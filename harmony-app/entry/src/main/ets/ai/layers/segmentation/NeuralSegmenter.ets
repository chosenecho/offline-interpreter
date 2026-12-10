import { hilog } from '@kit.PerformanceAnalysisKit';
import nativeAi, {
  NativeLocalTurnSegment,
  NativeSegmenterInitResult,
  NativeSegmentTurnsResult,
} from 'liboffline_ai_napi.so';
import { OfflineModelManager } from '../../../download/OfflineModelManager';
import { LocalTurnSegmentItem } from '../../../model/InterpreterModels';

const DOMAIN: number = 0x3211;
const TAG: string = 'NeuralSegmenter';
const SAMPLE_RATE: number = 16000;
const MIN_TURN_SAMPLES: number = 3200;  // 0.20 s @ 16 kHz

export interface SegmenterOutput {
  turns: LocalTurnSegmentItem[];
  cutSample: number;
}

export interface NeuralSegmenterLike {
  isReady(): boolean;
  getBackendLabel(): string;
  init(modelManager: OfflineModelManager): Promise<void>;
  segment(samples: Float32Array, streamingProbe: boolean): Promise<SegmenterOutput | null>;
  release(): void;
}

/**
 * 无状态局部神经分割器薄封装（reverb-diarization-v1 / pyannote-segmentation-3.0）。
 */
export class NeuralSegmenter implements NeuralSegmenterLike {
  private handle: number = 0;
  private backendLabel: string = '未加载（纯 VAD 回退）';

  isReady(): boolean {
    return this.handle > 0;
  }

  getBackendLabel(): string {
    return this.backendLabel;
  }

  async init(modelManager: OfflineModelManager): Promise<void> {
    this.release();
    const onnxPath: string | null = modelManager.getSegmenterOnnxPath();
    if (onnxPath === null) {
      this.backendLabel = '未下载（纯 VAD 回退）';
      return;
    }
    try {
      const res: NativeSegmenterInitResult = await nativeAi.initSegmenterAsync(onnxPath, 2);
      if (res.handle > 0) {
        this.handle = res.handle;
        this.backendLabel = onnxPath.indexOf('reverb') >= 0
          ? 'Reverb 神经分割 (ORT)'
          : 'Pyannote 3.0 神经分割 (ORT)';
      } else {
        this.backendLabel = `加载失败: ${res.errorMessage}`;
      }
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'initSegmenterAsync failed: %{public}s', JSON.stringify(err));
      this.backendLabel = '神经分割异常（纯 VAD 回退）';
    }
    hilog.info(DOMAIN, TAG, 'Segmenter init result: %{public}s', this.backendLabel);
  }

  async segment(samples: Float32Array, streamingProbe: boolean): Promise<SegmenterOutput | null> {
    if (this.handle <= 0 || samples.length === 0) {
      return null;
    }
    try {
      const res: NativeSegmentTurnsResult = await nativeAi.segmentTurnsAsync(
        this.handle,
        samples,
        SAMPLE_RATE,
        streamingProbe
      );
      if (res.errorMessage.length > 0) {
        hilog.warn(DOMAIN, TAG, 'segmentTurnsAsync error: %{public}s', res.errorMessage);
        return null;
      }
      const nowMs: number = Date.now();
      const out: LocalTurnSegmentItem[] = [];
      for (let i = 0; i < res.turns.length; i++) {
        const t: NativeLocalTurnSegment = res.turns[i];
        const s: number = Math.max(0, Math.min(samples.length, t.startSample));
        const e: number = Math.max(s, Math.min(samples.length, t.endSample));
        if (e - s < MIN_TURN_SAMPLES) {
          continue;
        }
        const slice: Float32Array = new Float32Array(e - s);
        slice.set(samples.subarray(s, e));
        out.push({
          samples: slice,
          cleanMask: t.cleanMask,
          frameHopSamples: t.frameHopSamples,
          cleanDurationSec: t.cleanDurationSec,
          overlapRatio: t.overlapRatio,
          capturedAtMs: nowMs,
        });
      }
      hilog.info(
        DOMAIN,
        TAG,
        'Segment in=%{public}dms probe=%{public}s turns=%{public}d cut=%{public}dms ms=%{public}d',
        Math.round((samples.length / SAMPLE_RATE) * 1000),
        String(streamingProbe),
        out.length,
        Math.round((res.cutSample / SAMPLE_RATE) * 1000),
        res.latencyMs
      );
      return { turns: out, cutSample: res.cutSample };
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'segmentTurnsAsync exception: %{public}s', JSON.stringify(err));
      return null;
    }
  }

  release(): void {
    if (this.handle > 0) {
      try {
        nativeAi.releaseSegmenter(this.handle);
      } catch (_e) {
        // ignore
      }
      this.handle = 0;
    }
  }
}
