import { hilog } from '@kit.PerformanceAnalysisKit';
import { OfflineModelManager } from '../../../download/OfflineModelManager';
import { VadSegmentationConfig } from '../../../model/InterpreterModels';
import { LiveSpeechSink, RunStamp, SegmentCause, SpeechSegment } from '../../contracts/PipelineTypes';
import { NeuralSegmenter, NeuralSegmenterLike, PositionedTurn, SegmenterOutput } from './NeuralSegmenter';
import { VadWatchdog, WatchdogTickResult } from './VadWatchdog';
import { CapturedSpeech } from './CapturedSpeech';

const DOMAIN: number = 0x3211;
const TAG: string = 'SegmentationLayer';
const OBSERVATION_SAMPLES: number = 160000; // Limit of the diarizer, not an ASR segment.

/** The microphone fans out to live ASR and speaker observation. A speaker window
 * cannot finalize an utterance merely because the neural model reached its input limit. */
export class SegmentationLayer {
  private readonly watchdog: VadWatchdog;
  private readonly segmenter: NeuralSegmenterLike;
  private lane: Promise<void> = Promise.resolve();
  private active: CapturedSpeech | null = null;
  private streamSink: LiveSpeechSink | null = null;
  private nextStream: number = 1;
  private nextSegment: number = 1;
  private generation: number = 0;
  private pendingPauseWindows: number = 0;

  constructor(watchdog?: VadWatchdog, neuralSegmenter?: NeuralSegmenterLike) {
    this.watchdog = watchdog !== undefined ? watchdog : new VadWatchdog();
    this.segmenter = neuralSegmenter !== undefined ? neuralSegmenter : new NeuralSegmenter();
  }

  setLiveSpeechSink(sink: LiveSpeechSink): void { this.streamSink = sink; }
  async init(modelManager: OfflineModelManager): Promise<void> {
    this.watchdog.init(modelManager);
    await this.segmenter.init(modelManager);
  }

  setPreset(preset: VadSegmentationConfig): void { this.watchdog.setPreset(preset); }
  isNeuralReady(): boolean { return this.segmenter.isReady(); }
  getBackendLabel(): string { return this.segmenter.getBackendLabel(); }
  getVadBackendLabel(): string { return this.watchdog.getBackendLabel(); }
  getPendingPauseWindows(): number { return this.pendingPauseWindows; }
  async waitIdle(): Promise<void> { await this.lane; }

  reset(clearPendingPause: boolean = false): void {
    if (this.active !== null) {
      this.discardDraft(this.active);
      this.active = null;
    }
    if (clearPendingPause) {
      this.generation++;
      this.pendingPauseWindows = 0;
    }
    this.watchdog.reset();
  }

  release(): void { this.reset(true); this.segmenter.release(); }

  acceptFrame(frame: Float32Array, stamp: RunStamp, allowStreamingProbe: boolean,
    isValid: () => boolean, isCaptureMatched: () => boolean,
    onSegment: (segment: SpeechSegment) => void): void {
    if (frame.length === 0) { return; }
    const neural: boolean = this.segmenter.isReady();
    const probe: boolean = neural && allowStreamingProbe && (this.active === null || !this.active.probePending);
    const tick: WatchdogTickResult = this.watchdog.acceptWatchdogFrame(frame, probe,
      (start: number, pcm: Float32Array): void => {
        if (this.active === null) {
          this.active = new CapturedSpeech(stamp, start, this.nextStream++, Date.now() - Math.round(pcm.length / 16));
        }
        this.active.append(start, pcm);
        if (this.streamSink !== null) {
          this.streamSink.append(this.active.streamId, this.active.stamp, start, pcm);
        }
      });
    const span: CapturedSpeech | null = this.active;
    if (span === null) { return; }
    if (tick.voiceEnded === true) {
      this.seal(span, 'silence', isValid, onSegment);
    } else if (neural && (tick.probeAudio !== null || tick.flushCause === 'maxLength')) {
      this.observe(span, tick.probeAudio !== null, false, 'speakerSwitch', isValid, isCaptureMatched, onSegment);
    }
  }

  drainPauseTail(_stamp: RunStamp, isValid: () => boolean, _isCaptureMatched: () => boolean,
    onSegment: (segment: SpeechSegment) => void): void {
    const span: CapturedSpeech | null = this.active;
    if (span !== null) { this.seal(span, 'pause', isValid, onSegment); }
    this.watchdog.reset();
  }

  private discardDraft(span: CapturedSpeech): void {
    if (span.streamId > 0 && this.streamSink !== null) {
      this.streamSink.discard(span.streamId);
    }
    span.streamId = -1;
  }

  private seal(span: CapturedSpeech, cause: SegmentCause, isValid: () => boolean,
    onSegment: (segment: SpeechSegment) => void): void {
    this.active = null;
    span.sealed = true;
    if (span.end - span.start < this.watchdog.minimumSpeechSamples() && !span.hasEvidence()) {
      this.discardDraft(span);
      return;
    }
    if (!this.segmenter.isReady()) {
      onSegment(span.segment(span.end, this.nextSegment++, span.streamId, cause, cause === 'pause'));
      return;
    }
    // Do not consult the current capture ID for sealed audio: pause intentionally
    // bumps capture before the old tail is drained. Run/record-generation still apply.
    this.observe(span, false, true, cause, isValid, (): boolean => true, onSegment);
  }

  private observe(span: CapturedSpeech, probe: boolean, final: boolean, cause: SegmentCause,
    isValid: () => boolean, isCaptureMatched: () => boolean,
    onSegment: (segment: SpeechSegment) => void): void {
    const end: number = span.end;
    const start: number = Math.max(span.start, end - OBSERVATION_SAMPLES);
    const version: number = this.generation;
    const pause: boolean = final && cause === 'pause';
    if (probe) { span.probePending = true; }
    if (pause) { this.pendingPauseWindows++; }
    const valid = (): boolean => this.generation === version && isValid() && (!probe || isCaptureMatched());
    this.lane = this.lane.then(async (): Promise<void> => {
      if (!valid() || end <= span.start) { return; }
      // Other queued observations may already have consumed a prefix.
      const head: number = Math.max(span.start, start);
      const pcm: Float32Array = span.slice(head, end);
      let out: SegmenterOutput | null = null;
      try {
        out = await this.segmenter.segment(pcm, probe);
      } catch (err) {
        hilog.warn(DOMAIN, TAG, 'Neural observation failed: %{public}s', String(err));
      }
      if (!valid()) { return; }
      if (out !== null && out.turns.length > 0) {
        this.applyObservation(span, head, end, out, probe, onSegment);
      }
      if (!final || span.end <= span.start) { return; }
      const seg: SpeechSegment = span.segment(span.end, this.nextSegment++, span.streamId, cause, pause);
      if (!pause && out !== null && !span.hasEvidence() && !this.audibleFallback(seg.samples)) {
        this.discardDraft(span);
        return;
      }
      onSegment(seg);
    }).catch((err: Object): void => {
      this.discardDraft(span);
      hilog.error(DOMAIN, TAG, 'Speech observation failed: %{public}s', String(err));
    }).finally((): void => {
      if (probe) { span.probePending = false; }
      if (pause && version === this.generation) { this.pendingPauseWindows--; }
    });
  }

  private applyObservation(span: CapturedSpeech, head: number, end: number, out: SegmenterOutput,
    probe: boolean, onSegment: (segment: SpeechSegment) => void): void {
    // A streaming result contains only completed turns; cutSample is the start
    // of the still-speaking person, NOT the observed PCM end.
    if (probe && (!Number.isInteger(out.cutSample) || out.cutSample <= 0 || head + out.cutSample >= end)) {
      return;
    }
    for (let i = 0; i < out.turns.length; i++) {
      // A positioned crop from native is mandatory. A full-window implementation
      // (including the shipped fake) has offset zero by definition.
      if (out.turns[i].offsetSamples === undefined && out.turns[i].samples.length !== end - head) {
        throw new Error('Diarization omitted a cropped turn offset');
      }
      span.observe(head, out.turns[i]);
    }
    const cuts: number[] = [];
    for (let i = 1; i < out.turns.length; i++) {
      const prev: PositionedTurn = out.turns[i - 1];
      const next: PositionedTurn = out.turns[i];
      if (prev.localSpeaker !== undefined && prev.localSpeaker === next.localSpeaker) { continue; }
      const prevEnd: number = head + (prev.offsetSamples ?? 0) + prev.samples.length;
      const nextStart: number = head + (next.offsetSamples ?? 0);
      // Each native crop has up to 80 ms padding. Allocate overlapping samples
      // once, between the two edges, rather than sending both speakers the same word.
      cuts.push(prevEnd > nextStart ? Math.floor((prevEnd + nextStart) / 2) : nextStart);
    }
    if (probe) { cuts.push(head + out.cutSample); }
    let switched: boolean = false;
    for (let i = 0; i < cuts.length; i++) {
      const cut: number = cuts[i];
      if (cut <= span.start || cut >= end) { continue; }
      if (!switched) { this.discardDraft(span); }
      switched = true;
      // Never attach a cumulative draft to a shorter/different speaker range.
      onSegment(span.segment(cut, this.nextSegment++, -1, 'speakerSwitch', false));
      span.consumeTo(cut);
    }
    if (switched && !span.sealed) {
      span.streamId = this.nextStream++;
      if (this.streamSink !== null) {
        // Includes frames received while the neural probe was in flight.
        this.streamSink.append(span.streamId, span.stamp, span.start, span.slice(span.start, span.end));
      }
    }
  }

  private audibleFallback(pcm: Float32Array): boolean {
    if (pcm.length < 6400) { return false; }
    let sum: number = 0;
    for (let i = 0; i < pcm.length; i++) { sum += pcm[i] * pcm[i]; }
    return Math.sqrt(sum / pcm.length) >= 0.012;
  }
}
