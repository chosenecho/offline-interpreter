import { hilog } from '@kit.PerformanceAnalysisKit';
import nativeAi, { NativeTranslateResult, NativeTranslatorInitResult } from 'liboffline_ai_napi.so';
import { OfflineModelManager } from '../../../download/OfflineModelManager';
import { LanguageOption, TranslationMetricStats } from '../../../model/InterpreterModels';
import { TranslationChunk, Utterance } from '../../contracts/PipelineTypes';
import { HyMtPromptBuilder } from './HyMtPromptBuilder';

const DOMAIN: number = 0x3211;
const TAG: string = 'TranslationLayer';
const WARN_TRANSLATION_QUEUE_DEPTH: number = 8;

export interface TranslationBackendLike {
  isReady(): boolean;
  getBackendLabel(): string;
  init(modelManager: OfflineModelManager): Promise<void>;
  translatePrompt(prompt: string, onPiece: (piece: string) => void): Promise<NativeTranslateResult>;
  setThreads?(decodeThreads: number, prefillThreads: number): void;
  clearCache?(): void;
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
    return nativeAi.translateStreamAsync(this.handle, prompt, 0.35, 192, onPiece);
  }

  setThreads(decodeThreads: number, prefillThreads: number): void {
    if (this.handle > 0) {
      try {
        nativeAi.setTranslatorThreads(this.handle, decodeThreads, prefillThreads);
      } catch (_e) {
        // ignore
      }
    }
  }

  clearCache(): void {
    if (this.handle > 0) {
      try {
        nativeAi.clearTranslatorCache(this.handle);
      } catch (_e) {
        // ignore
      }
    }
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
 * ④ 翻译层（Hy-MT3-1.8B 纯单句直译 + 独立串行队列）：
 * 只负责把 Utterance 翻译成流式 TranslationChunk；不携带跨句上下文（100% 复用前缀 KV-Cache，零 Prompt 泄漏），
 * 不阻塞上游 ASR/声纹，也不触碰分句或 TTS。
 */
export class TranslationLayer {
  private readonly backend: TranslationBackendLike;
  private readonly promptBuilder: HyMtPromptBuilder = new HyMtPromptBuilder();
  private lastStats: TranslationMetricStats | null = null;
  private lastEchoedPrompt: boolean = false;
  private queue: QueuedUtterance[] = [];
  private drainTask: Promise<void> | null = null;
  private onIdleCallback: (() => void) | null = null;

  constructor(backend?: TranslationBackendLike) {
    this.backend = backend !== undefined ? backend : new NativeHyMtBackend();
  }

  isReady(): boolean {
    return this.backend.isReady();
  }

  isBusy(): boolean {
    return this.drainTask !== null || this.queue.length > 0;
  }

  setOnIdleCallback(cb: (() => void) | null): void {
    this.onIdleCallback = cb;
  }

  private notifyIdleIfReady(): void {
    if (!this.isBusy() && this.onIdleCallback !== null) {
      this.onIdleCallback();
    }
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
    // 已提交句子的翻译永不丢弃（确保历史卡片与导出字幕 100% 完整），积压过深仅记录观测日志
    if (this.queue.length >= WARN_TRANSLATION_QUEUE_DEPTH) {
      hilog.warn(DOMAIN, TAG, 'Translation queue depth high (lossless): %{public}d', this.queue.length + 1);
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
      if (this.queue.length > 0) {
        this.kick();
      } else {
        this.notifyIdleIfReady();
      }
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
            sentenceIdx: utt.sentenceIdx,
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
        sentenceIdx: utt.sentenceIdx,
        text: translated,
        final: true,
        translateMs: Date.now() - t0,
        echoedPrompt: this.lastEchoedPrompt,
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
    const prompt: string = this.promptBuilder.buildDirectPrompt(cleanSrc, targetLang);
    let accum: string = '';
    const res: NativeTranslateResult = await this.backend.translatePrompt(prompt, (piece: string): void => {
      accum += piece;
      const cleaned: string = this.promptBuilder.sanitizeOutput(accum);
      if (cleaned.length > 0) {
        onPartial(cleaned);
      }
    });
    if (res.errorMessage.length > 0) {
      hilog.warn(DOMAIN, TAG, 'translateStreamAsync error: %{public}s', res.errorMessage);
    }
    this.lastEchoedPrompt = this.promptBuilder.hasEchoedPrompt(res.text);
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

  setThreads(decodeThreads: number, prefillThreads: number): void {
    if (this.backend.setThreads !== undefined) {
      this.backend.setThreads(decodeThreads, prefillThreads);
    }
  }

  clearCache(): void {
    if (this.backend.clearCache !== undefined) {
      this.backend.clearCache();
    }
  }

  release(): void {
    this.clearPending();
    this.backend.release();
  }
}
