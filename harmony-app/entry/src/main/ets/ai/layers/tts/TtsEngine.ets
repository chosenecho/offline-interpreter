import { hilog } from '@kit.PerformanceAnalysisKit';
import nativeAi, {
  NativeQwen3TtsInitResult,
  NativeQwen3TtsResult,
} from 'liboffline_ai_napi.so';
import { OfflineModelManager } from '../../../download/OfflineModelManager';
import {
  isQwen3TtsSupportedLang,
  LanguageOption,
  TtsVoiceOption,
} from '../../../model/InterpreterModels';
import { AudioRouteController, StreamingAudioSession } from '../../../system/AudioRouteController';

const DOMAIN: number = 0x3210;
const TAG: string = 'TtsEngine';

export interface TtsSynthesisBackend {
  setOnPlaybackModelPending(listener: () => void): void;
  getBackendLabel(): string;
  isReady(): boolean;
  isReadyForLang(langCode: string): boolean;
  setVoice(speakerKey: string): void;
  cancelActiveSynthesis(): void;
  initialize(modelManager: OfflineModelManager): Promise<void>;
  streamSynthesizeAndPlay(
    text: string,
    targetLang: LanguageOption,
    speed: number,
    routeCtrl: AudioRouteController | null,
    onFirstAudioByte?: () => void,
    manual?: boolean
  ): Promise<boolean>;
  previewVoice(
    voice: TtsVoiceOption,
    speed: number,
    routeCtrl: AudioRouteController | null
  ): Promise<boolean>;
  release(): void;
}

/**
 * 统一跨语种离线流式 TTS 引擎（Qwen3-TTS-12Hz-0.6B-CustomVoice）：
 * - 全原生 C++17 推理链：Talker (28L Q4_0 KleidiAI) + CodePredictor (5L Q4_0) + 有状态因果 12Hz 解码器（优先 NPU .omc，自动回退 FastSnakeBeta MMINT8）；
 * - 两阶段异步流水线边出码边解码，24kHz Int16 PCM 直推鸿蒙 AudioRenderer 硬件变速播报；
 * - 原生 LLM 准确朗读中文/英文小数、百分比与中英混读（如“1.6亿”“23.5%”），彻底替代 CoreSpeechKit 与 Supertonic 3。
 */
export class TtsEngine implements TtsSynthesisBackend {
  private nativeHandle: number = 0;
  private sampleRateHz: number = 24000;
  private backendLabel: string = '未初始化';
  private modelEpoch: number = 0;
  private outputRoute: AudioRouteController | null = null;
  private onModelPending: (() => void) | null = null;
  private speakerKey: string = 'vivian';
  private activeSynthIdle: Promise<void> = Promise.resolve();
  private synthBusy: boolean = false;

  setOnPlaybackModelPending(listener: () => void): void {
    this.onModelPending = listener;
  }

  private modelPending(): void {
    if (this.onModelPending !== null) {
      this.onModelPending();
    }
  }

  getBackendLabel(): string {
    return this.backendLabel;
  }

  isReady(): boolean {
    return this.nativeHandle > 0;
  }

  isReadyForLang(langCode: string): boolean {
    return this.nativeHandle > 0 && isQwen3TtsSupportedLang(langCode);
  }

  setVoice(speakerKey: string): void {
    const clean: string = speakerKey.trim().toLowerCase();
    if (clean.length > 0) {
      this.speakerKey = clean;
    }
  }

  cancelActiveSynthesis(): void {
    if (this.nativeHandle > 0) {
      try {
        nativeAi.cancelQwen3Tts(this.nativeHandle);
      } catch (_e) {
        // ignore cancel error
      }
    }
  }

  async initialize(modelManager: OfflineModelManager): Promise<void> {
    this.release();
    const epoch: number = this.modelEpoch;

    const talkerPath: string | null = modelManager.getQwen3TtsTalkerGgufPath();
    const cpPath: string | null = modelManager.getQwen3TtsCpGgufPath();
    const tablesPath: string | null = modelManager.getQwen3TtsTablesPath();
    const decoderOnnxPath: string | null = modelManager.getQwen3TtsDecoderOnnxPath();
    const vocabPath: string | null = modelManager.getQwen3TtsVocabPath();
    const mergesPath: string | null = modelManager.getQwen3TtsMergesPath();

    if (
      talkerPath === null ||
      cpPath === null ||
      tablesPath === null ||
      decoderOnnxPath === null ||
      vocabPath === null ||
      mergesPath === null
    ) {
      this.backendLabel = '未下载（Qwen3-TTS）';
      hilog.info(DOMAIN, TAG, 'Qwen3-TTS model files incomplete, awaiting push/download');
      return;
    }

    const decoderOmcPath: string = modelManager.getQwen3TtsDecoderOmcPath() ?? '';
    const t0: number = Date.now();
    try {
      // Kirin 9030 optimal 2-stage pipeline split: Talker+CP 3 threads || Stateful 12Hz Decoder 4 threads
      const initRes: NativeQwen3TtsInitResult = await nativeAi.initQwen3TtsAsync(
        talkerPath,
        cpPath,
        tablesPath,
        decoderOnnxPath,
        vocabPath,
        mergesPath,
        3,
        4,
        4,
        decoderOmcPath
      );
      if (epoch !== this.modelEpoch) {
        if (initRes.handle > 0) {
          nativeAi.releaseQwen3Tts(initRes.handle);
        }
        return;
      }
      if (initRes.handle > 0) {
        this.nativeHandle = initRes.handle;
        this.sampleRateHz = initRes.sampleRate > 0 ? initRes.sampleRate : 24000;
        this.backendLabel = `Qwen3-TTS-12Hz-0.6B (${initRes.backend})`;
        hilog.info(
          DOMAIN,
          TAG,
          'Qwen3-TTS initialized in %{public}dms: handle=%{public}d sr=%{public}d backend=%{public}s',
          Date.now() - t0,
          initRes.handle,
          this.sampleRateHz,
          initRes.backend
        );
      } else {
        this.backendLabel = '初始化失败';
        hilog.error(DOMAIN, TAG, 'Qwen3-TTS init failed: %{public}s', initRes.errorMessage);
      }
    } catch (err) {
      this.backendLabel = '初始化失败';
      hilog.error(DOMAIN, TAG, 'Qwen3-TTS init exception: %{public}s', JSON.stringify(err));
    }
  }

  async streamSynthesizeAndPlay(
    text: string,
    targetLang: LanguageOption,
    speed: number,
    routeCtrl: AudioRouteController | null,
    onFirstAudioByte?: () => void,
    manual: boolean = false
  ): Promise<boolean> {
    const clean: string = text.trim();
    if (!targetLang.supportsTts || !isQwen3TtsSupportedLang(targetLang.code) || clean.length === 0 || routeCtrl === null) {
      return false;
    }
    if (this.nativeHandle <= 0) {
      this.modelPending();
      return false;
    }
    return this.streamQwen3Tts(clean, targetLang.code, this.speakerKey, speed, routeCtrl, onFirstAudioByte, manual);
  }

  async previewVoice(
    voice: TtsVoiceOption,
    speed: number,
    routeCtrl: AudioRouteController | null
  ): Promise<boolean> {
    const clean: string = voice.sampleText.trim();
    if (clean.length === 0 || routeCtrl === null) {
      return false;
    }
    this.setVoice(voice.speakerKey);
    if (this.nativeHandle <= 0) {
      this.modelPending();
      return false;
    }
    return this.streamQwen3Tts(clean, voice.sampleLang, voice.speakerKey, speed, routeCtrl, undefined, true);
  }

  private mapLangCodeToQwen3Name(langCode: string): string {
    const c: string = langCode.trim().toLowerCase();
    if (c === 'zh') {
      return 'chinese';
    }
    if (c === 'en') {
      return 'english';
    }
    if (c === 'ja') {
      return 'japanese';
    }
    if (c === 'ko') {
      return 'korean';
    }
    if (c === 'fr') {
      return 'french';
    }
    if (c === 'de') {
      return 'german';
    }
    if (c === 'es') {
      return 'spanish';
    }
    if (c === 'ru') {
      return 'russian';
    }
    if (c === 'pt') {
      return 'portuguese';
    }
    if (c === 'it') {
      return 'italian';
    }
    return 'auto';
  }

  private async streamQwen3Tts(
    text: string,
    langCode: string,
    speaker: string,
    speed: number,
    routeCtrl: AudioRouteController,
    onFirstAudioByte?: () => void,
    manual: boolean = false
  ): Promise<boolean> {
    const handle: number = this.nativeHandle;
    if (handle <= 0) {
      return false;
    }

    const safeSpeed: number = Math.max(0.7, Math.min(1.6, speed));
    this.outputRoute = routeCtrl;
    const session: StreamingAudioSession | null = await routeCtrl.createStreamingPlayback(
      this.sampleRateHz,
      safeSpeed,
      manual
    );
    if (session === null) {
      return false;
    }

    // Wait briefly if a previous cancelled native synth is still unwinding (< 30ms).
    if (this.synthBusy) {
      this.cancelActiveSynthesis();
      let waitTimer: number = -1;
      const limit: Promise<void> = new Promise<void>((resolve: () => void) => {
        waitTimer = setTimeout(resolve, 1500);
      });
      try {
        await Promise.race<void>([this.activeSynthIdle, session.whenCancelled(), limit]);
      } finally {
        clearTimeout(waitTimer);
      }
    }
    if (session.isAborted() || this.nativeHandle !== handle || this.synthBusy) {
      await session.release();
      return false;
    }

    void session.whenCancelled().then((): void => {
      if (this.nativeHandle === handle) {
        try {
          nativeAi.cancelQwen3Tts(handle);
        } catch (_e) {
          // ignore
        }
      }
    });

    let gotAnyAudio: boolean = false;
    let firstFired: boolean = false;
    const qwenLang: string = this.mapLangCodeToQwen3Name(langCode);

    this.synthBusy = true;
    let synthRes: NativeQwen3TtsResult | null = null;
    try {
      const work: Promise<NativeQwen3TtsResult> = nativeAi.synthesizeQwen3TtsStreamAsync(
        handle,
        text,
        qwenLang,
        speaker,
        false,
        (pcmBuf: ArrayBuffer, _chunkIdx: number, _isFinal: boolean): void => {
          if (session.isAborted() || pcmBuf.byteLength === 0) {
            return;
          }
          gotAnyAudio = true;
          if (!firstFired) {
            firstFired = true;
            if (onFirstAudioByte !== undefined) {
              onFirstAudioByte();
            }
          }
          session.pushPcmBytes(new Uint8Array(pcmBuf));
        }
      );
      this.activeSynthIdle = work.then((): void => {}, (): void => {});
      synthRes = await work;
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'Qwen3-TTS synth exception: %{public}s', JSON.stringify(err));
      await session.release();
      return false;
    } finally {
      this.synthBusy = false;
    }

    if (
      synthRes === null ||
      synthRes.cancelled ||
      synthRes.errorMessage.length > 0 ||
      !gotAnyAudio ||
      session.isAborted()
    ) {
      if (synthRes !== null && synthRes.errorMessage.length > 0) {
        hilog.warn(DOMAIN, TAG, 'Qwen3-TTS synth error: %{public}s', synthRes.errorMessage);
      }
      await session.release();
      return false;
    }

    const audioSec: number = synthRes.numSamples > 0 ? synthRes.numSamples / Math.max(8000, synthRes.sampleRate) : 0;
    const rtf: number = audioSec > 0 ? (synthRes.totalMs / 1000.0) / audioSec : 0;
    hilog.info(
      DOMAIN,
      TAG,
      'Qwen3-TTS done: lang=%{public}s spk=%{public}s frames=%{public}d audio=%{public}ss ttfa=%{public}dms total=%{public}dms rtf=%{public}sx',
      qwenLang,
      speaker,
      synthRes.numFrames,
      audioSec.toFixed(2),
      synthRes.firstChunkMs,
      synthRes.totalMs,
      rtf.toFixed(2)
    );

    session.endInput();
    return await session.waitAndRelease();
  }

  release(): void {
    ++this.modelEpoch;
    if (this.outputRoute !== null) {
      this.outputRoute.abortPlayback();
      this.outputRoute = null;
    }
    if (this.nativeHandle > 0) {
      const h: number = this.nativeHandle;
      this.nativeHandle = 0;
      try {
        nativeAi.cancelQwen3Tts(h);
        nativeAi.releaseQwen3Tts(h);
      } catch (_e) {
        // ignore release error
      }
    }
    this.backendLabel = '未初始化';
  }
}
