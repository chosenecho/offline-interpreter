import { textToSpeech } from '@kit.CoreSpeechKit';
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
import { LanguageOption } from '../model/InterpreterModels';
import { AudioRouteController, StreamingAudioSession } from '../system/AudioRouteController';

const DOMAIN: number = 0x3210;
const TAG: string = 'TtsEngine';

/**
 * 精简单一流式离线 TTS 引擎（v2.0）：
 * - 移除重复的整句 synthesize() 状态机，实时同传与历史回放统一走流式 PCM 播报通道；
 * - 中/英优先走鸿蒙系统 @kit.CoreSpeechKit NPU（onData 截获首包直推 AudioRenderer）；
 * - 日/韩/粤或系统引擎不可用时无缝回退 Kokoro-82M INT8。
 */
export class TtsEngine {
  private zhEngine: textToSpeech.TextToSpeechEngine | null = null;
  private enEngine: textToSpeech.TextToSpeechEngine | null = null;
  private kokoroTts: OfflineTts | null = null;
  private backendLabel: string = '未初始化';
  private reqCounter: number = 1;

  getBackendLabel(): string {
    return this.backendLabel;
  }

  async initialize(modelManager: OfflineModelManager): Promise<void> {
    this.release();
    let coreOk: boolean = false;

    if (canIUse('SystemCapability.AI.TextToSpeech')) {
      try {
        const zhParams: textToSpeech.CreateEngineParams = {
          language: 'zh-CN',
          person: 13,
          online: 1,
          extraParams: {
            'style': 'interaction-broadcast',
            'locate': 'CN',
            'name': 'OfflineInterpreterZh',
            'isBackStage': true,
          },
        };
        this.zhEngine = await textToSpeech.createEngine(zhParams);
        coreOk = true;
      } catch (err) {
        hilog.warn(DOMAIN, TAG, 'CoreSpeechKit zh-CN skipped: %{public}s', JSON.stringify(err));
        this.zhEngine = null;
      }

      try {
        const enParams: textToSpeech.CreateEngineParams = {
          language: 'en-US',
          person: 8,
          online: 1,
          extraParams: {
            'style': 'interaction-broadcast',
            'locate': 'CN',
            'name': 'OfflineInterpreterEn',
            'isBackStage': true,
          },
        };
        this.enEngine = await textToSpeech.createEngine(enParams);
      } catch (err) {
        hilog.warn(DOMAIN, TAG, 'CoreSpeechKit en-US skipped: %{public}s', JSON.stringify(err));
        this.enEngine = null;
      }
    }

    if (modelManager.isKindReady('KOKORO_MULTILINGUAL_TTS')) {
      try {
        const kokoroCfg: OfflineTtsKokoroModelConfig = new OfflineTtsKokoroModelConfig();
        kokoroCfg.model = modelManager.filePath('kokoro-tts/model.int8.onnx');
        kokoroCfg.voices = modelManager.filePath('kokoro-tts/voices.bin');
        kokoroCfg.tokens = modelManager.filePath('kokoro-tts/tokens.txt');

        const modelCfg: OfflineTtsModelConfig = new OfflineTtsModelConfig();
        modelCfg.kokoro = kokoroCfg;
        modelCfg.numThreads = 2;
        modelCfg.provider = 'cpu';

        const ttsCfg: OfflineTtsConfig = new OfflineTtsConfig();
        ttsCfg.model = modelCfg;
        this.kokoroTts = new OfflineTts(ttsCfg);
      } catch (err) {
        hilog.warn(DOMAIN, TAG, 'Kokoro-82M init failed: %{public}s', JSON.stringify(err));
        this.kokoroTts = null;
      }
    }

    if (coreOk && this.kokoroTts !== null) {
      this.backendLabel = 'CoreSpeechKit NPU + Kokoro-82M';
    } else if (coreOk) {
      this.backendLabel = 'CoreSpeechKit NPU (中/英)';
    } else if (this.kokoroTts !== null) {
      this.backendLabel = 'Kokoro-82M CPU';
    } else {
      this.backendLabel = '仅字幕模式';
    }
  }

  async streamSynthesizeAndPlay(
    text: string,
    targetLang: LanguageOption,
    speed: number,
    routeCtrl: AudioRouteController,
    onFirstAudioByte?: () => void
  ): Promise<boolean> {
    const clean: string = text.trim();
    if (clean.length === 0) {
      return false;
    }

    const coreEngine: textToSpeech.TextToSpeechEngine | null = this.pickCoreEngine(targetLang.code);
    if (coreEngine !== null) {
      const ok: boolean = await this.streamCoreSpeech(coreEngine, clean, speed, routeCtrl, onFirstAudioByte);
      if (ok) {
        return true;
      }
    }

    if (this.kokoroTts !== null && targetLang.supportsKokoroTts) {
      return this.streamKokoro(clean, targetLang.code, speed, routeCtrl, onFirstAudioByte);
    }
    return false;
  }

  private pickCoreEngine(langCode: string): textToSpeech.TextToSpeechEngine | null {
    if (langCode === 'zh') {
      return this.zhEngine;
    }
    if (langCode === 'en') {
      return this.enEngine ?? this.zhEngine;
    }
    return null;
  }

  private async streamCoreSpeech(
    engine: textToSpeech.TextToSpeechEngine,
    text: string,
    speed: number,
    routeCtrl: AudioRouteController,
    onFirstAudioByte?: () => void
  ): Promise<boolean> {
    const session: StreamingAudioSession | null = await routeCtrl.createStreamingPlayback(16000, 1.0);
    if (session === null) {
      return false;
    }
    const reqId: string = `tts_${Date.now()}_${this.reqCounter++}`;
    let gotAnyAudio: boolean = false;
    let firstFired: boolean = false;

    const synthDone: Promise<boolean> = new Promise<boolean>((resolve: (ok: boolean) => void) => {
      let settled: boolean = false;
      const done = (ok: boolean): void => {
        if (!settled) {
          settled = true;
          session.endInput();
          resolve(ok);
        }
      };

      const listener: textToSpeech.SpeakListener = {
        onStart: (_requestId: string, _response: textToSpeech.StartResponse): void => {},
        onData: (_requestId: string, audioData: ArrayBuffer, _response: textToSpeech.SynthesisResponse): void => {
          if (audioData.byteLength === 0) {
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
          done(gotAnyAudio);
        },
        onStop: (_requestId: string, _response: textToSpeech.StopResponse): void => {
          done(gotAnyAudio);
        },
        onError: (_requestId: string, errCode: number, errMsg: string): void => {
          hilog.warn(DOMAIN, TAG, 'CoreSpeechKit error %{public}d: %{public}s', errCode, errMsg);
          done(false);
        },
      };

      try {
        engine.setListener(listener);
        const speakParams: textToSpeech.SpeakParams = {
          requestId: reqId,
          extraParams: {
            'speed': Math.max(0.5, Math.min(2.0, speed)),
            'volume': 1.0,
            'pitch': 1.0,
            'audioType': 'pcm',
            'playType': 0,
            'queueMode': 0,
          },
        };
        engine.speak(text, speakParams);
      } catch (err) {
        hilog.warn(DOMAIN, TAG, 'CoreSpeechKit speak exception: %{public}s', JSON.stringify(err));
        done(false);
      }

      setTimeout(() => {
        done(gotAnyAudio);
      }, 10000);
    });

    const synthOk: boolean = await synthDone;
    if (!synthOk) {
      await session.release();
      return false;
    }
    return session.waitAndRelease();
  }

  private mapKokoroSid(langCode: string): number {
    if (langCode === 'ja') {
      return 38;
    }
    if (langCode === 'es') {
      return 28;
    }
    if (langCode === 'fr') {
      return 31;
    }
    if (langCode === 'it') {
      return 36;
    }
    if (langCode === 'pt') {
      return 43;
    }
    if (langCode === 'zh') {
      return 46;
    }
    return 0;
  }

  private async streamKokoro(
    text: string,
    langCode: string,
    speed: number,
    routeCtrl: AudioRouteController,
    onFirstAudioByte?: () => void
  ): Promise<boolean> {
    if (this.kokoroTts === null) {
      return false;
    }
    try {
      const input: TtsInput = new TtsInput();
      input.text = text;
      input.sid = this.mapKokoroSid(langCode);
      input.speed = speed;
      const out: TtsOutput = await this.kokoroTts.generateAsync(input);
      if (out.samples.length === 0) {
        return false;
      }
      const session: StreamingAudioSession | null = await routeCtrl.createStreamingPlayback(out.sampleRate, 1.0);
      if (session === null) {
        return false;
      }
      const pcm16: Int16Array = new Int16Array(out.samples.length);
      for (let i = 0; i < out.samples.length; i++) {
        const clamped: number = Math.max(-1.0, Math.min(1.0, out.samples[i]));
        pcm16[i] = Math.round(clamped * 32767);
      }
      if (onFirstAudioByte !== undefined) {
        onFirstAudioByte();
      }
      session.pushPcmBytes(new Uint8Array(pcm16.buffer));
      session.endInput();
      return session.waitAndRelease();
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'Kokoro synth failed: %{public}s', JSON.stringify(err));
      return false;
    }
  }

  release(): void {
    if (this.zhEngine !== null) {
      try {
        this.zhEngine.shutdown();
      } catch (_e) {
        // ignore
      }
      this.zhEngine = null;
    }
    if (this.enEngine !== null) {
      try {
        this.enEngine.shutdown();
      } catch (_e) {
        // ignore
      }
      this.enEngine = null;
    }
    this.kokoroTts = null;
  }
}
