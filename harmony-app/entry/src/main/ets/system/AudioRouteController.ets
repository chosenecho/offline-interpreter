import { audio } from '@kit.AudioKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { AudioRouteInfo } from '../model/InterpreterModels';

const DOMAIN: number = 0x3201;
const TAG: string = 'AudioRouteCtrl';

export type PcmFrameCallback = (samples: Float32Array) => void;

/** A signal belongs to exactly one operation. Starting another never clears it. */
class Cancellation {
  cancelled: boolean = false;
  readonly ended: Promise<void>;
  private resolveEnd: (() => void) | null = null;

  constructor() {
    this.ended = new Promise<void>((resolve: () => void) => { this.resolveEnd = resolve; });
  }

  cancel(): void {
    this.cancelled = true;
    if (this.resolveEnd !== null) {
      this.resolveEnd();
      this.resolveEnd = null;
    }
  }
}

class CaptureLease extends Cancellation {
  readonly clip: boolean;
  opening: Promise<boolean> = Promise.resolve(false);
  capturer: audio.AudioCapturer | null = null;

  constructor(clip: boolean) {
    super();
    this.clip = clip;
  }
}

class PlaybackLease extends Cancellation {
  readonly manual: boolean;

  constructor(manual: boolean) {
    super();
    this.manual = manual;
  }

  session: StreamingAudioSession | null = null;
}

/**
 * 极简鸿蒙音频采集与流式播报控制器（v2.0）：
 * - 录音：使用官方语音识别源 SOURCE_TYPE_VOICE_RECOGNITION + 仅强制锁定手机内置麦克风（防蓝牙 HFP 窄带劣化）；
 * - 播报：单一流式 AudioRenderer（STREAM_USAGE_MUSIC），输出设备路由完全交由鸿蒙系统自动调度。
 */
export class AudioRouteController {
  private audioManager: audio.AudioManager;
  private routingManager: audio.AudioRoutingManager;
  private deviceEnhanceManager: audio.AudioDeviceEnhanceManager | null = null;

  private capture: CaptureLease | null = null;
  private captureClosing: Promise<void> = Promise.resolve();
  private unreleasedCapture: audio.AudioCapturer | null = null;
  private unreleasedMayBeRunning: boolean = false;
  private playback: PlaybackLease | null = null;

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

  startCapture(onFrame: PcmFrameCallback): Promise<boolean> {
    const lease: CaptureLease | null = this.requestCapture(onFrame, false);
    return lease === null ? Promise.resolve(false) : lease.opening;
  }

  cancelPendingCapture(): void {
    const lease: CaptureLease | null = this.capture;
    if (lease !== null && !lease.clip && lease.capturer === null) {
      // Revoke before the session-command queue can reach Stop. The opening task
      // remains responsible for releasing a late OS handle, never for starting it.
      lease.cancel();
    }
  }

  private requestCapture(onFrame: PcmFrameCallback, clip: boolean): CaptureLease | null {
    if (this.capture !== null) {
      // Two starts of the interpreter join one operation; the voiceprint recorder
      // cannot borrow/release its stream (and vice versa).
      return !clip && !this.capture.clip ? this.capture : null;
    }
    const lease: CaptureLease = new CaptureLease(clip);
    this.capture = lease; // Reserve before the first await, even while the preceding mic is closing.
    lease.opening = this.openCapture(lease, onFrame, this.captureClosing);
    return lease;
  }

  private async openCapture(lease: CaptureLease, onFrame: PcmFrameCallback, preceding: Promise<void>): Promise<boolean> {
    await preceding;
    if (lease.cancelled) {
      if (this.capture === lease) {
        this.capture = null;
      }
      return false;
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

    let acquired: audio.AudioCapturer | null = null;
    let mayHaveStarted: boolean = false;
    try {
      if (this.unreleasedCapture !== null) {
        // Never open a second mic if the OS has not acknowledged releasing the first.
        await this.disposeCapturer(this.unreleasedCapture, this.unreleasedMayBeRunning);
        if (this.unreleasedCapture !== null || lease.cancelled) {
          return false;
        }
      }
      const cap: audio.AudioCapturer = await audio.createAudioCapturer(options);
      acquired = cap;
      if (lease.cancelled) {
        return false;
      }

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

      if (lease.cancelled) {
        return false;
      }
      cap.on('readData', (buffer: ArrayBuffer) => {
        if (lease.cancelled || this.capture !== lease || lease.capturer !== cap || buffer.byteLength < 2) {
          return;
        }
        const int16: Int16Array = new Int16Array(buffer);
        const f32: Float32Array = new Float32Array(int16.length);
        for (let i = 0; i < int16.length; i++) {
          f32[i] = int16[i] / 32768.0;
        }
        onFrame(f32);
      });

      mayHaveStarted = true;
      await cap.start();
      if (lease.cancelled) {
        return false;
      }
      lease.capturer = cap;
      acquired = null;
      return true;
    } catch (err) {
      hilog.error(DOMAIN, TAG, 'startCapture failed: %{public}s', JSON.stringify(err));
      return false;
    } finally {
      if (acquired !== null) {
        await this.disposeCapturer(acquired, mayHaveStarted);
      }
      if (lease.capturer === null && this.capture === lease) {
        this.capture = null;
        lease.cancel();
      }
    }
  }

  stopCapture(): Promise<void> {
    if (this.capture !== null) {
      return this.stopLease(this.capture);
    }
    // A failed native stop/release may outlive the logical lease. Stop and
    // teardown retry it even if no one ever starts the microphone again.
    return this.queueCleanup(async (): Promise<void> => {
      if (this.unreleasedCapture !== null) {
        await this.disposeCapturer(this.unreleasedCapture, this.unreleasedMayBeRunning);
      }
      this.assertMicrophoneStopped();
    });
  }

  private queueCleanup(job: () => Promise<void>): Promise<void> {
    const result: Promise<void> = this.captureClosing.then(job);
    // Surface failure to the caller, but keep the serialization fence reusable
    // for a later stop/retry. Rejection is never interpreted as "mic stopped".
    this.captureClosing = result.catch((): void => {});
    return result;
  }

  private assertMicrophoneStopped(): void {
    if (this.unreleasedMayBeRunning) {
      throw new Error('系统未能停用麦克风，请重试停止收音');
    }
  }

  private stopLease(lease: CaptureLease | null): Promise<void> {
    if (lease === null || this.capture !== lease) {
      return this.captureClosing;
    }
    this.capture = null;
    lease.cancel(); // Old callbacks are blocked before even converting their PCM.
    return this.queueCleanup((): Promise<void> => this.closeCapture(lease));
  }

  private async closeCapture(lease: CaptureLease): Promise<void> {
    // An opening that was cancelled owns disposal of its local handle.
    await lease.opening;
    const cap: audio.AudioCapturer | null = lease.capturer;
    if (cap !== null) {
      lease.capturer = null;
      await this.disposeCapturer(cap, true);
    }
    this.assertMicrophoneStopped();
  }

  private async disposeCapturer(cap: audio.AudioCapturer, mayHaveStarted: boolean): Promise<void> {
    try { cap.off('readData'); } catch (_err) { /* may not have been registered */ }
    let mayBeRunning: boolean = mayHaveStarted;
    if (mayHaveStarted) {
      try {
        await cap.stop();
        mayBeRunning = false;
      } catch (err) {
        hilog.warn(DOMAIN, TAG, 'stop capturer: %{public}s', JSON.stringify(err));
      }
    }
    try {
      await cap.release();
      if (this.unreleasedCapture === cap) {
        this.unreleasedCapture = null;
        this.unreleasedMayBeRunning = false;
      }
    } catch (err) {
      this.unreleasedCapture = cap;
      this.unreleasedMayBeRunning = mayBeRunning;
      hilog.error(DOMAIN, TAG, 'release capturer: %{public}s', JSON.stringify(err));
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
    let complete: (() => void) | null = null;
    const samplesReady: Promise<void> = new Promise<void>((resolve: () => void) => { complete = resolve; });
    const lease: CaptureLease | null = this.requestCapture((frame: Float32Array): void => {
      let sumSq: number = 0;
      for (let i = 0; i < frame.length; i++) {
        sumSq += frame[i] * frame[i];
      }
      const remain: number = targetSamples - offset;
      const copyLen: number = Math.min(remain, frame.length);
      if (copyLen > 0) {
        collected.set(frame.subarray(0, copyLen), offset);
        offset += copyLen;
      }
      onProgress(Math.min(1.0, offset / Math.max(1, targetSamples)),
        frame.length > 0 ? Math.sqrt(sumSq / frame.length) : 0);
      if (offset >= targetSamples && complete !== null) {
        complete();
      }
    }, true);
    if (lease === null || !(await lease.opening)) {
      return new Float32Array(0);
    }
    let timerId: number = -1;
    try {
      const timeout: Promise<void> = new Promise<void>((resolve: () => void) => {
        timerId = setTimeout(resolve, durationMs + 600);
      });
      await Promise.race<void>([samplesReady, lease.ended, timeout]);
      return lease.cancelled ? new Float32Array(0) : collected.subarray(0, offset);
    } finally {
      clearTimeout(timerId);
      await this.stopLease(lease);
    }
  }

  abortPlayback(): void {
    const owner: PlaybackLease | null = this.playback;
    if (owner === null) {
      return;
    }
    this.playback = null;
    owner.cancel(); // Also settles renderer creation / a pending native generation.
    if (owner.session !== null) {
      void owner.session.release();
    }
  }

  /** One media output. A superseded allocation is released without starting it. */
  createStreamingPlayback(sampleRate: number, speed: number = 1.0, manual: boolean = false): Promise<StreamingAudioSession | null> {
    if (!manual && this.playback !== null && this.playback.manual) {
      return Promise.resolve(null); // Do not cut off a voice preview or user-triggered replay.
    }
    this.abortPlayback();
    const owner: PlaybackLease = new PlaybackLease(manual);
    this.playback = owner;
    const opening: Promise<StreamingAudioSession | null> = this.openRenderer(owner, sampleRate, speed);
    const cancelled: Promise<StreamingAudioSession | null> = owner.ended.then((): null => null);
    return Promise.race<StreamingAudioSession | null>([opening, cancelled]);
  }

  private async openRenderer(owner: PlaybackLease, sampleRate: number, speed: number): Promise<StreamingAudioSession | null> {
    const options: audio.AudioRendererOptions = {
      streamInfo: {
        samplingRate: this.mapSampleRate(sampleRate),
        channels: audio.AudioChannel.CHANNEL_1,
        sampleFormat: audio.AudioSampleFormat.SAMPLE_FORMAT_S16LE,
        encodingType: audio.AudioEncodingType.ENCODING_TYPE_RAW,
      },
      rendererInfo: { usage: audio.StreamUsage.STREAM_USAGE_MUSIC, rendererFlags: 0 },
    };
    let acquired: audio.AudioRenderer | null = null;
    try {
      const rend: audio.AudioRenderer = await audio.createAudioRenderer(options);
      acquired = rend;
      if (owner.cancelled) {
        return null;
      }
      const clampedSpeed: number = Math.max(0.5, Math.min(2.0, speed));
      try { rend.setSpeed(clampedSpeed); } catch (_err) { /* optional */ }
      const actualSampleRateHz: number = this.resolveSampleRateHz(sampleRate);
      const session = new StreamingAudioSession(rend, owner, actualSampleRateHz, clampedSpeed, (): void => {
        owner.session = null;
        if (this.playback === owner) {
          this.playback = null;
        }
      });
      owner.session = session;
      acquired = null;
      return session;
    } catch (err) {
      hilog.error(DOMAIN, TAG, 'createStreamingPlayback failed: %{public}s', JSON.stringify(err));
      return null;
    } finally {
      if (owner.session === null && this.playback === owner) {
        this.playback = null;
      }
      if (acquired !== null) {
        try { await acquired.release(); } catch (err) {
          hilog.warn(DOMAIN, TAG, 'release unused renderer: %{public}s', JSON.stringify(err));
        }
      }
    }
  }

  private resolveSampleRateHz(sr: number): number {
    if (sr >= 44100) {
      return 44100;
    }
    if (sr >= 24000) {
      return 24000;
    }
    if (sr >= 22050) {
      return 22050;
    }
    return 16000;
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
  private owner: PlaybackLease;
  private readonly sampleRateHz: number;
  private readonly playbackSpeed: number;
  private cleanup: Promise<void> | null = null;
  private failed: boolean = false;
  private onReleased: () => void;
  private queue: Uint8Array[] = [];
  private headOffset: number = 0;
  private inputEnded: boolean = false;
  private started: boolean = false;
  private released: boolean = false;
  private totalSubmittedFrames: number = 0;
  private totalAudioFrames: number = 0;
  private firstAudioWriteMs: number = 0;
  private drainStarted: boolean = false;
  private drainPollTimer: number = -1;
  private lastFramePos: number = -1;
  private lastTimestamp: number = -1;
  private stallPolls: number = 0;
  private finishResolve: (() => void) | null = null;
  private finishedPromise: Promise<void>;

  constructor(
    rend: audio.AudioRenderer,
    owner: PlaybackLease,
    sampleRateHz: number,
    playbackSpeed: number,
    onReleased: () => void
  ) {
    this.rend = rend;
    this.owner = owner;
    this.sampleRateHz = sampleRateHz;
    this.playbackSpeed = Math.max(0.5, Math.min(2.0, playbackSpeed));
    this.onReleased = onReleased;
    this.finishedPromise = new Promise<void>((resolve: () => void) => {
      this.finishResolve = resolve;
    });

    this.rend.on('writeData', (buf: ArrayBuffer): audio.AudioDataCallbackResult => {
      if (this.isAborted()) {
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
          this.beginDrainWait();
          return audio.AudioDataCallbackResult.INVALID;
        }
        dst.fill(0);
        this.totalSubmittedFrames += Math.floor(dst.byteLength / 2);
        return audio.AudioDataCallbackResult.VALID;
      }
      if (this.firstAudioWriteMs === 0) {
        this.firstAudioWriteMs = Date.now();
      }
      this.totalAudioFrames += Math.floor(written / 2);
      this.totalSubmittedFrames += Math.floor(dst.byteLength / 2);
      if (written < dst.byteLength) {
        dst.fill(0, written);
      }
      if (this.inputEnded && this.queue.length === 0) {
        this.beginDrainWait();
      }
      return audio.AudioDataCallbackResult.VALID;
    });
  }

  isAborted(): boolean {
    return this.released || this.failed || this.owner.cancelled;
  }

  whenCancelled(): Promise<void> {
    return this.owner.ended;
  }

  pushPcmBytes(chunk: Uint8Array): void {
    if (this.inputEnded || this.isAborted() || chunk.byteLength === 0) {
      return;
    }
    this.queue.push(chunk);
    if (!this.started) {
      this.started = true;
      this.rend.start().catch(() => {
        this.failed = true;
        this.owner.cancel();
        void this.release();
      });
    }
  }

  endInput(): void {
    this.inputEnded = true;
    if (!this.started) {
      this.markFinished();
    } else if (this.queue.length === 0) {
      this.beginDrainWait();
    }
  }

  private clearDrainTimer(): void {
    if (this.drainPollTimer !== -1) {
      clearInterval(this.drainPollTimer);
      this.drainPollTimer = -1;
    }
  }

  private beginDrainWait(): void {
    if (this.drainStarted || this.isAborted()) {
      return;
    }
    this.drainStarted = true;
    if (this.totalAudioFrames <= 0) {
      this.markFinished();
      return;
    }
    const audioDurationMs: number = Math.ceil(
      (this.totalAudioFrames * 1000) / Math.max(8000, this.sampleRateHz * this.playbackSpeed)
    );
    const drainStartMs: number = Date.now();
    const elapsedMs: number = this.firstAudioWriteMs > 0 ? Math.max(0, drainStartMs - this.firstAudioWriteMs) : 0;
    const remainingMs: number = Math.max(0, audioDurationMs - elapsedMs);
    const minFinishMs: number = drainStartMs + remainingMs + 40;
    const maxFinishMs: number = drainStartMs + remainingMs + 1200;
    this.drainPollTimer = setInterval((): void => {
      if (this.isAborted() || this.finishResolve === null) {
        this.markFinished();
        return;
      }
      const now: number = Date.now();
      if (now >= maxFinishMs) {
        this.markFinished();
        return;
      }
      this.rend.getAudioTimestampInfo().then((info: audio.AudioTimestampInfo): void => {
        if (this.isAborted() || this.finishResolve === null) {
          return;
        }
        if (info.framePos >= this.totalAudioFrames && Date.now() >= minFinishMs) {
          this.markFinished();
          return;
        }
        if (info.framePos === this.lastFramePos && info.timestamp === this.lastTimestamp) {
          this.stallPolls++;
          if (this.stallPolls >= 2 && Date.now() >= minFinishMs) {
            this.markFinished();
            return;
          }
        } else {
          this.lastFramePos = info.framePos;
          this.lastTimestamp = info.timestamp;
          this.stallPolls = 0;
        }
      }).catch((_err: Object): void => {
        if (Date.now() >= minFinishMs) {
          this.markFinished();
        }
      });
    }, 40);
  }

  private markFinished(): void {
    this.clearDrainTimer();
    if (this.finishResolve !== null) {
      if (this.drainStarted && !this.isAborted() && this.firstAudioWriteMs > 0) {
        hilog.info(
          DOMAIN,
          TAG,
          'Playback drained: audioFrames=%{public}d, elapsedMs=%{public}d',
          this.totalAudioFrames,
          Date.now() - this.firstAudioWriteMs
        );
      }
      const r: () => void = this.finishResolve;
      this.finishResolve = null;
      r();
    }
  }

  async waitAndRelease(): Promise<boolean> {
    await this.finishedPromise;
    await this.release();
    return !this.owner.cancelled && !this.failed;
  }

  release(): Promise<void> {
    if (this.cleanup === null) {
      this.released = true;
      this.queue = [];
      this.markFinished();
      this.cleanup = this.disposeRenderer();
    }
    // Native stop/release can resolve later. An explicitly cancelled request
    // leaves the queue now; the in-flight cleanup still owns this renderer.
    return Promise.race<void>([this.cleanup, this.owner.ended]);
  }

  private async disposeRenderer(): Promise<void> {
    this.clearDrainTimer();
    try { this.rend.off('writeData'); } catch (_err) { /* already unsubscribed */ }
    if (this.started) {
      try { await this.rend.stop(); } catch (err) {
        hilog.warn(DOMAIN, TAG, 'stop renderer: %{public}s', JSON.stringify(err));
      }
    }
    try {
      await this.rend.release();
    } catch (err) {
      this.failed = true;
      hilog.warn(DOMAIN, TAG, 'release renderer: %{public}s', JSON.stringify(err));
    } finally {
      this.onReleased();
    }
  }
}
