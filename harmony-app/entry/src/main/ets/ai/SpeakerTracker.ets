import {
  getSpeakerDisplayName,
  SensitivityConfig,
  SessionSpeakerItem,
  SpeakerDecisionResult,
  SpeakerRoleType,
  SubtitleRecord,
} from '../model/InterpreterModels';

const MIN_DURATION_FOR_SV_S: number = 0.80;
const MAX_HISTORY_SAMPLES: number = 80;
const AHC_MERGE_THRESHOLD: number = 0.58;
const AHC_TRIGGER_INTERVAL: number = 5;
const CENTROID_GATE_CLEAN_SEC: number = 1.50;
const CENTROID_GATE_MAX_OVERLAP: number = 0.20;
const CENTROID_GATE_MIN_SIM: number = 0.56;
const CENTROID_GATE_MIN_MARGIN: number = 0.06;

interface SpeakerClusterNode {
  id: string;
  defaultLabel: string;
  customName: string | null;
  colorIndex: number;
  centroid: Float32Array;
  sampleCount: number;
  userLocked: boolean;
}

interface PureEmbeddingEntry {
  subtitleId: number;
  clusterId: string;
  embedding: Float32Array;
}

export interface ClusterMergeEvent {
  fromId: string;
  intoId: string;
}

export interface SpeakerAssignOutcome {
  speakerId: string | null;
  merges: ClusterMergeEvent[];
}

export interface ClusterSnapshotState {
  clusters: SpeakerClusterNode[];
  lastSpeakerId: string | null;
  nextSlotIndex: number;
}

/**
 * v2.0 说话人全生命周期状态机（合并原 SpeakerDecisionEngine + OnlineSpeakerClusterer）：
 * - 支持双语多锚点本人声纹过滤（与多人聚类解耦，未录本人声纹同样可区分 2~6 位对方）；
 * - 快轨：余弦相似度 + Margin 判别 + 高纯度门控 EMA 质心更新；
 * - 慢轨：维护近 80 条高纯度向量，每新建角色或每 5 条样本运行 <2ms Average-Linkage AHC，自动合并裂变角色；
 * - 同说话人语义碎片续接判别。
 */
export class SpeakerTracker {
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
    minCreateCleanSec: number = 1.2,
    matchThreshold: number = 0.50,
    shortMatchThreshold: number = 0.38
  ) {
    this.maxSpeakers = maxSpeakers;
    this.minCreateCleanSec = minCreateCleanSec;
    this.matchThreshold = matchThreshold;
    this.shortMatchThreshold = shortMatchThreshold;
  }

  static cosineSimilarity(a: Float32Array, b: Float32Array): number {
    if (a.length !== b.length || a.length === 0) {
      return 0;
    }
    let dot: number = 0;
    let normA: number = 0;
    let normB: number = 0;
    for (let i = 0; i < a.length; i++) {
      const va: number = a[i];
      const vb: number = b[i];
      dot += va * vb;
      normA += va * va;
      normB += vb * vb;
    }
    const denom: number = Math.sqrt(normA) * Math.sqrt(normB);
    return denom <= 1e-8 ? 0 : dot / denom;
  }

  static maxAnchorSimilarity(emb: Float32Array | null, anchors: Float32Array[]): number | null {
    if (emb === null || emb.length === 0 || anchors.length === 0) {
      return null;
    }
    let best: number = -1;
    for (let i = 0; i < anchors.length; i++) {
      const sim: number = SpeakerTracker.cosineSimilarity(emb, anchors[i]);
      if (sim > best) {
        best = sim;
      }
    }
    return best > -1 ? best : null;
  }

  static decideSelfOrOther(
    detectedLang: string,
    targetLangCode: string,
    cleanDurationSec: number,
    similarity: number | null,
    voiceprintEnabled: boolean,
    sensitivity: SensitivityConfig,
    languageTrusted: boolean = true
  ): SpeakerDecisionResult {
    // A display hint (e.g. Latin-script English) is not grounds for skipping interpretation.
    const sameLang: boolean = languageTrusted && detectedLang !== 'und' &&
      detectedLang.trim().toLowerCase() === targetLangCode.trim().toLowerCase();

    if (!voiceprintEnabled || similarity === null) {
      if (sameLang) {
        return { role: 'SELF', similarity: similarity, reason: 'LID降级: 目标语一致', shouldTranslate: false };
      }
      return { role: 'OTHER', similarity: similarity, reason: `LID降级: 外语(${detectedLang})`, shouldTranslate: true };
    }

    if (cleanDurationSec < MIN_DURATION_FOR_SV_S && sameLang) {
      return { role: 'SELF', similarity: similarity, reason: '短句+目标语一致防误播', shouldTranslate: false };
    }

    if (similarity >= sensitivity.highThreshold) {
      return { role: 'SELF', similarity: similarity, reason: `CAM++高置信本人(${similarity.toFixed(2)})`, shouldTranslate: false };
    }

    if (similarity >= sensitivity.lowThreshold) {
      if (sameLang) {
        return { role: 'SELF', similarity: similarity, reason: '灰区+LID一致判本人', shouldTranslate: false };
      }
      return { role: 'OTHER', similarity: similarity, reason: `灰区+外语(${detectedLang})判对方`, shouldTranslate: true };
    }

    if (sameLang) {
      return { role: 'OTHER', similarity: similarity, reason: '对方已为目标语，仅记字幕', shouldTranslate: false };
    }
    return { role: 'OTHER', similarity: similarity, reason: `CAM++判定对方(${similarity.toFixed(2)})`, shouldTranslate: true };
  }

  /**
   * 同说话人语义碎片续接判别（防神经分割偶发过切）。
   */
  static shouldMergeWithPrevious(
    prev: SubtitleRecord | null,
    role: SpeakerRoleType,
    speakerId: string | null,
    gapMs: number
  ): boolean {
    if (prev === null || prev.role !== role || prev.speakerId !== speakerId) {
      return false;
    }
    if (gapMs < 0 || gapMs >= 1200) {
      return false;
    }
    const text: string = prev.originalText.trim();
    if (text.length === 0) {
      return false;
    }
    const lastCh: string = text.charAt(text.length - 1);
    const terminalPunct: string = '。！？.!?';
    return terminalPunct.indexOf(lastCh) < 0;
  }

  /**
   * 快轨在线归属 + 门控质心更新 + 慢轨后台 AHC 重聚。
   */
  assignOtherSpeaker(
    subtitleId: number,
    embedding: Float32Array | null,
    cleanDurationSec: number,
    overlapRatio: number = 0.0,
    lowQuality: boolean = false
  ): SpeakerAssignOutcome {
    if (embedding === null || embedding.length === 0) {
      return { speakerId: this.lastSpeakerId, merges: [] };
    }
    const normEmb: Float32Array = this.l2Normalize(embedding);
    if (!Number.isFinite(normEmb[0]) || SpeakerTracker.cosineSimilarity(normEmb, normEmb) < 0.99) {
      return { speakerId: null, merges: [] };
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
      const sim: number = SpeakerTracker.cosineSimilarity(normEmb, c.centroid);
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
        return { speakerId: matched.id, merges: [] };
      }
      return { speakerId: this.lastSpeakerId, merges: [] };
    }

    let assignedId: string;
    let createdNew: boolean = false;
    const isHighPurity: boolean =
      cleanDurationSec >= CENTROID_GATE_CLEAN_SEC && overlapRatio < CENTROID_GATE_MAX_OVERLAP;

    // 2. 命中已有角色：满足高纯度 + 高置信 + 清晰判别间隔才更新质心
    if (bestCluster !== null && bestSim >= this.matchThreshold) {
      const matched: SpeakerClusterNode = bestCluster;
      assignedId = matched.id;
      const canUpdateCentroid: boolean =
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
      return { speakerId: null, merges: [] };
    }

    this.lastSpeakerId = assignedId;

    // 5. 高纯度样本入历史池，并按需触发慢轨 AHC 重聚 (<2ms)
    let merges: ClusterMergeEvent[] = [];
    if (isHighPurity) {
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
      merges = this.runBackgroundAhcMerge();
      for (let i = 0; i < merges.length; i++) {
        if (assignedId === merges[i].fromId) {
          assignedId = merges[i].intoId;
        }
        if (this.lastSpeakerId === merges[i].fromId) {
          this.lastSpeakerId = merges[i].intoId;
        }
      }
    }

    return { speakerId: assignedId, merges: merges };
  }

  /**
   * 慢轨后台 Average-Linkage AHC 重聚：自动合并因跨语种/远场波动裂变的同一说话人。
   */
  runBackgroundAhcMerge(): ClusterMergeEvent[] {
    const merges: ClusterMergeEvent[] = [];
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
        // 用户手动改名或样本数更多的角色作为保留目标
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
        sum += SpeakerTracker.cosineSimilarity(vecsA[i], vecsB[j]);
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
      // Explicitly merging a new live voice into a historical label is a user-initiated rebind.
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
    // Keep old labels addressable without reusing an ID (A…Z, AA…).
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
    const wOld: number = Math.max(1, Math.min(8, cluster.sampleCount));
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
