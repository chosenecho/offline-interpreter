import { SessionSpeakerItem, getSpeakerDisplayName } from '../model/InterpreterModels';
import { SpeakerDecisionEngine } from './SpeakerDecisionEngine';

interface InternalSpeakerCluster {
  id: string;
  defaultLabel: string;
  customName: string | null;
  colorIndex: number;
  centroid: Float32Array;
  sampleCount: number;
}

export interface ClusterSnapshotState {
  clusters: InternalSpeakerCluster[];
  lastSpeakerId: string | null;
  nextSlotIndex: number;
}

export interface PreviewSpeakerPair {
  firstId: string;
  secondId: string;
}

/**
 * 端侧零延迟在线说话人聚类器（1:1 对齐 Android v2.1）：
 * - 硬上限 6 位对方（说话人 A ~ F），达上限后归入最相似者；
 * - 短句（< 1.2s）禁止新建角色，优先宽松匹配（>= 0.38），否则沿用上一位开口的对方；
 * - 支持改名、合并（按样本权重融合质心）、3 秒撤销快照与模拟对话预览。
 */
export class OnlineSpeakerClusterer {
  private readonly maxSpeakers: number;
  private readonly minCreateDurationSec: number;
  private readonly matchThreshold: number;
  private readonly shortMatchThreshold: number;

  private clusters: Map<string, InternalSpeakerCluster> = new Map<string, InternalSpeakerCluster>();
  private lastSpeakerId: string | null = null;
  private nextSlotIndex: number = 0;

  constructor(
    maxSpeakers: number = 6,
    minCreateDurationSec: number = 1.2,
    matchThreshold: number = 0.50,
    shortMatchThreshold: number = 0.38
  ) {
    this.maxSpeakers = maxSpeakers;
    this.minCreateDurationSec = minCreateDurationSec;
    this.matchThreshold = matchThreshold;
    this.shortMatchThreshold = shortMatchThreshold;
  }

  assignSpeaker(embedding: Float32Array | null, durationSec: number): string | null {
    if (embedding === null || embedding.length === 0) {
      return this.lastSpeakerId;
    }
    const normEmb: Float32Array = this.l2Normalize(embedding);

    let bestCluster: InternalSpeakerCluster | null = null;
    let bestSim: number = -1;
    this.clusters.forEach((c: InternalSpeakerCluster) => {
      const sim: number = SpeakerDecisionEngine.cosineSimilarity(normEmb, c.centroid);
      if (sim > bestSim) {
        bestSim = sim;
        bestCluster = c;
      }
    });

    // 极短插话（< 1.2s）禁止新建角色
    if (durationSec < this.minCreateDurationSec) {
      if (bestCluster !== null && bestSim >= this.shortMatchThreshold) {
        const matched: InternalSpeakerCluster = bestCluster;
        this.lastSpeakerId = matched.id;
        return matched.id;
      }
      return this.lastSpeakerId;
    }

    // 命中已有角色：滑动更新质心
    if (bestCluster !== null && bestSim >= this.matchThreshold) {
      const matched: InternalSpeakerCluster = bestCluster;
      this.updateCentroid(matched, normEmb);
      this.lastSpeakerId = matched.id;
      return matched.id;
    }

    // 未命中且未达硬上限：新建下一位对方角色（说话人 A ~ F）
    if (this.clusters.size < this.maxSpeakers) {
      const created: InternalSpeakerCluster = this.createNewCluster(normEmb);
      this.lastSpeakerId = created.id;
      return created.id;
    }

    // 已达上限，归入最相似者
    if (bestCluster !== null) {
      const fallback: InternalSpeakerCluster = bestCluster;
      this.lastSpeakerId = fallback.id;
      return fallback.id;
    }
    return this.lastSpeakerId;
  }

  renameSpeaker(speakerId: string, newName: string): boolean {
    const c: InternalSpeakerCluster | undefined = this.clusters.get(speakerId);
    if (c === undefined) {
      return false;
    }
    const trimmed: string = newName.trim();
    c.customName = trimmed.length > 0 ? trimmed : null;
    return true;
  }

  mergeSpeakers(fromId: string, intoId: string): boolean {
    if (fromId === intoId) {
      return false;
    }
    const from: InternalSpeakerCluster | undefined = this.clusters.get(fromId);
    const into: InternalSpeakerCluster | undefined = this.clusters.get(intoId);
    if (from === undefined || into === undefined) {
      return false;
    }

    const wInto: number = Math.max(1, into.sampleCount);
    const wFrom: number = Math.max(1, from.sampleCount);
    if (into.centroid.length === from.centroid.length) {
      const merged: Float32Array = new Float32Array(into.centroid.length);
      for (let i = 0; i < into.centroid.length; i++) {
        merged[i] = into.centroid[i] * wInto + from.centroid[i] * wFrom;
      }
      into.centroid = this.l2Normalize(merged);
    }
    into.sampleCount += from.sampleCount;
    if ((into.customName === null || into.customName.trim().length === 0) &&
      from.customName !== null && from.customName.trim().length > 0) {
      into.customName = from.customName;
    }

    this.clusters.delete(fromId);
    if (this.lastSpeakerId === fromId) {
      this.lastSpeakerId = intoId;
    }
    return true;
  }

  profiles(): Map<string, SessionSpeakerItem> {
    const out: Map<string, SessionSpeakerItem> = new Map<string, SessionSpeakerItem>();
    this.clusters.forEach((c: InternalSpeakerCluster, key: string) => {
      out.set(key, {
        id: c.id,
        defaultLabel: c.defaultLabel,
        customName: c.customName,
        colorIndex: c.colorIndex,
        sampleCount: c.sampleCount,
      });
    });
    return out;
  }

  profileList(): SessionSpeakerItem[] {
    const list: SessionSpeakerItem[] = [];
    this.clusters.forEach((c: InternalSpeakerCluster) => {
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
    const c: InternalSpeakerCluster | undefined = this.clusters.get(speakerId);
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
    const list: InternalSpeakerCluster[] = [];
    this.clusters.forEach((c: InternalSpeakerCluster) => {
      list.push({
        id: c.id,
        defaultLabel: c.defaultLabel,
        customName: c.customName,
        colorIndex: c.colorIndex,
        centroid: new Float32Array(c.centroid),
        sampleCount: c.sampleCount,
      });
    });
    return {
      clusters: list,
      lastSpeakerId: this.lastSpeakerId,
      nextSlotIndex: this.nextSlotIndex,
    };
  }

  restore(snap: ClusterSnapshotState): void {
    this.clusters.clear();
    for (let i = 0; i < snap.clusters.length; i++) {
      const st: InternalSpeakerCluster = snap.clusters[i];
      this.clusters.set(st.id, {
        id: st.id,
        defaultLabel: st.defaultLabel,
        customName: st.customName,
        colorIndex: st.colorIndex,
        centroid: new Float32Array(st.centroid),
        sampleCount: st.sampleCount,
      });
    }
    this.lastSpeakerId = snap.lastSpeakerId;
    this.nextSlotIndex = snap.nextSlotIndex;
  }

  reset(): void {
    this.clusters.clear();
    this.lastSpeakerId = null;
    this.nextSlotIndex = 0;
  }

  seedPreviewSpeakers(): PreviewSpeakerPair {
    const embA: Float32Array = new Float32Array(16);
    embA[0] = 1.0;
    const embB: Float32Array = new Float32Array(16);
    embB[1] = 1.0;

    const keys: string[] = Array.from(this.clusters.keys());
    const idA: string = keys.length > 0 ? keys[0] : this.createNewCluster(embA).id;
    const idB: string = keys.length > 1 ? keys[1] : this.createNewCluster(embB).id;
    this.lastSpeakerId = idB;
    return { firstId: idA, secondId: idB };
  }

  private createNewCluster(normEmb: Float32Array): InternalSpeakerCluster {
    const letters: string[] = ['A', 'B', 'C', 'D', 'E', 'F'];
    let chosenIndex: number = this.nextSlotIndex % letters.length;
    for (let i = 0; i < letters.length; i++) {
      if (!this.clusters.has(letters[i])) {
        chosenIndex = i;
        break;
      }
    }
    const letter: string = letters[chosenIndex];
    this.nextSlotIndex = Math.max(this.nextSlotIndex + 1, chosenIndex + 1);

    const cluster: InternalSpeakerCluster = {
      id: letter,
      defaultLabel: `说话人 ${letter}`,
      customName: null,
      colorIndex: chosenIndex,
      centroid: new Float32Array(normEmb),
      sampleCount: 1,
    };
    this.clusters.set(letter, cluster);
    return cluster;
  }

  private updateCentroid(cluster: InternalSpeakerCluster, normEmb: Float32Array): void {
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
