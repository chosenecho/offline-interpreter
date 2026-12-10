import { hilog } from '@kit.PerformanceAnalysisKit';
import nativeAi, {
  NativeQwen3AsrInitResult,
  NativeQwen3AsrResult,
  NativeQwen3StreamStepResult,
} from 'liboffline_ai_napi.so';
import { OfflineModelManager } from '../../../download/OfflineModelManager';
import { SourceLangLockCode } from '../../../model/InterpreterModels';
import { LanguageBasis, SpeechSegment, Transcript } from '../../contracts/PipelineTypes';
import { detectTextLanguage } from './TextLanguage';

const DOMAIN: number = 0x3211;
const TAG: string = 'AsrLayer';

/**
 * 将 Qwen3-ASR 输出的规范化语种名映射为内部 ISO 语言码；未识别返回空串。
 */
export function mapQwen3LanguageToCode(langName: string): string {
  const key: string = langName.trim().toLowerCase();
  switch (key) {
    case 'chinese':
    case 'mandarin':
    case 'zh':
      return 'zh';
    case 'english':
    case 'en':
      return 'en';
    case 'cantonese':
    case 'yue':
      return 'yue';
    case 'japanese':
    case 'ja':
      return 'ja';
    case 'korean':
    case 'ko':
      return 'ko';
    case 'french':
    case 'fr':
      return 'fr';
    case 'german':
    case 'de':
      return 'de';
    case 'spanish':
    case 'es':
      return 'es';
    case 'russian':
    case 'ru':
      return 'ru';
    case 'portuguese':
    case 'pt':
      return 'pt';
    case 'italian':
    case 'it':
      return 'it';
    case 'thai':
    case 'th':
      return 'th';
    case 'vietnamese':
    case 'vi':
      return 'vi';
    case 'arabic':
    case 'ar':
      return 'ar';
    case 'indonesian':
    case 'id':
      return 'id';
    case 'turkish':
    case 'tr':
      return 'tr';
    case 'hindi':
    case 'hi':
      return 'hi';
    case 'malay':
    case 'ms':
      return 'ms';
    case 'dutch':
    case 'nl':
      return 'nl';
    case 'swedish':
    case 'sv':
      return 'sv';
    case 'danish':
    case 'da':
      return 'da';
    case 'finnish':
    case 'fi':
      return 'fi';
    case 'polish':
    case 'pl':
      return 'pl';
    case 'czech':
    case 'cs':
      return 'cs';
    case 'filipino':
    case 'fil':
      return 'fil';
    case 'persian':
    case 'fa':
      return 'fa';
    case 'greek':
    case 'el':
      return 'el';
    case 'romanian':
    case 'ro':
      return 'ro';
    case 'hungarian':
    case 'hu':
      return 'hu';
    case 'macedonian':
    case 'mk':
      return 'mk';
    default:
      return '';
  }
}

export interface StreamingAsrStepOutput {
  streamId: number;
  stepIndex: number;
  skippedBusy: boolean;
  audioSec: number;
  lockWaitMs: number;
  queueWaitMs?: number;
  encoderMs?: number;
  prefillMs?: number;
  decodeMs?: number;
  cachedKvTokens?: number;
  stableText: string;
  unstableText: string;
  fullText: string;
  lang: string;
  langBasis: LanguageBasis;
  backend: string;
  asrMs: number;
  notice?: string;
}

export interface AsrLayerLike {
  isReady(): boolean;
  getBackendLabel(): string;
  init(modelManager: OfflineModelManager): Promise<void>;
  transcribe(
    segment: SpeechSegment,
    lockedLang: SourceLangLockCode,
    hotwordsCsv: string,
    onPartial?: (partial: Transcript) => void
  ): Promise<Transcript>;
  beginStream?(lockedLang: SourceLangLockCode, hotwordsCsv: string): Promise<number>;
  stepStream?(
    streamId: number,
    newSamples: Float32Array,
    isFinal: boolean,
    lockedLang: SourceLangLockCode,
    onPartial?: (stableText: string, unstableText: string) => void
  ): Promise<StreamingAsrStepOutput>;
  commitStreamPrefix?(streamId: number, committedText: string): Promise<boolean>;
  resetStream?(streamId: number): Promise<void>;
  setThreads?(decodeThreads: number, prefillThreads: number): void;
  release(): void;
}

/**
 * ② ASR 识别层（Qwen3-ASR-0.6B：ORT INT8 声学编码器 + llama.cpp Q8_0 解码器）：
 * 只负责把切分层产出的 SpeechSegment 转写为 Transcript（优先采用模型原生 LID），不涉及说话人裁决或翻译。
 */
export class AsrLayer implements AsrLayerLike {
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
    const omcPath: string | null = modelManager.getQwen3AsrEncoderOmcPath();
    const encPath: string | null = modelManager.getQwen3AsrEncoderOnnxPath();
    const llmPath: string | null = modelManager.getQwen3AsrLlmGgufPath();
    const cacheDir: string = modelManager.getQwen3AsrEncoderCacheDir();
    if ((omcPath === null && encPath === null) || llmPath === null) {
      this.backendLabel = '未下载 Qwen3-ASR 模型';
      return;
    }
    try {
      const res: NativeQwen3AsrInitResult = await nativeAi.initQwen3AsrAsync(
        encPath !== null ? encPath : '',
        llmPath,
        4,
        4,
        omcPath !== null ? omcPath : '',
        cacheDir
      );
      if (res.handle > 0) {
        this.handle = res.handle;
        this.backendLabel = `Qwen3-ASR (${res.encoderBackend} + ${res.llmBackend})`;
        hilog.info(DOMAIN, TAG, 'ASR init result: %{public}s', this.backendLabel);
      } else {
        this.backendLabel = `加载失败: ${res.errorMessage}`;
      }
    } catch (err) {
      hilog.error(DOMAIN, TAG, 'initQwen3AsrAsync exception: %{public}s', JSON.stringify(err));
      this.backendLabel = 'Qwen3-ASR 加载异常';
    }
  }

  async transcribe(
    segment: SpeechSegment,
    lockedLang: SourceLangLockCode = 'auto',
    hotwordsCsv: string = '',
    onPartial?: (partial: Transcript) => void
  ): Promise<Transcript> {
    const t0: number = Date.now();
    if (this.handle <= 0) {
      return {
        segmentId: segment.segmentId,
        text: '',
        partial: false,
        lang: lockedLang === 'auto' ? 'und' : lockedLang,
        langBasis: lockedLang !== 'auto' ? 'manual' : 'unknown',
        backend: this.backendLabel,
        asrMs: 0,
      };
    }

    let accum: string = '';
    const langArg: string = lockedLang === 'auto' ? '' : lockedLang;
    const res: NativeQwen3AsrResult = await nativeAi.recognizeQwen3AsrStreamAsync(
      this.handle,
      segment.samples,
      langArg,
      hotwordsCsv,
      onPartial !== undefined
        ? (piece: string): void => {
            accum += piece;
            const partialClean: string = accum.trim();
            if (partialClean.length > 0) {
              const pLang: string = detectTextLanguage(partialClean, lockedLang);
              onPartial({
                segmentId: segment.segmentId,
                text: partialClean,
                partial: true,
                lang: pLang,
                langBasis: this.resolveBasis(pLang, lockedLang, false),
                backend: this.backendLabel,
                asrMs: Date.now() - t0,
              });
            }
          }
        : undefined
    );

    const elapsedMs: number = Date.now() - t0;
    if (res.errorMessage.length > 0) {
      hilog.warn(DOMAIN, TAG, 'Qwen3-ASR recognize error: %{public}s', res.errorMessage);
      return {
        segmentId: segment.segmentId,
        text: '',
        partial: false,
        lang: lockedLang === 'auto' ? 'und' : lockedLang,
        langBasis: lockedLang !== 'auto' ? 'manual' : 'unknown',
        backend: res.backend,
        asrMs: elapsedMs,
        notice: res.errorMessage.startsWith('热词过长，请缩短热词后重试')
          ? '热词过长，请缩短热词后重试'
          : undefined,
      };
    }

    const cleanText: string = res.text.trim();
    const modelLangCode: string = lockedLang === 'auto' ? mapQwen3LanguageToCode(res.language) : '';
    const hasModelLang: boolean = modelLangCode.length > 0;
    const lang: string = lockedLang !== 'auto'
      ? lockedLang
      : (hasModelLang ? modelLangCode : detectTextLanguage(cleanText, lockedLang));
    const rmsBuckets: string = this.formatRmsBuckets(segment.samples);
    hilog.info(
      DOMAIN,
      TAG,
      'ASR seg=%{public}d dur=%{public}dms total=%{public}dms enc=%{public}dms pf=%{public}dms dec=%{public}dms tok=%{public}d lang=%{public}s rms=[%{public}s] len=%{public}d',
      segment.segmentId,
      Math.round((segment.samples.length / 16000.0) * 1000),
      elapsedMs,
      res.encoderMs,
      res.prefillMs,
      res.decodeMs,
      res.genTokens,
      lang,
      rmsBuckets,
      cleanText.length
    );
    return {
      segmentId: segment.segmentId,
      text: cleanText,
      partial: false,
      lang: lang,
      langBasis: this.resolveBasis(lang, lockedLang, hasModelLang),
      backend: res.backend,
      asrMs: elapsedMs,
      encoderMs: res.encoderMs,
      decodeMs: res.decodeMs,
      genTokens: res.genTokens,
    };
  }

  async beginStream(lockedLang: SourceLangLockCode = 'auto', hotwordsCsv: string = ''): Promise<number> {
    if (this.handle <= 0) {
      return 0;
    }
    const langArg: string = lockedLang === 'auto' ? '' : lockedLang;
    try {
      return await nativeAi.asrStreamBeginAsync(this.handle, langArg, hotwordsCsv);
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'asrStreamBeginAsync failed: %{public}s', JSON.stringify(err));
      return 0;
    }
  }

  async stepStream(
    streamId: number,
    newSamples: Float32Array,
    isFinal: boolean,
    lockedLang: SourceLangLockCode = 'auto',
    onPartial?: (stableText: string, unstableText: string) => void
  ): Promise<StreamingAsrStepOutput> {
    const t0: number = Date.now();
    if (this.handle <= 0 || streamId <= 0) {
      return {
        streamId: streamId,
        stepIndex: 0,
        skippedBusy: false,
        audioSec: 0,
        lockWaitMs: 0,
        stableText: '',
        unstableText: '',
        fullText: '',
        lang: lockedLang === 'auto' ? 'und' : lockedLang,
        langBasis: lockedLang !== 'auto' ? 'manual' : 'unknown',
        backend: this.backendLabel,
        asrMs: 0,
      };
    }
    const res: NativeQwen3StreamStepResult = await nativeAi.asrStreamStepAsync(
      this.handle,
      streamId,
      newSamples,
      isFinal,
      onPartial
    );
    const elapsedMs: number = Date.now() - t0;
    const lockWaitMs: number = res.lockWaitMs !== undefined ? res.lockWaitMs : 0;
    if (res.errorMessage.length > 0) {
      hilog.warn(DOMAIN, TAG, 'Qwen3-ASR stream step error: %{public}s', res.errorMessage);
      return {
        streamId: res.streamId,
        stepIndex: res.stepIndex,
        skippedBusy: res.skippedBusy,
        audioSec: res.audioSec,
        lockWaitMs: lockWaitMs,
        stableText: '',
        unstableText: '',
        fullText: '',
        lang: lockedLang === 'auto' ? 'und' : lockedLang,
        langBasis: lockedLang !== 'auto' ? 'manual' : 'unknown',
        backend: res.backend,
        asrMs: elapsedMs,
        notice: res.errorMessage.startsWith('热词过长，请缩短热词后重试')
          ? '热词过长，请缩短热词后重试'
          : undefined,
      };
    }
    const fullClean: string = res.fullText.trim();
    const modelLangCode: string = lockedLang === 'auto' ? mapQwen3LanguageToCode(res.language) : '';
    const hasModelLang: boolean = modelLangCode.length > 0;
    const lang: string = lockedLang !== 'auto'
      ? lockedLang
      : (hasModelLang ? modelLangCode : detectTextLanguage(fullClean, lockedLang));
    hilog.info(
      DOMAIN,
      TAG,
      'ASR-Stream id=%{public}d step=%{public}d final=%{public}s busy=%{public}s audio=%{public}dms enc=%{public}dms wait=%{public}dms pf=%{public}dms dec=%{public}dms tot=%{public}dms lang=%{public}s len=%{public}d',
      res.streamId,
      res.stepIndex,
      String(isFinal),
      String(res.skippedBusy),
      Math.round(res.audioSec * 1000),
      res.encoderMs,
      lockWaitMs,
      res.prefillMs,
      res.decodeMs,
      res.totalMs,
      lang,
      fullClean.length
    );
    return {
      streamId: res.streamId,
      stepIndex: res.stepIndex,
      skippedBusy: res.skippedBusy,
      audioSec: res.audioSec,
      lockWaitMs: lockWaitMs,
      queueWaitMs: res.queueWaitMs !== undefined ? res.queueWaitMs : 0,
      encoderMs: res.encoderMs,
      prefillMs: res.prefillMs,
      decodeMs: res.decodeMs,
      cachedKvTokens: res.cachedKvTokens !== undefined ? res.cachedKvTokens : 0,
      stableText: res.stableText,
      unstableText: res.unstableText,
      fullText: fullClean,
      lang: lang,
      langBasis: this.resolveBasis(lang, lockedLang, hasModelLang),
      backend: res.backend,
      asrMs: elapsedMs,
    };
  }

  setThreads(decodeThreads: number, prefillThreads: number): void {
    if (this.handle > 0) {
      try {
        nativeAi.setAsrThreads(this.handle, decodeThreads, prefillThreads);
      } catch (_e) {
        // ignore
      }
    }
  }

  async commitStreamPrefix(streamId: number, committedText: string): Promise<boolean> {
    if (this.handle <= 0 || streamId <= 0 || committedText.trim().length === 0) {
      return false;
    }
    try {
      return await nativeAi.asrStreamCommitPrefixAsync(this.handle, streamId, committedText);
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'asrStreamCommitPrefixAsync failed: %{public}s', JSON.stringify(err));
      return false;
    }
  }

  async resetStream(streamId: number = 0): Promise<void> {
    if (this.handle <= 0) {
      return;
    }
    try {
      await nativeAi.asrStreamResetAsync(this.handle, streamId);
    } catch (_e) {
      // ignore
    }
  }

  private formatRmsBuckets(samples: Float32Array): string {
    const step: number = 16000;
    const parts: string[] = [];
    for (let off = 0; off < samples.length; off += step) {
      const end: number = Math.min(samples.length, off + step);
      let sumSq: number = 0;
      for (let i = off; i < end; i++) {
        sumSq += samples[i] * samples[i];
      }
      const rms: number = Math.sqrt(sumSq / Math.max(1, end - off));
      parts.push((rms * 1000).toFixed(0));
    }
    return parts.join(',');
  }

  private resolveBasis(lang: string, lockedLang: SourceLangLockCode, fromModel: boolean): LanguageBasis {
    if (lockedLang !== 'auto') {
      return 'manual';
    }
    if (fromModel) {
      return 'model';
    }
    if (lang === 'und') {
      return 'unknown';
    }
    return lang === 'en' ? 'tentative' : 'script';
  }

  release(): void {
    if (this.handle > 0) {
      try {
        nativeAi.releaseQwen3Asr(this.handle);
      } catch (_e) {
        // ignore
      }
      this.handle = 0;
    }
  }
}
