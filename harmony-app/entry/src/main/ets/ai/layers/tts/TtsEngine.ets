import { textToSpeech } from '@kit.CoreSpeechKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import {
  OfflineTts,
  OfflineTtsConfig,
  OfflineTtsModelConfig,
  OfflineTtsSupertonicModelConfig,
  TtsGenerationConfig,
  TtsInputWithConfig,
  TtsOutput,
} from 'sherpa_onnx';
import { OfflineModelManager } from '../../../download/OfflineModelManager';
import { isSupertonicSupportedLang, LanguageOption, TtsVoiceOption } from '../../../model/InterpreterModels';
import { AudioRouteController, StreamingAudioSession } from '../../../system/AudioRouteController';
import { TtsTextNormalizer } from './TtsTextNormalizer';

const DOMAIN: number = 0x3210;
const TAG: string = 'TtsEngine';

export interface TtsSynthesisBackend {
  setOnPlaybackModelPending(listener: () => void): void;
  getBackendLabel(): string;
  isReady(): boolean;
  isSupertonicLoaded(): boolean;
  isReadyForLang(langCode: string): boolean;
  setVoices(zhPerson: number, foreignSid: number): void;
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
 * 双轨离线 TTS 引擎：
 * - 中文（zh）：调用华为原生 @kit.CoreSpeechKit 离线 NPU（16kHz PCM onData 流式直推 AudioRenderer，0 下载）；
 * - 10 种外语（en/ja/ko/fr/de/es/ru/pt/it/vi）：调用 Supertonic 3 INT8（44.1kHz，10 音色，无 espeak 依赖）。
 */
export class TtsEngine implements TtsSynthesisBackend {
  private zhEngine: textToSpeech.TextToSpeechEngine | null = null;
  private zhEnginePerson: number = -1;
  private zhInitFlight: Promise<textToSpeech.TextToSpeechEngine | null> | null = null;
  private supertonicTts: OfflineTts | null = null;
  private backendLabel: string = '未初始化';
  private modelEpoch: number = 0;
  private outputRoute: AudioRouteController | null = null;
  private onModelPending: (() => void) | null = null;
  private nativeOwner: OfflineTts | null = null;
  private nativeIdle: Promise<void> = Promise.resolve();
  private zhPerson: number = 13;
  private foreignVoiceSid: number = 0;
  private reqCounter: number = 1;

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
    return this.zhEngine !== null || this.supertonicTts !== null;
  }

  isSupertonicLoaded(): boolean {
    return this.supertonicTts !== null;
  }

  isReadyForLang(langCode: string): boolean {
    if (langCode === 'zh') {
      return this.zhEngine !== null;
    }
    return isSupertonicSupportedLang(langCode) && this.supertonicTts !== null;
  }

  setVoices(zhPerson: number, foreignSid: number): void {
    this.zhPerson = zhPerson;
    this.foreignVoiceSid = foreignSid;
  }

  private updateBackendLabel(): void {
    const coreOk: boolean = this.zhEngine !== null;
    const stOk: boolean = this.supertonicTts !== null;
    if (coreOk && stOk) {
      this.backendLabel = 'CoreSpeechKit NPU + Supertonic 3';
    } else if (coreOk) {
      this.backendLabel = 'CoreSpeechKit NPU (中文)';
    } else if (stOk) {
      this.backendLabel = 'Supertonic 3 (外语)';
    } else {
      this.backendLabel = '未初始化';
    }
  }

  private async ensureZhEngine(person: number): Promise<textToSpeech.TextToSpeechEngine | null> {
    if (this.zhEngine !== null && this.zhEnginePerson === person) {
      return this.zhEngine;
    }
    if (this.zhInitFlight !== null) {
      await this.zhInitFlight;
      if (this.zhEngine !== null && this.zhEnginePerson === person) {
        return this.zhEngine;
      }
    }
    const epoch: number = this.modelEpoch;
    const job: Promise<textToSpeech.TextToSpeechEngine | null> = this.createZhEngineWithFallback(person, epoch);
    this.zhInitFlight = job;
    try {
      return await job;
    } finally {
      if (this.zhInitFlight === job) {
        this.zhInitFlight = null;
      }
    }
  }

  private async createZhEngineWithFallback(
    person: number,
    epoch: number
  ): Promise<textToSpeech.TextToSpeechEngine | null> {
    if (!canIUse('SystemCapability.AI.TextToSpeech')) {
      return null;
    }
    if (this.zhEngine !== null) {
      try {
        this.zhEngine.shutdown();
      } catch (_e) {
        // ignore shutdown error
      }
      this.zhEngine = null;
      this.zhEnginePerson = -1;
    }

    const candidates: number[] = person === 13 ? [13] : [person, 13];
    for (let i = 0; i < candidates.length; i++) {
      if (epoch !== this.modelEpoch) {
        return null;
      }
      const candidatePerson: number = candidates[i];
      try {
        const params: textToSpeech.CreateEngineParams = {
          language: 'zh-CN',
          person: candidatePerson,
          online: 1,
          extraParams: {
            'style': 'interaction-broadcast',
            'locate': 'CN',
            'name': 'OfflineInterpreterZh',
            'isBackStage': true,
          },
        };
        const engine: textToSpeech.TextToSpeechEngine = await textToSpeech.createEngine(params);
        if (epoch !== this.modelEpoch) {
          try {
            engine.shutdown();
          } catch (_e) {
            // ignore
          }
          return null;
        }
        this.zhEngine = engine;
        this.zhEnginePerson = candidatePerson;
        hilog.info(DOMAIN, TAG, 'CoreSpeechKit zh-CN initialized: person=%{public}d', candidatePerson);
        return engine;
      } catch (err) {
        hilog.warn(
          DOMAIN,
          TAG,
          'CoreSpeechKit zh-CN init failed (person=%{public}d): %{public}s',
          candidatePerson,
          JSON.stringify(err)
        );
      }
    }
    return null;
  }

  async initialize(modelManager: OfflineModelManager): Promise<void> {
    this.release();
    const epoch: number = this.modelEpoch;

    await this.ensureZhEngine(this.zhPerson);
    if (epoch !== this.modelEpoch) {
      return;
    }

    if (modelManager.isKindReady('SUPERTONIC_MULTILINGUAL_TTS')) {
      try {
        const stCfg: OfflineTtsSupertonicModelConfig = new OfflineTtsSupertonicModelConfig();
        stCfg.durationPredictor = modelManager.filePath('supertonic-tts/duration_predictor.int8.onnx');
        stCfg.textEncoder = modelManager.filePath('supertonic-tts/text_encoder.int8.onnx');
        stCfg.vectorEstimator = modelManager.filePath('supertonic-tts/vector_estimator.int8.onnx');
        stCfg.vocoder = modelManager.filePath('supertonic-tts/vocoder.int8.onnx');
        stCfg.ttsJson = modelManager.filePath('supertonic-tts/tts.json');
        stCfg.unicodeIndexer = modelManager.filePath('supertonic-tts/unicode_indexer.bin');
        stCfg.voiceStyle = modelManager.filePath('supertonic-tts/voice.bin');

        const modelCfg: OfflineTtsModelConfig = new OfflineTtsModelConfig();
        modelCfg.supertonic = stCfg;
        modelCfg.numThreads = 2;
        modelCfg.provider = 'cpu';

        const ttsCfg: OfflineTtsConfig = new OfflineTtsConfig();
        ttsCfg.model = modelCfg;
        ttsCfg.maxNumSentences = 1;
        ttsCfg.silenceScale = 0.2;

        const loaded: OfflineTts = new OfflineTts(ttsCfg);
        if (epoch !== this.modelEpoch) {
          return;
        }
        this.supertonicTts = loaded;
        hilog.info(
          DOMAIN,
          TAG,
          'Supertonic 3 initialized: sampleRate=%{public}d, numSpeakers=%{public}d',
          loaded.sampleRate,
          loaded.numSpeakers
        );
      } catch (err) {
        hilog.error(DOMAIN, TAG, 'Supertonic 3 init failed: %{public}s', JSON.stringify(err));
        this.supertonicTts = null;
      }
    }

    this.updateBackendLabel();
  }

  async streamSynthesizeAndPlay(
    text: string,
    targetLang: LanguageOption,
    speed: number,
    routeCtrl: AudioRouteController | null,
    onFirstAudioByte?: () => void,
    manual: boolean = false
  ): Promise<boolean> {
    const clean: string = TtsTextNormalizer.normalize(text.trim(), targetLang.code);
    if (!targetLang.supportsTts || clean.length === 0 || routeCtrl === null) {
      return false;
    }

    if (targetLang.code === 'zh') {
      const core: textToSpeech.TextToSpeechEngine | null = await this.ensureZhEngine(this.zhPerson);
      if (core === null) {
        this.modelPending();
        return false;
      }
      this.updateBackendLabel();
      return this.streamCoreSpeech(core, clean, speed, routeCtrl, onFirstAudioByte, manual);
    }

    if (!isSupertonicSupportedLang(targetLang.code)) {
      return false;
    }
    if (this.supertonicTts === null) {
      this.modelPending();
      return false;
    }
    return this.streamSupertonic(
      clean,
      targetLang.code,
      this.foreignVoiceSid,
      speed,
      routeCtrl,
      onFirstAudioByte,
      manual
    );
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
    if (voice.langGroup === 'zh') {
      this.zhPerson = voice.sid;
      const core: textToSpeech.TextToSpeechEngine | null = await this.ensureZhEngine(this.zhPerson);
      if (core === null) {
        this.modelPending();
        return false;
      }
      this.updateBackendLabel();
      return this.streamCoreSpeech(core, clean, speed, routeCtrl, undefined, true);
    }
    if (this.supertonicTts === null) {
      this.modelPending();
      return false;
    }
    return this.streamSupertonic(clean, 'en', voice.sid, speed, routeCtrl, undefined, true);
  }

  private async streamCoreSpeech(
    engine: textToSpeech.TextToSpeechEngine,
    text: string,
    speed: number,
    routeCtrl: AudioRouteController,
    onFirstAudioByte?: () => void,
    manual: boolean = false
  ): Promise<boolean> {
    this.outputRoute = routeCtrl;
    const session: StreamingAudioSession | null = await routeCtrl.createStreamingPlayback(16000, 1.0, manual);
    if (session === null) {
      return false;
    }

    const reqId: string = `tts_${Date.now()}_${this.reqCounter++}`;
    let gotAnyAudio: boolean = false;
    let firstFired: boolean = false;

    const synthDone: Promise<boolean> = new Promise<boolean>((resolve: (ok: boolean) => void) => {
      let settled: boolean = false;
      let timerId: number = -1;
      const done = (ok: boolean): void => {
        if (!settled) {
          settled = true;
          if (timerId !== -1) {
            clearTimeout(timerId);
            timerId = -1;
          }
          resolve(ok);
        }
      };

      void session.whenCancelled().then((): void => {
        if (!settled) {
          try {
            engine.stop();
          } catch (_e) {
            // ignore stop error
          }
          done(false);
        }
      });

      const listener: textToSpeech.SpeakListener = {
        onStart: (_requestId: string, _response: textToSpeech.StartResponse): void => {},
        onData: (_requestId: string, audioData: ArrayBuffer, _response: textToSpeech.SynthesisResponse): void => {
          if (settled || session.isAborted() || audioData.byteLength === 0) {
            return;
          }
          gotAnyAudio = true;
          if (!firstFired) {
            firstFired = true;
            if (onFirstAudioByte !== undefined) {
              onFirstAudioByte();
            }
          }
          const copy: Uint8Array = new Uint8Array(audioData.byteLength);
          copy.set(new Uint8Array(audioData));
          session.pushPcmBytes(copy);
        },
        onComplete: (_requestId: string, _response: textToSpeech.CompleteResponse): void => {
          done(gotAnyAudio && !session.isAborted());
        },
        onStop: (_requestId: string, _response: textToSpeech.StopResponse): void => {
          done(gotAnyAudio && !session.isAborted());
        },
        onError: (_requestId: string, errCode: number, errMsg: string): void => {
          hilog.warn(DOMAIN, TAG, 'CoreSpeechKit error %{public}d: %{public}s', errCode, errMsg);
          done(false);
        },
      };

      timerId = setTimeout((): void => {
        done(gotAnyAudio && !session.isAborted());
      }, 15000);

      try {
        engine.setListener(listener);
        const speakParams: textToSpeech.SpeakParams = {
          requestId: reqId,
          extraParams: {
            'speed': Math.max(0.5, Math.min(2.0, speed)),
            'volume': 1.0,
            'pitch': 1.0,
            'languageContext': 'zh-CN',
            'audioType': 'pcm',
            'playType': 0,
            'queueMode': 1,
          },
        };
        engine.speak(text, speakParams);
      } catch (err) {
        hilog.warn(DOMAIN, TAG, 'CoreSpeechKit speak exception: %{public}s', JSON.stringify(err));
        done(false);
      }
    });

    const synthOk: boolean = await synthDone;
    if (!synthOk || session.isAborted()) {
      await session.release();
      return false;
    }
    session.endInput();
    return await session.waitAndRelease();
  }

  private float32ToPcm16Bytes(samples: Float32Array): Uint8Array {
    const pcm16: Int16Array = new Int16Array(samples.length);
    for (let i = 0; i < samples.length; i++) {
      const clamped: number = Math.max(-1.0, Math.min(1.0, samples[i]));
      pcm16[i] = Math.round(clamped * 32767);
    }
    return new Uint8Array(pcm16.buffer);
  }

  private async generateExclusiveWithConfig(
    engine: OfflineTts,
    input: TtsInputWithConfig,
    session: StreamingAudioSession
  ): Promise<TtsOutput | null> {
    if (this.nativeOwner !== null) {
      let timerId: number = -1;
      const limit: Promise<void> = new Promise<void>((resolve: () => void) => {
        timerId = setTimeout(resolve, 2500);
      });
      try {
        await Promise.race<void>([this.nativeIdle, session.whenCancelled(), limit]);
      } finally {
        clearTimeout(timerId);
      }
    }
    if (session.isAborted() || this.supertonicTts !== engine || this.nativeOwner !== null) {
      return null;
    }
    this.nativeOwner = engine;
    try {
      const work: Promise<TtsOutput> = engine.generateAsyncWithConfig(input);
      this.nativeIdle = work.then((): void => {}, (): void => {});
      return await work;
    } finally {
      this.nativeOwner = null;
    }
  }

  private async streamSupertonic(
    text: string,
    langCode: string,
    sid: number,
    speed: number,
    routeCtrl: AudioRouteController,
    onFirstAudioByte?: () => void,
    manual: boolean = false
  ): Promise<boolean> {
    const engine: OfflineTts | null = this.supertonicTts;
    if (engine === null) {
      return false;
    }
    const clean: string = text.trim();
    if (clean.length === 0) {
      return false;
    }

    const safeSid: number = Math.max(0, Math.min(Math.max(0, engine.numSpeakers - 1), sid));
    const safeSpeed: number = Math.max(0.7, Math.min(1.6, speed));
    const sampleRate: number = engine.sampleRate > 0 ? engine.sampleRate : 44100;
    this.outputRoute = routeCtrl;
    const session: StreamingAudioSession | null = await routeCtrl.createStreamingPlayback(sampleRate, 1.0, manual);
    if (session === null) {
      return false;
    }

    try {
      const genCfg: TtsGenerationConfig = new TtsGenerationConfig();
      genCfg.sid = safeSid;
      genCfg.speed = safeSpeed;
      genCfg.numSteps = 5;
      genCfg.silenceScale = 0.2;
      const extra: Record<string, string> = {};
      extra['lang'] = langCode;
      genCfg.extra = extra;

      const input: TtsInputWithConfig = new TtsInputWithConfig();
      input.text = clean;
      input.generationConfig = genCfg;
      input.enableExternalBuffer = false;

      const cancelled: Promise<TtsOutput | null> = session.whenCancelled().then((): null => null);
      const out: TtsOutput | null = await Promise.race<TtsOutput | null>([
        this.generateExclusiveWithConfig(engine, input, session),
        cancelled,
      ]);
      if (out === null || session.isAborted() || out.samples.length === 0) {
        if (out !== null && out.samples.length === 0) {
          hilog.warn(DOMAIN, TAG, 'Supertonic synth empty: lang=%{public}s, chars=%{public}d, sid=%{public}d', langCode, clean.length, safeSid);
        }
        await session.release();
        return false;
      }

      hilog.info(
        DOMAIN,
        TAG,
        'Supertonic synth done: lang=%{public}s, chars=%{public}d, outSamples=%{public}d, sr=%{public}d',
        langCode,
        clean.length,
        out.samples.length,
        sampleRate
      );
      if (onFirstAudioByte !== undefined) {
        onFirstAudioByte();
      }
      session.pushPcmBytes(this.float32ToPcm16Bytes(out.samples));
      session.endInput();
      return await session.waitAndRelease();
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'Supertonic synth failed (lang=%{public}s, sid=%{public}d): %{public}s', langCode, safeSid, JSON.stringify(err));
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
    if (this.zhEngine !== null) {
      try {
        this.zhEngine.shutdown();
      } catch (_e) {
        // ignore shutdown error
      }
      this.zhEngine = null;
      this.zhEnginePerson = -1;
    }
    this.supertonicTts = null;
    this.backendLabel = '未初始化';
  }
}
