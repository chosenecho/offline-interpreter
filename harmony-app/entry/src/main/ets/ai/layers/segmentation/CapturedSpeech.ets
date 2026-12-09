import { RunStamp, SegmentCause, SpeechSegment } from '../../contracts/PipelineTypes';
import { PositionedTurn } from './NeuralSegmenter';

const RATE: number = 16000;

interface MaskObservation {
  start: number;
  end: number;
  hop: number;
  mask: Uint8Array;
  overlap: number;
}

/** Audio retained only for the still-uncommitted part of one VAD utterance.
 * All coordinates refer to microphone samples, not inference completion times. */
export class CapturedSpeech {
  readonly stamp: RunStamp;
  start: number;
  end: number;
  streamId: number;
  sealed: boolean = false;
  probePending: boolean = false;
  private readonly originSample: number;
  private readonly originTime: number;
  private chunks: Float32Array[] = [];
  private masks: MaskObservation[] = [];

  constructor(stamp: RunStamp, start: number, streamId: number, startTime: number) {
    this.stamp = stamp;
    this.start = start;
    this.end = start;
    this.streamId = streamId;
    this.originSample = start;
    this.originTime = startTime;
  }

  append(start: number, pcm: Float32Array): void {
    if (this.sealed || start !== this.end) {
      throw new Error('Discontinuous 16 kHz capture');
    }
    this.chunks.push(pcm);
    this.end += pcm.length;
  }

  slice(start: number, end: number): Float32Array {
    if (start < this.start || end > this.end || end < start) {
      throw new Error('Speech span outside retained PCM');
    }
    const result: Float32Array = new Float32Array(end - start);
    let pos: number = this.end;
    // Neural observations read the most recent <= 10 s; do not rescan an entire monologue.
    for (let i = this.chunks.length - 1; i >= 0 && pos > start; i--) {
      const block: Float32Array = this.chunks[i];
      const first: number = pos - block.length;
      const a: number = Math.max(start, first);
      const b: number = Math.min(end, pos);
      if (b > a) {
        result.set(block.subarray(a - first, b - first), a - start);
      }
      pos = first;
    }
    return result;
  }

  observe(windowStart: number, turn: PositionedTurn): void {
    const start: number = windowStart + (turn.offsetSamples ?? 0);
    const end: number = start + turn.samples.length;
    if (end <= this.start || turn.cleanMask.length === 0 || turn.frameHopSamples <= 0) {
      return;
    }
    const obs: MaskObservation = {
      start: start, end: end, mask: turn.cleanMask, hop: turn.frameHopSamples, overlap: turn.overlapRatio
    };
    this.masks.push(obs);
  }

  hasEvidence(): boolean { return this.masks.length > 0; }

  segment(end: number, id: number, liveId: number, cause: SegmentCause, pause: boolean): SpeechSegment {
    const pcm: Float32Array = this.slice(this.start, end);
    const hop: number = this.masks.length > 0 ? this.masks[0].hop : 270;
    const mask: Uint8Array = this.masks.length === 0 ? new Uint8Array(0) :
      new Uint8Array(Math.ceil(pcm.length / hop));
    let overlapSum: number = 0;
    let evidenceFrames: number = 0;
    for (let i = 0; i < this.masks.length; i++) {
      const observation: MaskObservation = this.masks[i];
      // Both ASR and CAM++ receive the identical PCM range. Place local clean-speech
      // masks onto that range; never align them to relative offsets of another turn.
      const lo: number = Math.max(0, Math.ceil((observation.start - this.start) / hop));
      const hi: number = Math.min(mask.length, Math.ceil((observation.end - this.start) / hop));
      for (let j = lo; j < hi; j++) {
        const k: number = Math.floor((this.start + j * hop - observation.start) / observation.hop);
        mask[j] = k >= 0 && k < observation.mask.length ? observation.mask[k] : 0;
      }
      if (hi > lo) {
        overlapSum += (hi - lo) * observation.overlap;
        evidenceFrames += hi - lo;
      }
    }
    let clean: number = 0;
    for (let i = 0; i < mask.length; i++) {
      if (mask[i] !== 0) { clean++; }
    }
    const startMs: number = this.originTime + Math.round((this.start - this.originSample) / 16);
    const endMs: number = this.originTime + Math.round((end - this.originSample) / 16);
    return {
      segmentId: id, asrRange: { startSample: this.start, endSample: end, streamId: liveId },
      stamp: this.stamp, startMs: startMs, endMs: endMs, capturedAtMs: endMs,
      samples: pcm, cleanMask: mask, frameHopSamples: hop,
      cleanDurationSec: mask.length > 0 ? Math.min(pcm.length, clean * hop) / RATE : pcm.length / RATE,
      overlapRatio: evidenceFrames > 0 ? overlapSum / evidenceFrames : 0, cause: cause, pauseTail: pause,
    };
  }

  consumeTo(cut: number): void {
    const remaining: Float32Array = this.slice(cut, this.end);
    this.start = cut;
    this.chunks = remaining.length > 0 ? [remaining] : [];
    this.masks = this.masks.filter((a: MaskObservation): boolean => a.end > cut);
  }
}
