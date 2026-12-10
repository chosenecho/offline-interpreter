import { hilog } from '@kit.PerformanceAnalysisKit';
import { OfflineModelManager } from '../../../download/OfflineModelManager';
import { LocalTurnSegmentItem, VadSegmentationConfig } from '../../../model/InterpreterModels';
import { RunStamp, SegmentCause, SpeechSegment } from '../../contracts/PipelineTypes';
import { NeuralSegmenter, NeuralSegmenterLike, SegmenterOutput } from './NeuralSegmenter';
import { EndpointTickResult, FallbackVadSegment, VadWatchdog, WatchdogTickResult } from './VadWatchdog';

const DOMAIN: number = 0x3211;
const TAG: string = 'SegmentationLayer';
const SAMPLE_RATE: number = 16000;
const MIN_FALLBACK_SAMPLES: number = 3200;  // 0.20 s @ 16 kHz
const MIN_FALLBACK_RMS: number = 0.004;

export interface StreamingEndpointHandlers {
  onUtteranceStart: (segmentId: number, stamp: RunStamp, preRollAudio: Float32Array) => void;
  onUtteranceAudio: (segmentId: number, stamp: RunStamp, frame: Float32Array) => void;
  onUtteranceEnd: (segmentId: number, segment: SpeechSegment | null, hadValleySplit: boolean) => void;
  onSpeakerSwitchProbe?: (audio: Float32Array) => Promise<number>;
}

/**
 * ① VAD 与神经切分层：
 * 只负责把连续 16kHz PCM 切分成独立的 SpeechSegment，不感知 ASR、声纹或翻译。
 */
export class SegmentationLayer {
  private readonly watchdog: VadWatchdog;
  private readonly segmenter: NeuralSegmenterLike;
  private readonly streamingEndpointMode: boolean;

  private segmentationLane: Promise<void> = Promise.resolve();
  private probeOwner: number = 0;
  private nextProbe: number = 0;
  private pendingPauseWindows: number = 0;
  private segmentCounter: number = 1;
  private activeStreamingSegmentId: number = 0;

  constructor(
    watchdog?: VadWatchdog,
    neuralSegmenter?: NeuralSegmenterLike,
    streamingEndpointMode: boolean = true
  ) {
    this.watchdog = watchdog !== undefined ? watchdog : new VadWatchdog();
    this.segmenter = neuralSegmenter !== undefined ? neuralSegmenter : new NeuralSegmenter();
    this.streamingEndpointMode = streamingEndpointMode;
  }

  async init(modelManager: OfflineModelManager): Promise<void> {
    await this.watchdog.init(modelManager);
    // 流式端点模式已由 Silero-VAD + CAM++ 声纹切分主导，跳过废弃的 Reverb 模型加载以节省内存与 ORT 线程。
    if (!this.streamingEndpointMode) {
      await this.segmenter.init(modelManager);
    }
  }

  setPreset(preset: VadSegmentationConfig): void {
    this.watchdog.setPreset(preset);
  }

  isStreamingEndpointMode(): boolean {
    return this.streamingEndpointMode;
  }

  isNeuralReady(): boolean {
    return this.segmenter.isReady();
  }

  getBackendLabel(): string {
    if (this.streamingEndpointMode) {
      return `${this.watchdog.getBackendLabel()} · CAM++ 声纹切分`;
    }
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
    this.activeStreamingSegmentId = 0;
    if (clearPendingPause) {
      this.pendingPauseWindows = 0;
    }
    this.watchdog.reset();
  }

  release(): void {
    this.reset(true);
    this.watchdog.release();
    this.segmenter.release();
  }

  /**
   * P2 混合流式端点模式（Silero-VAD v5 实时流式 + Reverb 句中说话人切换探针）：
   * - 句首立即启动流、句中透传音频帧、句末零丢失产出 SpeechSegment；
   * - 若 Reverb 就绪，长句进行中自动后台探测说话人切换并零停顿切分，避免两人发言粘连。
   */
  acceptStreamingFrame(
    frame: Float32Array,
    stamp: RunStamp,
    handlers: StreamingEndpointHandlers,
    isValid?: () => boolean
  ): void {
    // P2 流式端点由 Silero-VAD (28s 安全阀) 驱动，连续发言 >= 4.5s 后每 2.0s 触发轻量 CAM++ 换人探针。
    const hasCamppProbe: boolean = handlers.onSpeakerSwitchProbe !== undefined;
    const allowProbe: boolean = hasCamppProbe && this.probeOwner === 0;
    const tick: EndpointTickResult = this.watchdog.acceptEndpointFrame(frame, allowProbe);
    if (tick.started && tick.preRollAudio !== null) {
      const segId: number = this.segmentCounter++;
      this.activeStreamingSegmentId = segId;
      handlers.onUtteranceStart(segId, stamp, tick.preRollAudio);
      return;
    }
    if (tick.liveFrame !== null && this.activeStreamingSegmentId > 0) {
      handlers.onUtteranceAudio(this.activeStreamingSegmentId, stamp, tick.liveFrame);
    }
    if (tick.ended) {
      this.probeOwner = 0;
      const endedId: number = this.activeStreamingSegmentId > 0
        ? this.activeStreamingSegmentId
        : this.segmentCounter++;
      this.activeStreamingSegmentId = 0;
      const cause: SegmentCause = tick.endCause !== undefined ? tick.endCause : 'silence';
      const remainMs: number = tick.remainderStart !== null
        ? Math.round((tick.remainderStart.length / SAMPLE_RATE) * 1000)
        : 0;
      const seg: SpeechSegment | null = tick.endAudio !== null
        ? this.buildRawSegment(endedId, tick.endAudio, stamp, cause, false, remainMs)
        : null;
      const hadValleySplit: boolean = tick.remainderStart !== null;
      handlers.onUtteranceEnd(endedId, seg, hadValleySplit);
      if (tick.remainderStart !== null) {
        const nextId: number = this.segmentCounter++;
        this.activeStreamingSegmentId = nextId;
        handlers.onUtteranceStart(nextId, stamp, tick.remainderStart);
      }
      return;
    }
    if (
      tick.probeAudio !== null &&
      tick.probeAudio !== undefined &&
      handlers.onSpeakerSwitchProbe !== undefined &&
      this.probeOwner === 0 &&
      this.activeStreamingSegmentId > 0
    ) {
      this.dispatchCamppSwitchProbe(
        tick.probeAudio,
        stamp,
        this.activeStreamingSegmentId,
        handlers,
        handlers.onSpeakerSwitchProbe,
        isValid
      );
    }
  }

  private dispatchCamppSwitchProbe(
    probeAudio: Float32Array,
    stamp: RunStamp,
    expectedSegId: number,
    handlers: StreamingEndpointHandlers,
    probeFn: (audio: Float32Array) => Promise<number>,
    isValid?: () => boolean
  ): void {
    const ticket: number = ++this.nextProbe;
    const version: number = this.watchdog.windowVersion();
    const head: number = this.watchdog.windowHead();
    this.probeOwner = ticket;
    const stillValid = (): boolean => (
      (isValid === undefined || isValid()) &&
      this.probeOwner === ticket &&
      this.activeStreamingSegmentId === expectedSegId &&
      this.watchdog.windowVersion() === version &&
      this.watchdog.windowHead() === head
    );

    this.segmentationLane = this.segmentationLane.then(async (): Promise<void> => {
      if (!stillValid()) {
        return;
      }
      const cutSample: number = await probeFn(probeAudio);
      if (!stillValid()) {
        return;
      }
      if (!Number.isInteger(cutSample) || cutSample <= 0 || cutSample >= probeAudio.length) {
        return;
      }
      this.watchdog.consumePrefix(cutSample);
      const remain: Float32Array = this.watchdog.peekRingCopy();
      const remainMs: number = Math.round((remain.length / SAMPLE_RATE) * 1000);
      const firstAudio: Float32Array = probeAudio.slice(0, cutSample);
      const firstSeg: SpeechSegment = this.buildRawSegment(
        expectedSegId,
        firstAudio,
        stamp,
        'speakerSwitch',
        false,
        remainMs
      );
      this.activeStreamingSegmentId = 0;
      handlers.onUtteranceEnd(expectedSegId, firstSeg, true);

      if (remain.length > 0) {
        const nextId: number = this.segmentCounter++;
        this.activeStreamingSegmentId = nextId;
        handlers.onUtteranceStart(nextId, stamp, remain);
      }
    }).catch((err: Object): void => {
      hilog.warn(DOMAIN, TAG, 'CAM++ mid-stream probe failed: %{public}s', JSON.stringify(err));
    }).finally((): void => {
      if (this.probeOwner === ticket) {
        this.probeOwner = 0;
      }
    });
  }

  private dispatchStreamingSpeakerProbe(
    probeAudio: Float32Array,
    stamp: RunStamp,
    expectedSegId: number,
    handlers: StreamingEndpointHandlers,
    isValid?: () => boolean
  ): void {
    const ticket: number = ++this.nextProbe;
    const version: number = this.watchdog.windowVersion();
    const head: number = this.watchdog.windowHead();
    this.probeOwner = ticket;
    const stillValid = (): boolean => (
      (isValid === undefined || isValid()) &&
      this.probeOwner === ticket &&
      this.activeStreamingSegmentId === expectedSegId &&
      this.watchdog.windowVersion() === version &&
      this.watchdog.windowHead() === head
    );

    this.segmentationLane = this.segmentationLane.then(async (): Promise<void> => {
      if (!stillValid()) {
        return;
      }
      const out: SegmenterOutput | null = await this.segmenter.segment(probeAudio, true);
      if (!stillValid() || out === null) {
        return;
      }
      if (
        !Number.isInteger(out.cutSample) ||
        out.cutSample <= 0 ||
        out.cutSample >= probeAudio.length ||
        out.turns.length === 0
      ) {
        return;
      }
      this.watchdog.consumePrefix(out.cutSample);
      const remain: Float32Array = this.watchdog.peekRingCopy();
      const remainMs: number = Math.round((remain.length / SAMPLE_RATE) * 1000);
      const cutEndMs: number = Math.max(0, Date.now() - remainMs);

      this.activeStreamingSegmentId = 0;
      const first: LocalTurnSegmentItem = out.turns[0];
      const firstDurMs: number = Math.round((first.samples.length / SAMPLE_RATE) * 1000);
      const firstSeg: SpeechSegment = {
        segmentId: expectedSegId,
        stamp: stamp,
        startMs: Math.max(0, cutEndMs - firstDurMs),
        endMs: cutEndMs,
        capturedAtMs: cutEndMs,
        samples: first.samples,
        cleanMask: first.cleanMask,
        frameHopSamples: first.frameHopSamples,
        cleanDurationSec: first.cleanDurationSec,
        overlapRatio: first.overlapRatio,
        cause: 'speakerSwitch',
        pauseTail: false,
      };
      handlers.onUtteranceEnd(expectedSegId, firstSeg, true);

      for (let i = 1; i < out.turns.length; i++) {
        const extra: LocalTurnSegmentItem = out.turns[i];
        const extraId: number = this.segmentCounter++;
        const extraDurMs: number = Math.round((extra.samples.length / SAMPLE_RATE) * 1000);
        const extraSeg: SpeechSegment = {
          segmentId: extraId,
          stamp: stamp,
          startMs: Math.max(0, cutEndMs - extraDurMs),
          endMs: cutEndMs,
          capturedAtMs: cutEndMs,
          samples: extra.samples,
          cleanMask: extra.cleanMask,
          frameHopSamples: extra.frameHopSamples,
          cleanDurationSec: extra.cleanDurationSec,
          overlapRatio: extra.overlapRatio,
          cause: 'speakerSwitch',
          pauseTail: false,
        };
        handlers.onUtteranceEnd(extraId, extraSeg, false);
      }

      if (remain.length > 0) {
        const nextId: number = this.segmentCounter++;
        this.activeStreamingSegmentId = nextId;
        handlers.onUtteranceStart(nextId, stamp, remain);
      }
    }).catch((err: Object): void => {
      hilog.warn(DOMAIN, TAG, 'Streaming speaker probe failed: %{public}s', JSON.stringify(err));
    }).finally((): void => {
      if (this.probeOwner === ticket) {
        this.probeOwner = 0;
      }
    });
  }

  /**
   * 端点 Reverb 精修：
   * - 单人发言：为原段附加精确单人 cleanMask / overlapRatio（不切分、保留 segmentId 供流式缓存零开销收口）；
   * - 多人粘连：按 Reverb 换人边界拆分为多段纯单人 SpeechSegment，避免跨说话人混句及声纹污染。
   */
  async refineEndedSegment(seg: SpeechSegment): Promise<SpeechSegment[]> {
    const MIN_REFINE_SAMPLES: number = 28800; // 1.8 s @ 16 kHz
    if (!this.segmenter.isReady() || seg.cleanMask.length > 0 || seg.samples.length < MIN_REFINE_SAMPLES) {
      return [seg];
    }
    const out: SegmenterOutput | null = await this.segmenter.segment(seg.samples, false);
    if (out === null || out.turns.length === 0) {
      return [seg];
    }
    if (out.turns.length === 1) {
      const only: LocalTurnSegmentItem = out.turns[0];
      return [{
        segmentId: seg.segmentId,
        stamp: seg.stamp,
        startMs: seg.startMs,
        endMs: seg.endMs,
        capturedAtMs: seg.capturedAtMs,
        samples: seg.samples,
        cleanMask: only.cleanMask,
        frameHopSamples: only.frameHopSamples,
        cleanDurationSec: only.cleanDurationSec,
        overlapRatio: only.overlapRatio,
        cause: seg.cause,
        pauseTail: seg.pauseTail,
      }];
    }
    const result: SpeechSegment[] = [];
    let cursorMs: number = seg.startMs;
    for (let i = 0; i < out.turns.length; i++) {
      const t: LocalTurnSegmentItem = out.turns[i];
      const durMs: number = Math.round((t.samples.length / SAMPLE_RATE) * 1000);
      const isLast: boolean = i === out.turns.length - 1;
      const endMs: number = isLast ? seg.endMs : Math.min(seg.endMs, cursorMs + durMs);
      result.push({
        segmentId: i === 0 ? seg.segmentId : this.segmentCounter++,
        stamp: seg.stamp,
        startMs: cursorMs,
        endMs: endMs,
        capturedAtMs: endMs,
        samples: t.samples,
        cleanMask: t.cleanMask,
        frameHopSamples: t.frameHopSamples,
        cleanDurationSec: t.cleanDurationSec,
        overlapRatio: t.overlapRatio,
        cause: isLast ? seg.cause : 'speakerSwitch',
        pauseTail: isLast ? seg.pauseTail : false,
      });
      cursorMs = endMs;
    }
    return result;
  }

  drainStreamingPauseTail(stamp: RunStamp): SpeechSegment | null {
    const endedId: number = this.activeStreamingSegmentId > 0
      ? this.activeStreamingSegmentId
      : this.segmentCounter++;
    this.activeStreamingSegmentId = 0;
    this.probeOwner = 0;
    const tails: Float32Array[] = this.watchdog.drainPauseTail(true);
    if (tails.length === 0 || tails[0].length === 0) {
      return null;
    }
    return this.buildRawSegment(endedId, tails[0], stamp, 'pause', true);
  }

  private buildRawSegment(
    segmentId: number,
    audio: Float32Array,
    stamp: RunStamp,
    cause: SegmentCause,
    pauseTail: boolean,
    tailOffsetMs: number = 0
  ): SpeechSegment {
    const endMs: number = Math.max(0, Date.now() - tailOffsetMs);
    const durMs: number = Math.round((audio.length / SAMPLE_RATE) * 1000);
    return {
      segmentId: segmentId,
      stamp: stamp,
      startMs: Math.max(0, endMs - durMs),
      endMs: endMs,
      capturedAtMs: endMs,
      samples: audio,
      cleanMask: new Uint8Array(0),
      frameHopSamples: 270,
      cleanDurationSec: audio.length / SAMPLE_RATE,
      overlapRatio: 0,
      cause: cause,
      pauseTail: pauseTail,
    };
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
