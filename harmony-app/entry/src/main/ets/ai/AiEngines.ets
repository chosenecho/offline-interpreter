import { hilog } from '@kit.PerformanceAnalysisKit';
import nativeAi, {
  NativeFunAsrInitResult,
  NativeFunAsrResult,
  NativeLocalTurnSegment,
  NativeSegmenterInitResult,
  NativeSegmentTurnsResult,
  NativeSpeakerEmbeddingResult,
  NativeSpeakerInitResult,
  NativeTranslateResult,
  NativeTranslatorInitResult,
} from 'liboffline_ai_napi.so';
import {
  SileroVadConfig,
  SpeechSegment,
  TenVadConfig,
  Vad,
  VadConfig,
} from 'sherpa_onnx';
import { OfflineModelManager } from '../download/OfflineModelManager';
import {
  AsrRecognizedOutput,
  findVadSegmentationConfig,
  LanguageOption,
  LocalTurnSegmentItem,
  SourceLangLockCode,
  SpeakerExtractOutput,
  TranslationMetricStats,
  VadSegmentationConfig,
} from '../model/InterpreterModels';
import { HyMtPromptBuilder } from './HyMtPromptBuilder';

const DOMAIN: number = 0x3211;
const TAG: string = 'AiEngines';
const SAMPLE_RATE: number = 16000;
const MAX_RING_SAMPLES: number = 160000;  // 10.0 s @ 16 kHz

/**
 * 零延迟纯文本语种规则判定（从 C++ 移回 ArkTS 层）：
 * 支持 zh / en / ja / ko / yue。
 */
export function detectTextLanguage(text: string, lockedLang: SourceLangLockCode = 'auto'): string {
  if (lockedLang !== 'auto') {
    return lockedLang;
  }
  let cjk: number = 0;
  let kana: number = 0;
  let hangul: number = 0;
  let latin: number = 0;
  let otherScript: boolean = false;
  let yueMarkers: number = 0;
  const yueChars: string = '嘅喺咗佢冇唔啲咩㗎喇嘢嚟瞓';

  for (let i = 0; i < text.length; i++) {
    const code: number = text.charCodeAt(i);
    if ((code >= 0x3041 && code <= 0x3096) || (code >= 0x30A1 && code <= 0x30FA)) {
      kana += 1;
    } else if ((code >= 0xAC00 && code <= 0xD7AF) || (code >= 0x1100 && code <= 0x11FF)) {
      hangul += 1;
    } else if ((code >= 0x4E00 && code <= 0x9FFF) || (code >= 0x3400 && code <= 0x4DBF)) {
      cjk += 1;
      if (yueChars.indexOf(text.charAt(i)) >= 0) {
        yueMarkers += 1;
      }
    } else if ((code >= 65 && code <= 90) || (code >= 97 && code <= 122)) {
      latin += 1;
    } else if (code > 0x7F && code !== 0x00A0 && !(code >= 0x2000 && code <= 0x206F) &&
      !(code >= 0x3000 && code <= 0x303F) && !(code >= 0x30FB && code <= 0x30FE) &&
      !(code >= 0xFF01 && code <= 0xFF20) && !(code >= 0xFF3B && code <= 0xFF40) &&
      !(code >= 0xFF5B && code <= 0xFF65)) {
      // Unrecognised script/symbol: favour translating over guessing that a sentence is SELF.
      otherScript = true;
    }
  }

  const mandarinMarker: boolean = /[这吗们说请谢还]/.test(text);
  if (otherScript || (latin > 0 && cjk + kana + hangul > 0) || (hangul > 0 && kana > 0)) {
    return 'und';
  }
  // A foreign place name inside another sentence must not veto translation.
  if (hangul > 0) {
    return hangul >= 2 && cjk === 0 ? 'ko' : 'und';
  }
  if (kana > 0) {
    return kana >= 2 && kana * 3 >= cjk && !mandarinMarker && yueMarkers === 0 ? 'ja' : 'und';
  }
  if (cjk > 0) {
    if (yueMarkers >= 1) {
      return mandarinMarker ? 'und' : 'yue';
    }
    // Pure Han names/kanji can be shared with Japanese. Don't use them alone as a translation veto.
    if (mandarinMarker) {
      return 'zh';
    }
    return 'und';
  }
  if (latin > 0) {
    // Latin script alone cannot distinguish English, French, Spanish, etc.
    const tokens: string[] = text.toLowerCase().split(/[^a-z]+/);
    const anchors: string[] = ['the', 'with', 'everyone', 'hello', 'these', 'those', 'your', 'this', 'would', 'should', 'please'];
    const hits: string[] = anchors.filter((word: string): boolean => tokens.indexOf(word) >= 0);
    if (hits.length >= 2) {
      return 'en';
    }
  }
  return 'und';
}

/** Only actionable recognizer failures have a notice; ordinary silences stay silent. */
export interface AsrAdapterResult extends AsrRecognizedOutput {
  languageBasis?: 'manual' | 'script' | 'tentative' | 'unknown';
  notice?: string;
}

export interface WatchdogTickResult {
  flushAudio: Float32Array | null;
  probeAudio: Float32Array | null;
}

/**
 * 轻量看门狗 VAD + 10s 滚动缓冲触发器（v2.0）：
 * - 当神经分割器就绪时：维护最长 10s 活跃音频缓冲，尾静音/满 10s 触发全量精切，连续发言 >3.5s 每 0.75s 触发无状态抢检；
 * - 当神经分割器未下载时：退化为 Silero-VAD v5 整句弹出。
 */
export class VadWatchdogAdapter {
  private vad: Vad | null = null;
  private modelManager: OfflineModelManager | null = null;
  private preset: VadSegmentationConfig = findVadSegmentationConfig('BALANCED');
  private backendLabel: string = '能量检测兜底';

  // Rolling speech buffer for neural segmenter (up to 10.0 s)
  private ringChunks: Float32Array[] = [];
  private ringSamples: number = 0;
  // A probe may consume the front only while both the generation and absolute head still match.
  private windowGeneration: number = 0;
  private acceptedSamples: number = 0;
  private inSpeech: boolean = false;
  windowVersion(): number { return this.windowGeneration; }
  windowHead(): number { return this.acceptedSamples - this.ringSamples; }
  private silenceSamples: number = 0;
  private sinceLastProbeSamples: number = 0;
  private preRollChunks: Float32Array[] = [];
  private preRollSamples: number = 0;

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
    if (modelManager.isKindReady('SILERO_VAD')) {
      try {
        const silero: SileroVadConfig = new SileroVadConfig(
          modelManager.filePath('silero-vad-v5/silero_vad.onnx'),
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
        this.backendLabel = `Silero-VAD v5 (${Math.round(this.preset.minSilenceSec * 1000)}ms)`;
        return;
      } catch (err) {
        hilog.warn(DOMAIN, TAG, 'Silero-VAD init failed: %{public}s', JSON.stringify(err));
      }
    }
    this.backendLabel = '能量检测兜底';
  }

  /**
   * 仅在未安装神经分割模型时调用：直接弹出 Silero-VAD 整句。
   */
  popFallbackVadSegments(frame: Float32Array): Float32Array[] {
    const out: Float32Array[] = [];
    if (this.vad !== null) {
      this.vad.acceptWaveform(frame);
      while (!this.vad.isEmpty()) {
        const seg: SpeechSegment = this.vad.front(false);
        this.vad.pop();
        if (seg.samples.length > 0) {
          const copy: Float32Array = new Float32Array(seg.samples.length);
          copy.set(seg.samples);
          out.push(copy);
        }
      }
      return out;
    }
    const tick: WatchdogTickResult = this.acceptWatchdogFrame(frame, false);
    if (tick.flushAudio !== null) {
      out.push(tick.flushAudio);
    }
    return out;
  }

  /**
   * 看门狗模式：喂入 16kHz PCM 帧，按尾静音 / 10s 硬上限 / 3.5s+ 周期抢检返回待分割缓冲。
   */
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

    // 1. 尾静音到达或缓冲满 10s -> 全量冲刷
    if (this.silenceSamples >= minSilenceSamples || this.ringSamples >= MAX_RING_SAMPLES) {
      const audio: Float32Array = this.flattenRing();
      this.clearRing();
      if (audio.length >= minSpeechSamples) {
        return { flushAudio: audio, probeAudio: null };
      }
      return { flushAudio: null, probeAudio: null };
    }

    // 2. 连续发言超过 3.5s -> 每 0.75s 触发无状态抢检
    if (allowStreamingProbe && this.ringSamples >= probeStartSamples && this.sinceLastProbeSamples >= probeStepSamples) {
      this.sinceLastProbeSamples = 0;
      return { flushAudio: null, probeAudio: this.flattenRing() };
    }

    return { flushAudio: null, probeAudio: null };
  }

  /**
   * 抢检确认换人后：将滚动缓冲左移 cutSample（无状态重置，零跨窗槽位对齐）。
   */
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

  /** Freeze and consume *only* speech collected before Pause. The returned arrays own their samples. */
  drainPauseTail(neural: boolean): Float32Array[] {
    const tails: Float32Array[] = [];
    try {
      if (!neural && this.vad !== null) {
        this.vad.flush();
        while (!this.vad.isEmpty()) {
          const seg: SpeechSegment = this.vad.front(false);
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
    this.clearRing();
    this.preRollChunks = [];
    this.preRollSamples = 0;
  }

  private detectFrameSpeech(frame: Float32Array): boolean {
    if (this.vad !== null) {
      try {
        this.vad.acceptWaveform(frame);
        const detected: boolean = this.vad.isDetected();
        while (!this.vad.isEmpty()) {
          this.vad.pop();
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
    // The threshold closes the window; cutting its final PCM callback would silently lose the overshoot.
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

export interface SegmenterOutput {
  turns: LocalTurnSegmentItem[];
  cutSample: number;
}

/**
 * 无状态局部神经分割器薄封装（reverb-diarization-v1 / pyannote-segmentation-3.0）。
 */
export class SegmenterEngineAdapter {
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
        if (e - s < 1600) {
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

/**
 * Fun-ASR-MLT-Nano 薄封装（ORT INT8 Encoder + Qwen3-0.6B KleidiAI，固定 4d/4p）。
 */
export class AsrEngineAdapter {
  private handle: number = 0;
  private backendLabel: string = '未加载';

  isReady(): boolean {
    return this.handle > 0;
  }

  getBackendLabel(): string {
    return this.backendLabel;
  }

  async init(modelManager: OfflineModelManager): Promise<void> {
    this.release();
    const encPath: string | null = modelManager.getFunAsrEncoderOnnxPath();
    const llmPath: string | null = modelManager.getFunAsrLlmGgufPath();
    if (encPath === null || llmPath === null) {
      this.backendLabel = '未下载 Fun-ASR 模型';
      return;
    }
    try {
      const res: NativeFunAsrInitResult = await nativeAi.initFunAsrAsync(encPath, llmPath, 4, 4);
      if (res.handle > 0) {
        this.handle = res.handle;
        this.backendLabel = `Fun-ASR (${res.encoderBackend} + ${res.llmBackend})`;
      } else {
        this.backendLabel = `加载失败: ${res.errorMessage}`;
      }
    } catch (err) {
      hilog.error(DOMAIN, TAG, 'initFunAsrAsync exception: %{public}s', JSON.stringify(err));
      this.backendLabel = 'Fun-ASR 加载异常';
    }
  }

  async recognize(
    samples: Float32Array,
    lockedLang: SourceLangLockCode = 'auto',
    hotwordsCsv: string = '',
    onPartial?: (partialText: string) => void
  ): Promise<AsrAdapterResult> {
    if (this.handle <= 0) {
      return { text: '', detectedLang: lockedLang === 'auto' ? 'und' : lockedLang, backend: this.backendLabel };
    }
    let accum: string = '';
    const langArg: string = lockedLang === 'auto' ? '' : lockedLang;
    const res: NativeFunAsrResult = await nativeAi.recognizeFunAsrStreamAsync(
      this.handle,
      samples,
      langArg,
      hotwordsCsv,
      true,
      onPartial !== undefined
        ? (piece: string): void => {
            accum += piece;
            onPartial(accum);
          }
        : undefined
    );
    if (res.errorMessage.length > 0) {
      hilog.warn(DOMAIN, TAG, 'Fun-ASR recognize error: %{public}s', res.errorMessage);
      const result: AsrAdapterResult = { text: '', detectedLang: lockedLang === 'auto' ? 'und' : lockedLang, backend: res.backend };
      if (res.errorMessage.startsWith('热词过长，请缩短热词后重试')) {
        result.notice = '热词过长，请缩短热词后重试';
      }
      return result;
    }
    const cleanText: string = res.text.trim();
    const lang: string = detectTextLanguage(cleanText, lockedLang);
    return {
      text: cleanText,
      detectedLang: lang,
      languageBasis: lockedLang !== 'auto' ? 'manual' : (lang === 'und' ? 'unknown' : (lang === 'en' ? 'tentative' : 'script')),
      backend: res.backend,
      encoderMs: res.encoderMs,
      decodeMs: res.decodeMs,
      genTokens: res.genTokens,
    };
  }

  release(): void {
    if (this.handle > 0) {
      try {
        nativeAi.releaseFunAsr(this.handle);
      } catch (_e) {
        // ignore
      }
      this.handle = 0;
    }
  }
}

/**
 * 3D-Speaker CAM++ 薄封装：
 * - 上层显式优先尝试麒麟 NPU (.omc)，失败或无 .omc 时显式回退 ORT CPU (.onnx)；
 * - 支持掩码提纯声纹提取与 7 秒双语分段录入（修复单 3s 窗丢弃另一语种的问题）。
 */
export class SpeakerEngineAdapter {
  private handle: number = 0;
  private backendLabel: string = '未加载';

  isReady(): boolean {
    return this.handle > 0;
  }

  getBackendLabel(): string {
    return this.backendLabel;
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
          return;
        }
        this.backendLabel = `加载失败: ${res.errorMessage}`;
      } catch (err) {
        hilog.error(DOMAIN, TAG, 'CAM++ CPU init exception: %{public}s', JSON.stringify(err));
        this.backendLabel = 'CAM++ 加载异常';
      }
      return;
    }
    this.backendLabel = '未下载 CAM++ 模型';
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

/**
 * Hy-MT3-1.8B 翻译薄封装（固定 4d/4p KleidiAI + LCP 前缀 KV-Cache 复用）。
 */
export class TranslatorEngineAdapter {
  private handle: number = 0;
  private backendLabel: string = '未加载';
  private promptBuilder: HyMtPromptBuilder = new HyMtPromptBuilder();
  private lastStats: TranslationMetricStats | null = null;

  isReady(): boolean {
    return this.handle > 0;
  }

  getBackendLabel(): string {
    return this.backendLabel;
  }

  getLastStats(): TranslationMetricStats | null {
    return this.lastStats;
  }

  async init(modelManager: OfflineModelManager): Promise<void> {
    this.release();
    const ggufPath: string | null = modelManager.getTranslatorGgufPath();
    if (ggufPath === null) {
      this.backendLabel = '未下载 Hy-MT3 模型';
      return;
    }
    try {
      const res: NativeTranslatorInitResult = await nativeAi.initTranslatorAsync(ggufPath, 4, 4, 768);
      if (res.handle > 0) {
        this.handle = res.handle;
        this.backendLabel = `Hy-MT3-1.8B Q4_K_M (${res.backend})`;
      } else {
        this.backendLabel = `加载失败: ${res.errorMessage}`;
      }
    } catch (err) {
      hilog.error(DOMAIN, TAG, 'initTranslatorAsync exception: %{public}s', JSON.stringify(err));
      this.backendLabel = 'Hy-MT3 加载异常';
    }
  }

  async translateStream(
    sourceText: string,
    targetLang: LanguageOption,
    onPartial: (partialText: string) => void
  ): Promise<string> {
    const cleanSrc: string = sourceText.trim();
    if (cleanSrc.length === 0 || this.handle <= 0) {
      return '';
    }
    const prompt: string = this.promptBuilder.buildPrompt(cleanSrc, targetLang);
    let accum: string = '';
    const res: NativeTranslateResult = await nativeAi.translateStreamAsync(
      this.handle,
      prompt,
      0.0,
      192,
      (piece: string): void => {
        accum += piece;
        const cleaned: string = this.promptBuilder.sanitizeOutput(accum);
        if (cleaned.length > 0) {
          onPartial(cleaned);
        }
      }
    );
    if (res.errorMessage.length > 0) {
      hilog.warn(DOMAIN, TAG, 'translateStreamAsync error: %{public}s', res.errorMessage);
    }
    const translated: string = this.promptBuilder.sanitizeOutput(res.text);
    const tps: number = res.decodeMs > 0 ? (res.genTokens * 1000.0) / res.decodeMs : 0;
    this.lastStats = {
      prefillMs: res.prefillMs,
      decodeMs: res.decodeMs,
      promptTokens: res.promptTokens,
      cachedTokens: res.cachedTokens,
      genTokens: res.genTokens,
      totalMs: res.totalMs,
      tokensPerSec: tps,
      backend: res.backend,
    };
    return translated;
  }

  release(): void {
    if (this.handle > 0) {
      try {
        nativeAi.releaseTranslator(this.handle);
      } catch (_e) {
        // ignore
      }
      this.handle = 0;
    }
  }
}
