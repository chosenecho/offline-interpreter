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
const TAG: string = 'CoreSpeechNpuTts';

export interface SynthesizedPcmAudio {
  pcm16: Int16Array;
  sampleRate: number;
  backend: string;
}

interface OrderedPcmChunk {
  seq: number;
  bytes: Uint8Array;
}

/**
 * 双轨离线 TTS 引擎：
 * 1. 中 / 英目标语：优先调用鸿蒙原生 @kit.CoreSpeechKit 离线引擎（直吃麒麟 NPU，零额外权重下载），
 *    通过 onData 接管 16 kHz PCM 流，交由 AudioRouteController 锁 A2DP 播放（不走系统黑盒播报）。
 * 2. 日 / 韩 / 粤语或 CoreSpeechKit 不可用时：自动切换端侧 Kokoro-82M (sherpa_onnx)。
 */
export class HybridNpuTtsEngine {
  private zhEngine: textToSpeech.TextToSpeechEngine | null = null;
  private enEngine: textToSpeech.TextToSpeechEngine | null = null;
  private kokoroTts: OfflineTts | null = null;
  private coreSpeechAvailable: boolean = false;
  private lastBackendLabel: string = '未初始化';
  private reqCounter: number = 1;

  getBackendLabel(): string {
    return this.lastBackendLabel;
  }

  isCoreSpeechNpuReady(): boolean {
    return this.coreSpeechAvailable;
  }

  hasMultilingualFallback(): boolean {
    return this.kokoroTts !== null;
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
        hilog.warn(DOMAIN, TAG, 'CoreSpeechKit zh-CN init skipped: %{public}s', JSON.stringify(err));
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
        hilog.warn(DOMAIN, TAG, 'CoreSpeechKit en-US init skipped: %{public}s', JSON.stringify(err));
        this.enEngine = null;
      }
    }

    this.coreSpeechAvailable = coreOk;

    // Optional Kokoro-82M multilingual TTS (for JA / KO / YUE or fallback)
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

    if (this.coreSpeechAvailable && this.kokoroTts !== null) {
      this.lastBackendLabel = 'CoreSpeechKit 麒麟 NPU + Kokoro-82M';
    } else if (this.coreSpeechAvailable) {
      this.lastBackendLabel = 'CoreSpeechKit 系统离线 NPU (中/英)';
    } else if (this.kokoroTts !== null) {
      this.lastBackendLabel = 'Kokoro-82M 端侧 CPU';
    } else {
      this.lastBackendLabel = '仅字幕 / 合成未就绪';
    }
  }

  async synthesize(
    text: string,
    targetLang: LanguageOption,
    speed: number
  ): Promise<SynthesizedPcmAudio | null> {
    const clean: string = text.trim();
    if (clean.length === 0) {
      return null;
    }

    // 1. 中/英优先走鸿蒙系统 CoreSpeechKit NPU，onData 接管 PCM
    if (targetLang.code === 'zh' && this.zhEngine !== null) {
      const pcm: Int16Array | null = await this.synthesizeViaCoreSpeech(this.zhEngine, clean, speed);
      if (pcm !== null && pcm.length > 0) {
        this.lastBackendLabel = 'CoreSpeechKit 麒麟 NPU (中)';
        return { pcm16: pcm, sampleRate: 16000, backend: 'corespeech-npu' };
      }
    }
    if (targetLang.code === 'en') {
      const enOrBilingual: textToSpeech.TextToSpeechEngine | null = this.enEngine ?? this.zhEngine;
      if (enOrBilingual !== null) {
        const pcm: Int16Array | null = await this.synthesizeViaCoreSpeech(enOrBilingual, clean, speed);
        if (pcm !== null && pcm.length > 0) {
          this.lastBackendLabel = this.enEngine !== null
            ? 'CoreSpeechKit 麒麟 NPU (英)'
            : 'CoreSpeechKit 麒麟 NPU (中英双语)';
          return { pcm16: pcm, sampleRate: 16000, backend: 'corespeech-npu' };
        }
      }
    }

    // 2. 非中英（日/韩/粤）或 CoreSpeechKit 不可用时走 Kokoro-82M
    if (this.kokoroTts !== null) {
      try {
        const input: TtsInput = new TtsInput();
        input.text = clean;
        input.sid = this.kokoroSpeakerIdFor(targetLang.code);
        input.speed = speed;
        const out: TtsOutput = await this.kokoroTts.generateAsync(input);
        if (out.samples.length > 0) {
          const pcm16: Int16Array = new Int16Array(out.samples.length);
          for (let i = 0; i < out.samples.length; i++) {
            const clamped: number = Math.max(-1.0, Math.min(1.0, out.samples[i]));
            pcm16[i] = Math.round(clamped * 32767);
          }
          this.lastBackendLabel = 'Kokoro-82M 端侧 CPU';
          return { pcm16: pcm16, sampleRate: out.sampleRate, backend: 'kokoro-cpu' };
        }
      } catch (err) {
        hilog.warn(DOMAIN, TAG, 'Kokoro synthesize failed: %{public}s', JSON.stringify(err));
      }
    }

    return null;
  }

  /**
   * 低延迟流式直出播报：CoreSpeechKit NPU 首个 onData 分片到达即刻推入 AudioRenderer 发声（~50ms TTFA）。
   */
  async streamSynthesizeAndPlay(
    text: string,
    targetLang: LanguageOption,
    speed: number,
    routeCtrl: AudioRouteController,
    allowWithoutHeadphone: boolean,
    onFirstAudioChunk?: () => void
  ): Promise<boolean> {
    const clean: string = text.trim();
    if (clean.length === 0) {
      return false;
    }
    const coreEngine: textToSpeech.TextToSpeechEngine | null =
      targetLang.code === 'zh'
        ? this.zhEngine
        : (targetLang.code === 'en' ? (this.enEngine ?? this.zhEngine) : null);

    if (coreEngine !== null) {
      const session: StreamingAudioSession | null = await routeCtrl.createStreamingPlayback(
        16000,
        speed,
        allowWithoutHeadphone
      );
      if (session === null) {
        return false;
      }
      this.lastBackendLabel = targetLang.code === 'zh'
        ? 'CoreSpeechKit 麒麟 NPU (中)'
        : 'CoreSpeechKit 麒麟 NPU (英)';

      const reqId: string = `sreq${this.reqCounter++}`;
      let gotFirst: boolean = false;
      let synthSettled: boolean = false;

      const synthDone: Promise<boolean> = new Promise<boolean>((resolve: (ok: boolean) => void) => {
        const done = (ok: boolean): void => {
          if (synthSettled) {
            return;
          }
          synthSettled = true;
          session.endInput();
          resolve(ok);
        };

        const listener: textToSpeech.SpeakListener = {
          onStart: (_id: string, _resp: textToSpeech.StartResponse): void => {},
          onComplete: (_id: string, _resp: textToSpeech.CompleteResponse): void => {
            done(gotFirst);
          },
          onStop: (_id: string, _resp: textToSpeech.StopResponse): void => {
            done(gotFirst);
          },
          onError: (_id: string, errCode: number, errMsg: string): void => {
            hilog.warn(DOMAIN, TAG, 'CoreSpeech stream onError %{public}d: %{public}s', errCode, errMsg);
            done(false);
          },
          onData: (_id: string, audioBuf: ArrayBuffer, _resp: textToSpeech.SynthesisResponse): void => {
            if (audioBuf.byteLength > 0) {
              const copy: Uint8Array = new Uint8Array(audioBuf.byteLength);
              copy.set(new Uint8Array(audioBuf));
              if (!gotFirst) {
                gotFirst = true;
                if (onFirstAudioChunk !== undefined) {
                  onFirstAudioChunk();
                }
              }
              session.pushPcmBytes(copy);
            }
          },
        };

        try {
          coreEngine.setListener(listener);
          const speakParams: textToSpeech.SpeakParams = {
            requestId: reqId,
            extraParams: {
              'speed': Math.max(0.5, Math.min(2.0, speed)),
              'volume': 1,
              'pitch': 1,
              'playType': 0,
              'audioType': 'pcm',
            },
          };
          coreEngine.speak(clean, speakParams);
        } catch (err) {
          hilog.warn(DOMAIN, TAG, 'CoreSpeech stream speak exception: %{public}s', JSON.stringify(err));
          done(false);
        }

        setTimeout(() => {
          if (!synthSettled) {
            done(gotFirst);
          }
        }, 6000);
      });

      const okSynth: boolean = await synthDone;
      const okPlay: boolean = await session.waitAndRelease();
      return okSynth && okPlay;
    }

    // 回退 Kokoro-82M 多语种合成
    const audioOut: SynthesizedPcmAudio | null = await this.synthesize(clean, targetLang, speed);
    if (audioOut === null) {
      return false;
    }
    if (onFirstAudioChunk !== undefined) {
      onFirstAudioChunk();
    }
    return routeCtrl.playPcm16ToHeadphone(audioOut.pcm16, audioOut.sampleRate, speed, allowWithoutHeadphone);
  }

  private async synthesizeViaCoreSpeech(
    engine: textToSpeech.TextToSpeechEngine,
    text: string,
    speed: number
  ): Promise<Int16Array | null> {
    const reqId: string = `req${this.reqCounter++}`;
    const chunks: OrderedPcmChunk[] = [];
    let seqFallback: number = 0;

    return new Promise<Int16Array | null>((resolve: (val: Int16Array | null) => void) => {
      let settled: boolean = false;
      const finish = (ok: boolean): void => {
        if (settled) {
          return;
        }
        settled = true;
        if (!ok || chunks.length === 0) {
          resolve(null);
          return;
        }
        chunks.sort((a: OrderedPcmChunk, b: OrderedPcmChunk): number => a.seq - b.seq);
        let totalBytes: number = 0;
        for (let i = 0; i < chunks.length; i++) {
          totalBytes += chunks[i].bytes.byteLength;
        }
        const merged: Uint8Array = new Uint8Array(totalBytes);
        let offset: number = 0;
        for (let i = 0; i < chunks.length; i++) {
          merged.set(chunks[i].bytes, offset);
          offset += chunks[i].bytes.byteLength;
        }
        const sampleCount: number = Math.floor(merged.byteLength / 2);
        const pcm16: Int16Array = new Int16Array(sampleCount);
        const view: DataView = new DataView(merged.buffer, merged.byteOffset, merged.byteLength);
        for (let i = 0; i < sampleCount; i++) {
          pcm16[i] = view.getInt16(i * 2, true);
        }
        resolve(pcm16);
      };

      const listener: textToSpeech.SpeakListener = {
        onStart: (_id: string, _resp: textToSpeech.StartResponse): void => {},
        onComplete: (_id: string, _resp: textToSpeech.CompleteResponse): void => {
          finish(true);
        },
        onStop: (_id: string, _resp: textToSpeech.StopResponse): void => {
          finish(chunks.length > 0);
        },
        onError: (_id: string, errCode: number, errMsg: string): void => {
          hilog.warn(DOMAIN, TAG, 'CoreSpeech onError %{public}d: %{public}s', errCode, errMsg);
          finish(false);
        },
        onData: (_id: string, audioBuf: ArrayBuffer, resp: textToSpeech.SynthesisResponse): void => {
          if (audioBuf.byteLength > 0) {
            const copy: Uint8Array = new Uint8Array(audioBuf.byteLength);
            copy.set(new Uint8Array(audioBuf));
            const seq: number = resp.sequence !== undefined ? resp.sequence : seqFallback++;
            chunks.push({ seq: seq, bytes: copy });
          }
        },
      };

      try {
        engine.setListener(listener);
        const speakParams: textToSpeech.SpeakParams = {
          requestId: reqId,
          extraParams: {
            'speed': Math.max(0.5, Math.min(2.0, speed)),
            'volume': 1,
            'pitch': 1,
            'playType': 0, // 0 = 仅合成返回 PCM 流，不走系统播放器
            'audioType': 'pcm',
          },
        };
        engine.speak(text, speakParams);
      } catch (err) {
        hilog.warn(DOMAIN, TAG, 'CoreSpeech speak exception: %{public}s', JSON.stringify(err));
        finish(false);
      }

      // 安全超时防挂起
      setTimeout(() => {
        if (!settled) {
          finish(chunks.length > 0);
        }
      }, 6000);
    });
  }

  private kokoroSpeakerIdFor(langCode: string): number {
    if (langCode === 'ja') {
      return 37;
    }
    if (langCode === 'zh') {
      return 45;
    }
    return 0;
  }

  release(): void {
    try {
      this.zhEngine?.shutdown();
    } catch (_e) {
      // ignore
    }
    try {
      this.enEngine?.shutdown();
    } catch (_e) {
      // ignore
    }
    this.zhEngine = null;
    this.enEngine = null;
    this.kokoroTts = null;
    this.coreSpeechAvailable = false;
  }
}
