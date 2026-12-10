import { AudioRouteController } from '../../system/AudioRouteController';

const DEFAULT_SAMPLE_RATE: number = 16000;
const DEFAULT_FRAME_SAMPLES: number = 640; // 40ms @ 16kHz (matches OHOS AudioCapturer cadence)

export type AudioFrameListener = (frame: Float32Array) => void;

/**
 * 音频采集源抽象：屏蔽实时麦克风与离线 PCM/WAV 回放差异，确保两者走完全一致的管线。
 */
export interface AudioSource {
  readonly label: string;
  start(onFrame: AudioFrameListener): Promise<boolean>;
  stop(): Promise<void>;
}

export class MicAudioSource implements AudioSource {
  readonly label: string = 'mic';
  private readonly routeCtrl: AudioRouteController;

  constructor(routeCtrl: AudioRouteController) {
    this.routeCtrl = routeCtrl;
  }

  async start(onFrame: AudioFrameListener): Promise<boolean> {
    return this.routeCtrl.startCapture(onFrame);
  }

  async stop(): Promise<void> {
    await this.routeCtrl.stopCapture();
  }
}

/**
 * 将 16-bit signed little-endian PCM（或标准单声道 RIFF/WAV）解码为 [-1, 1] Float32Array。
 */
export function decodePcm16LeToFloat32(raw: ArrayBuffer): Float32Array {
  const bytes: Uint8Array = new Uint8Array(raw);
  let dataOffset: number = 0;
  let dataBytes: number = bytes.byteLength;

  // 自动识别标准 RIFF/WAVE 头，定位到 'data' 子块
  if (
    bytes.byteLength >= 44 &&
    bytes[0] === 0x52 && bytes[1] === 0x49 && bytes[2] === 0x46 && bytes[3] === 0x46 && // RIFF
    bytes[8] === 0x57 && bytes[9] === 0x41 && bytes[10] === 0x56 && bytes[11] === 0x45   // WAVE
  ) {
    let pos: number = 12;
    while (pos + 8 <= bytes.byteLength) {
      const chunkSize: number =
        (bytes[pos + 4]) |
        (bytes[pos + 5] << 8) |
        (bytes[pos + 6] << 16) |
        ((bytes[pos + 7] << 24) >>> 0);
      const isData: boolean =
        bytes[pos] === 0x64 && bytes[pos + 1] === 0x61 && bytes[pos + 2] === 0x74 && bytes[pos + 3] === 0x61;
      if (isData) {
        dataOffset = pos + 8;
        dataBytes = Math.min(chunkSize, bytes.byteLength - dataOffset);
        break;
      }
      const nextPos: number = pos + 8 + chunkSize + (chunkSize % 2);
      if (nextPos <= pos) {
        break;
      }
      pos = nextPos;
    }
  }

  const sampleCount: number = Math.floor(Math.max(0, dataBytes) / 2);
  const out: Float32Array = new Float32Array(sampleCount);
  const view: DataView = new DataView(raw, dataOffset, sampleCount * 2);
  for (let i = 0; i < sampleCount; i++) {
    out[i] = view.getInt16(i * 2, true) / 32768.0;
  }
  return out;
}

/**
 * 内存音频帧源：按真实时间节拍（或无等待高速模式）分帧送入管线，末尾自动补静音触发 VAD 收口。
 */
export class BufferAudioSource implements AudioSource {
  readonly label: string;
  private readonly samples: Float32Array;
  private readonly frameSamples: number;
  private readonly sampleRate: number;
  private readonly realtime: boolean;
  private readonly trailingSilenceSamples: number;
  private readonly onCompleted?: () => void;

  private running: boolean = false;
  private timerId: number = -1;
  private startWallMs: number = 0;
  private totalFedSamples: number = 0;
  private completedResolve: (() => void) | null = null;
  private completionPromise: Promise<void> = Promise.resolve();

  constructor(
    label: string,
    samples: Float32Array,
    frameSamples: number = DEFAULT_FRAME_SAMPLES,
    realtime: boolean = true,
    trailingSilenceSec: number = 2.2,
    sampleRate: number = DEFAULT_SAMPLE_RATE,
    onCompleted?: () => void
  ) {
    this.label = label;
    this.samples = samples;
    this.frameSamples = Math.max(160, frameSamples);
    this.sampleRate = sampleRate;
    this.realtime = realtime;
    this.trailingSilenceSamples = Math.max(0, Math.round(trailingSilenceSec * sampleRate));
    this.onCompleted = onCompleted;
  }

  getAudioDurationMs(): number {
    return Math.round((this.samples.length * 1000) / this.sampleRate);
  }

  getStartWallMs(): number {
    return this.startWallMs;
  }

  waitUntilEnded(): Promise<void> {
    return this.completionPromise;
  }

  async start(onFrame: AudioFrameListener): Promise<boolean> {
    await this.stop();
    this.running = true;
    this.totalFedSamples = 0;
    this.startWallMs = Date.now();
    const totalTarget: number = this.samples.length + this.trailingSilenceSamples;

    this.completionPromise = new Promise<void>((resolve: () => void): void => {
      this.completedResolve = resolve;
    });

    if (!this.realtime) {
      let cursor: number = 0;
      while (this.running && cursor < totalTarget) {
        const frame: Float32Array = this.sliceFrame(cursor, totalTarget);
        cursor += frame.length;
        this.totalFedSamples = cursor;
        onFrame(frame);
      }
      this.finishPlayback();
      return true;
    }

    const frameMs: number = (this.frameSamples * 1000) / this.sampleRate;
    let frameIndex: number = 0;
    const pump = (): void => {
      if (!this.running) {
        return;
      }
      this.timerId = -1;
      const nowMs: number = Date.now();
      // 若主线程被轻度阻塞，单次最多追帧 4 帧，保持音频时钟贴合墙钟
      let catchup: number = 0;
      while (this.running && this.totalFedSamples < totalTarget && catchup < 4) {
        const dueMs: number = this.startWallMs + frameIndex * frameMs;
        if (catchup > 0 && nowMs < dueMs) {
          break;
        }
        const frame: Float32Array = this.sliceFrame(this.totalFedSamples, totalTarget);
        this.totalFedSamples += frame.length;
        frameIndex++;
        catchup++;
        onFrame(frame);
      }
      if (!this.running) {
        return;
      }
      if (this.totalFedSamples >= totalTarget) {
        this.finishPlayback();
        return;
      }
      const nextDueMs: number = this.startWallMs + frameIndex * frameMs;
      const delayMs: number = Math.max(4, Math.round(nextDueMs - Date.now()));
      this.timerId = setTimeout(pump, delayMs);
    };

    pump();
    return true;
  }

  async stop(): Promise<void> {
    this.running = false;
    if (this.timerId >= 0) {
      clearTimeout(this.timerId);
      this.timerId = -1;
    }
    this.resolveCompletion();
  }

  private sliceFrame(offset: number, totalTarget: number): Float32Array {
    const remaining: number = Math.min(this.frameSamples, totalTarget - offset);
    const out: Float32Array = new Float32Array(remaining);
    if (offset < this.samples.length) {
      const avail: number = Math.min(remaining, this.samples.length - offset);
      out.set(this.samples.subarray(offset, offset + avail), 0);
    }
    return out;
  }

  private finishPlayback(): void {
    this.running = false;
    if (this.timerId >= 0) {
      clearTimeout(this.timerId);
      this.timerId = -1;
    }
    if (this.onCompleted !== undefined) {
      this.onCompleted();
    }
    this.resolveCompletion();
  }

  private resolveCompletion(): void {
    if (this.completedResolve !== null) {
      const cb: () => void = this.completedResolve;
      this.completedResolve = null;
      cb();
    }
  }
}
