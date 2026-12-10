import { hilog } from '@kit.PerformanceAnalysisKit';
import nativeAi, { NativeSpeakerEmbeddingResult, NativeSpeakerInitResult } from 'liboffline_ai_napi.so';
import { OfflineModelManager } from '../../../download/OfflineModelManager';
import { SessionSpeakerItem, SpeakerExtractOutput } from '../../../model/InterpreterModels';
import {
  ClusterSnapshotState,
  SpeakerAnalysis,
  SpeakerClusterOutcome,
  SpeechSegment,
} from '../../contracts/PipelineTypes';
import { SelfVoiceMatcher } from './SelfVoiceMatcher';
import { ClusterMatchProbe, SpeakerClusterer } from './SpeakerClusterer';

const DOMAIN: number = 0x3211;
const TAG: string = 'SpeakerLayer';
const SAMPLE_RATE: number = 16000;

export interface SpeakerLayerLike {
  isReady(): boolean;
  getBackendLabel(): string;
  hasActiveSelfVoiceprint(): boolean;
  analyze(segment: SpeechSegment): Promise<SpeakerAnalysis>;
  analyzeAudioSlice?(segmentId: number, samples: Float32Array): Promise<SpeakerAnalysis>;
  shouldSplitSentenceCard?(currentSpeakerId: string | null, analysis: SpeakerAnalysis): boolean;
  splitBySpeakerChange?(segment: SpeechSegment): Promise<SpeechSegment[]>;
  probeMidStreamSpeakerSwitch?(audio: Float32Array): Promise<number>;
  assignCluster(subtitleId: number, analysis: SpeakerAnalysis, allowCentroidUpdate?: boolean): SpeakerClusterOutcome;
  profileList(): SessionSpeakerItem[];
  renameSpeaker(speakerId: string, newName: string): boolean;
  mergeSpeakers(fromId: string, intoId: string): boolean;
  snapshot(): ClusterSnapshotState;
  restore(snap: ClusterSnapshotState): void;
  restoreProfiles(profiles: SessionSpeakerItem[]): void;
  reset(): void;
}

/**
 * ③ 说话人识别与聚类层（3D-Speaker CAM++ NPU/CPU + 本人双语锚点比对 + 在线/AHC聚类）：
 * 只负责从切分出的音频提取声纹、比对本人相似度和维护对方说话人标签，不读取 ASR 文本或语种。
 */
export class SpeakerLayer implements SpeakerLayerLike {
  private handle: number = 0;
  private backendLabel: string = '未加载';
  private selfAnchors: Float32Array[] = [];
  private voiceprintEnabled: boolean = true;
  private multiSpeakerEnabled: boolean = true;
  private readonly clusterer: SpeakerClusterer;

  constructor(clusterer?: SpeakerClusterer) {
    this.clusterer = clusterer !== undefined ? clusterer : new SpeakerClusterer();
  }

  isReady(): boolean {
    return this.handle > 0;
  }

  getBackendLabel(): string {
    return this.backendLabel;
  }

  setSelfVoiceprints(anchors: Float32Array[]): void {
    this.selfAnchors = anchors;
  }

  setVoiceprintEnabled(enabled: boolean): void {
    this.voiceprintEnabled = enabled;
  }

  setMultiSpeakerEnabled(enabled: boolean): void {
    this.multiSpeakerEnabled = enabled;
  }

  hasActiveSelfVoiceprint(): boolean {
    return this.voiceprintEnabled && this.selfAnchors.length > 0;
  }

  async init(modelManager: OfflineModelManager): Promise<void> {
    this.release();
    const omcPath: string | null = modelManager.getCamppOmcPath();
    const onnxPath: string | null = modelManager.getCamppOnnxPath();
    const cacheDir: string = modelManager.getCamppCacheDir();

    if (omcPath !== null) {
      try {
        const res: NativeSpeakerInitResult = await nativeAi.initSpeakerAsync(omcPath, cacheDir, true, 2);
        if (res.handle > 0) {
          this.handle = res.handle;
          this.backendLabel = `CAM++ NPU (${res.deviceName})`;
          hilog.info(DOMAIN, TAG, 'Speaker init result: %{public}s', this.backendLabel);
          return;
        }
        hilog.warn(DOMAIN, TAG, 'CAM++ NPU init skipped: %{public}s', res.errorMessage);
      } catch (err) {
        hilog.warn(DOMAIN, TAG, 'CAM++ NPU init exception: %{public}s', JSON.stringify(err));
      }
    }

    if (onnxPath !== null) {
      try {
        const res: NativeSpeakerInitResult = await nativeAi.initSpeakerAsync(onnxPath, '', false, 2);
        if (res.handle > 0) {
          this.handle = res.handle;
          this.backendLabel = 'CAM++ CPU (ORT)';
          hilog.info(DOMAIN, TAG, 'Speaker init result: %{public}s', this.backendLabel);
          return;
        }
        this.backendLabel = `加载失败: ${res.errorMessage}`;
      } catch (err) {
        hilog.error(DOMAIN, TAG, 'CAM++ CPU init exception: %{public}s', JSON.stringify(err));
        this.backendLabel = 'CAM++ 加载异常';
      }
      hilog.info(DOMAIN, TAG, 'Speaker init result: %{public}s', this.backendLabel);
      return;
    }
    this.backendLabel = '未下载 CAM++ 模型';
    hilog.info(DOMAIN, TAG, 'Speaker init result: %{public}s', this.backendLabel);
  }

  async analyze(segment: SpeechSegment): Promise<SpeakerAnalysis> {
    const needSpeaker: boolean = this.isReady() && (this.multiSpeakerEnabled || this.hasActiveSelfVoiceprint());
    if (!needSpeaker) {
      return {
        segmentId: segment.segmentId,
        embedding: null,
        selfSimilarity: null,
        cleanSec: segment.cleanDurationSec,
        overlapRatio: segment.overlapRatio,
        lowQuality: false,
        speakerMs: 0,
      };
    }

    const t0: number = Date.now();
    const out: SpeakerExtractOutput | null = await this.extractMasked(
      segment.samples,
      segment.cleanMask,
      segment.frameHopSamples
    );
    const speakerMs: number = Date.now() - t0;
    const emb: Float32Array | null = out !== null ? out.embedding : null;
    const cleanSec: number = out !== null && out.cleanDurationSec > 0
      ? out.cleanDurationSec
      : segment.cleanDurationSec;
    const selfSim: number | null = SelfVoiceMatcher.maxAnchorSimilarity(emb, this.selfAnchors);

    return {
      segmentId: segment.segmentId,
      embedding: emb,
      selfSimilarity: selfSim,
      cleanSec: cleanSec,
      overlapRatio: segment.overlapRatio,
      lowQuality: out !== null ? out.lowQuality : false,
      speakerMs: speakerMs,
    };
  }

  /**
   * 单句提交前的轻量声纹分析（~30–50ms）：
   * 同时支持本人声纹即时过滤（SELF 跳过翻译/TTS）与多说话人句界即时分卡。
   */
  async analyzeAudioSlice(segmentId: number, samples: Float32Array): Promise<SpeakerAnalysis> {
    const rawSec: number = samples.length / SAMPLE_RATE;
    const needSpeaker: boolean = this.isReady() && (this.multiSpeakerEnabled || this.hasActiveSelfVoiceprint());
    if (!needSpeaker || samples.length < 400) {
      return {
        segmentId: segmentId,
        embedding: null,
        selfSimilarity: null,
        cleanSec: rawSec,
        overlapRatio: 0,
        lowQuality: samples.length < 400,
        speakerMs: 0,
      };
    }
    const t0: number = Date.now();
    // Copy to zero-offset buffer (arkui_napi requirement)
    const sliceCopy: Float32Array = samples.slice();
    const out: SpeakerExtractOutput | null = await this.extractMasked(sliceCopy);
    const speakerMs: number = Date.now() - t0;
    const emb: Float32Array | null = out !== null ? out.embedding : null;
    const cleanSec: number = out !== null && out.cleanDurationSec > 0 ? out.cleanDurationSec : 0;
    const selfSim: number | null = SelfVoiceMatcher.maxAnchorSimilarity(emb, this.selfAnchors);
    return {
      segmentId: segmentId,
      embedding: emb,
      selfSimilarity: selfSim,
      cleanSec: cleanSec,
      overlapRatio: 0,
      lowQuality: out !== null ? out.lowQuality : true,
      speakerMs: speakerMs,
    };
  }

  /**
   * 句界说话人切换判定（只读不改质心）：
   * - 极短句（<0.65s 有效人声）或低质量直接沿用当前卡说话人，绝不乱拆；
   * - 2+ 已有簇：命中另一已知簇即在句界开新卡（0.65–0.85s 简短反驳需 sim>=0.50 && margin>=0.18；
   *   0.85–1.20s 需 sim>=0.45 && margin>=0.10；>=1.20s 需 sim>=0.45 && margin>=0.08）；
   * - 仅 1 簇（首次发现第二说话人）：cleanSec>=1.4s 且 sim<0.46，或 cleanSec>=0.85s 且余弦骤降 <0.32 立即开新卡。
   */
  shouldSplitSentenceCard(currentSpeakerId: string | null, analysis: SpeakerAnalysis): boolean {
    if (
      !this.multiSpeakerEnabled ||
      currentSpeakerId === null ||
      analysis.embedding === null ||
      analysis.lowQuality ||
      analysis.cleanSec < 0.65
    ) {
      return false;
    }
    const probe: ClusterMatchProbe = this.clusterer.classifyEmbedding(analysis.embedding);
    if (probe.clusterCount === 0) {
      return false;
    }
    let split: boolean = false;
    if (probe.clusterCount >= 2) {
      if (probe.speakerId !== null && probe.speakerId !== currentSpeakerId) {
        if (analysis.cleanSec >= 1.20 && probe.bestSim >= 0.45 && probe.margin >= 0.08) {
          split = true;
        } else if (analysis.cleanSec >= 0.85 && probe.bestSim >= 0.45 && probe.margin >= 0.10) {
          split = true;
        } else if (analysis.cleanSec >= 0.65 && probe.bestSim >= 0.50 && probe.margin >= 0.18) {
          split = true;
        }
      } else if (analysis.cleanSec >= 1.40 && probe.bestSim < 0.42) {
        split = true;
      }
    } else if (probe.clusterCount === 1) {
      if ((analysis.cleanSec >= 1.40 && probe.bestSim < 0.46) || (analysis.cleanSec >= 0.85 && probe.bestSim < 0.32)) {
        split = true;
      }
    }
    if (split) {
      hilog.info(
        DOMAIN,
        TAG,
        'SentenceSpkSplit cur=%{public}s -> probe=%{public}s sim=%{public}s margin=%{public}s clean=%{public}ss k=%{public}d',
        currentSpeakerId,
        probe.speakerId ?? 'new',
        probe.bestSim.toFixed(3),
        probe.margin.toFixed(3),
        analysis.cleanSec.toFixed(2),
        probe.clusterCount
      );
    }
    return split;
  }

  /**
   * 句中轻量 CAM++ 换人探针（连续发言 >= 4.5s 时每 2.0s 调用一次）：
   * - 仅对比句首 1.5s 与当前尾段 1.5s（同人仅 2 次调用 ~60ms 即返回 0）；
   * - 仅当确认换人（非同一已知说话人 + 集群翻转或余弦骤降 + 左右整段复核 + 新人已讲满 >= 1.2s）时返回能量谷底切点。
   */
  async probeMidStreamSpeakerSwitch(audio: Float32Array): Promise<number> {
    const MIN_PROBE_SAMPLES: number = 64000; // 4.0 s
    if (!this.multiSpeakerEnabled || !this.isReady() || audio.length < MIN_PROBE_SAMPLES) {
      return 0;
    }
    const totalLen: number = audio.length;
    const winLen: number = 24000;        // 1.5 s
    const minLeftSamples: number = 24000; // 1.5 s prior speaker
    const minRightSamples: number = 19200; // 1.2 s new speaker
    const minCleanSec: number = 0.50;
    const clusterMinSim: number = 0.54;
    const clusterMinMargin: number = 0.09;

    const headOut: SpeakerExtractOutput | null = await this.extractMasked(audio.slice(0, winLen));
    const tailOut: SpeakerExtractOutput | null = await this.extractMasked(audio.slice(totalLen - winLen, totalLen));
    if (
      headOut === null || tailOut === null ||
      headOut.embedding.length === 0 || tailOut.embedding.length === 0 ||
      headOut.cleanDurationSec < minCleanSec || tailOut.cleanDurationSec < minCleanSec
    ) {
      return 0;
    }

    const headEmb: Float32Array = this.l2Normalize(headOut.embedding);
    const tailEmb: Float32Array = this.l2Normalize(tailOut.embedding);
    const resolveKnown = (emb: Float32Array): string | null => {
      const p: ClusterMatchProbe = this.clusterer.classifyEmbedding(emb);
      if (p.clusterCount >= 2 && p.speakerId !== null && p.bestSim >= clusterMinSim && p.margin >= clusterMinMargin) {
        return p.speakerId;
      }
      return null;
    };

    const headSpk: string | null = resolveKnown(headEmb);
    const tailSpk: string | null = resolveKnown(tailEmb);
    if (headSpk !== null && tailSpk !== null && headSpk === tailSpk) {
      return 0; // Ironclad same-speaker veto
    }
    const htCos: number = SelfVoiceMatcher.cosineSimilarity(headEmb, tailEmb);
    const hasMulti: boolean = this.clusterer.speakerCount() >= 2;
    const flipped: boolean = headSpk !== null && tailSpk !== null && headSpk !== tailSpk;
    // Keep blind threshold close to proven 15:10 tuning (0.36/0.38) so true B<->A switches
    // under speakerphone reverb (~0.32–0.37) are caught before poisoning Cluster A's centroid.
    const blindThr: number = hasMulti ? 0.36 : 0.38;
    if (!flipped && htCos >= blindThr) {
      return 0;
    }

    // Confirmed candidate speaker switch -> 4-step binary search across [1.5s, total - 1.2s]
    let loSample: number = minLeftSamples;
    let hiSample: number = totalLen - minRightSamples;
    for (let step = 0; step < 4 && hiSample - loSample > 4800; step++) {
      const midSample: number = Math.floor((loSample + hiSample) / 2);
      const w0: number = Math.max(0, Math.min(totalLen - winLen, midSample - Math.floor(winLen / 2)));
      const midOut: SpeakerExtractOutput | null = await this.extractMasked(audio.slice(w0, w0 + winLen));
      if (midOut === null || midOut.embedding.length === 0) {
        break;
      }
      const midEmb: Float32Array = this.l2Normalize(midOut.embedding);
      const simL: number = SelfVoiceMatcher.cosineSimilarity(midEmb, headEmb);
      const simR: number = SelfVoiceMatcher.cosineSimilarity(midEmb, tailEmb);
      if (simL >= simR) {
        loSample = midSample;
      } else {
        hiSample = midSample;
      }
    }
    const estSample: number = Math.floor((loSample + hiSample) / 2);
    const cutPos: number = this.findEnergyValley(audio, estSample, minLeftSamples, totalLen - minRightSamples);
    if (cutPos < minLeftSamples || totalLen - cutPos < minRightSamples) {
      return 0;
    }

    // Full left vs right verification with same-speaker veto & realistic clean speech minimums:
    // left (>=1.5s raw) requires >=0.90s active speech (blocks 0.80s lowQ fragments);
    // right (>=1.2s raw) requires >=0.65s active speech (matches ~60% speech density while blocking silence).
    const leftOut: SpeakerExtractOutput | null = await this.extractMasked(audio.slice(0, cutPos));
    const rightOut: SpeakerExtractOutput | null = await this.extractMasked(audio.slice(cutPos, totalLen));
    if (
      leftOut === null || rightOut === null ||
      leftOut.embedding.length === 0 || rightOut.embedding.length === 0 ||
      leftOut.cleanDurationSec < 0.90 || rightOut.cleanDurationSec < 0.65
    ) {
      return 0;
    }
    const leftEmb: Float32Array = this.l2Normalize(leftOut.embedding);
    const rightEmb: Float32Array = this.l2Normalize(rightOut.embedding);
    const leftSpk: string | null = resolveKnown(leftEmb);
    const rightSpk: string | null = resolveKnown(rightEmb);
    if (leftSpk !== null && rightSpk !== null && leftSpk === rightSpk) {
      return 0;
    }
    const lrCos: number = SelfVoiceMatcher.cosineSimilarity(leftEmb, rightEmb);
    const verifyFlip: boolean = leftSpk !== null && rightSpk !== null && leftSpk !== rightSpk;
    const verifyThr: number = hasMulti ? 0.40 : 0.42;
    if (!verifyFlip && lrCos >= verifyThr) {
      return 0;
    }
    hilog.info(
      DOMAIN,
      TAG,
      'CamppMidProbe dur=%{public}dms cut=%{public}dms ht=%{public}s lr=%{public}s flip=%{public}s',
      Math.round((totalLen / SAMPLE_RATE) * 1000),
      Math.round((cutPos / SAMPLE_RATE) * 1000),
      htCos.toFixed(3),
      lrCos.toFixed(3),
      String(verifyFlip)
    );
    return cutPos;
  }

  /**
   * 基于 CAM++ 滑窗声纹突变检测的说话人切分（解决远场/同扬声器下 Reverb 漏切或晚切导致的两人粘连）：
   * - 按 1.5s 窗 / 1.0s 步长提取声纹（跳过纯静音窗），追踪当前说话人运行质心；
   * - 余弦骤降 (< 0.40) 时二分精确定位边界并贴合 ±0.30s 能量谷底，再验证左右全段声纹余弦 (< 0.46)；
   * - 单人发言原样返回 `[segment]`（不破坏流式缓存命中）；多人粘连拆分为多段纯单人 SpeechSegment。
   */
  async splitBySpeakerChange(segment: SpeechSegment): Promise<SpeechSegment[]> {
    const MIN_SPLIT_AUDIO_SAMPLES: number = 48000; // 3.0 s @ 16 kHz
    if (!this.multiSpeakerEnabled || !this.isReady() || segment.samples.length < MIN_SPLIT_AUDIO_SAMPLES) {
      return [segment];
    }
    const pcm: Float32Array = segment.samples;
    const totalLen: number = pcm.length;
    const winLen: number = 24000;   // 1.5 s
    const hopLen: number = 21600;   // 1.35 s (~35% faster while maintaining full overlap coverage)
    const minCleanWindowSec: number = 0.45;
    const hasMultiClusters: boolean = this.clusterer.speakerCount() >= 2;
    // When A/B centroids already exist, rely on cluster-flip for A<->B and keep blind cosine strict
    // (0.38/0.42) so one speaker's intonation variance NEVER shreds a single sentence into A+A or B+B.
    const changeThreshold: number = hasMultiClusters ? 0.38 : 0.40;
    const verifyThreshold: number = hasMultiClusters ? 0.42 : 0.44;
    const minTurnSamples: number = 19200; // 1.20 s (prevents tiny phrase/word fragments)
    const clusterMinSim: number = 0.54;
    const clusterMinMargin: number = 0.09;

    const starts: number[] = [];
    for (let s = 0; s + winLen <= totalLen; s += hopLen) {
      starts.push(s);
    }
    if (starts.length === 0) {
      return [segment];
    }
    const lastStart: number = totalLen - winLen;
    if (lastStart - starts[starts.length - 1] >= 5600) { // >= 0.35 s tail uncovered
      starts.push(lastStart);
    }
    if (starts.length < 2) {
      return [segment];
    }

    const t0: number = Date.now();
    const embs: Float32Array[] = [];
    const centers: number[] = [];
    for (let i = 0; i < starts.length; i++) {
      const s: number = starts[i];
      const out: SpeakerExtractOutput | null = await this.extractMasked(pcm.slice(s, s + winLen));
      if (out !== null && out.embedding.length > 0 && out.cleanDurationSec >= minCleanWindowSec) {
        embs.push(this.l2Normalize(out.embedding));
        centers.push(s + Math.floor(winLen / 2));
      }
    }
    if (embs.length < 2) {
      return [segment];
    }

    const resolveKnownSpeaker = (emb: Float32Array): string | null => {
      const p: ClusterMatchProbe = this.clusterer.classifyEmbedding(emb);
      if (p.clusterCount >= 2 && p.speakerId !== null && p.bestSim >= clusterMinSim && p.margin >= clusterMinMargin) {
        return p.speakerId;
      }
      return null;
    };

    const cutSamples: number[] = [];
    let curCentroid: Float32Array = new Float32Array(embs[0]);
    let curCount: number = 1;
    let curKnownSpk: string | null = resolveKnownSpeaker(curCentroid);
    let turnStartSample: number = 0;
    let idx: number = 1;
    let minObservedSim: number = 1.0;

    while (idx < embs.length) {
      const sim: number = SelfVoiceMatcher.cosineSimilarity(embs[idx], curCentroid);
      if (sim < minObservedSim) {
        minObservedSim = sim;
      }
      const winKnownSpk: string | null = resolveKnownSpeaker(embs[idx]);
      const sameKnownSpeaker: boolean =
        curKnownSpk !== null && winKnownSpk !== null && winKnownSpk === curKnownSpk;
      const clusterFlipped: boolean =
        curKnownSpk !== null && winKnownSpk !== null && winKnownSpk !== curKnownSpk;
      if (!sameKnownSpeaker && (sim < changeThreshold || clusterFlipped)) {
        const refLeft: Float32Array = curCentroid;
        let refRight: Float32Array = embs[idx];
        if (idx + 1 < embs.length && SelfVoiceMatcher.cosineSimilarity(embs[idx + 1], embs[idx]) >= 0.48) {
          refRight = this.averageNormalized(embs[idx], embs[idx + 1]);
        }

        let loSample: number = Math.max(turnStartSample + minTurnSamples, centers[idx - 1] - 9600);
        let hiSample: number = Math.min(totalLen - minTurnSamples, centers[idx] + 4000);
        if (hiSample > loSample) {
          for (let step = 0; step < 3; step++) {
            const midSample: number = Math.floor((loSample + hiSample) / 2);
            const w0: number = Math.max(0, Math.min(totalLen - winLen, midSample - Math.floor(winLen / 2)));
            const midOut: SpeakerExtractOutput | null = await this.extractMasked(pcm.slice(w0, w0 + winLen));
            if (midOut === null || midOut.embedding.length === 0) {
              break;
            }
            const midEmb: Float32Array = this.l2Normalize(midOut.embedding);
            const simLeft: number = SelfVoiceMatcher.cosineSimilarity(midEmb, refLeft);
            const simRight: number = SelfVoiceMatcher.cosineSimilarity(midEmb, refRight);
            if (simLeft >= simRight) {
              loSample = midSample;
            } else {
              hiSample = midSample;
            }
          }
          const estSample: number = Math.floor((loSample + hiSample) / 2);
          const cutPos: number = this.findEnergyValley(pcm, estSample, turnStartSample + minTurnSamples, totalLen - minTurnSamples);
          if (cutPos - turnStartSample >= minTurnSamples && totalLen - cutPos >= minTurnSamples) {
            const rightVerifyEnd: number = Math.min(totalLen, cutPos + 48000); // up to 3.0s of new turn
            const leftOut: SpeakerExtractOutput | null = await this.extractMasked(pcm.slice(turnStartSample, cutPos));
            const rightOut: SpeakerExtractOutput | null = await this.extractMasked(pcm.slice(cutPos, rightVerifyEnd));
            if (
              leftOut !== null &&
              rightOut !== null &&
              leftOut.embedding.length > 0 &&
              rightOut.embedding.length > 0 &&
              leftOut.cleanDurationSec >= 0.70 &&
              rightOut.cleanDurationSec >= 0.50
            ) {
              const leftEmb: Float32Array = this.l2Normalize(leftOut.embedding);
              const rightEmb: Float32Array = this.l2Normalize(rightOut.embedding);
              const lrCos: number = SelfVoiceMatcher.cosineSimilarity(leftEmb, rightEmb);
              const leftSpk: string | null = resolveKnownSpeaker(leftEmb);
              const rightSpk: string | null = resolveKnownSpeaker(rightEmb);
              const verifiedSameSpk: boolean =
                leftSpk !== null && rightSpk !== null && leftSpk === rightSpk;
              const verifiedClusterFlip: boolean =
                leftSpk !== null && rightSpk !== null && leftSpk !== rightSpk;
              if (!verifiedSameSpk && (lrCos < verifyThreshold || verifiedClusterFlip)) {
                cutSamples.push(cutPos);
                turnStartSample = cutPos;
                curCentroid = rightEmb;
                curCount = 1;
                curKnownSpk = rightSpk;
                while (idx < centers.length && centers[idx] < cutPos + 8000) {
                  idx++;
                }
                continue;
              }
            }
          }
        }
      }
      if (sim >= 0.55 && !clusterFlipped) {
        const next: Float32Array = new Float32Array(curCentroid.length);
        for (let k = 0; k < curCentroid.length; k++) {
          next[k] = curCentroid[k] * curCount + embs[idx][k];
        }
        curCentroid = this.l2Normalize(next);
        curCount++;
        if (curKnownSpk === null) {
          curKnownSpk = resolveKnownSpeaker(curCentroid);
        }
      }
      idx++;
    }

    const elapsedMs: number = Date.now() - t0;
    if (cutSamples.length === 0) {
      hilog.info(DOMAIN, TAG, 'CamppSplit seg=%{public}d dur=%{public}dms wins=%{public}d minSim=%{public}s -> 1 turn (%{public}dms)',
        segment.segmentId, Math.round((totalLen / SAMPLE_RATE) * 1000), embs.length, minObservedSim.toFixed(3), elapsedMs);
      return [segment];
    }

    const bounds: number[] = [0];
    for (let i = 0; i < cutSamples.length; i++) {
      bounds.push(cutSamples[i]);
    }
    bounds.push(totalLen);

    const outSegments: SpeechSegment[] = [];
    let cursorMs: number = segment.startMs;
    for (let i = 0; i < bounds.length - 1; i++) {
      const s: number = bounds[i];
      const e: number = bounds[i + 1];
      const slice: Float32Array = new Float32Array(e - s);
      slice.set(pcm.subarray(s, e));
      const durMs: number = Math.round(((e - s) / SAMPLE_RATE) * 1000);
      const isLast: boolean = i === bounds.length - 2;
      const endMs: number = isLast ? segment.endMs : Math.min(segment.endMs, cursorMs + durMs);
      outSegments.push({
        segmentId: i === 0 ? segment.segmentId : segment.segmentId * 100 + i,
        stamp: segment.stamp,
        startMs: cursorMs,
        endMs: endMs,
        capturedAtMs: endMs,
        samples: slice,
        cleanMask: new Uint8Array(0),
        frameHopSamples: 270,
        cleanDurationSec: slice.length / SAMPLE_RATE,
        overlapRatio: 0,
        cause: isLast ? segment.cause : 'speakerSwitch',
        pauseTail: isLast ? segment.pauseTail : false,
      });
      cursorMs = endMs;
    }
    hilog.info(
      DOMAIN,
      TAG,
      'CamppSplit seg=%{public}d dur=%{public}dms wins=%{public}d -> %{public}d turns (%{public}dms)',
      segment.segmentId,
      Math.round((totalLen / SAMPLE_RATE) * 1000),
      embs.length,
      outSegments.length,
      elapsedMs
    );
    return outSegments;
  }

  private findEnergyValley(pcm: Float32Array, centerSample: number, minSample: number, maxSample: number): number {
    const halfSearch: number = 4800; // ±300 ms
    const lo: number = Math.max(minSample, centerSample - halfSearch);
    const hi: number = Math.min(maxSample, centerSample + halfSearch);
    if (hi <= lo) {
      return Math.max(minSample, Math.min(maxSample, centerSample));
    }
    const win: number = 1600; // 100 ms
    const halfWin: number = Math.floor(win / 2);
    const step: number = 320; // 20 ms
    let bestPos: number = Math.max(lo, Math.min(hi, centerSample));
    let bestEnergy: number = Number.POSITIVE_INFINITY;
    for (let p = lo; p <= hi; p += step) {
      const s0: number = Math.max(0, p - halfWin);
      const s1: number = Math.min(pcm.length, p + halfWin);
      let e: number = 0;
      for (let i = s0; i < s1; i++) {
        const v: number = pcm[i];
        e += v * v;
      }
      const meanE: number = s1 > s0 ? e / (s1 - s0) : 0;
      if (meanE < bestEnergy) {
        bestEnergy = meanE;
        bestPos = p;
      }
    }
    return bestPos;
  }

  private l2Normalize(vec: Float32Array): Float32Array {
    let sumSq: number = 0;
    for (let i = 0; i < vec.length; i++) {
      sumSq += vec[i] * vec[i];
    }
    const norm: number = Math.sqrt(sumSq);
    const out: Float32Array = new Float32Array(vec.length);
    if (norm > 1e-8) {
      for (let i = 0; i < vec.length; i++) {
        out[i] = vec[i] / norm;
      }
    }
    return out;
  }

  private averageNormalized(a: Float32Array, b: Float32Array): Float32Array {
    const len: number = Math.min(a.length, b.length);
    const out: Float32Array = new Float32Array(len);
    for (let i = 0; i < len; i++) {
      out[i] = a[i] + b[i];
    }
    return this.l2Normalize(out);
  }

  assignCluster(subtitleId: number, analysis: SpeakerAnalysis, allowCentroidUpdate: boolean = true): SpeakerClusterOutcome {
    if (!this.multiSpeakerEnabled) {
      return { speakerId: null, revisions: [] };
    }
    const outcome: SpeakerClusterOutcome = this.clusterer.assignOtherSpeaker(
      subtitleId,
      analysis.embedding,
      analysis.cleanSec,
      analysis.overlapRatio,
      analysis.lowQuality,
      allowCentroidUpdate
    );
    const bestStr: string = outcome.bestSim !== undefined && outcome.bestSim >= -0.99
      ? outcome.bestSim.toFixed(3)
      : 'n/a';
    const secStr: string = outcome.secondBestSim !== undefined && outcome.secondBestSim >= -0.99
      ? outcome.secondBestSim.toFixed(3)
      : 'n/a';
    hilog.info(
      DOMAIN,
      TAG,
      'Spk sub=%{public}d -> %{public}s clean=%{public}ss ovl=%{public}s lowQ=%{public}s best=%{public}s sec=%{public}s k=%{public}d rev=%{public}d',
      subtitleId,
      outcome.speakerId ?? 'null',
      analysis.cleanSec.toFixed(2),
      analysis.overlapRatio.toFixed(2),
      String(analysis.lowQuality),
      bestStr,
      secStr,
      this.clusterer.speakerCount(),
      outcome.revisions.length
    );
    return outcome;
  }

  async extractMasked(
    samples: Float32Array,
    cleanMask: Uint8Array = new Uint8Array(0),
    frameHopSamples: number = 270
  ): Promise<SpeakerExtractOutput | null> {
    if (this.handle <= 0 || samples.length < 400) {
      return null;
    }
    try {
      const res: NativeSpeakerEmbeddingResult = await nativeAi.extractSpeakerMaskedAsync(
        this.handle,
        samples,
        cleanMask,
        frameHopSamples,
        SAMPLE_RATE
      );
      if (res.errorMessage.length === 0 && res.embedding.length > 0) {
        return {
          embedding: res.embedding,
          cleanDurationSec: res.cleanDurationSec,
          lowQuality: res.lowQuality,
        };
      }
      hilog.warn(DOMAIN, TAG, 'CAM++ extract error: %{public}s', res.errorMessage);
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'CAM++ extract exception: %{public}s', JSON.stringify(err));
    }
    return null;
  }

  /**
   * 7 秒中英双语录入：切分为前后两段分别提取 L2 声纹锚点，防止单 3s 窗丢弃另一语种。
   */
  async extractBilingualAnchors(clip: Float32Array): Promise<Float32Array[]> {
    if (this.handle <= 0 || clip.length < SAMPLE_RATE) {
      return [];
    }
    if (clip.length < SAMPLE_RATE * 4) {
      const single: SpeakerExtractOutput | null = await this.extractMasked(clip);
      return single !== null ? [single.embedding] : [];
    }
    const mid: number = Math.floor(clip.length / 2);
    const firstHalf: Float32Array = new Float32Array(mid);
    firstHalf.set(clip.subarray(0, mid));
    const secondHalf: Float32Array = new Float32Array(clip.length - mid);
    secondHalf.set(clip.subarray(mid));

    const firstOut: SpeakerExtractOutput | null = await this.extractMasked(firstHalf);
    const secondOut: SpeakerExtractOutput | null = await this.extractMasked(secondHalf);
    const anchors: Float32Array[] = [];
    if (firstOut !== null && firstOut.embedding.length > 0) {
      anchors.push(firstOut.embedding);
    }
    if (secondOut !== null && secondOut.embedding.length > 0) {
      anchors.push(secondOut.embedding);
    }
    return anchors;
  }

  renameSpeaker(speakerId: string, newName: string): boolean {
    return this.clusterer.renameSpeaker(speakerId, newName);
  }

  mergeSpeakers(fromId: string, intoId: string): boolean {
    return this.clusterer.mergeSpeakers(fromId, intoId);
  }

  profileList(): SessionSpeakerItem[] {
    return this.clusterer.profileList();
  }

  snapshot(): ClusterSnapshotState {
    return this.clusterer.snapshot();
  }

  restore(snap: ClusterSnapshotState): void {
    this.clusterer.restore(snap);
  }

  restoreProfiles(profiles: SessionSpeakerItem[]): void {
    this.clusterer.restoreProfiles(profiles);
  }

  reset(): void {
    this.clusterer.reset();
  }

  release(): void {
    if (this.handle > 0) {
      try {
        nativeAi.releaseSpeaker(this.handle);
      } catch (_e) {
        // ignore
      }
      this.handle = 0;
    }
  }
}
