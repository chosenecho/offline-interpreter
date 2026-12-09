import { hilog } from '@kit.PerformanceAnalysisKit';
import { OfflineModelManager } from '../../../download/OfflineModelManager';
import { LocalTurnSegmentItem, VadSegmentationConfig } from '../../../model/InterpreterModels';
import { RunStamp, SegmentCause, SpeechSegment } from '../../contracts/PipelineTypes';
import { NeuralSegmenter, NeuralSegmenterLike, SegmenterOutput } from './NeuralSegmenter';
import { FallbackVadSegment, VadWatchdog, WatchdogTickResult } from './VadWatchdog';

const DOMAIN: number = 0x3211;
const TAG: string = 'SegmentationLayer';
const SAMPLE_RATE: number = 16000;
const MIN_FALLBACK_SAMPLES: number = 6400;  // 0.40 s @ 16 kHz
const MIN_FALLBACK_RMS: number = 0.012;

/**
 * ① VAD 与神经切分层：
 * 只负责把连续 16kHz PCM 切分成独立的 SpeechSegment，不感知 ASR、声纹或翻译。
 */
export class SegmentationLayer {
  private readonly watchdog: VadWatchdog;
  private readonly segmenter: NeuralSegmenterLike;

  private segmentationLane: Promise<void> = Promise.resolve();
  private probeOwner: number = 0;
  private nextProbe: number = 0;
  private pendingPauseWindows: number = 0;
  private segmentCounter: number = 1;

  constructor(watchdog?: VadWatchdog, neuralSegmenter?: NeuralSegmenterLike) {
    this.watchdog = watchdog !== undefined ? watchdog : new VadWatchdog();
    this.segmenter = neuralSegmenter !== undefined ? neuralSegmenter : new NeuralSegmenter();
  }

  async init(modelManager: OfflineModelManager): Promise<void> {
    this.watchdog.init(modelManager);
    await this.segmenter.init(modelManager);
  }

  setPreset(preset: VadSegmentationConfig): void {
    this.watchdog.setPreset(preset);
  }

  isNeuralReady(): boolean {
    return this.segmenter.isReady();
  }

  getBackendLabel(): string {
    return this.segmenter.getBackendLabel();
  }

  getVadBackendLabel(): string {
    return this.watchdog.getBackendLabel();
  }

  getPendingPauseWindows(): number {
    return this.pendingPauseWindows;
  }

  async waitIdle(): Promise<void> {
    await this.segmentationLane;
  }

  reset(clearPendingPause: boolean = false): void {
    this.probeOwner = 0;
    if (clearPendingPause) {
      this.pendingPauseWindows = 0;
    }
    this.watchdog.reset();
  }

  release(): void {
    this.reset(true);
    this.segmenter.release();
  }

  acceptFrame(
    frame: Float32Array,
    stamp: RunStamp,
    allowStreamingProbe: boolean,
    isValid: () => boolean,
    isCaptureMatched: () => boolean,
    onSegment: (segment: SpeechSegment) => void
  ): void {
    if (!this.segmenter.isReady()) {
      const rawSegs: FallbackVadSegment[] = this.watchdog.popFallbackVadSegments(frame);
      for (let i = 0; i < rawSegs.length; i++) {
        this.emitRaw(rawSegs[i].audio, stamp, rawSegs[i].cause, false, onSegment);
      }
      return;
    }

    const allowProbe: boolean = allowStreamingProbe && this.probeOwner === 0;
    const tick: WatchdogTickResult = this.watchdog.acceptWatchdogFrame(frame, allowProbe);
    if (tick.flushAudio !== null) {
      this.probeOwner = 0;
      const cause: SegmentCause = tick.flushCause !== undefined ? tick.flushCause : 'silence';
      this.dispatchSegmentation(tick.flushAudio, false, cause, stamp, false, isValid, isCaptureMatched, onSegment);
    } else if (tick.probeAudio !== null) {
      this.dispatchSegmentation(tick.probeAudio, true, 'speakerSwitch', stamp, false, isValid, isCaptureMatched, onSegment);
    }
  }

  drainPauseTail(
    stamp: RunStamp,
    isValid: () => boolean,
    isCaptureMatched: () => boolean,
    onSegment: (segment: SpeechSegment) => void
  ): void {
    this.probeOwner = 0;
    const neural: boolean = this.segmenter.isReady();
    const tails: Float32Array[] = this.watchdog.drainPauseTail(neural);
    for (let i = 0; i < tails.length; i++) {
      if (neural) {
        this.dispatchSegmentation(tails[i], false, 'pause', stamp, true, isValid, isCaptureMatched, onSegment);
      } else {
        this.emitRaw(tails[i], stamp, 'pause', true, onSegment);
      }
    }
  }

  private emitRaw(
    audio: Float32Array,
    stamp: RunStamp,
    cause: SegmentCause,
    pauseTail: boolean,
    onSegment: (segment: SpeechSegment) => void
  ): void {
    const nowMs: number = Date.now();
    const durMs: number = Math.round((audio.length / SAMPLE_RATE) * 1000);
    onSegment({
      segmentId: this.segmentCounter++,
      stamp: stamp,
      startMs: Math.max(0, nowMs - durMs),
      endMs: nowMs,
      capturedAtMs: nowMs,
      samples: audio,
      cleanMask: new Uint8Array(0),
      frameHopSamples: 270,
      cleanDurationSec: audio.length / SAMPLE_RATE,
      overlapRatio: 0,
      cause: cause,
      pauseTail: pauseTail,
    });
  }

  private emitTurn(
    turn: LocalTurnSegmentItem,
    stamp: RunStamp,
    cause: SegmentCause,
    pauseTail: boolean,
    onSegment: (segment: SpeechSegment) => void
  ): void {
    const durMs: number = Math.round((turn.samples.length / SAMPLE_RATE) * 1000);
    onSegment({
      segmentId: this.segmentCounter++,
      stamp: stamp,
      startMs: Math.max(0, turn.capturedAtMs - durMs),
      endMs: turn.capturedAtMs,
      capturedAtMs: turn.capturedAtMs,
      samples: turn.samples,
      cleanMask: turn.cleanMask,
      frameHopSamples: turn.frameHopSamples,
      cleanDurationSec: turn.cleanDurationSec,
      overlapRatio: turn.overlapRatio,
      cause: cause,
      pauseTail: pauseTail,
    });
  }

  private dispatchSegmentation(
    audio: Float32Array,
    probe: boolean,
    cause: SegmentCause,
    stamp: RunStamp,
    retainTail: boolean,
    isValid: () => boolean,
    isCaptureMatched: () => boolean,
    onSegment: (segment: SpeechSegment) => void
  ): void {
    const ticket: number = probe ? ++this.nextProbe : 0;
    const version: number = this.watchdog.windowVersion();
    const head: number = this.watchdog.windowHead();
    if (probe) {
      this.probeOwner = ticket;
    }
    if (retainTail) {
      this.pendingPauseWindows++;
    }
    const allowed = (): boolean => isValid() && (!probe || (
      this.probeOwner === ticket &&
      isCaptureMatched() &&
      this.watchdog.windowVersion() === version &&
      this.watchdog.windowHead() === head
    ));

    this.segmentationLane = this.segmentationLane.then(async (): Promise<void> => {
      if (!allowed()) {
        return;
      }
      const out: SegmenterOutput | null = await this.segmenter.segment(audio, probe);
      if (!allowed()) {
        return;
      }
      if (out === null || (retainTail && out.turns.length === 0)) {
        if (!probe) {
          this.emitRaw(audio, stamp, cause, retainTail, onSegment);
        }
        return;
      }
      if (!probe && out.turns.length === 0 && audio.length >= MIN_FALLBACK_SAMPLES) {
        let sumSq: number = 0;
        for (let i = 0; i < audio.length; i++) {
          sumSq += audio[i] * audio[i];
        }
        const rms: number = Math.sqrt(sumSq / audio.length);
        if (rms >= MIN_FALLBACK_RMS) {
          this.emitRaw(audio, stamp, cause, retainTail, onSegment);
        }
        return;
      }
      if (probe) {
        if (!Number.isInteger(out.cutSample) || out.cutSample <= 0 || out.cutSample > audio.length ||
          out.turns.length === 0) {
          return;
        }
        this.watchdog.consumePrefix(out.cutSample);
      }
      for (let i = 0; i < out.turns.length; i++) {
        this.emitTurn(out.turns[i], stamp, cause, retainTail, onSegment);
      }
    }).catch((err: Object): void => {
      if (!probe && allowed()) {
        this.emitRaw(audio, stamp, cause, retainTail, onSegment);
      }
      hilog.warn(DOMAIN, TAG, 'Segmentation dispatch error: %{public}s', JSON.stringify(err));
    }).finally((): void => {
      if (probe && this.probeOwner === ticket) {
        this.probeOwner = 0;
      }
      if (retainTail && isValid()) {
        this.pendingPauseWindows--;
      }
    });
  }
}
