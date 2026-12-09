import { hilog } from '@kit.PerformanceAnalysisKit';
import {
  OfflineTts,
  OfflineTtsConfig,
  OfflineTtsKokoroModelConfig,
  OfflineTtsModelConfig,
  TtsInput,
  TtsOutput,
} from 'sherpa_onnx';
import { OfflineModelManager } from '../download/OfflineModelManager';
import { KokoroVoiceOption, LanguageOption } from '../model/InterpreterModels';
import { AudioRouteController, StreamingAudioSession } from '../system/AudioRouteController';

const DOMAIN: number = 0x3210;
const TAG: string = 'TtsEngine';

interface KokoroChunkData {
  samples: Float32Array;
  progress: number;
}

/**
 * 纯离线 Kokoro-82M v1.1-zh 流式 TTS 引擎：
 * - 不依赖鸿蒙系统 CoreSpeechKit，全链路端侧 sherpa-onnx ONNX INT8 推理；
 * - 完整挂载 espeak-ng-data + 中英词典（lexicon-us-en/zh）+ 中文数字/日期/电话规整 FST；
 * - 通过 TtsInput.callback 逐句流式回推 24kHz PCM 至 AudioRenderer，静音/停止立即中止合成；
 * - 支持中/英独立音色切换与离线一键试听。
 */
export class TtsEngine {
  private kokoroTts: OfflineTts | null = null;
  private backendLabel: string = '未初始化';
  private modelEpoch: number = 0;
  private outputRoute: AudioRouteController | null = null;
  private onModelPending: (() => void) | null = null;
  private nativeOwner: OfflineTts | null = null;
  private nativeIdle: Promise<void> = Promise.resolve();

  setOnPlaybackModelPending(listener: () => void): void {
    this.onModelPending = listener;
  }

  private modelPending(): void {
    if (this.onModelPending !== null) {
      this.onModelPending();
    }
  }
  private zhVoiceSid: number = 3;
  private enVoiceSid: number = 0;

  getBackendLabel(): string {
    return this.backendLabel;
  }

  isReady(): boolean {
    return this.kokoroTts !== null;
  }

  setVoices(zhSid: number, enSid: number): void {
    this.zhVoiceSid = zhSid;
    this.enVoiceSid = enSid;
  }

  async initialize(modelManager: OfflineModelManager): Promise<void> {
    this.release();
    const epoch: number = this.modelEpoch;

    if (!modelManager.isKindReady('KOKORO_MULTILINGUAL_TTS')) {
      this.backendLabel = '未下载语音包';
      return;
    }

    const espeakDir: string | null = await modelManager.ensureKokoroEspeakData();
    if (epoch !== this.modelEpoch) {
      return;
    }
    if (espeakDir === null) {
      this.backendLabel = '音素数据解压失败';
      hilog.error(DOMAIN, TAG, 'Kokoro init aborted: espeak-ng-data unavailable');
      return;
    }

    try {
      const kokoroCfg: OfflineTtsKokoroModelConfig = new OfflineTtsKokoroModelConfig();
      kokoroCfg.model = modelManager.filePath('kokoro-tts/model.int8.onnx');
      kokoroCfg.voices = modelManager.filePath('kokoro-tts/voices.bin');
      kokoroCfg.tokens = modelManager.filePath('kokoro-tts/tokens.txt');
      kokoroCfg.dataDir = espeakDir;
      kokoroCfg.lexicon = `${modelManager.filePath('kokoro-tts/lexicon-us-en.txt')},${modelManager.filePath('kokoro-tts/lexicon-zh.txt')}`;

      const modelCfg: OfflineTtsModelConfig = new OfflineTtsModelConfig();
      modelCfg.kokoro = kokoroCfg;
      modelCfg.numThreads = 4;
      modelCfg.provider = 'cpu';

      const ttsCfg: OfflineTtsConfig = new OfflineTtsConfig();
      ttsCfg.model = modelCfg;
      ttsCfg.ruleFsts = `${modelManager.filePath('kokoro-tts/date-zh.fst')},${modelManager.filePath('kokoro-tts/number-zh.fst')},${modelManager.filePath('kokoro-tts/phone-zh.fst')}`;
      ttsCfg.maxNumSentences = 1;
      ttsCfg.silenceScale = 0.2;

      this.kokoroTts = new OfflineTts(ttsCfg);
      const srKhz: number = Math.round(this.kokoroTts.sampleRate / 1000);
      this.backendLabel = `Kokoro-82M (${srKhz}kHz · ${this.kokoroTts.numSpeakers}音色)`;
      hilog.info(
        DOMAIN,
        TAG,
        'Kokoro-82M initialized: sampleRate=%{public}d, numSpeakers=%{public}d',
        this.kokoroTts.sampleRate,
        this.kokoroTts.numSpeakers
      );
    } catch (err) {
      hilog.error(DOMAIN, TAG, 'Kokoro-82M init failed: %{public}s', JSON.stringify(err));
      this.kokoroTts = null;
      this.backendLabel = 'Kokoro 初始化失败';
    }
  }

  async streamSynthesizeAndPlay(
    text: string,
    targetLang: LanguageOption,
    speed: number,
    routeCtrl: AudioRouteController,
    onFirstAudioByte?: () => void,
    manual: boolean = false
  ): Promise<boolean> {
    if (!targetLang.supportsTts || text.trim().length === 0) {
      return false;
    }
    if (this.kokoroTts === null) {
      this.modelPending();
      return false;
    }
    const sid: number = targetLang.code === 'en' ? this.enVoiceSid : this.zhVoiceSid;
    return this.streamKokoroBySid(text, sid, speed, routeCtrl, onFirstAudioByte, manual);
  }

  async previewVoice(
    voice: KokoroVoiceOption,
    speed: number,
    routeCtrl: AudioRouteController
  ): Promise<boolean> {
    if (voice.sampleText.trim().length === 0) {
      return false;
    }
    if (this.kokoroTts === null) {
      this.modelPending();
      return false;
    }
    return this.streamKokoroBySid(voice.sampleText, voice.sid, speed, routeCtrl, undefined, true);
  }

  private float32ToPcm16Bytes(samples: Float32Array): Uint8Array {
    const pcm16: Int16Array = new Int16Array(samples.length);
    for (let i = 0; i < samples.length; i++) {
      const clamped: number = Math.max(-1.0, Math.min(1.0, samples[i]));
      pcm16[i] = Math.round(clamped * 32767);
    }
    return new Uint8Array(pcm16.buffer);
  }

  // The native worker retains a raw pointer to its engine. Keep its wrapper
  // alive and do not generate concurrently on it, even after UI cancellation.
  private async generateExclusive(engine: OfflineTts, input: TtsInput, session: StreamingAudioSession): Promise<TtsOutput | null> {
    if (this.nativeOwner !== null) {
      // Cancellation normally unwinds sherpa at the next callback. If it is
      // stuck, a later request must fail rather than hold the UI queue forever.
      let timerId: number = -1;
      const limit: Promise<void> = new Promise<void>((resolve: () => void) => {
        timerId = setTimeout(resolve, 2000);
      });
      try {
        await Promise.race<void>([this.nativeIdle, session.whenCancelled(), limit]);
      } finally {
        clearTimeout(timerId);
      }
    }
    if (session.isAborted() || this.kokoroTts !== engine || this.nativeOwner !== null) {
      return null;
    }
    this.nativeOwner = engine;
    try {
      const work: Promise<TtsOutput> = engine.generateAsync(input);
      this.nativeIdle = work.then((): void => {}, (): void => {});
      return await work;
    } finally {
      this.nativeOwner = null;
    }
  }

  private async streamKokoroBySid(
    text: string,
    sid: number,
    speed: number,
    routeCtrl: AudioRouteController,
    onFirstAudioByte?: () => void,
    manual: boolean = false
  ): Promise<boolean> {
    const engine: OfflineTts | null = this.kokoroTts;
    if (engine === null) {
      return false;
    }
    const clean: string = text.trim();
    if (clean.length === 0) {
      return false;
    }

    const safeSid: number = Math.max(0, Math.min(engine.numSpeakers - 1, sid));
    const safeSpeed: number = Math.max(0.6, Math.min(1.8, speed));
    const sampleRate: number = engine.sampleRate > 0 ? engine.sampleRate : 24000;
    this.outputRoute = routeCtrl;
    const session: StreamingAudioSession | null = await routeCtrl.createStreamingPlayback(sampleRate, 1.0, manual);
    if (session === null) {
      return false;
    }

    let submitted: number = 0;
    let acceptingChunks: boolean = true;
    let firstFired: boolean = false;

    try {
      const input: TtsInput = new TtsInput();
      input.text = clean;
      input.sid = safeSid;
      input.speed = safeSpeed;
      input.enableExternalBuffer = true;
      input.callback = (chunk: KokoroChunkData): number => {
        if (!acceptingChunks || session.isAborted()) {
          return 0;
        }
        if (chunk.samples.length > 0) {
          submitted += chunk.samples.length;
          if (!firstFired) {
            firstFired = true;
            if (onFirstAudioByte !== undefined) {
              onFirstAudioByte();
            }
          }
          session.pushPcmBytes(this.float32ToPcm16Bytes(chunk.samples));
        }
        return 1;
      };

      // Stop/mute/preview settles this caller even if native synthesis has no
      // more callbacks. Its original input callback will reject late samples.
      const cancelled: Promise<TtsOutput | null> = session.whenCancelled().then((): null => null);
      const out: TtsOutput | null = await Promise.race<TtsOutput | null>([
        this.generateExclusive(engine, input, session), cancelled,
      ]);
      acceptingChunks = false;
      if (out === null || session.isAborted()) {
        await session.release();
        return false;
      }
      // sherpa 1.13.3 uses a non-blocking JS callback for each Kokoro batch.
      // Its resolved output concatenates those same samples. Append only the
      // not-yet-delivered suffix and disregard any callbacks arriving later.
      if (out.samples.length > submitted) {
        const tail: Float32Array = out.samples.subarray(submitted);
        submitted = out.samples.length;
        if (!firstFired) {
          firstFired = true;
          if (onFirstAudioByte !== undefined) {
            onFirstAudioByte();
          }
        }
        session.pushPcmBytes(this.float32ToPcm16Bytes(tail));
      }

      session.endInput();
      if (submitted === 0) {
        await session.release();
        return false;
      }
      return await session.waitAndRelease();
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'Kokoro synth failed (sid=%{public}d): %{public}s', safeSid, JSON.stringify(err));
      await session.release();
      return false;
    }
  }

  release(): void {
    ++this.modelEpoch;
    if (this.outputRoute !== null) {
      this.outputRoute.abortPlayback();
      this.outputRoute = null;
    }
    this.kokoroTts = null;
  }
}
