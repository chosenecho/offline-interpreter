import { mindSporeLite } from '@kit.MindSporeLiteKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import nativeAi, {
  NativeAsrResult,
  NativeEmbeddingResult,
  NativeMindSporeInitResult,
  NativeTranslateResult,
  NativeTranslatorInitResult,
  NpuDeviceEntry,
  NpuHardwareProbeResult,
} from 'liboffline_ai_napi.so';
import {
  OfflineModelConfig,
  OfflineRecognizer,
  OfflineRecognizerConfig,
  OfflineRecognizerResult,
  OfflineSenseVoiceModelConfig,
  OfflineStream,
  OnlineStream,
  SileroVadConfig,
  SpeakerEmbeddingExtractor,
  SpeakerEmbeddingExtractorConfig,
  SpeechSegment,
  TenVadConfig,
  Vad,
  VadConfig,
} from 'sherpa_onnx';
import { OfflineModelManager } from '../download/OfflineModelManager';
import {
  AsrRecognizedOutput,
  LanguageOption,
  NpuRuntimeInfo,
  ThermalTier,
  TranslationMetricStats,
} from '../model/InterpreterModels';
import { HyMtPromptBuilder } from './HyMtPromptBuilder';

const DOMAIN: number = 0x3211;
const TAG: string = 'NativeAiEngines';

export class VadEngineAdapter {
  private vad: Vad | null = null;
  private energyBuffer: number[] = [];
  private silentFrames: number = 0;
  private speaking: boolean = false;
  private backendLabel: string = '能量检测兜底';

  getBackendLabel(): string {
    return this.backendLabel;
  }

  init(modelManager: OfflineModelManager): void {
    this.vad = null;
    if (modelManager.isKindReady('SILERO_VAD')) {
      try {
        const silero: SileroVadConfig = new SileroVadConfig(
          modelManager.filePath('silero-vad-v5/silero_vad.onnx'),
          0.45,
          0.25,
          0.45,
          512,
          15.0
        );
        const ten: TenVadConfig = new TenVadConfig('', 0.5, 0.25, 0.45, 256, 15.0);
        const cfg: VadConfig = new VadConfig(silero, ten, 16000, false, 1, 'cpu');
        this.vad = new Vad(cfg, 60);
        this.backendLabel = 'Silero-VAD v5 (CPU 轻量)';
        return;
      } catch (err) {
        hilog.warn(DOMAIN, TAG, 'Silero-VAD init failed, falling back to energy VAD: %{public}s', JSON.stringify(err));
      }
    }
    this.backendLabel = '能量检测兜底 (等待下载 VAD)';
  }

  acceptAndPopSegments(frame: Float32Array): Float32Array[] {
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

    // 轻量能量端点检测兜底
    let sumSq: number = 0;
    for (let i = 0; i < frame.length; i++) {
      sumSq += frame[i] * frame[i];
    }
    const rms: number = frame.length > 0 ? Math.sqrt(sumSq / frame.length) : 0;
    if (rms >= 0.015) {
      this.speaking = true;
      this.silentFrames = 0;
      for (let i = 0; i < frame.length; i++) {
        this.energyBuffer.push(frame[i]);
      }
    } else if (this.speaking) {
      for (let i = 0; i < frame.length; i++) {
        this.energyBuffer.push(frame[i]);
      }
      this.silentFrames += 1;
      if (this.silentFrames >= 12 || this.energyBuffer.length >= 16000 * 15) {
        if (this.energyBuffer.length >= 16000 * 0.4) {
          out.push(new Float32Array(this.energyBuffer));
        }
        this.energyBuffer = [];
        this.silentFrames = 0;
        this.speaking = false;
      }
    }
    return out;
  }

  reset(): void {
    this.energyBuffer = [];
    this.silentFrames = 0;
    this.speaking = false;
    try {
      this.vad?.reset();
    } catch (_e) {
      // ignore
    }
  }
}

export class AsrEngineAdapter {
  private msHandle: number = 0;
  private sherpaRecognizer: OfflineRecognizer | null = null;
  private backendLabel: string = '未加载';

  getBackendLabel(): string {
    return this.backendLabel;
  }

  isRealModelLoaded(): boolean {
    return this.msHandle > 0 || this.sherpaRecognizer !== null;
  }

  async init(modelManager: OfflineModelManager): Promise<void> {
    this.release();
    const tokensPath: string = modelManager.filePath('sensevoice-small/tokens.txt');

    // 1. 优先尝试 MindSpore Lite + NNRt 麒麟 NPU 通道（需存在 sensevoice.ms）
    const msPath: string | null = modelManager.getSenseVoiceMindSporePath();
    if (msPath !== null && modelManager.hasFile('sensevoice-small/tokens.txt')) {
      try {
        const res: NativeMindSporeInitResult = await nativeAi.initMindSporeAsrAsync(msPath, tokensPath, 3);
        if (res.handle > 0) {
          this.msHandle = res.handle;
          this.backendLabel = `MindSpore NNRt (${res.deviceName})`;
          hilog.info(DOMAIN, TAG, 'SenseVoice ASR running on %{public}s', this.backendLabel);
          return;
        }
      } catch (err) {
        hilog.warn(DOMAIN, TAG, 'MindSpore ASR skipped: %{public}s', JSON.stringify(err));
      }
    }

    // 2. 自动回退 sherpa_onnx SenseVoice-Small INT8
    if (modelManager.isKindReady('SENSE_VOICE_ASR')) {
      try {
        const svCfg: OfflineSenseVoiceModelConfig = new OfflineSenseVoiceModelConfig();
        svCfg.model = modelManager.filePath('sensevoice-small/model.int8.onnx');
        svCfg.language = '';
        svCfg.useItn = true;

        const mCfg: OfflineModelConfig = new OfflineModelConfig();
        mCfg.senseVoice = svCfg;
        mCfg.tokens = tokensPath;
        mCfg.numThreads = 3;
        mCfg.provider = 'cpu';

        const rCfg: OfflineRecognizerConfig = new OfflineRecognizerConfig();
        rCfg.modelConfig = mCfg;

        this.sherpaRecognizer = new OfflineRecognizer(rCfg);
        this.backendLabel = 'SenseVoice-Small (sherpa_onnx CPU)';
        return;
      } catch (err) {
        hilog.error(DOMAIN, TAG, 'sherpa_onnx SenseVoice init failed: %{public}s', JSON.stringify(err));
      }
    }

    this.backendLabel = '未下载 SenseVoice 模型';
  }

  applyThermalTier(tier: ThermalTier): void {
    if (this.msHandle > 0) {
      const perfMode: number = tier === 'NORMAL' ? 3 : 2; // HIGH -> MEDIUM
      try {
        nativeAi.setMindSporePerfMode(this.msHandle, perfMode);
      } catch (_e) {
        // ignore
      }
    }
  }

  async recognize(samples: Float32Array, sampleRate: number = 16000): Promise<AsrRecognizedOutput> {
    if (this.msHandle > 0) {
      const res: NativeAsrResult = await nativeAi.recognizeAsrAsync(this.msHandle, samples, sampleRate);
      if (res.errorMessage.length === 0) {
        return {
          text: res.text.trim(),
          detectedLang: AsrEngineAdapter.normalizeLang(res.detectedLang),
          backend: res.backend,
        };
      }
    }

    if (this.sherpaRecognizer !== null) {
      const stream: OfflineStream = this.sherpaRecognizer.createStream();
      stream.acceptWaveform({ samples: samples, sampleRate: sampleRate });
      this.sherpaRecognizer.decode(stream);
      const r: OfflineRecognizerResult = this.sherpaRecognizer.getResult(stream);
      return {
        text: r.text.trim(),
        detectedLang: AsrEngineAdapter.normalizeLang(r.lang),
        backend: 'sherpa-cpu',
      };
    }

    return {
      text: '',
      detectedLang: 'en',
      backend: 'stub',
    };
  }

  static normalizeLang(raw: string): string {
    const clean: string = raw.replace(/<\|/g, '').replace(/\|>/g, '').trim().toLowerCase();
    if (clean === 'zh' || clean === 'en' || clean === 'ja' || clean === 'ko' || clean === 'yue') {
      return clean;
    }
    return clean.length > 0 ? clean : 'en';
  }

  release(): void {
    if (this.msHandle > 0) {
      try {
        nativeAi.releaseMindSporeModel(this.msHandle);
      } catch (_e) {
        // ignore
      }
      this.msHandle = 0;
    }
    this.sherpaRecognizer = null;
  }
}

export class SpeakerEngineAdapter {
  private msHandle: number = 0;
  private sherpaExtractor: SpeakerEmbeddingExtractor | null = null;
  private backendLabel: string = '未加载';

  getBackendLabel(): string {
    return this.backendLabel;
  }

  isRealModelLoaded(): boolean {
    return this.msHandle > 0 || this.sherpaExtractor !== null;
  }

  async init(modelManager: OfflineModelManager): Promise<void> {
    this.release();

    // 1. 优先尝试 MindSpore Lite + NNRt 麒麟 NPU（存在 campplus.ms 时自动启用）
    const msPath: string | null = modelManager.getCamppMindSporePath();
    if (msPath !== null) {
      try {
        const res: NativeMindSporeInitResult = await nativeAi.initMindSporeSpeakerAsync(msPath, 3);
        if (res.handle > 0) {
          this.msHandle = res.handle;
          this.backendLabel = `MindSpore NNRt (${res.deviceName})`;
          hilog.info(DOMAIN, TAG, 'CAM++ Speaker running on %{public}s', this.backendLabel);
          return;
        }
      } catch (err) {
        hilog.warn(DOMAIN, TAG, 'MindSpore CAM++ skipped: %{public}s', JSON.stringify(err));
      }
    }

    // 2. 自动回退 sherpa_onnx CAM++
    if (modelManager.isKindReady('CAMPP_SPEAKER')) {
      try {
        const cfg: SpeakerEmbeddingExtractorConfig = new SpeakerEmbeddingExtractorConfig();
        cfg.model = modelManager.filePath('campp/3dspeaker_speech_campplus_sv_zh_en_16k-common_advanced.onnx');
        cfg.numThreads = 2;
        cfg.provider = 'cpu';
        this.sherpaExtractor = new SpeakerEmbeddingExtractor(cfg);
        this.backendLabel = 'CAM++ 3D-Speaker (sherpa_onnx CPU)';
        return;
      } catch (err) {
        hilog.error(DOMAIN, TAG, 'sherpa_onnx CAM++ init failed: %{public}s', JSON.stringify(err));
      }
    }

    this.backendLabel = '未下载 CAM++ 模型';
  }

  applyThermalTier(tier: ThermalTier): void {
    if (this.msHandle > 0) {
      const perfMode: number = tier === 'NORMAL' ? 3 : 2;
      try {
        nativeAi.setMindSporePerfMode(this.msHandle, perfMode);
      } catch (_e) {
        // ignore
      }
    }
  }

  async extractEmbedding(samples: Float32Array, sampleRate: number = 16000): Promise<Float32Array | null> {
    if (samples.length < 1600) {
      return null;
    }

    if (this.msHandle > 0) {
      const res: NativeEmbeddingResult = await nativeAi.extractSpeakerEmbeddingAsync(this.msHandle, samples, sampleRate);
      if (res.errorMessage.length === 0 && res.embedding.length > 0) {
        return res.embedding;
      }
    }

    if (this.sherpaExtractor !== null) {
      const stream: OnlineStream = this.sherpaExtractor.createStream();
      stream.acceptWaveform({ samples: samples, sampleRate: sampleRate });
      stream.inputFinished();
      if (this.sherpaExtractor.isReady(stream)) {
        const emb: Float32Array = this.sherpaExtractor.compute(stream, false);
        const copy: Float32Array = new Float32Array(emb.length);
        copy.set(emb);
        return copy;
      }
    }

    // 演示兜底声纹（未下载模型时仍可验证注册流程）
    const fallback: Float32Array = new Float32Array(192);
    for (let i = 0; i < 192; i++) {
      fallback[i] = Math.sin((i + 1) * 0.37) * 0.1;
    }
    return fallback;
  }

  release(): void {
    if (this.msHandle > 0) {
      try {
        nativeAi.releaseMindSporeModel(this.msHandle);
      } catch (_e) {
        // ignore
      }
      this.msHandle = 0;
    }
    this.sherpaExtractor = null;
  }
}

export class TranslatorEngineAdapter {
  private handle: number = 0;
  private baseDecodeThreads: number = 4;
  private basePrefillThreads: number = 6;
  private backendLabel: string = '未加载';
  private loadedQuantTag: string = '';
  private promptBuilder: HyMtPromptBuilder = new HyMtPromptBuilder();
  private lastStats: TranslationMetricStats | null = null;

  getBackendLabel(): string {
    return this.backendLabel;
  }

  getLastStats(): TranslationMetricStats | null {
    return this.lastStats;
  }

  isRealModelLoaded(): boolean {
    return this.handle > 0;
  }

  async init(modelManager: OfflineModelManager): Promise<void> {
    this.release();
    const bestGguf: string | null = modelManager.getBestTranslatorGgufPath();
    const ggufPath: string = bestGguf ?? modelManager.filePath('hy-mt3-1.8b/Hy-MT3-1.8B-Q4_K_M.gguf');
    const cannDir: string = modelManager.getCannLlmConfigDir();

    if (bestGguf === null && cannDir.length === 0) {
      this.backendLabel = '未下载 Hy-MT3 模型';
      this.loadedQuantTag = '';
      return;
    }

    if (ggufPath.indexOf('Q4_0') >= 0) {
      this.loadedQuantTag = 'Q4_0';
    } else if (ggufPath.indexOf('Q4_K_M') >= 0) {
      this.loadedQuantTag = 'Q4_K_M';
    } else if (ggufPath.indexOf('IQ2_M') >= 0) {
      this.loadedQuantTag = 'IQ2_M';
    } else {
      this.loadedQuantTag = 'GGUF';
    }

    try {
      const res: NativeTranslatorInitResult = await nativeAi.initTranslatorAsync(
        ggufPath,
        this.baseDecodeThreads,
        this.basePrefillThreads,
        512,
        cannDir
      );
      if (res.handle > 0) {
        this.handle = res.handle;
        this.backendLabel = this.formatBackend(res.backend);
        hilog.info(DOMAIN, TAG, 'Translator initialized: %{public}s', this.backendLabel);
      } else {
        this.backendLabel = `加载失败: ${res.errorMessage}`;
      }
    } catch (err) {
      hilog.error(DOMAIN, TAG, 'initTranslatorAsync failed: %{public}s', JSON.stringify(err));
      this.backendLabel = '原生库加载异常';
    }
  }

  applyThermalTier(tier: ThermalTier): void {
    if (this.handle <= 0) {
      return;
    }
    const dec: number = tier === 'NORMAL' ? this.baseDecodeThreads : Math.max(2, this.baseDecodeThreads - 2);
    const pf: number = tier === 'NORMAL' ? this.basePrefillThreads : Math.max(2, this.basePrefillThreads - 2);
    try {
      nativeAi.setTranslatorThreads(this.handle, dec, pf);
    } catch (_e) {
      // ignore
    }
  }

  recordSelfUtterance(text: string): void {
    this.promptBuilder.recordTurn(text, null, Date.now(), '我');
  }

  clearContext(): void {
    this.promptBuilder.clear();
  }

  async translate(
    sourceText: string,
    targetLang: LanguageOption,
    speakerLabel: string | null = null
  ): Promise<string> {
    return this.translateStream(sourceText, targetLang, speakerLabel, null);
  }

  async translateStream(
    sourceText: string,
    targetLang: LanguageOption,
    speakerLabel: string | null = null,
    onPartialText: ((partialSanitized: string) => void) | null = null
  ): Promise<string> {
    const cleanSrc: string = sourceText.trim();
    if (cleanSrc.length === 0) {
      return '';
    }
    if (this.handle <= 0) {
      const stub: string = `[未加载翻译模型] ${cleanSrc}`;
      this.lastStats = {
        prefillMs: 0,
        decodeMs: 1,
        promptTokens: 0,
        genTokens: 0,
        totalMs: 1,
        tokensPerSec: 0,
        backend: 'stub',
      };
      if (onPartialText !== null) {
        onPartialText(stub);
      }
      return stub;
    }

    const prompt: string = this.promptBuilder.buildPrompt(cleanSrc, targetLang, Date.now(), speakerLabel);
    let rawAccum: string = '';
    const emitToken = (piece: string): void => {
      rawAccum += piece;
      if (onPartialText !== null) {
        const sanitized: string = this.promptBuilder.sanitizeOutput(rawAccum, speakerLabel);
        if (sanitized.length > 0) {
          onPartialText(sanitized);
        }
      }
    };

    let res: NativeTranslateResult = onPartialText !== null
      ? await nativeAi.translateStreamAsync(this.handle, prompt, 0.0, 160, emitToken)
      : await nativeAi.translateAsync(this.handle, prompt, 0.0, 160);
    let translated: string = this.promptBuilder.sanitizeOutput(res.text, speakerLabel);

    // 兜底：若带背景上下文触发首 token 提前结束，自动用纯单句官方 Prompt 重试一次
    if (translated.length === 0) {
      rawAccum = '';
      const direct: string = this.promptBuilder.buildDirectPrompt(cleanSrc, targetLang);
      res = onPartialText !== null
        ? await nativeAi.translateStreamAsync(this.handle, direct, 0.0, 160, emitToken)
        : await nativeAi.translateAsync(this.handle, direct, 0.0, 160);
      translated = this.promptBuilder.sanitizeOutput(res.text, speakerLabel);
    }

    const tps: number = res.decodeMs > 0 && res.genTokens > 0 ? (res.genTokens * 1000) / res.decodeMs : 0;
    this.lastStats = {
      prefillMs: res.prefillMs,
      decodeMs: res.decodeMs,
      promptTokens: res.promptTokens,
      genTokens: res.genTokens,
      totalMs: res.totalMs,
      tokensPerSec: tps,
      backend: res.backend,
    };

    if (translated.length > 0) {
      this.promptBuilder.recordTurn(cleanSrc, translated, Date.now(), speakerLabel);
    }
    return translated;
  }

  private formatBackend(code: string): string {
    const q: string = this.loadedQuantTag.length > 0 ? ` ${this.loadedQuantTag}` : '';
    if (code === 'cann-npu-llm') {
      return 'CANNKit NPU LLM Engine';
    }
    if (code === 'llama-cpp-kleidiai') {
      return `Hy-MT3-1.8B${q} (ARM64 KleidiAI)`;
    }
    if (code === 'llama-cpp-avx2') {
      return `Hy-MT3-1.8B${q} (x86_64 AVX2)`;
    }
    return `Hy-MT3-1.8B${q} (${code})`;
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

export class NpuHardwareInspector {
  static probe(
    asrBackend: string,
    speakerBackend: string,
    translatorBackend: string,
    ttsBackend: string
  ): NpuRuntimeInfo {
    let nativeReport: NpuHardwareProbeResult | null = null;
    try {
      nativeReport = nativeAi.probeNpuHardware();
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'probeNpuHardware failed: %{public}s', JSON.stringify(err));
    }

    let etsNnrtNames: string[] = [];
    let hasEtsAccel: boolean = false;
    try {
      if (canIUse('SystemCapability.AI.MindSporeLite')) {
        const descs: mindSporeLite.NNRTDeviceDescription[] = mindSporeLite.getAllNNRTDeviceDescriptions();
        for (let i = 0; i < descs.length; i++) {
          const d: mindSporeLite.NNRTDeviceDescription = descs[i];
          const dt: mindSporeLite.NNRTDeviceType = d.deviceType();
          const name: string = d.deviceName();
          if (dt === mindSporeLite.NNRTDeviceType.NNRTDEVICE_ACCELERATOR) {
            hasEtsAccel = true;
            etsNnrtNames.push(`${name} (NPU)`);
          } else {
            etsNnrtNames.push(name);
          }
        }
      }
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'ArkTS getAllNNRTDeviceDescriptions error: %{public}s', JSON.stringify(err));
    }

    const nativeDevices: NpuDeviceEntry[] = nativeReport !== null ? nativeReport.nnrtDevices : [];
    if (etsNnrtNames.length === 0 && nativeDevices.length > 0) {
      for (let i = 0; i < nativeDevices.length; i++) {
        etsNnrtNames.push(`${nativeDevices[i].deviceName} (${nativeDevices[i].deviceType})`);
      }
    }

    const hasAccel: boolean = (nativeReport !== null && nativeReport.hasNnrtAccelerator) || hasEtsAccel;
    const summary: string =
      etsNnrtNames.length > 0 ? etsNnrtNames.join(' · ') : '未检测到专用 NPU（模拟器/CPU 自动回退）';

    return {
      arch: nativeReport !== null ? nativeReport.arch : 'unknown',
      cpuFeatures: nativeReport !== null ? nativeReport.cpuFeatures : '-',
      hasNnrtAccelerator: hasAccel,
      nnrtDeviceSummary: summary,
      hasCannLlmLibrary: nativeReport !== null ? nativeReport.hasCannLlmLibrary : false,
      asrBackend: asrBackend,
      speakerBackend: speakerBackend,
      translatorBackend: translatorBackend,
      ttsBackend: ttsBackend,
    };
  }
}
