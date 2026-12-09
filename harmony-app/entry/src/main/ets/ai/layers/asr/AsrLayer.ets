import { hilog } from '@kit.PerformanceAnalysisKit';
import nativeAi, { NativeFunAsrInitResult, NativeFunAsrResult } from 'liboffline_ai_napi.so';
import { OfflineModelManager } from '../../../download/OfflineModelManager';
import { SourceLangLockCode } from '../../../model/InterpreterModels';
import { LanguageBasis, SpeechSegment, Transcript } from '../../contracts/PipelineTypes';
import { detectTextLanguage } from './TextLanguage';

const DOMAIN: number = 0x3211;
const TAG: string = 'AsrLayer';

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
  release(): void;
}

/**
 * ② ASR 识别层（Fun-ASR-MLT-Nano：ORT INT8 Encoder + Qwen3-0.6B KleidiAI）：
 * 只负责把切分层产出的 SpeechSegment 转写为 Transcript（含语种判定），不涉及说话人裁决或翻译。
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
    const res: NativeFunAsrResult = await nativeAi.recognizeFunAsrStreamAsync(
      this.handle,
      segment.samples,
      langArg,
      hotwordsCsv,
      true,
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
                langBasis: this.resolveBasis(pLang, lockedLang),
                backend: this.backendLabel,
                asrMs: Date.now() - t0,
              });
            }
          }
        : undefined
    );

    const elapsedMs: number = Date.now() - t0;
    if (res.errorMessage.length > 0) {
      hilog.warn(DOMAIN, TAG, 'Fun-ASR recognize error: %{public}s', res.errorMessage);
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
    const lang: string = detectTextLanguage(cleanText, lockedLang);
    return {
      segmentId: segment.segmentId,
      text: cleanText,
      partial: false,
      lang: lang,
      langBasis: this.resolveBasis(lang, lockedLang),
      backend: res.backend,
      asrMs: elapsedMs,
      encoderMs: res.encoderMs,
      decodeMs: res.decodeMs,
      genTokens: res.genTokens,
    };
  }

  private resolveBasis(lang: string, lockedLang: SourceLangLockCode): LanguageBasis {
    if (lockedLang !== 'auto') {
      return 'manual';
    }
    if (lang === 'und') {
      return 'unknown';
    }
    return lang === 'en' ? 'tentative' : 'script';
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
