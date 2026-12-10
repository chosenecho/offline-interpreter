import { hilog } from '@kit.PerformanceAnalysisKit';
import {
  SileroVadConfig,
  SpeechSegment as VadSpeechSegment,
  TenVadConfig,
  Vad,
  VadConfig,
} from 'sherpa_onnx';
import { OfflineModelManager } from '../../../download/OfflineModelManager';
import { findVadSegmentationConfig, VadSegmentationConfig } from '../../../model/InterpreterModels';
import { SegmentCause } from '../../contracts/PipelineTypes';

const DOMAIN: number = 0x3211;
const TAG: string = 'VadWatchdog';
const SAMPLE_RATE: number = 16000;
const MAX_RING_SAMPLES: number = 160000;       // 10.0 s @ 16 kHz (legacy neural window)
const MAX_ENDPOINT_SAMPLES: number = 448000;   // 28.0 s @ 16 kHz (invisible safety fuse below Qwen3-ASR 30s ceiling)

export interface WatchdogTickResult {
  flushAudio: Float32Array | null;
  probeAudio: Float32Array | null;
  flushCause?: SegmentCause;
}

export interface EndpointTickResult {
  started: boolean;
  preRollAudio: Float32Array | null;
  liveFrame: Float32Array | null;
  probeAudio?: Float32Array | null;
  ended: boolean;
  endAudio: Float32Array | null;
  endCause?: SegmentCause;
  remainderStart: Float32Array | null;
}

export interface FallbackVadSegment {
  audio: Float32Array;
  cause: SegmentCause;
}

/**
 * 轻量看门狗 VAD + 10s 滚动缓冲触发器：
 * - 当神经分割器就绪时：维护最长 10s 活跃音频缓冲，尾静音/满 10s 停顿谷底切/3.5s+ 周期抢检返回待分割缓冲；
 * - 当神经分割器未下载时：退化为 Silero-VAD v5 整句弹出（未下载模型时再回退能量检测）。
 */
export class VadWatchdog {
  private vad: Vad | null = null;
  private watchdogVad: Vad | null = null;
  private modelManager: OfflineModelManager | null = null;
  private preset: VadSegmentationConfig = findVadSegmentationConfig('BALANCED');
  private backendLabel: string = '能量检测兜底';

  private ringChunks: Float32Array[] = [];
  private ringSamples: number = 0;
  private windowGeneration: number = 0;
  private acceptedSamples: number = 0;
  private inSpeech: boolean = false;
  private silenceSamples: number = 0;
  private sinceLastProbeSamples: number = 0;
  private preRollChunks: Float32Array[] = [];
  private preRollSamples: number = 0;

  windowVersion(): number {
    return this.windowGeneration;
  }

  windowHead(): number {
    return this.acceptedSamples - this.ringSamples;
  }

  getBackendLabel(): string {
    return this.backendLabel;
  }

  setPreset(preset: VadSegmentationConfig): void {
    this.preset = preset;
    if (this.modelManager !== null) {
      this.init(this.modelManager);
    }
  }

  init(modelManager: OfflineModelManager): void {
    this.modelManager = modelManager;
    this.vad = null;
    this.watchdogVad = null;
    if (modelManager.isKindReady('SILERO_VAD')) {
      try {
        const modelPath: string = modelManager.filePath('silero-vad-v5/silero_vad.onnx');
        const silero: SileroVadConfig = new SileroVadConfig(
          modelPath,
          this.preset.threshold,
          this.preset.minSpeechSec,
          this.preset.minSilenceSec,
          512,
          this.preset.maxSpeechSec
        );
        const ten: TenVadConfig = new TenVadConfig(
          '',
          0.5,
          this.preset.minSpeechSec,
          this.preset.minSilenceSec,
          256,
          this.preset.maxSpeechSec
        );
        const cfg: VadConfig = new VadConfig(silero, ten, SAMPLE_RATE, false, 1, 'cpu');
        this.vad = new Vad(cfg, 60);

        const wdSilero: SileroVadConfig = new SileroVadConfig(
          modelPath,
          this.preset.threshold,
          0.10,
          0.12,
          512,
          this.preset.maxSpeechSec
        );
        const wdTen: TenVadConfig = new TenVadConfig(
          '',
          0.5,
          0.10,
          0.12,
          256,
          this.preset.maxSpeechSec
        );
        const wdCfg: VadConfig = new VadConfig(wdSilero, wdTen, SAMPLE_RATE, false, 1, 'cpu');
        this.watchdogVad = new Vad(wdCfg, 60);
        this.backendLabel = `Silero-VAD v5 (${Math.round(this.preset.minSilenceSec * 1000)}ms)`;
        return;
      } catch (err) {
        this.vad = null;
        this.watchdogVad = null;
        hilog.warn(DOMAIN, TAG, 'Silero-VAD init failed: %{public}s', JSON.stringify(err));
      }
    }
    this.backendLabel = '能量检测兜底';
  }

  popFallbackVadSegments(frame: Float32Array): FallbackVadSegment[] {
    const out: FallbackVadSegment[] = [];
    if (this.vad !== null) {
      this.vad.acceptWaveform(frame);
      while (!this.vad.isEmpty()) {
        const seg: VadSpeechSegment = this.vad.front(false);
        this.vad.pop();
        if (seg.samples.length > 0) {
          const copy: Float32Array = new Float32Array(seg.samples.length);
          copy.set(seg.samples);
          out.push({ audio: copy, cause: 'silence' });
        }
      }
      return out;
    }
    const tick: WatchdogTickResult = this.acceptWatchdogFrame(frame, false);
    if (tick.flushAudio !== null) {
      out.push({ audio: tick.flushAudio, cause: tick.flushCause ?? 'silence' });
    }
    return out;
  }

  acceptWatchdogFrame(frame: Float32Array, allowStreamingProbe: boolean): WatchdogTickResult {
    this.acceptedSamples += frame.length;
    const isVoice: boolean = this.detectFrameSpeech(frame);
    const minSpeechSamples: number = Math.round(this.preset.minSpeechSec * SAMPLE_RATE);
    const minSilenceSamples: number = Math.round(this.preset.minSilenceSec * SAMPLE_RATE);
    const probeStartSamples: number = Math.round(3.5 * SAMPLE_RATE);
    const probeStepSamples: number = Math.round(0.75 * SAMPLE_RATE);

    if (!this.inSpeech) {
      this.pushPreRoll(frame);
      if (!isVoice) {
        return { flushAudio: null, probeAudio: null };
      }
      this.inSpeech = true;
      this.silenceSamples = 0;
      this.sinceLastProbeSamples = 0;
      for (let i = 0; i < this.preRollChunks.length; i++) {
        this.pushRing(this.preRollChunks[i]);
      }
      this.preRollChunks = [];
      this.preRollSamples = 0;
      return { flushAudio: null, probeAudio: null };
    }

    this.pushRing(frame);
    if (isVoice) {
      this.silenceSamples = 0;
    } else {
      this.silenceSamples += frame.length;
    }
    this.sinceLastProbeSamples += frame.length;
    this.sinceLastProbeSamples += frame.length;

    if (this.silenceSamples >= minSilenceSamples) {
      const audio: Float32Array = this.flattenRing();
      this.clearRing();
      if (audio.length >= minSpeechSamples) {
        return { flushAudio: audio, probeAudio: null, flushCause: 'silence' };
      }
      return { flushAudio: null, probeAudio: null };
    }

    if (this.ringSamples >= MAX_RING_SAMPLES) {
      const full: Float32Array = this.flattenRing();
      const cutPos: number = this.findTrailingPauseValley(full, minSpeechSamples);
      if (cutPos > 0 && cutPos < full.length) {
        const flushAudio: Float32Array = full.slice(0, cutPos);
        const remain: Float32Array = full.slice(cutPos);
        this.windowGeneration++;
        this.ringChunks = [remain];
        this.ringSamples = remain.length;
        this.inSpeech = true;
        this.silenceSamples = 0;
        this.sinceLastProbeSamples = 0;
        return { flushAudio: flushAudio, probeAudio: null, flushCause: 'maxLength' };
      }
      this.clearRing();
      if (full.length >= minSpeechSamples) {
        return { flushAudio: full, probeAudio: null, flushCause: 'maxLength' };
      }
      return { flushAudio: null, probeAudio: null };
    }

    if (allowStreamingProbe && this.ringSamples >= probeStartSamples && this.sinceLastProbeSamples >= probeStepSamples) {
      this.sinceLastProbeSamples = 0;
      return { flushAudio: null, probeAudio: this.flattenRing() };
    }

    return { flushAudio: null, probeAudio: null };
  }

  /**
   * P2 句内流式端点状态机（Silero-VAD v5 + 28s 安全阀 + 可选句中轻量 CAM++ 换人探针）：
   * - 句首触发 started + preRollAudio（300ms）；
   * - 句中每帧透出 liveFrame 供 StreamingAsrLayer 按 hop 增量解码，达 4.5s+ 每 2.0s 触发轻量探针；
   * - 静音或达 28s 安全阀停顿谷底时触发 ended + 完整 endAudio，若有谷底余段同步返回 remainderStart。
   */
  acceptEndpointFrame(frame: Float32Array, allowProbe: boolean = false): EndpointTickResult {
    this.acceptedSamples += frame.length;
    const isVoice: boolean = this.detectFrameSpeech(frame);
    const minSpeechSamples: number = Math.round(this.preset.minSpeechSec * SAMPLE_RATE);
    const minSilenceSamples: number = Math.round(this.preset.minSilenceSec * SAMPLE_RATE);
    const probeStartSamples: number = Math.round(4.5 * SAMPLE_RATE);
    const probeStepSamples: number = Math.round(2.0 * SAMPLE_RATE);

    if (!this.inSpeech) {
      this.pushPreRoll(frame);
      if (!isVoice) {
        return {
          started: false,
          preRollAudio: null,
          liveFrame: null,
          ended: false,
          endAudio: null,
          remainderStart: null,
        };
      }
      this.inSpeech = true;
      this.silenceSamples = 0;
      this.sinceLastProbeSamples = 0;
      for (let i = 0; i < this.preRollChunks.length; i++) {
        this.pushRing(this.preRollChunks[i]);
      }
      this.preRollChunks = [];
      this.preRollSamples = 0;
      const preRoll: Float32Array = this.flattenRing();
      return {
        started: true,
        preRollAudio: preRoll,
        liveFrame: null,
        ended: false,
        endAudio: null,
        remainderStart: null,
      };
    }

    this.pushRing(frame);
    if (isVoice) {
      this.silenceSamples = 0;
    } else {
      this.silenceSamples += frame.length;
    }
    this.sinceLastProbeSamples += frame.length;

    if (this.silenceSamples >= minSilenceSamples) {
      const audio: Float32Array = this.flattenRing();
      this.clearRing();
      return {
        started: false,
        preRollAudio: null,
        liveFrame: audio.length >= minSpeechSamples ? frame : null,
        ended: true,
        endAudio: audio.length >= minSpeechSamples ? audio : null,
        endCause: 'silence',
        remainderStart: null,
      };
    }

    if (this.ringSamples >= MAX_ENDPOINT_SAMPLES) {
      const full: Float32Array = this.flattenRing();
      const cutPos: number = this.findTrailingPauseValley(full, minSpeechSamples);
      if (cutPos > 0 && cutPos < full.length) {
        const flushAudio: Float32Array = full.slice(0, cutPos);
        const remain: Float32Array = full.slice(cutPos);
        this.windowGeneration++;
        this.ringChunks = [remain];
        this.ringSamples = remain.length;
        this.inSpeech = true;
        this.silenceSamples = 0;
        this.sinceLastProbeSamples = 0;
        return {
          started: false,
          preRollAudio: null,
          liveFrame: null,
          ended: true,
          endAudio: flushAudio,
          endCause: 'maxLength',
          remainderStart: remain,
        };
      }
      this.clearRing();
      return {
        started: false,
        preRollAudio: null,
        liveFrame: frame,
        ended: true,
        endAudio: full.length >= minSpeechSamples ? full : null,
        endCause: 'maxLength',
        remainderStart: null,
      };
    }

    let probeAudio: Float32Array | null = null;
    if (allowProbe && this.ringSamples >= probeStartSamples && this.sinceLastProbeSamples >= probeStepSamples) {
      this.sinceLastProbeSamples = 0;
      probeAudio = this.flattenRing();
    }

    return {
      started: false,
      preRollAudio: null,
      liveFrame: frame,
      probeAudio: probeAudio,
      ended: false,
      endAudio: null,
      remainderStart: null,
    };
  }

  peekRingCopy(): Float32Array {
    return this.flattenRing();
  }

  consumePrefix(cutSample: number): void {
    if (cutSample <= 0 || this.ringSamples === 0) {
      return;
    }
    if (cutSample >= this.ringSamples) {
      this.clearRing();
      return;
    }
    const full: Float32Array = this.flattenRing();
    const remain: Float32Array = new Float32Array(full.length - cutSample);
    remain.set(full.subarray(cutSample));
    this.windowGeneration++;
    this.ringChunks = [remain];
    this.ringSamples = remain.length;
    this.sinceLastProbeSamples = 0;
    this.silenceSamples = 0;
  }

  drainPauseTail(neural: boolean): Float32Array[] {
    const tails: Float32Array[] = [];
    try {
      if (!neural && this.vad !== null) {
        this.vad.flush();
        while (!this.vad.isEmpty()) {
          const seg: VadSpeechSegment = this.vad.front(false);
          if (seg.samples.length > 0) {
            tails.push(new Float32Array(seg.samples));
          }
          this.vad.pop();
        }
      } else if (this.inSpeech && this.ringSamples >= Math.round(this.preset.minSpeechSec * SAMPLE_RATE)) {
        tails.push(this.flattenRing());
      }
    } finally {
      this.reset();
    }
    return tails;
  }

  reset(): void {
    if (this.vad !== null) {
      try {
        this.vad.reset();
        this.vad.clear();
      } catch (_e) {
        // ignore
      }
    }
    if (this.watchdogVad !== null) {
      try {
        this.watchdogVad.reset();
        this.watchdogVad.clear();
      } catch (_e) {
        // ignore
      }
    }
    this.clearRing();
    this.preRollChunks = [];
    this.preRollSamples = 0;
  }

  private findTrailingPauseValley(full: Float32Array, minSpeechSamples: number): number {
    const minKeep: number = Math.max(minSpeechSamples, Math.round(full.length * 0.72));
    const searchStart: number = Math.max(minKeep, full.length - Math.round(2.8 * SAMPLE_RATE));
    const winSamples: number = 2560; // 160ms @ 16kHz
    const hopSamples: number = 320;  // 20ms @ 16kHz
    if (searchStart + winSamples >= full.length) {
      return -1;
    }

    let speechSumSq: number = 0;
    let speechCount: number = 0;
    let totalSumSq: number = 0;
    for (let off = 0; off + hopSamples <= full.length; off += hopSamples) {
      let e: number = 0;
      for (let i = 0; i < hopSamples; i++) {
        const s: number = full[off + i];
        e += s * s;
      }
      totalSumSq += e;
      if (Math.sqrt(e / hopSamples) >= 0.0056) {
        speechSumSq += e;
        speechCount += hopSamples;
      }
    }
    const windowSpeechRms: number = speechCount >= hopSamples
      ? Math.sqrt(speechSumSq / speechCount)
      : Math.sqrt(totalSumSq / Math.max(1, full.length));

    let bestValleyRms: number = Number.MAX_VALUE;
    let bestStart: number = -1;
    for (let start = searchStart; start + winSamples <= full.length; start += hopSamples) {
      let sumSq: number = 0;
      for (let i = 0; i < winSamples; i++) {
        const s: number = full[start + i];
        sumSq += s * s;
      }
      const rms: number = Math.sqrt(sumSq / winSamples);
      if (rms < bestValleyRms) {
        bestValleyRms = rms;
        bestStart = start;
      }
    }
    if (bestStart >= minKeep && (bestValleyRms < 0.35 * windowSpeechRms || bestValleyRms < 0.015)) {
      return bestStart + Math.floor(winSamples / 2);
    }
    return -1;
  }

  private detectFrameSpeech(frame: Float32Array): boolean {
    if (this.watchdogVad !== null) {
      try {
        this.watchdogVad.acceptWaveform(frame);
        const detected: boolean = this.watchdogVad.isDetected();
        while (!this.watchdogVad.isEmpty()) {
          this.watchdogVad.pop();
        }
        return detected;
      } catch (_e) {
        // fall through to RMS energy
      }
    }
    let sumSq: number = 0;
    for (let i = 0; i < frame.length; i++) {
      sumSq += frame[i] * frame[i];
    }
    const rms: number = frame.length > 0 ? Math.sqrt(sumSq / frame.length) : 0;
    return rms >= 0.015;
  }

  private pushPreRoll(frame: Float32Array): void {
    const copy: Float32Array = new Float32Array(frame.length);
    copy.set(frame);
    this.preRollChunks.push(copy);
    this.preRollSamples += copy.length;
    const maxPreRoll: number = 4800;  // 300 ms pre-roll
    while (this.preRollSamples > maxPreRoll && this.preRollChunks.length > 1) {
      const removed: Float32Array | undefined = this.preRollChunks.shift();
      if (removed !== undefined) {
        this.preRollSamples -= removed.length;
      }
    }
  }

  private pushRing(frame: Float32Array): void {
    const copy: Float32Array = new Float32Array(frame.length);
    copy.set(frame);
    this.ringChunks.push(copy);
    this.ringSamples += copy.length;
  }

  private flattenRing(): Float32Array {
    const total: number = this.ringSamples;
    const out: Float32Array = new Float32Array(total);
    let offset: number = 0;
    for (let i = 0; i < this.ringChunks.length && offset < total; i++) {
      const c: Float32Array = this.ringChunks[i];
      const take: number = Math.min(c.length, total - offset);
      out.set(c.subarray(0, take), offset);
      offset += take;
    }
    return out;
  }

  private clearRing(): void {
    this.windowGeneration++;
    this.ringChunks = [];
    this.ringSamples = 0;
    this.inSpeech = false;
    this.silenceSamples = 0;
    this.sinceLastProbeSamples = 0;
  }
}
