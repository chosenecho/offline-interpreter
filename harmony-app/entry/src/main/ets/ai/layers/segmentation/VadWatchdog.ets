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
const MAX_RING_SAMPLES: number = 160000;  // 10.0 s @ 16 kHz

export interface WatchdogTickResult {
  flushAudio: Float32Array | null;
  probeAudio: Float32Array | null;
  flushCause?: SegmentCause;
  voiceEnded?: boolean;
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

  minimumSpeechSamples(): number {
    return Math.round(this.preset.minSpeechSec * SAMPLE_RATE);
  }

  acceptWatchdogFrame(frame: Float32Array, allowStreamingProbe: boolean,
    onLiveAudio?: (startSample: number, samples: Float32Array) => void): WatchdogTickResult {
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
      if (onLiveAudio !== undefined) {
        onLiveAudio(this.windowHead(), this.flattenRing());
      }
      this.preRollChunks = [];
      this.preRollSamples = 0;
      return { flushAudio: null, probeAudio: null };
    }

    this.pushRing(frame);
    if (onLiveAudio !== undefined) {
      onLiveAudio(this.acceptedSamples - frame.length, frame);
    }
    if (isVoice) {
      this.silenceSamples = 0;
    } else {
      this.silenceSamples += frame.length;
    }
    this.sinceLastProbeSamples += frame.length;

    if (this.silenceSamples >= minSilenceSamples) {
      const audio: Float32Array = this.flattenRing();
      this.clearRing();
      if (audio.length >= minSpeechSamples) {
        return { flushAudio: audio, probeAudio: null, flushCause: 'silence', voiceEnded: true };
      }
      return { flushAudio: null, probeAudio: null, voiceEnded: true };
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
        this.sinceLastProbeSamples = 0;
        return { flushAudio: flushAudio, probeAudio: null, flushCause: 'maxLength' };
      }
      // Exhausting the diarizer's 10 s observation is not a VAD end.
      const pendingSilence: number = this.silenceSamples;
      this.clearRing();
      this.inSpeech = true;
      this.silenceSamples = pendingSilence;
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
    const minKeep: number = Math.max(minSpeechSamples, Math.round(6.5 * SAMPLE_RATE));
    const searchStart: number = Math.max(minKeep, full.length - Math.round(2.5 * SAMPLE_RATE));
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
    const maxPreRoll: number = 3200;  // 200 ms pre-roll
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
