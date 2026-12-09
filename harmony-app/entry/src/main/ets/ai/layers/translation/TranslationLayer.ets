import { hilog } from '@kit.PerformanceAnalysisKit';
import nativeAi, { NativeTranslateResult, NativeTranslatorInitResult } from 'liboffline_ai_napi.so';
import { OfflineModelManager } from '../../../download/OfflineModelManager';
import { LanguageOption, TranslationMetricStats } from '../../../model/InterpreterModels';
import { TranslationChunk, Utterance } from '../../contracts/PipelineTypes';
import { HyMtPromptBuilder } from './HyMtPromptBuilder';

const DOMAIN: number = 0x3211;
const TAG: string = 'TranslationLayer';
const MAX_TRANSLATION_QUEUE: number = 8;

export interface TranslationBackendLike {
  isReady(): boolean;
  getBackendLabel(): string;
  init(modelManager: OfflineModelManager): Promise<void>;
  translatePrompt(prompt: string, onPiece: (piece: string) => void): Promise<NativeTranslateResult>;
  release(): void;
}

interface QueuedUtterance {
  utterance: Utterance;
  isValid: () => boolean;
  onChunk: (chunk: TranslationChunk) => void;
  onError: (utterance: Utterance, err: Error) => void;
}

class NativeHyMtBackend implements TranslationBackendLike {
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

  async translatePrompt(prompt: string, onPiece: (piece: string) => void): Promise<NativeTranslateResult> {
    if (this.handle <= 0) {
      return {
        text: '',
        prefillMs: 0,
        decodeMs: 0,
        promptTokens: 0,
        cachedTokens: 0,
        genTokens: 0,
        totalMs: 0,
        backend: this.backendLabel,
        errorMessage: 'Translator not initialized',
      };
    }
    return nativeAi.translateStreamAsync(this.handle, prompt, 0.0, 192, onPiece);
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

/**
 * ④ 翻译层（Hy-MT3-1.8B + 安全原文滑动上下文 + 独立串行队列）：
 * 只负责把 Utterance 翻译成流式 TranslationChunk；不阻塞上游 ASR/声纹，也不触碰分句或 TTS。
 */
export class TranslationLayer {
  private readonly backend: TranslationBackendLike;
  private readonly promptBuilder: HyMtPromptBuilder = new HyMtPromptBuilder();
  private lastStats: TranslationMetricStats | null = null;
  private queue: QueuedUtterance[] = [];
  private drainTask: Promise<void> | null = null;

  constructor(backend?: TranslationBackendLike) {
    this.backend = backend !== undefined ? backend : new NativeHyMtBackend();
  }

  isReady(): boolean {
    return this.backend.isReady();
  }

  getBackendLabel(): string {
    return this.backend.getBackendLabel();
  }

  getLastStats(): TranslationMetricStats | null {
    return this.lastStats;
  }

  async init(modelManager: OfflineModelManager): Promise<void> {
    await this.backend.init(modelManager);
  }

  clearContext(): void {
    this.promptBuilder.clear();
  }

  recordContextOnly(sourceText: string): void {
    this.promptBuilder.recordSourceOnly(sourceText);
  }

  clearPending(): void {
    this.queue = [];
  }

  async waitIdle(): Promise<void> {
    if (this.drainTask !== null) {
      await this.drainTask;
    }
  }

  enqueue(
    utterance: Utterance,
    isValid: () => boolean,
    onChunk: (chunk: TranslationChunk) => void,
    onError: (utterance: Utterance, err: Error) => void
  ): void {
    if (this.queue.length >= MAX_TRANSLATION_QUEUE) {
      this.queue.shift();
    }
    this.queue.push({
      utterance: utterance,
      isValid: isValid,
      onChunk: onChunk,
      onError: onError,
    });
    this.kick();
  }

  private kick(): void {
    if (this.drainTask !== null || this.queue.length === 0) {
      return;
    }
    this.drainTask = this.drainQueue().finally((): void => {
      this.drainTask = null;
      this.kick();
    });
  }

  private async drainQueue(): Promise<void> {
    while (this.queue.length > 0) {
      const task: QueuedUtterance = this.queue.shift()!;
      if (!task.isValid()) {
        continue;
      }
      try {
        await this.processUtterance(task);
      } catch (err) {
        const failure: Error = err instanceof Error ? err : new Error(String(err));
        task.onError(task.utterance, failure);
      }
    }
  }

  private async processUtterance(task: QueuedUtterance): Promise<void> {
    const utt: Utterance = task.utterance;
    const t0: number = Date.now();
    let active: boolean = true;
    try {
      const translated: string = await this.translateStream(
        utt.text,
        utt.targetLang,
        (partialText: string): void => {
          if (!active || !task.isValid()) {
            return;
          }
          task.onChunk({
            utteranceId: utt.utteranceId,
            recordId: utt.recordId,
            text: partialText,
            final: false,
          });
        }
      );
      if (!task.isValid()) {
        return;
      }
      task.onChunk({
        utteranceId: utt.utteranceId,
        recordId: utt.recordId,
        text: translated,
        final: true,
        translateMs: Date.now() - t0,
        stats: this.lastStats,
      });
    } finally {
      active = false;
    }
  }

  async translateStream(
    sourceText: string,
    targetLang: LanguageOption,
    onPartial: (partialText: string) => void
  ): Promise<string> {
    const cleanSrc: string = sourceText.trim();
    if (cleanSrc.length === 0 || !this.backend.isReady()) {
      return '';
    }
    const usedContext: boolean = this.promptBuilder.hasContext();
    const prompt: string = this.promptBuilder.buildPrompt(cleanSrc, targetLang);
    let accum: string = '';
    let res: NativeTranslateResult = await this.backend.translatePrompt(prompt, (piece: string): void => {
      accum += piece;
      const cleaned: string = this.promptBuilder.sanitizeOutput(accum);
      if (cleaned.length > 0) {
        onPartial(cleaned);
      }
    });
    if (res.errorMessage.length > 0) {
      hilog.warn(DOMAIN, TAG, 'translateStreamAsync error: %{public}s', res.errorMessage);
    }
    let translated: string = this.promptBuilder.sanitizeOutput(res.text);
    const hasEchoedHeader: boolean =
      res.text.indexOf('前文参考') >= 0 || res.text.indexOf('待翻译文本') >= 0;
    const exploded: boolean = translated.length > Math.max(120, cleanSrc.length * 4 + 80);
    if (usedContext && (translated.length === 0 || hasEchoedHeader || exploded)) {
      this.promptBuilder.clear();
      accum = '';
      const directPrompt: string = this.promptBuilder.buildDirectPrompt(cleanSrc, targetLang);
      res = await this.backend.translatePrompt(directPrompt, (piece: string): void => {
        accum += piece;
        const cleaned: string = this.promptBuilder.sanitizeOutput(accum);
        if (cleaned.length > 0) {
          onPartial(cleaned);
        }
      });
      if (res.errorMessage.length > 0) {
        hilog.warn(DOMAIN, TAG, 'translateStreamAsync fallback error: %{public}s', res.errorMessage);
      }
      translated = this.promptBuilder.sanitizeOutput(res.text);
    }
    if (translated.length > 0) {
      this.promptBuilder.recordSourceOnly(cleanSrc);
    }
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
    this.clearPending();
    this.backend.release();
  }
}
