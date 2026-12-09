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
import { SpeakerClusterer } from './SpeakerClusterer';

const DOMAIN: number = 0x3211;
const TAG: string = 'SpeakerLayer';
const SAMPLE_RATE: number = 16000;

export interface SpeakerLayerLike {
  isReady(): boolean;
  getBackendLabel(): string;
  hasActiveSelfVoiceprint(): boolean;
  analyze(segment: SpeechSegment): Promise<SpeakerAnalysis>;
  assignCluster(subtitleId: number, analysis: SpeakerAnalysis): SpeakerClusterOutcome;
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

  assignCluster(subtitleId: number, analysis: SpeakerAnalysis): SpeakerClusterOutcome {
    if (!this.multiSpeakerEnabled) {
      return { speakerId: null, revisions: [] };
    }
    return this.clusterer.assignOtherSpeaker(
      subtitleId,
      analysis.embedding,
      analysis.cleanSec,
      analysis.overlapRatio,
      analysis.lowQuality
    );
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
