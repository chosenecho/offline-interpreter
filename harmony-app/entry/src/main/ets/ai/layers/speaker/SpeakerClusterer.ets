import { getSpeakerDisplayName, SessionSpeakerItem } from '../../../model/InterpreterModels';
import {
  ClusterSnapshotState,
  SpeakerClusterNode,
  SpeakerClusterOutcome,
  SpeakerRevision,
} from '../../contracts/PipelineTypes';
import { SelfVoiceMatcher } from './SelfVoiceMatcher';

const MAX_HISTORY_SAMPLES: number = 80;
const AHC_MERGE_THRESHOLD: number = 0.68;
const AHC_TRIGGER_INTERVAL: number = 5;
const CENTROID_GATE_CLEAN_SEC: number = 1.60;
const CENTROID_GATE_MAX_OVERLAP: number = 0.20;
const CENTROID_GATE_MIN_SIM: number = 0.66;
const CENTROID_GATE_MIN_MARGIN: number = 0.10;

export interface ClusterMatchProbe {
  speakerId: string | null;
  bestSim: number;
  margin: number;
  clusterCount: number;
}

interface PureEmbeddingEntry {
  subtitleId: number;
  clusterId: string;
  embedding: Float32Array;
}

/**
 * 纯声学在线说话人聚类器（快轨在线匹配 + 门控质心更新 + 慢轨后台 AHC 重聚）：
 * 只消费 192 维声纹向量和纯声学质量门控，不感知 ASR 文本或语种。
 */
export class SpeakerClusterer {
  private readonly maxSpeakers: number;
  private readonly minCreateCleanSec: number;
  private readonly matchThreshold: number;
  private readonly shortMatchThreshold: number;

  private clusters: Map<string, SpeakerClusterNode> = new Map<string, SpeakerClusterNode>();
  private historyPool: PureEmbeddingEntry[] = [];
  private highQualitySinceAhc: number = 0;
  private lastSpeakerId: string | null = null;
  private nextSlotIndex: number = 0;

  constructor(
    maxSpeakers: number = 6,
    minCreateCleanSec: number = 1.40,
    matchThreshold: number = 0.56,
    shortMatchThreshold: number = 0.45
  ) {
    this.maxSpeakers = maxSpeakers;
    this.minCreateCleanSec = minCreateCleanSec;
    this.matchThreshold = matchThreshold;
    this.shortMatchThreshold = shortMatchThreshold;
  }

  /**
   * 只读声纹分类探针（不修改任何聚类状态），供滑窗切分器检测已知说话人间的明确切换（如 A↔B）。
   */
  classifyEmbedding(embedding: Float32Array): ClusterMatchProbe {
    if (embedding.length === 0) {
      return { speakerId: null, bestSim: -1, margin: 0, clusterCount: 0 };
    }
    const normEmb: Float32Array = this.l2Normalize(embedding);
    let bestId: string | null = null;
    let bestSim: number = -1;
    let secondBestSim: number = -1;
    let matchableCount: number = 0;
    this.clusters.forEach((c: SpeakerClusterNode) => {
      if (c.centroid.length === 0 || c.centroid.length !== normEmb.length) {
        return;
      }
      matchableCount++;
      const sim: number = SelfVoiceMatcher.cosineSimilarity(normEmb, c.centroid);
      if (sim > bestSim) {
        secondBestSim = bestSim;
        bestSim = sim;
        bestId = c.id;
      } else if (sim > secondBestSim) {
        secondBestSim = sim;
      }
    });
    const margin: number = secondBestSim > -1 ? (bestSim - secondBestSim) : 0;
    return {
      speakerId: bestId,
      bestSim: bestSim,
      margin: margin,
      clusterCount: matchableCount,
    };
  }

  assignOtherSpeaker(
    subtitleId: number,
    embedding: Float32Array | null,
    cleanDurationSec: number,
    overlapRatio: number = 0.0,
    lowQuality: boolean = false,
    allowCentroidUpdate: boolean = true
  ): SpeakerClusterOutcome {
    if (embedding === null || embedding.length === 0) {
      return { speakerId: this.lastSpeakerId, revisions: [] };
    }
    const normEmb: Float32Array = this.l2Normalize(embedding);
    if (!Number.isFinite(normEmb[0]) || SelfVoiceMatcher.cosineSimilarity(normEmb, normEmb) < 0.99) {
      return { speakerId: null, revisions: [] };
    }

    let bestCluster: SpeakerClusterNode | null = null;
    let bestSim: number = -1;
    let secondBestSim: number = -1;
    let matchableCount: number = 0;
    this.clusters.forEach((c: SpeakerClusterNode) => {
      // Restored profiles are display metadata, never biometric evidence.
      if (c.centroid.length === 0 || c.centroid.length !== normEmb.length) {
        return;
      }
      matchableCount++;
      const sim: number = SelfVoiceMatcher.cosineSimilarity(normEmb, c.centroid);
      if (sim > bestSim) {
        secondBestSim = bestSim;
        bestSim = sim;
        bestCluster = c;
      } else if (sim > secondBestSim) {
        secondBestSim = sim;
      }
    });
    const margin: number = secondBestSim > -1 ? (bestSim - secondBestSim) : 1.0;

    // 1. 短插话或低纯度/高重叠段：严禁新建角色或污染质心
    if (lowQuality || cleanDurationSec < this.minCreateCleanSec || overlapRatio >= 0.35) {
      if (bestCluster !== null && bestSim >= this.shortMatchThreshold) {
        const matched: SpeakerClusterNode = bestCluster;
        this.lastSpeakerId = matched.id;
        return { speakerId: matched.id, revisions: [], bestSim: bestSim, secondBestSim: secondBestSim };
      }
      return { speakerId: this.lastSpeakerId, revisions: [], bestSim: bestSim, secondBestSim: secondBestSim };
    }

    let assignedId: string;
    let createdNew: boolean = false;
    const isHighPurity: boolean =
      cleanDurationSec >= CENTROID_GATE_CLEAN_SEC && overlapRatio < CENTROID_GATE_MAX_OVERLAP;

    // 2. 命中已有角色：
    // - 常规匹配：bestSim >= matchThreshold (0.56)
    // - 已有 2+ 说话人且优势显著（bestSim >= 0.48 && margin >= 0.15，例如激动/轻重叠时 best=0.550 vs sec=0.358）：
    //   直接归入胜出角色，杜绝误建鬼影说话人 C（不更新质心以保纯度）。
    const matchedByMargin: boolean =
      bestCluster !== null &&
      matchableCount >= 2 &&
      bestSim >= 0.48 &&
      margin >= 0.15;
    if (bestCluster !== null && (bestSim >= this.matchThreshold || matchedByMargin)) {
      const matched: SpeakerClusterNode = bestCluster;
      assignedId = matched.id;
      const canUpdateCentroid: boolean =
        allowCentroidUpdate &&
        isHighPurity &&
        bestSim >= CENTROID_GATE_MIN_SIM &&
        (matchableCount < 2 || margin >= CENTROID_GATE_MIN_MARGIN);
      if (canUpdateCentroid) {
        this.updateCentroid(matched, normEmb);
      }
    } else if (matchableCount < this.maxSpeakers) {
      // 3. 未命中且未达上限：新建对方角色
      const created: SpeakerClusterNode = this.createNewCluster(normEmb);
      assignedId = created.id;
      createdNew = true;
    } else {
      // Reaching capacity is not evidence that an unmatched voice belongs to anyone on file.
      this.lastSpeakerId = null;
      return { speakerId: null, revisions: [] };
    }

    this.lastSpeakerId = assignedId;

    // 4. 高纯度单句样本入历史池，并按需触发慢轨 AHC 重聚
    let revisions: SpeakerRevision[] = [];
    if (allowCentroidUpdate && isHighPurity) {
      this.historyPool.push({
        subtitleId: subtitleId,
        clusterId: assignedId,
        embedding: normEmb,
      });
      while (this.historyPool.length > MAX_HISTORY_SAMPLES) {
        this.historyPool.shift();
      }
      this.highQualitySinceAhc += 1;
    }

    if (createdNew || this.highQualitySinceAhc >= AHC_TRIGGER_INTERVAL) {
      this.highQualitySinceAhc = 0;
      revisions = this.runBackgroundAhcMerge();
      for (let i = 0; i < revisions.length; i++) {
        if (assignedId === revisions[i].fromId) {
          assignedId = revisions[i].intoId;
        }
        if (this.lastSpeakerId === revisions[i].fromId) {
          this.lastSpeakerId = revisions[i].intoId;
        }
      }
    }

    return { speakerId: assignedId, revisions: revisions, bestSim: bestSim, secondBestSim: secondBestSim };
  }

  runBackgroundAhcMerge(): SpeakerRevision[] {
    const merges: SpeakerRevision[] = [];
    if (this.clusters.size < 2) {
      return merges;
    }

    let mergedAny: boolean = true;
    while (mergedAny && this.clusters.size >= 2) {
      mergedAny = false;
      const ids: string[] = [];
      this.clusters.forEach((c: SpeakerClusterNode) => {
        if (c.centroid.length > 0) {
          ids.push(c.id);
        }
      });
      let bestPairA: string = '';
      let bestPairB: string = '';
      let bestAvgSim: number = -1;

      for (let i = 0; i < ids.length; i++) {
        for (let j = i + 1; j < ids.length; j++) {
          const avgSim: number = this.computeAverageLinkageSim(ids[i], ids[j]);
          if (avgSim > bestAvgSim) {
            bestAvgSim = avgSim;
            bestPairA = ids[i];
            bestPairB = ids[j];
          }
        }
      }

      if (bestAvgSim >= AHC_MERGE_THRESHOLD && bestPairA.length > 0 && bestPairB.length > 0) {
        const nodeA: SpeakerClusterNode | undefined = this.clusters.get(bestPairA);
        const nodeB: SpeakerClusterNode | undefined = this.clusters.get(bestPairB);
        if (nodeA === undefined || nodeB === undefined) {
          break;
        }
        let intoId: string = bestPairA;
        let fromId: string = bestPairB;
        if (nodeB.userLocked && !nodeA.userLocked) {
          intoId = bestPairB;
          fromId = bestPairA;
        } else if (nodeA.userLocked === nodeB.userLocked && nodeB.sampleCount > nodeA.sampleCount) {
          intoId = bestPairB;
          fromId = bestPairA;
        }
        if (this.mergeSpeakers(fromId, intoId)) {
          merges.push({ fromId: fromId, intoId: intoId });
          mergedAny = true;
        }
      }
    }
    return merges;
  }

  private computeAverageLinkageSim(idA: string, idB: string): number {
    const vecsA: Float32Array[] = [];
    const vecsB: Float32Array[] = [];
    for (let i = 0; i < this.historyPool.length; i++) {
      const entry: PureEmbeddingEntry = this.historyPool[i];
      if (entry.clusterId === idA) {
        vecsA.push(entry.embedding);
      } else if (entry.clusterId === idB) {
        vecsB.push(entry.embedding);
      }
    }
    const cA: SpeakerClusterNode | undefined = this.clusters.get(idA);
    const cB: SpeakerClusterNode | undefined = this.clusters.get(idB);
    if (vecsA.length === 0 && cA !== undefined) {
      vecsA.push(cA.centroid);
    }
    if (vecsB.length === 0 && cB !== undefined) {
      vecsB.push(cB.centroid);
    }
    if (vecsA.length === 0 || vecsB.length === 0) {
      return -1;
    }
    let sum: number = 0;
    let count: number = 0;
    for (let i = 0; i < vecsA.length; i++) {
      for (let j = 0; j < vecsB.length; j++) {
        sum += SelfVoiceMatcher.cosineSimilarity(vecsA[i], vecsB[j]);
        count += 1;
      }
    }
    return count > 0 ? sum / count : -1;
  }

  renameSpeaker(speakerId: string, newName: string): boolean {
    const c: SpeakerClusterNode | undefined = this.clusters.get(speakerId);
    if (c === undefined) {
      return false;
    }
    const trimmed: string = newName.trim();
    c.customName = trimmed.length > 0 ? trimmed : null;
    c.userLocked = trimmed.length > 0;
    return true;
  }

  mergeSpeakers(fromId: string, intoId: string): boolean {
    if (fromId === intoId) {
      return false;
    }
    const src: SpeakerClusterNode | undefined = this.clusters.get(fromId);
    const dst: SpeakerClusterNode | undefined = this.clusters.get(intoId);
    if (src === undefined || dst === undefined) {
      return false;
    }
    if (dst.centroid.length === 0 && src.centroid.length > 0) {
      dst.centroid = new Float32Array(src.centroid);
      dst.sampleCount = src.sampleCount;
    } else if (src.centroid.length === dst.centroid.length && src.centroid.length > 0) {
      const totalW: number = Math.max(1, src.sampleCount + dst.sampleCount);
      const merged: Float32Array = new Float32Array(dst.centroid.length);
      for (let i = 0; i < dst.centroid.length; i++) {
        merged[i] = (dst.centroid[i] * dst.sampleCount + src.centroid[i] * src.sampleCount) / totalW;
      }
      dst.centroid = this.l2Normalize(merged);
      dst.sampleCount += src.sampleCount;
    }
    for (let i = 0; i < this.historyPool.length; i++) {
      if (this.historyPool[i].clusterId === fromId) {
        this.historyPool[i].clusterId = intoId;
      }
    }
    this.clusters.delete(fromId);
    if (this.lastSpeakerId === fromId) {
      this.lastSpeakerId = intoId;
    }
    return true;
  }

  profileList(): SessionSpeakerItem[] {
    const list: SessionSpeakerItem[] = [];
    this.clusters.forEach((c: SpeakerClusterNode) => {
      list.push({
        id: c.id,
        defaultLabel: c.defaultLabel,
        customName: c.customName,
        colorIndex: c.colorIndex,
        sampleCount: c.sampleCount,
      });
    });
    return list;
  }

  displayNameFor(speakerId: string | null): string | null {
    if (speakerId === null) {
      return null;
    }
    const c: SpeakerClusterNode | undefined = this.clusters.get(speakerId);
    if (c === undefined) {
      return null;
    }
    return getSpeakerDisplayName({
      id: c.id,
      defaultLabel: c.defaultLabel,
      customName: c.customName,
      colorIndex: c.colorIndex,
      sampleCount: c.sampleCount,
    });
  }

  speakerCount(): number {
    return this.clusters.size;
  }

  snapshot(): ClusterSnapshotState {
    const list: SpeakerClusterNode[] = [];
    this.clusters.forEach((c: SpeakerClusterNode) => {
      list.push({
        id: c.id,
        defaultLabel: c.defaultLabel,
        customName: c.customName,
        colorIndex: c.colorIndex,
        centroid: new Float32Array(c.centroid),
        sampleCount: c.sampleCount,
        userLocked: c.userLocked,
      });
    });
    return {
      clusters: list,
      lastSpeakerId: this.lastSpeakerId,
      nextSlotIndex: this.nextSlotIndex,
    };
  }

  restore(snap: ClusterSnapshotState): void {
    this.reset();
    for (let i = 0; i < snap.clusters.length; i++) {
      const st: SpeakerClusterNode = snap.clusters[i];
      this.clusters.set(st.id, {
        id: st.id,
        defaultLabel: st.defaultLabel,
        customName: st.customName,
        colorIndex: st.colorIndex,
        centroid: new Float32Array(st.centroid),
        sampleCount: st.sampleCount,
        userLocked: st.userLocked,
      });
    }
    this.lastSpeakerId = snap.lastSpeakerId;
    this.nextSlotIndex = snap.nextSlotIndex;
  }

  restoreProfiles(profiles: SessionSpeakerItem[]): void {
    this.reset();
    for (let i = 0; i < profiles.length; i++) {
      const p: SessionSpeakerItem = profiles[i];
      this.clusters.set(p.id, {
        id: p.id,
        defaultLabel: p.defaultLabel,
        customName: p.customName,
        colorIndex: p.colorIndex,
        centroid: new Float32Array(0),
        sampleCount: p.sampleCount,
        userLocked: p.customName !== null && p.customName.trim().length > 0,
      });
    }
    this.nextSlotIndex = profiles.length;
  }

  reset(): void {
    this.clusters.clear();
    this.historyPool = [];
    this.highQualitySinceAhc = 0;
    this.lastSpeakerId = null;
    this.nextSlotIndex = 0;
  }

  private createNewCluster(normEmb: Float32Array): SpeakerClusterNode {
    let letter: string = '';
    let index: number = 0;
    do {
      index = this.nextSlotIndex++;
      let value: number = index + 1;
      letter = '';
      while (value > 0) {
        value--;
        letter = String.fromCharCode(65 + value % 26) + letter;
        value = Math.floor(value / 26);
      }
    } while (this.clusters.has(letter));
    const node: SpeakerClusterNode = {
      id: letter,
      defaultLabel: `说话人 ${letter}`,
      customName: null,
      colorIndex: index % 6,
      centroid: new Float32Array(normEmb),
      sampleCount: 1,
      userLocked: false,
    };
    this.clusters.set(letter, node);
    return node;
  }

  private updateCentroid(cluster: SpeakerClusterNode, normEmb: Float32Array): void {
    if (cluster.centroid.length !== normEmb.length) {
      return;
    }
    const wOld: number = Math.max(2, Math.min(10, cluster.sampleCount + 1));
    const updated: Float32Array = new Float32Array(normEmb.length);
    for (let i = 0; i < normEmb.length; i++) {
      updated[i] = (cluster.centroid[i] * wOld + normEmb[i]) / (wOld + 1);
    }
    cluster.centroid = this.l2Normalize(updated);
    cluster.sampleCount += 1;
  }

  private l2Normalize(vec: Float32Array): Float32Array {
    let sumSq: number = 0;
    for (let i = 0; i < vec.length; i++) {
      sumSq += vec[i] * vec[i];
    }
    const norm: number = Math.sqrt(sumSq);
    const out: Float32Array = new Float32Array(vec.length);
    if (norm <= 1e-8) {
      out.set(vec);
      return out;
    }
    for (let i = 0; i < vec.length; i++) {
      out[i] = vec[i] / norm;
    }
    return out;
  }
}
