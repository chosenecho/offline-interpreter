import { audio } from '@kit.AudioKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { AudioRouteInfo } from '../model/InterpreterModels';

const DOMAIN: number = 0x3201;
const TAG: string = 'AudioRouteCtrl';

export type PcmFrameCallback = (samples: Float32Array) => void;

/**
 * 极简鸿蒙音频采集与流式播报控制器（v2.0）：
 * - 录音：使用官方语音识别源 SOURCE_TYPE_VOICE_RECOGNITION + 仅强制锁定手机内置麦克风（防蓝牙 HFP 窄带劣化）；
 * - 播报：单一流式 AudioRenderer（STREAM_USAGE_MUSIC），输出设备路由完全交由鸿蒙系统自动调度。
 */
export class AudioRouteController {
  private audioManager: audio.AudioManager;
  private routingManager: audio.AudioRoutingManager;
  private deviceEnhanceManager: audio.AudioDeviceEnhanceManager | null = null;

  private capturer: audio.AudioCapturer | null = null;
  private isCapturing: boolean = false;
  private activeRenderer: audio.AudioRenderer | null = null;
  private playbackAborted: boolean = false;

  constructor() {
    this.audioManager = audio.getAudioManager();
    this.routingManager = this.audioManager.getRoutingManager();
    try {
      if (canIUse('SystemCapability.Multimedia.Audio.DeviceEnhance')) {
        this.deviceEnhanceManager = this.audioManager.getDeviceEnhanceManager();
      }
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'AudioDeviceEnhanceManager unavailable: %{public}s', JSON.stringify(err));
      this.deviceEnhanceManager = null;
    }
  }

  getRouteInfo(): AudioRouteInfo {
    const mic: audio.AudioDeviceDescriptor | null = this.findBuiltInMicDescriptor();
    return {
      builtInMicName: mic !== null ? (mic.name || '内置麦克风') : null,
      isBuiltInMicAvailable: mic !== null,
      isMicLocked: this.deviceEnhanceManager !== null && mic !== null,
    };
  }

  private findBuiltInMicDescriptor(): audio.AudioDeviceDescriptor | null {
    try {
      const inputs: audio.AudioDeviceDescriptors =
        this.routingManager.getDevicesSync(audio.DeviceFlag.INPUT_DEVICES_FLAG);
      for (let i = 0; i < inputs.length; i++) {
        if (inputs[i].deviceType === audio.DeviceType.MIC) {
          return inputs[i];
        }
      }
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'findBuiltInMicDescriptor failed: %{public}s', JSON.stringify(err));
    }
    return null;
  }

  async startCapture(onFrame: PcmFrameCallback): Promise<boolean> {
    if (this.isCapturing) {
      return true;
    }
    const streamInfo: audio.AudioStreamInfo = {
      samplingRate: audio.AudioSamplingRate.SAMPLE_RATE_16000,
      channels: audio.AudioChannel.CHANNEL_1,
      sampleFormat: audio.AudioSampleFormat.SAMPLE_FORMAT_S16LE,
      encodingType: audio.AudioEncodingType.ENCODING_TYPE_RAW,
    };
    const capturerInfo: audio.AudioCapturerInfo = {
      source: audio.SourceType.SOURCE_TYPE_VOICE_RECOGNITION,
      capturerFlags: 0,
    };
    const options: audio.AudioCapturerOptions = {
      streamInfo: streamInfo,
      capturerInfo: capturerInfo,
    };

    try {
      const cap: audio.AudioCapturer = await audio.createAudioCapturer(options);
      this.capturer = cap;

      // 仅锁定输入为手机内置麦克风，防止系统拉起蓝牙 HFP 窄带通话链路
      const micDesc: audio.AudioDeviceDescriptor | null = this.findBuiltInMicDescriptor();
      if (this.deviceEnhanceManager !== null && micDesc !== null) {
        try {
          await this.deviceEnhanceManager.selectInputDeviceForAudioCapturer(cap, micDesc);
          hilog.info(DOMAIN, TAG, 'Locked capture input to built-in MIC: %{public}s', micDesc.name);
        } catch (lockErr) {
          hilog.warn(DOMAIN, TAG, 'selectInputDeviceForAudioCapturer fallback: %{public}s', JSON.stringify(lockErr));
        }
      }

      cap.on('readData', (buffer: ArrayBuffer) => {
        if (!this.isCapturing || buffer.byteLength < 2) {
          return;
        }
        const int16: Int16Array = new Int16Array(buffer);
        const f32: Float32Array = new Float32Array(int16.length);
        for (let i = 0; i < int16.length; i++) {
          f32[i] = int16[i] / 32768.0;
        }
        onFrame(f32);
      });

      this.isCapturing = true;
      await cap.start();
      return true;
    } catch (err) {
      hilog.error(DOMAIN, TAG, 'startCapture failed: %{public}s', JSON.stringify(err));
      this.isCapturing = false;
      this.capturer = null;
      return false;
    }
  }

  async stopCapture(): Promise<void> {
    this.isCapturing = false;
    const cap: audio.AudioCapturer | null = this.capturer;
    this.capturer = null;
    if (cap === null) {
      return;
    }
    try {
      cap.off('readData');
      await cap.stop();
      await cap.release();
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'stopCapture cleanup error: %{public}s', JSON.stringify(err));
    }
  }

  /**
   * 录制固定时长音频（用于 7 秒中英双语本人声纹录入），全程内存流转零落盘。
   */
  async recordClip(
    durationMs: number,
    onProgress: (progress: number, rms: number) => void
  ): Promise<Float32Array> {
    const targetSamples: number = Math.floor((16000 * durationMs) / 1000);
    const collected: Float32Array = new Float32Array(targetSamples);
    let offset: number = 0;

    return new Promise<Float32Array>(async (resolve: (val: Float32Array) => void) => {
      let finished: boolean = false;
      const finish = async (): Promise<void> => {
        if (finished) {
          return;
        }
        finished = true;
        await this.stopCapture();
        resolve(collected.subarray(0, offset));
      };

      const started: boolean = await this.startCapture((frame: Float32Array) => {
        if (finished) {
          return;
        }
        let sumSq: number = 0;
        for (let i = 0; i < frame.length; i++) {
          sumSq += frame[i] * frame[i];
        }
        const rms: number = frame.length > 0 ? Math.sqrt(sumSq / frame.length) : 0;
        const remain: number = targetSamples - offset;
        const copyLen: number = Math.min(remain, frame.length);
        if (copyLen > 0) {
          collected.set(frame.subarray(0, copyLen), offset);
          offset += copyLen;
        }
        onProgress(Math.min(1.0, offset / Math.max(1, targetSamples)), rms);
        if (offset >= targetSamples) {
          finish();
        }
      });

      if (!started) {
        finished = true;
        resolve(new Float32Array(0));
        return;
      }

      setTimeout(() => {
        if (!finished) {
          finish();
        }
      }, durationMs + 600);
    });
  }

  abortPlayback(): void {
    this.playbackAborted = true;
    const rend: audio.AudioRenderer | null = this.activeRenderer;
    if (rend !== null) {
      try {
        rend.stop().catch(() => {});
      } catch (_e) {
        // ignore
      }
    }
  }

  /**
   * 创建单一流式播报会话：遵循系统默认音频路由（星闪/蓝牙 A2DP/有线/扬声器均由鸿蒙系统调度）。
   */
  async createStreamingPlayback(
    sampleRate: number,
    speed: number = 1.0
  ): Promise<StreamingAudioSession | null> {
    this.playbackAborted = false;
    const options: audio.AudioRendererOptions = {
      streamInfo: {
        samplingRate: this.mapSampleRate(sampleRate),
        channels: audio.AudioChannel.CHANNEL_1,
        sampleFormat: audio.AudioSampleFormat.SAMPLE_FORMAT_S16LE,
        encodingType: audio.AudioEncodingType.ENCODING_TYPE_RAW,
      },
      rendererInfo: {
        usage: audio.StreamUsage.STREAM_USAGE_MUSIC,
        rendererFlags: 0,
      },
    };

    try {
      const rend: audio.AudioRenderer = await audio.createAudioRenderer(options);
      this.activeRenderer = rend;
      try {
        rend.setSpeed(Math.max(0.5, Math.min(2.0, speed)));
      } catch (_e) {
        // ignore on devices without renderer speed support
      }
      return new StreamingAudioSession(
        rend,
        (): boolean => this.playbackAborted,
        (): void => {
          if (this.activeRenderer === rend) {
            this.activeRenderer = null;
          }
        }
      );
    } catch (err) {
      hilog.error(DOMAIN, TAG, 'createStreamingPlayback failed: %{public}s', JSON.stringify(err));
      return null;
    }
  }

  private mapSampleRate(sr: number): audio.AudioSamplingRate {
    if (sr >= 44100) {
      return audio.AudioSamplingRate.SAMPLE_RATE_44100;
    }
    if (sr >= 24000) {
      return audio.AudioSamplingRate.SAMPLE_RATE_24000;
    }
    if (sr >= 22050) {
      return audio.AudioSamplingRate.SAMPLE_RATE_22050;
    }
    return audio.AudioSamplingRate.SAMPLE_RATE_16000;
  }
}

export class StreamingAudioSession {
  private rend: audio.AudioRenderer;
  private isAbortedFn: () => boolean;
  private onReleased: () => void;
  private queue: Uint8Array[] = [];
  private headOffset: number = 0;
  private inputEnded: boolean = false;
  private started: boolean = false;
  private released: boolean = false;
  private finishResolve: (() => void) | null = null;
  private finishedPromise: Promise<void>;

  constructor(rend: audio.AudioRenderer, isAbortedFn: () => boolean, onReleased: () => void) {
    this.rend = rend;
    this.isAbortedFn = isAbortedFn;
    this.onReleased = onReleased;
    this.finishedPromise = new Promise<void>((resolve: () => void) => {
      this.finishResolve = resolve;
    });

    this.rend.on('writeData', (buf: ArrayBuffer): audio.AudioDataCallbackResult => {
      if (this.isAbortedFn()) {
        this.markFinished();
        return audio.AudioDataCallbackResult.INVALID;
      }
      const dst: Uint8Array = new Uint8Array(buf);
      let written: number = 0;
      while (written < dst.byteLength && this.queue.length > 0) {
        const head: Uint8Array = this.queue[0];
        const avail: number = head.byteLength - this.headOffset;
        const need: number = dst.byteLength - written;
        const take: number = Math.min(avail, need);
        dst.set(head.subarray(this.headOffset, this.headOffset + take), written);
        written += take;
        this.headOffset += take;
        if (this.headOffset >= head.byteLength) {
          this.queue.shift();
          this.headOffset = 0;
        }
      }
      if (written === 0) {
        if (this.inputEnded) {
          this.markFinished();
          return audio.AudioDataCallbackResult.INVALID;
        }
        dst.fill(0);
        return audio.AudioDataCallbackResult.VALID;
      }
      if (written < dst.byteLength) {
        dst.fill(0, written);
      }
      if (this.inputEnded && this.queue.length === 0) {
        setTimeout(() => {
          this.markFinished();
        }, 50);
      }
      return audio.AudioDataCallbackResult.VALID;
    });
  }

  isAborted(): boolean {
    return this.released || this.isAbortedFn();
  }

  pushPcmBytes(chunk: Uint8Array): void {
    if (this.released || chunk.byteLength === 0) {
      return;
    }
    this.queue.push(chunk);
    if (!this.started) {
      this.started = true;
      this.rend.start().catch(() => {
        this.markFinished();
      });
    }
  }

  endInput(): void {
    this.inputEnded = true;
    if (!this.started) {
      this.markFinished();
    }
  }

  private markFinished(): void {
    if (this.finishResolve !== null) {
      const r: () => void = this.finishResolve;
      this.finishResolve = null;
      r();
    }
  }

  async waitAndRelease(): Promise<boolean> {
    await this.finishedPromise;
    await this.release();
    return !this.isAbortedFn();
  }

  async release(): Promise<void> {
    if (this.released) {
      return;
    }
    this.released = true;
    this.markFinished();
    try {
      this.rend.off('writeData');
      if (this.started) {
        await this.rend.stop();
      }
      await this.rend.release();
    } catch (_e) {
      // ignore
    }
    this.onReleased();
  }
}
