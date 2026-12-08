import { audio } from '@kit.AudioKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { AudioRouteInfo } from '../model/InterpreterModels';

const DOMAIN: number = 0x3201;
const TAG: string = 'AudioRouteCtrl';

export type RouteChangeListener = (info: AudioRouteInfo) => void;
export type PcmFrameCallback = (samples: Float32Array) => void;

/**
 * 强制音频路由锁死控制器（HarmonyOS 26.0.0+ AudioDeviceEnhanceManager）：
 * - 录音：SOURCE_TYPE_MIC + 单流硬锁 DeviceType.MIC（手机内置麦），杜绝拉起蓝牙 HFP 窄带；
 * - 播报：STREAM_USAGE_MUSIC + 单流硬锁 DeviceType.BLUETOOTH_A2DP（或有线/USB 耳机），
 *   耳机热拔出瞬断静音切「仅字幕模式」，彻底杜绝公放社死。
 */
export class AudioRouteController {
  private audioManager: audio.AudioManager;
  private routingManager: audio.AudioRoutingManager;
  private deviceEnhanceManager: audio.AudioDeviceEnhanceManager | null = null;
  private listeners: RouteChangeListener[] = [];

  private currentRoute: AudioRouteInfo = {
    builtInMicName: null,
    headphoneName: null,
    headphoneTypeLabel: null,
    isHeadphoneConnected: false,
    isBuiltInMicAvailable: false,
    isSingleStreamLocked: false,
  };

  private capturer: audio.AudioCapturer | null = null;
  private isCapturing: boolean = false;
  private renderer: audio.AudioRenderer | null = null;
  private playbackAborted: boolean = false;
  private monitoring: boolean = false;
  private abortOnHeadphoneDisconnect: boolean = true;

  constructor() {
    this.audioManager = audio.getAudioManager();
    this.routingManager = this.audioManager.getRoutingManager();
    try {
      this.routingManager.declareDeviceTypesCompatibility([
        audio.DeviceType.NEARLINK,
        audio.DeviceType.HEARING_AID,
      ]);
    } catch (_e) {
      // ignore on devices below API 26
    }
    try {
      if (canIUse('SystemCapability.Multimedia.Audio.DeviceEnhance')) {
        this.deviceEnhanceManager = this.audioManager.getDeviceEnhanceManager();
      }
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'AudioDeviceEnhanceManager unavailable: %{public}s', JSON.stringify(err));
      this.deviceEnhanceManager = null;
    }
    this.refreshDevices();
  }

  setAbortOnHeadphoneDisconnect(enabled: boolean): void {
    this.abortOnHeadphoneDisconnect = enabled;
  }

  getRouteInfo(): AudioRouteInfo {
    return this.currentRoute;
  }

  addListener(cb: RouteChangeListener): void {
    this.listeners.push(cb);
    cb(this.currentRoute);
  }

  removeListener(cb: RouteChangeListener): void {
    const idx: number = this.listeners.indexOf(cb);
    if (idx >= 0) {
      this.listeners.splice(idx, 1);
    }
  }

  startMonitoring(): void {
    if (this.monitoring) {
      return;
    }
    this.monitoring = true;
    try {
      this.routingManager.on('deviceChange', audio.DeviceFlag.ALL_DEVICES_FLAG, () => {
        const wasConnected: boolean = this.currentRoute.isHeadphoneConnected;
        this.refreshDevices();
        if (wasConnected && !this.currentRoute.isHeadphoneConnected && this.abortOnHeadphoneDisconnect) {
          hilog.warn(DOMAIN, TAG, 'Headphone disconnected -> aborting playback immediately to prevent speaker leak');
          this.abortPlayback();
        }
      });
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'deviceChange listener failed: %{public}s', JSON.stringify(err));
    }
    this.refreshDevices();
  }

  stopMonitoring(): void {
    if (!this.monitoring) {
      return;
    }
    this.monitoring = false;
    try {
      this.routingManager.off('deviceChange');
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'off deviceChange error: %{public}s', JSON.stringify(err));
    }
  }

  refreshDevices(): AudioRouteInfo {
    let builtInMic: audio.AudioDeviceDescriptor | null = null;
    let headphone: audio.AudioDeviceDescriptor | null = null;
    let headphoneTypeLabel: string | null = null;

    try {
      const inputs: audio.AudioDeviceDescriptors = this.routingManager.getDevicesSync(audio.DeviceFlag.INPUT_DEVICES_FLAG);
      for (let i = 0; i < inputs.length; i++) {
        const d: audio.AudioDeviceDescriptor = inputs[i];
        if (d.deviceType === audio.DeviceType.MIC) {
          builtInMic = d;
          break;
        }
      }
      if (builtInMic === null && inputs.length > 0) {
        builtInMic = inputs[0];
      }

      const outputs: audio.AudioDeviceDescriptors = this.routingManager.getDevicesSync(audio.DeviceFlag.OUTPUT_DEVICES_FLAG);
      for (let i = 0; i < outputs.length; i++) {
        const d: audio.AudioDeviceDescriptor = outputs[i];
        if (d.deviceType === audio.DeviceType.NEARLINK) {
          headphone = d;
          headphoneTypeLabel = '星闪耳机';
          break;
        } else if (d.deviceType === audio.DeviceType.BLUETOOTH_A2DP) {
          headphone = d;
          headphoneTypeLabel = '蓝牙耳机';
          break;
        } else if (
          d.deviceType === audio.DeviceType.WIRED_HEADSET ||
          d.deviceType === audio.DeviceType.WIRED_HEADPHONES ||
          d.deviceType === audio.DeviceType.USB_HEADSET ||
          d.deviceType === audio.DeviceType.HEARING_AID
        ) {
          headphone = d;
          headphoneTypeLabel = '有线/USB 耳机';
        }
      }
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'getDevicesSync failed: %{public}s', JSON.stringify(err));
    }

    const updated: AudioRouteInfo = {
      builtInMicName: builtInMic !== null ? (builtInMic.name || '内置麦克风') : null,
      headphoneName: headphone !== null ? (headphone.name || headphoneTypeLabel || '蓝牙耳机') : null,
      headphoneTypeLabel: headphoneTypeLabel,
      isHeadphoneConnected: headphone !== null,
      isBuiltInMicAvailable: builtInMic !== null,
      isSingleStreamLocked: this.deviceEnhanceManager !== null,
    };
    this.currentRoute = updated;
    for (let i = 0; i < this.listeners.length; i++) {
      this.listeners[i](updated);
    }
    return updated;
  }

  private findBuiltInMicDescriptor(): audio.AudioDeviceDescriptor | null {
    try {
      const inputs: audio.AudioDeviceDescriptors = this.routingManager.getDevicesSync(audio.DeviceFlag.INPUT_DEVICES_FLAG);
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

  private findHeadphoneDescriptor(): audio.AudioDeviceDescriptor | null {
    try {
      const outputs: audio.AudioDeviceDescriptors = this.routingManager.getDevicesSync(audio.DeviceFlag.OUTPUT_DEVICES_FLAG);
      for (let i = 0; i < outputs.length; i++) {
        if (outputs[i].deviceType === audio.DeviceType.NEARLINK ||
          outputs[i].deviceType === audio.DeviceType.BLUETOOTH_A2DP) {
          return outputs[i];
        }
      }
      for (let i = 0; i < outputs.length; i++) {
        const dt: audio.DeviceType = outputs[i].deviceType;
        if (dt === audio.DeviceType.WIRED_HEADSET ||
          dt === audio.DeviceType.WIRED_HEADPHONES ||
          dt === audio.DeviceType.USB_HEADSET ||
          dt === audio.DeviceType.HEARING_AID) {
          return outputs[i];
        }
      }
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'findHeadphoneDescriptor failed: %{public}s', JSON.stringify(err));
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
      source: audio.SourceType.SOURCE_TYPE_MIC,
      capturerFlags: 0,
    };
    const options: audio.AudioCapturerOptions = {
      streamInfo: streamInfo,
      capturerInfo: capturerInfo,
    };

    try {
      const cap: audio.AudioCapturer = await audio.createAudioCapturer(options);
      this.capturer = cap;

      // HarmonyOS 26.0.0 单流硬锁手机内置麦克风
      const micDesc: audio.AudioDeviceDescriptor | null = this.findBuiltInMicDescriptor();
      if (this.deviceEnhanceManager !== null && micDesc !== null) {
        try {
          await this.deviceEnhanceManager.selectInputDeviceForAudioCapturer(cap, micDesc);
          hilog.info(DOMAIN, TAG, 'Locked AudioCapturer input to built-in MIC: %{public}s', micDesc.name);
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
   * 录制固定时长（用于 5 秒本人声纹注册），全程内存处理零落盘。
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
        const prog: number = Math.min(1.0, offset / Math.max(1, targetSamples));
        onProgress(prog, rms);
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
    const rend: audio.AudioRenderer | null = this.renderer;
    if (rend !== null) {
      try {
        rend.stop().catch(() => {});
      } catch (_e) {
        // ignore
      }
    }
  }

  /**
   * 仅在耳机连接状态下通过 STREAM_USAGE_MUSIC + A2DP 通道播报 PCM16 音频。
   * 未连接耳机时立即返回 false（绝不走扬声器公放）。
   */
  async playPcm16ToHeadphone(
    pcm16: Int16Array,
    sampleRate: number,
    speed: number = 1.0,
    allowWithoutHeadphone: boolean = false
  ): Promise<boolean> {
    if (pcm16.length === 0) {
      return false;
    }
    this.refreshDevices();
    if (!allowWithoutHeadphone && !this.currentRoute.isHeadphoneConnected) {
      hilog.info(DOMAIN, TAG, 'No headphone connected -> skipping audio playback');
      return false;
    }

    this.playbackAborted = false;
    const mappedRate: audio.AudioSamplingRate = this.mapSampleRate(sampleRate);
    const streamInfo: audio.AudioStreamInfo = {
      samplingRate: mappedRate,
      channels: audio.AudioChannel.CHANNEL_1,
      sampleFormat: audio.AudioSampleFormat.SAMPLE_FORMAT_S16LE,
      encodingType: audio.AudioEncodingType.ENCODING_TYPE_RAW,
    };
    const rendererInfo: audio.AudioRendererInfo = {
      usage: audio.StreamUsage.STREAM_USAGE_MUSIC,
      rendererFlags: 0,
    };
    const options: audio.AudioRendererOptions = {
      streamInfo: streamInfo,
      rendererInfo: rendererInfo,
    };

    let rend: audio.AudioRenderer | null = null;
    try {
      rend = await audio.createAudioRenderer(options);
      this.renderer = rend;

      // HarmonyOS 26.0.0 单流硬锁蓝牙 A2DP 耳机
      const hpDesc: audio.AudioDeviceDescriptor | null = this.findHeadphoneDescriptor();
      if (this.deviceEnhanceManager !== null && hpDesc !== null) {
        try {
          await this.deviceEnhanceManager.selectOutputDeviceForAudioRenderer(rend, hpDesc);
        } catch (lockErr) {
          hilog.warn(DOMAIN, TAG, 'selectOutputDeviceForAudioRenderer fallback: %{public}s', JSON.stringify(lockErr));
        }
      }

      const clampedSpeed: number = Math.max(0.5, Math.min(2.0, speed));
      try {
        rend.setSpeed(clampedSpeed);
      } catch (_e) {
        // ignore if unsupported on emulator
      }

      const byteBuffer: Uint8Array = new Uint8Array(pcm16.buffer, pcm16.byteOffset, pcm16.byteLength);
      let cursor: number = 0;

      await new Promise<void>(async (resolve: () => void) => {
        let done: boolean = false;
        const finish = (): void => {
          if (!done) {
            done = true;
            resolve();
          }
        };

        if (rend === null) {
          finish();
          return;
        }

        rend.on('writeData', (buf: ArrayBuffer): audio.AudioDataCallbackResult => {
          if (this.playbackAborted || (!allowWithoutHeadphone && !this.currentRoute.isHeadphoneConnected)) {
            finish();
            return audio.AudioDataCallbackResult.INVALID;
          }
          const remain: number = byteBuffer.byteLength - cursor;
          if (remain <= 0) {
            finish();
            return audio.AudioDataCallbackResult.INVALID;
          }
          const dst: Uint8Array = new Uint8Array(buf);
          const toCopy: number = Math.min(dst.byteLength, remain);
          dst.set(byteBuffer.subarray(cursor, cursor + toCopy), 0);
          if (toCopy < dst.byteLength) {
            dst.fill(0, toCopy);
          }
          cursor += toCopy;
          if (cursor >= byteBuffer.byteLength) {
            setTimeout(() => {
              finish();
            }, 60);
          }
          return audio.AudioDataCallbackResult.VALID;
        });

        try {
          await rend.start();
        } catch (startErr) {
          hilog.warn(DOMAIN, TAG, 'AudioRenderer start error: %{public}s', JSON.stringify(startErr));
          finish();
        }
      });

      return !this.playbackAborted;
    } catch (err) {
      hilog.error(DOMAIN, TAG, 'playPcm16ToHeadphone failed: %{public}s', JSON.stringify(err));
      return false;
    } finally {
      if (rend !== null) {
        try {
          rend.off('writeData');
          await rend.stop();
          await rend.release();
        } catch (_e) {
          // ignore
        }
      }
      if (this.renderer === rend) {
        this.renderer = null;
      }
    }
  }

  /**
   * 创建边收边播的流式 AudioRenderer 会话（CoreSpeechKit onData 首个分片到达即发声，零整句缓冲）
   */
  async createStreamingPlayback(
    sampleRate: number,
    speed: number = 1.0,
    allowWithoutHeadphone: boolean = false
  ): Promise<StreamingAudioSession | null> {
    this.refreshDevices();
    if (!allowWithoutHeadphone && !this.currentRoute.isHeadphoneConnected) {
      return null;
    }
    this.playbackAborted = false;
    const mappedRate: audio.AudioSamplingRate = this.mapSampleRate(sampleRate);
    const streamInfo: audio.AudioStreamInfo = {
      samplingRate: mappedRate,
      channels: audio.AudioChannel.CHANNEL_1,
      sampleFormat: audio.AudioSampleFormat.SAMPLE_FORMAT_S16LE,
      encodingType: audio.AudioEncodingType.ENCODING_TYPE_RAW,
    };
    const rendererInfo: audio.AudioRendererInfo = {
      usage: audio.StreamUsage.STREAM_USAGE_MUSIC,
      rendererFlags: 0,
    };
    const options: audio.AudioRendererOptions = {
      streamInfo: streamInfo,
      rendererInfo: rendererInfo,
    };

    try {
      const rend: audio.AudioRenderer = await audio.createAudioRenderer(options);
      this.renderer = rend;
      const hpDesc: audio.AudioDeviceDescriptor | null = this.findHeadphoneDescriptor();
      if (this.deviceEnhanceManager !== null && hpDesc !== null) {
        try {
          await this.deviceEnhanceManager.selectOutputDeviceForAudioRenderer(rend, hpDesc);
        } catch (lockErr) {
          hilog.warn(DOMAIN, TAG, 'stream selectOutputDevice fallback: %{public}s', JSON.stringify(lockErr));
        }
      }
      const clampedSpeed: number = Math.max(0.5, Math.min(2.0, speed));
      try {
        rend.setSpeed(clampedSpeed);
      } catch (_e) {
        // ignore if unsupported
      }
      return new StreamingAudioSession(
        rend,
        () => this.playbackAborted || (!allowWithoutHeadphone && !this.currentRoute.isHeadphoneConnected),
        () => {
          if (this.renderer === rend) {
            this.renderer = null;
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
