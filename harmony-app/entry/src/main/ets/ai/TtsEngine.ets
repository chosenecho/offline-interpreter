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

    if (!modelManager.isKindReady('KOKORO_MULTILINGUAL_TTS')) {
      this.backendLabel = '未下载语音包';
      return;
    }

    const espeakDir: string | null = await modelManager.ensureKokoroEspeakData();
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
    onFirstAudioByte?: () => void
  ): Promise<boolean> {
    if (this.kokoroTts === null || !targetLang.supportsTts) {
      return false;
    }
    const sid: number = targetLang.code === 'en' ? this.enVoiceSid : this.zhVoiceSid;
    return this.streamKokoroBySid(text, sid, speed, routeCtrl, onFirstAudioByte);
  }

  async previewVoice(
    voice: KokoroVoiceOption,
    speed: number,
    routeCtrl: AudioRouteController
  ): Promise<boolean> {
    if (this.kokoroTts === null) {
      return false;
    }
    routeCtrl.abortPlayback();
    return this.streamKokoroBySid(voice.sampleText, voice.sid, speed, routeCtrl);
  }

  private float32ToPcm16Bytes(samples: Float32Array): Uint8Array {
    const pcm16: Int16Array = new Int16Array(samples.length);
    for (let i = 0; i < samples.length; i++) {
      const clamped: number = Math.max(-1.0, Math.min(1.0, samples[i]));
      pcm16[i] = Math.round(clamped * 32767);
    }
    return new Uint8Array(pcm16.buffer);
  }

  private async streamKokoroBySid(
    text: string,
    sid: number,
    speed: number,
    routeCtrl: AudioRouteController,
    onFirstAudioByte?: () => void
  ): Promise<boolean> {
    if (this.kokoroTts === null) {
      return false;
    }
    const clean: string = text.trim();
    if (clean.length === 0) {
      return false;
    }

    const safeSid: number = Math.max(0, Math.min(this.kokoroTts.numSpeakers - 1, sid));
    const safeSpeed: number = Math.max(0.6, Math.min(1.8, speed));
    const sampleRate: number = this.kokoroTts.sampleRate > 0 ? this.kokoroTts.sampleRate : 24000;
    const session: StreamingAudioSession | null = await routeCtrl.createStreamingPlayback(sampleRate, 1.0);
    if (session === null) {
      return false;
    }

    let gotAnyAudio: boolean = false;
    let firstFired: boolean = false;

    try {
      const input: TtsInput = new TtsInput();
      input.text = clean;
      input.sid = safeSid;
      input.speed = safeSpeed;
      input.enableExternalBuffer = true;
      input.callback = (chunk: KokoroChunkData): number => {
        if (session.isAborted()) {
          return 0;
        }
        if (chunk.samples.length > 0) {
          gotAnyAudio = true;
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

      const out: TtsOutput = await this.kokoroTts.generateAsync(input);
      if (!gotAnyAudio && out.samples.length > 0 && !session.isAborted()) {
        gotAnyAudio = true;
        if (!firstFired) {
          firstFired = true;
          if (onFirstAudioByte !== undefined) {
            onFirstAudioByte();
          }
        }
        session.pushPcmBytes(this.float32ToPcm16Bytes(out.samples));
      }

      session.endInput();
      if (!gotAnyAudio) {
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
    this.kokoroTts = null;
  }
}
