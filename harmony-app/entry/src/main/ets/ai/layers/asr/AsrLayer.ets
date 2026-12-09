import { hilog } from '@kit.PerformanceAnalysisKit';
import nativeAi, { NativeQwenAsrResult } from 'liboffline_ai_napi.so';
import { OfflineModelManager } from '../../../download/OfflineModelManager';
import { SourceLangLockCode } from '../../../model/InterpreterModels';
import { LanguageBasis, Transcript } from '../../contracts/PipelineTypes';
import { detectTextLanguage } from './TextLanguage';

const DOMAIN: number = 0x3211;
const TAG: string = 'QwenASR';
const FEED_SAMPLES: number = 32000; // Native owns the official 2 s chunk / rollback algorithm.
const LANGUAGE_NAMES: Map<string, string> = new Map<string, string>([
  ['zh', 'Chinese'], ['en', 'English'], ['ja', 'Japanese'], ['ko', 'Korean'],
  ['fr', 'French'], ['de', 'German'], ['es', 'Spanish'], ['ru', 'Russian'],
  ['pt', 'Portuguese'], ['it', 'Italian'], ['th', 'Thai'], ['vi', 'Vietnamese'],
  ['yue', 'Cantonese'], ['ar', 'Arabic'], ['cs', 'Czech'], ['da', 'Danish'],
  ['fi', 'Finnish'], ['el', 'Greek'], ['hi', 'Hindi'], ['hu', 'Hungarian'],
  ['id', 'Indonesian'], ['ms', 'Malay'], ['nl', 'Dutch'], ['fa', 'Persian'],
  ['fil', 'Filipino'], ['pl', 'Polish'], ['ro', 'Romanian'], ['sv', 'Swedish'],
  ['tr', 'Turkish'], ['mk', 'Macedonian']
]);

function resultTranscript(id: number, text: string, language: string, locked: SourceLangLockCode,
  partial: boolean, elapsed: number, failure: string): Transcript {
  let code: string = 'und';
  let basis: LanguageBasis = 'unknown';
  if (locked !== 'auto') {
    code = locked;
    basis = 'manual';
  } else {
    // An explicit multilingual/unknown label is not evidence for suppressing translation.
    const detected: string = language.trim().toLowerCase();
    if (detected.length > 0) {
      LANGUAGE_NAMES.forEach((name: string, key: string): void => {
        if (detected === name.toLowerCase() || detected === key) {
          code = key;
          basis = 'model';
        }
      });
    } else {
      code = detectTextLanguage(text);
      basis = code === 'und' ? 'unknown' : (code === 'en' ? 'tentative' : 'script');
    }
  }
  return {
    segmentId: id, text: text.trim(), partial: partial, lang: code, langBasis: basis,
    backend: 'Qwen3-ASR-0.6B (llama.cpp/mtmd)', asrMs: elapsed,
    notice: failure.length > 0 ? failure : undefined,
  };
}

/** A single *audio span*. Native produces replacement snapshots, never text deltas. */
export class QwenSpeechStream {
  private nativeHandle: number = 0;
  private buffer: Float32Array[] = [];
  private buffered: number = 0;
  private cancelled: boolean = false;
  private failure: string = '';
  private elapsed: number = 0;
  private finalTask: Promise<Transcript> | null = null;
  private readonly layer: AsrLayer;
  private readonly engine: number;
  private readonly lang: SourceLangLockCode;
  private readonly context: string;
  private readonly onSnapshot?: (t: Transcript) => void;
  readonly segmentId: number;

  constructor(layer: AsrLayer, engine: number, id: number, language: SourceLangLockCode,
    context: string, onSnapshot?: (t: Transcript) => void) {
    this.layer = layer;
    this.engine = engine;
    this.segmentId = id;
    this.lang = language;
    this.context = context;
    this.onSnapshot = onSnapshot;
  }

  append(samples: Float32Array): void {
    if (this.cancelled || this.finalTask !== null || samples.length === 0 || this.failure.length > 0) {
      return;
    }
    this.buffer.push(samples);
    this.buffered += samples.length;
    if (this.buffered >= FEED_SAMPLES) {
      this.submitPending();
    }
  }

  private openHandle(): number {
    if (this.nativeHandle === 0) {
      if (this.engine <= 0 || !this.layer.ownsEngine(this.engine)) {
        throw new Error('Qwen3-ASR 未就绪');
      }
      const langArg: string = this.lang === 'auto' ? '' : (LANGUAGE_NAMES.get(this.lang) ?? '');
      this.nativeHandle = nativeAi.startQwen3AsrSession(this.engine, langArg, this.context);
      if (this.nativeHandle <= 0) {
        throw new Error('无法创建 Qwen3-ASR 会话');
      }
    }
    return this.nativeHandle;
  }

  private submitPending(): void {
    if (this.buffered === 0) {
      return;
    }
    const audio: Float32Array = this.buffer.length === 1 ? this.buffer[0] : new Float32Array(this.buffered);
    if (this.buffer.length > 1) {
      let pos: number = 0;
      for (let i = 0; i < this.buffer.length; i++) {
        audio.set(this.buffer[i], pos);
        pos += this.buffer[i].length;
      }
    }
    this.buffer = [];
    this.buffered = 0;
    this.layer.schedule(async (): Promise<void> => {
      if (this.cancelled || this.failure.length > 0) {
        return;
      }
      const started: number = Date.now();
      try {
        const snapshots: NativeQwenAsrResult[] = await nativeAi.feedQwen3AsrAsync(this.openHandle(), audio);
        this.elapsed += Date.now() - started;
        for (let i = 0; i < snapshots.length && !this.cancelled; i++) {
          const snapshot: NativeQwenAsrResult = snapshots[i];
          if (snapshot.errorMessage.length > 0) {
            throw new Error(snapshot.errorMessage);
          }
          if (this.onSnapshot !== undefined) {
            this.onSnapshot(resultTranscript(this.segmentId, snapshot.text, snapshot.language,
              this.lang, true, this.elapsed, ''));
          }
        }
      } catch (err) {
        this.failure = err instanceof Error ? err.message : String(err);
      }
    });
  }

  finish(): Promise<Transcript> {
    if (this.finalTask !== null) {
      return this.finalTask;
    }
    this.submitPending();
    let text: string = '';
    let language: string = '';
    this.finalTask = this.layer.schedule(async (): Promise<void> => {
      try {
        if (!this.cancelled && this.failure.length === 0) {
          const started: number = Date.now();
          const last: NativeQwenAsrResult = await nativeAi.finishQwen3AsrAsync(this.openHandle());
          this.elapsed += Date.now() - started;
          this.failure = last.errorMessage;
          if (this.failure.length === 0 && !this.cancelled) {
            text = last.text;
            language = last.language;
          }
        }
      } catch (err) {
        this.failure = err instanceof Error ? err.message : String(err);
      } finally {
        this.releaseNative();
      }
    }).then((): Transcript => resultTranscript(this.segmentId, this.cancelled ? '' : text, language,
      this.lang, false, this.elapsed, this.cancelled ? '' : this.failure));
    return this.finalTask;
  }

  cancel(): void {
    if (this.cancelled) {
      return;
    }
    this.cancelled = true;
    this.buffer = [];
    this.buffered = 0;
    // Never free an engine/session from underneath an in-flight native call.
    this.layer.schedule(async (): Promise<void> => { this.releaseNative(); });
  }

  private releaseNative(): void {
    if (this.nativeHandle > 0) {
      nativeAi.releaseQwen3AsrSession(this.nativeHandle);
      this.nativeHandle = 0;
    }
  }
}

export class AsrLayer {
  private handle: number = 0;
  private backendLabel: string = '未加载';
  private lane: Promise<void> = Promise.resolve();

  isReady(): boolean { return this.handle > 0; }
  getBackendLabel(): string { return this.backendLabel; }
  ownsEngine(id: number): boolean { return this.handle > 0 && this.handle === id; }

  async init(modelManager: OfflineModelManager): Promise<void> {
    await this.waitIdle();
    this.release();
    const modelPath: string | null = modelManager.getQwen3AsrModelPath();
    const mmprojPath: string | null = modelManager.getQwen3AsrMmprojPath();
    if (modelPath === null || mmprojPath === null) {
      this.backendLabel = '未下载完整的 Qwen3-ASR-0.6B 模型（GGUF + 音频编码器）';
      return;
    }
    try {
      const res = await nativeAi.initQwen3AsrAsync(modelPath, mmprojPath);
      if (res.handle > 0) {
        this.handle = res.handle;
        this.backendLabel = 'Qwen3-ASR-0.6B (llama.cpp/mtmd)';
      } else {
        this.backendLabel = '加载失败: ' + res.errorMessage;
      }
    } catch (err) {
      this.backendLabel = 'Qwen3-ASR 加载失败: ' + (err instanceof Error ? err.message : String(err));
      hilog.error(DOMAIN, TAG, '%{public}s', this.backendLabel);
    }
  }

  open(id: number, lang: SourceLangLockCode, context: string,
    onSnapshot?: (t: Transcript) => void): QwenSpeechStream {
    return new QwenSpeechStream(this, this.handle, id, lang, context, onSnapshot);
  }

  schedule(job: () => Promise<void>): Promise<void> {
    const task: Promise<void> = this.lane.then(job);
    this.lane = task.catch((err: Object): void => {
      hilog.error(DOMAIN, TAG, 'Qwen ASR task: %{public}s', String(err));
    });
    return task;
  }

  async waitIdle(): Promise<void> { await this.lane; }

  release(): void {
    if (this.handle > 0) {
      nativeAi.releaseQwen3Asr(this.handle);
      this.handle = 0;
    }
  }
}
