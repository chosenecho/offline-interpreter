import { hilog } from '@kit.PerformanceAnalysisKit';
import {
  LanguageOption,
  LocalTurnSegmentItem,
  SensitivityConfig,
  SessionSpeakerItem,
  SourceLangLockCode,
  SpeakerDecisionResult,
  SpeakerExtractOutput,
  SpeechSpeedConfig,
  SubtitleRecord,
  ThermalTier,
  TranslationMetricStats,
} from '../model/InterpreterModels';
import { AudioRouteController } from '../system/AudioRouteController';
import {
  AsrAdapterResult,
  AsrEngineAdapter,
  SegmenterEngineAdapter,
  SegmenterOutput,
  SpeakerEngineAdapter,
  TranslatorEngineAdapter,
  VadWatchdogAdapter,
  WatchdogTickResult,
} from './AiEngines';
import { ClauseSplitter } from './ClauseSplitter';
import { ClusterMergeEvent, ClusterSnapshotState, SpeakerAssignOutcome, SpeakerTracker } from './SpeakerTracker';
import { TtsEngine } from './TtsEngine';

const DOMAIN: number = 0x3212;
const TAG: string = 'InterpretPipeline';
const BACKPRESSURE_DROP_MS: number = 10000;
const MAX_SEGMENT_QUEUE: number = 6;

export interface SessionClearSnapshot {
  subtitles: SubtitleRecord[];
  clusterSnapshot: ClusterSnapshotState;
}

/** Opaque run identity. Subtitle IDs alone are only unique within one history file. */
interface SessionRun {
  sessionId: string;
  epoch: number;
}

interface WorkStamp {
  run: SessionRun;
  records: number;
  capture: number;
  playback: number;
}

interface QueuedTurn {
  turn: LocalTurnSegmentItem;
  stamp: WorkStamp;
  pauseTail: boolean;
}

interface SourceTurnPlayback {
  modelDeferred: boolean;
}

interface PlaybackQueueItem {
  stamp: WorkStamp;
  source: SourceTurnPlayback;
  itemId: number;
  text: string;
  lang: LanguageOption;
  enqueuedAtMs: number;
}

export interface PipelineCallbacks {
  onRecognitionError?: (message: string) => void;
  onSubtitlesChanged: (items: SubtitleRecord[]) => void;
  onSpeakersChanged: (profiles: SessionSpeakerItem[]) => void;
  onBackpressureChanged: (warning: boolean) => void;
  onAudioLevelChanged: (level: number) => void;
  onPlayingSubtitleChanged: (itemId: number | null) => void;
}

/**
 * 精简版 v2.0 端侧离线同声传译主调度器：
 * - 看门狗 VAD + 10s 滚动缓冲 -> 无状态局部神经分割（尾静音全量切 / 3.5s+ 周期抢切）
 * - 真并行：Fun-ASR-MLT-Nano 识别 ∥ 掩码提纯麒麟 NPU CAM++ 声纹
 * - 双轨说话人跟踪（本人双语锚点过滤 + 快轨在线归属 + 慢轨后台 AHC 重聚 + 同说话人碎片续接）
 * - Hy-MT3 流式翻译（单/多人均命中 LCP KV-Cache 复用）+ 边译边播
 */
export class InterpretationPipeline {
  private routeCtrl: AudioRouteController;
  private vadWatchdog: VadWatchdogAdapter;
  private segmenter: SegmenterEngineAdapter;
  private asrEngine: AsrEngineAdapter;
  private speakerEngine: SpeakerEngineAdapter;
  private translatorEngine: TranslatorEngineAdapter;
  private ttsEngine: TtsEngine;
  private callbacks: PipelineCallbacks;

  private speakerTracker: SpeakerTracker = new SpeakerTracker();
  private subtitles: SubtitleRecord[] = [];
  private idCounter: number = 1;

  private running: boolean = false;
  private paused: boolean = false;
  private muted: boolean = false;
  private thermalTier: ThermalTier = 'NORMAL';
  private multiSpeakerEnabled: boolean = true;
  private voiceprintEnabled: boolean = true;
  private selfAnchors: Float32Array[] = [];
  private targetLang: LanguageOption;
  private lockedSourceLang: SourceLangLockCode = 'auto';
  private hotwordsCsv: string = '';
  private sensitivity: SensitivityConfig;
  private speechSpeed: SpeechSpeedConfig;

  private smoothedLevel: number = 0;
  private lastLevelEmitMs: number = 0;
  private probeOwner: number = 0;
  private nextProbe: number = 0;
  private runSerial: number = 0;
  private run: SessionRun | null = null;
  private recordSerial: number = 0;
  private captureSerial: number = 0;
  private playbackSerial: number = 0;
  private manualPlayback: number = 0;
  private lastTurnCapture: number = -1;
  private lastRecognitionNotice: string = '';
  private hotwordRevision: number = 0;
  private pendingPauseWindows: number = 0;
  private startTask: Promise<boolean> | null = null;
  private resumeTask: Promise<boolean> | null = null;
  private captureStopTask: Promise<void> | null = null;
  private captureStopUnconfirmed: boolean = false;
  // Native handles are shared. Serialize window commits even when flush/probe resolve at different speeds.
  private segmentationLane: Promise<void> = Promise.resolve();
  private processingTask: Promise<void> | null = null;
  private lastTurnEndMs: number = 0;

  private segmentQueue: QueuedTurn[] = [];
  private playbackQueue: PlaybackQueueItem[] = [];
  private playingAudio: boolean = false;

  constructor(
    routeCtrl: AudioRouteController,
    vadWatchdog: VadWatchdogAdapter,
    segmenter: SegmenterEngineAdapter,
    asrEngine: AsrEngineAdapter,
    speakerEngine: SpeakerEngineAdapter,
    translatorEngine: TranslatorEngineAdapter,
    ttsEngine: TtsEngine,
    initLang: LanguageOption,
    initSens: SensitivityConfig,
    initSpeed: SpeechSpeedConfig,
    callbacks: PipelineCallbacks
  ) {
    this.routeCtrl = routeCtrl;
    this.vadWatchdog = vadWatchdog;
    this.segmenter = segmenter;
    this.asrEngine = asrEngine;
    this.speakerEngine = speakerEngine;
    this.translatorEngine = translatorEngine;
    this.ttsEngine = ttsEngine;
    this.targetLang = initLang;
    this.sensitivity = initSens;
    this.speechSpeed = initSpeed;
    this.callbacks = callbacks;
  }

  setTargetLang(lang: LanguageOption): void {
    this.targetLang = lang;
  }

  setLockedSourceLang(lang: SourceLangLockCode): void {
    this.lockedSourceLang = lang;
  }

  setHotwordsCsv(hotwords: string): void {
    if (this.hotwordsCsv !== hotwords.trim()) {
      this.lastRecognitionNotice = '';
      this.hotwordRevision++;
      this.hotwordsCsv = hotwords.trim();
    }
  }

  setSensitivity(sens: SensitivityConfig): void {
    this.sensitivity = sens;
  }

  setSpeechSpeed(speed: SpeechSpeedConfig): void {
    this.speechSpeed = speed;
  }

  private cancelPlayback(): void {
    this.playbackSerial++;
    this.manualPlayback = 0;
    this.playbackQueue = [];
    this.routeCtrl.abortPlayback();
    this.callbacks.onPlayingSubtitleChanged(null);
  }

  setMuted(muted: boolean): void {
    this.muted = muted;
    if (muted) {
      this.cancelPlayback();
    }
  }

  async setPaused(paused: boolean): Promise<boolean> {
    const run: SessionRun | null = this.run;
    if (!this.running || run === null) { return false; }
    if (this.paused === paused) {
      if (paused && (this.resumeTask !== null || this.captureStopUnconfirmed)) {
        // Ignore all pre-pause PCM, but don't confuse logical invalidation with OS confirmation.
        this.captureSerial++;
        this.resumeTask = null;
        await this.confirmCaptureStopped();
      }
      return this.run === run;
    }
    if (paused) {
      // Reserve the old capture/playback identities for the tail BEFORE revoking them.
      const stamp: WorkStamp = this.stamp(run);
      this.paused = true;
      this.captureSerial++;
      this.probeOwner = 0;
      this.cancelPlayback();
      this.smoothedLevel = 0;
      this.callbacks.onAudioLevelChanged(0);
      const stopping: Promise<void> = this.confirmCaptureStopped();
      try {
        const neural: boolean = this.segmenter.isReady();
        const tails: Float32Array[] = this.vadWatchdog.drainPauseTail(neural);
        for (let i = 0; i < tails.length; i++) {
          if (neural) { this.dispatchSegmentation(tails[i], false, stamp, true); }
          else { this.enqueueRaw(tails[i], stamp, true); }
        }
      } finally {
        await stopping;
      }
      return this.run === run;
    }
    if (this.resumeTask !== null) { return this.resumeTask; }
    this.vadWatchdog.reset();
    const task: Promise<boolean> = this.resumeOwned(run, ++this.captureSerial);
    this.resumeTask = task;
    try { return await task; }
    finally {
      if (this.resumeTask === task) { this.resumeTask = null; }
    }
  }

  private async resumeOwned(run: SessionRun, capture: number): Promise<boolean> {
    // Live overload may discard ordinary segments, never a committed Pause boundary. When the
    // reserved backlog is full keep the mic closed until inference drains it, rather than accumulating PCM.
    let reserved: number = this.pendingPauseWindows;
    for (let i = 0; i < this.segmentQueue.length; i++) {
      if (this.segmentQueue[i].pauseTail) { reserved++; }
    }
    if (reserved >= MAX_SEGMENT_QUEUE) { await this.waitForInferenceIdle(); }
    const ok: boolean = await this.openMic(run, capture);
    if (this.run !== run || this.captureSerial !== capture) { return false; }
    this.paused = !ok;
    return ok;
  }

  setSelfVoiceprints(anchors: Float32Array[]): void {
    this.selfAnchors = anchors;
  }

  setVoiceprintEnabled(enabled: boolean): void {
    this.voiceprintEnabled = enabled;
  }

  setMultiSpeakerEnabled(enabled: boolean): void {
    this.multiSpeakerEnabled = enabled;
  }

  setThermalTier(tier: ThermalTier): void {
    this.thermalTier = tier;
    if (tier === 'HOT') {
      this.cancelPlayback();
    }
  }

  isRunning(): boolean {
    return this.running;
  }

  private stamp(run: SessionRun): WorkStamp {
    return { run: run, records: this.recordSerial, capture: this.captureSerial, playback: this.playbackSerial };
  }

  private owns(stamp: WorkStamp): boolean {
    return this.running && this.run === stamp.run && this.recordSerial === stamp.records;
  }

  private canSpeak(stamp: WorkStamp): boolean {
    return this.owns(stamp) && !this.paused && !this.muted && !this.isThermalHot() &&
      stamp.capture === this.captureSerial && stamp.playback === this.playbackSerial;
  }

  private confirmCaptureStopped(): Promise<void> {
    if (this.captureStopTask !== null) { return this.captureStopTask; }
    this.captureStopUnconfirmed = true;
    const task: Promise<void> = this.routeCtrl.stopCapture().then((): void => {
      this.captureStopUnconfirmed = false;
    }).finally((): void => { this.captureStopTask = null; });
    this.captureStopTask = task;
    return task;
  }

  private async openMic(run: SessionRun, capture: number): Promise<boolean> {
    if (this.captureStopUnconfirmed) { await this.confirmCaptureStopped(); }
    if (this.run !== run || this.captureSerial !== capture) { return false; }
    return this.routeCtrl.startCapture((frame: Float32Array): void => {
      if (!this.running || this.paused || this.run !== run || this.captureSerial !== capture) {
        return;
      }
      this.emitSmoothedAudioLevel(frame);
      this.handleCapturedFrame(frame, this.stamp(run));
    });
  }

  async start(sessionId: string = ''): Promise<boolean> {
    if (this.startTask !== null) { return this.startTask; }
    if (this.running) {
      if (this.captureStopUnconfirmed) { await this.confirmCaptureStopped(); }
      return this.running;
    }
    const run: SessionRun = { sessionId: sessionId, epoch: ++this.runSerial };
    this.run = run;
    this.paused = false;
    this.vadWatchdog.reset();
    this.segmentQueue = [];
    this.playbackQueue = [];
    this.probeOwner = 0;
    this.lastTurnEndMs = 0;
    this.lastTurnCapture = -1;
    this.lastRecognitionNotice = '';
    const task: Promise<boolean> = this.startOwned(run, ++this.captureSerial);
    this.startTask = task;
    try { return await task; }
    catch (err) {
      if (this.run === run) { this.run = null; }
      throw err;
    } finally {
      if (this.startTask === task) { this.startTask = null; }
    }
  }

  private async startOwned(run: SessionRun, capture: number): Promise<boolean> {
    const ok: boolean = await this.openMic(run, capture);
    if (this.run !== run) { return false; }
    this.running = ok;
    if (!ok) { this.run = null; }
    return ok;
  }

  private invalidateRun(): void {
    this.run = null;
    this.startTask = null;
    this.resumeTask = null;
    this.running = false;
    this.paused = false;
    this.captureSerial++;
    this.recordSerial++;
    this.pendingPauseWindows = 0;
    this.probeOwner = 0;
    this.smoothedLevel = 0;
    this.segmentQueue = [];
    this.vadWatchdog.reset();
    this.cancelPlayback();
  }

  async stop(): Promise<void> {
    this.invalidateRun(); // synchronous: late partials/finals cannot edit a different session.
    this.callbacks.onBackpressureChanged(false);
    this.callbacks.onAudioLevelChanged(0);
    await this.confirmCaptureStopped();
  }

  /** Await outstanding native users before model reload/release; normal Stop need not block on ASR. */
  async waitForInferenceIdle(): Promise<void> {
    await this.segmentationLane;
    if (this.processingTask !== null) {
      await this.processingTask;
    }
  }

  private emitSmoothedAudioLevel(frame: Float32Array): void {
    let sumSq: number = 0;
    for (let i = 0; i < frame.length; i += 2) {
      const s: number = frame[i];
      sumSq += s * s;
    }
    const rms: number = frame.length > 0 ? Math.sqrt((sumSq * 2) / frame.length) : 0;
    const normalized: number = Math.min(1.0, Math.max(0.0, (rms - 0.004) * 9.5));
    const alpha: number = normalized > this.smoothedLevel ? 0.55 : 0.22;
    this.smoothedLevel = this.smoothedLevel * (1 - alpha) + normalized * alpha;
    const now: number = Date.now();
    if (now - this.lastLevelEmitMs >= 45) {
      this.lastLevelEmitMs = now;
      this.callbacks.onAudioLevelChanged(this.smoothedLevel);
    }
  }

  private enqueueRaw(audio: Float32Array, stamp: WorkStamp, pauseTail: boolean = false): void {
    this.enqueueTurn({
      samples: audio, cleanMask: new Uint8Array(0), frameHopSamples: 270,
      cleanDurationSec: audio.length / 16000, overlapRatio: 0, capturedAtMs: Date.now(),
    }, stamp, pauseTail);
  }

  private handleCapturedFrame(frame: Float32Array, stamp: WorkStamp): void {
    // 无神经分割模型时自动退化为纯 Silero-VAD 整句弹出
    if (!this.segmenter.isReady()) {
      const rawSegs: Float32Array[] = this.vadWatchdog.popFallbackVadSegments(frame);
      for (let i = 0; i < rawSegs.length; i++) {
        this.enqueueRaw(rawSegs[i], stamp);
      }
      return;
    }

    // v2.0 看门狗 + 无状态局部神经分割（HOT 温控时关闭 0.75s 周期抢切）
    const allowProbe: boolean = this.thermalTier !== 'HOT' && this.probeOwner === 0;
    const tick: WatchdogTickResult = this.vadWatchdog.acceptWatchdogFrame(frame, allowProbe);
    if (tick.flushAudio !== null) {
      this.probeOwner = 0;
      this.dispatchSegmentation(tick.flushAudio, false, stamp);
    } else if (tick.probeAudio !== null) {
      this.dispatchSegmentation(tick.probeAudio, true, stamp);
    }
  }

  private dispatchSegmentation(audio: Float32Array, probe: boolean, stamp: WorkStamp, retainTail: boolean = false): void {
    const ticket: number = probe ? ++this.nextProbe : 0;
    const version: number = this.vadWatchdog.windowVersion();
    const head: number = this.vadWatchdog.windowHead();
    if (probe) { this.probeOwner = ticket; }
    if (retainTail) { this.pendingPauseWindows++; }
    const allowed = (): boolean => this.owns(stamp) && (!probe || (this.probeOwner === ticket &&
      this.captureSerial === stamp.capture && this.vadWatchdog.windowVersion() === version &&
      this.vadWatchdog.windowHead() === head));
    this.segmentationLane = this.segmentationLane.then(async (): Promise<void> => {
      if (!allowed()) { return; }
      const out: SegmenterOutput | null = await this.segmenter.segment(audio, probe);
      if (!allowed()) { return; }
      if (out === null || (retainTail && out.turns.length === 0)) {
        if (!probe) { this.enqueueRaw(audio, stamp, retainTail); }
        return;
      }
      if (probe) {
        if (!Number.isInteger(out.cutSample) || out.cutSample <= 0 || out.cutSample > audio.length ||
          out.turns.length === 0) { return; }
        this.vadWatchdog.consumePrefix(out.cutSample);
      }
      for (let i = 0; i < out.turns.length; i++) {
        this.enqueueTurn(out.turns[i], stamp, retainTail);
      }
    }).catch((err: Object): void => {
      if (!probe && allowed()) { this.enqueueRaw(audio, stamp, retainTail); }
      hilog.warn(DOMAIN, TAG, 'Segmentation dispatch error: %{public}s', JSON.stringify(err));
    }).finally((): void => {
      if (probe && this.probeOwner === ticket) { this.probeOwner = 0; }
      if (retainTail && this.owns(stamp)) { this.pendingPauseWindows--; }
    });
  }

  private enqueueTurn(turn: LocalTurnSegmentItem, stamp: WorkStamp, pauseTail: boolean = false): void {
    if (!this.owns(stamp)) { return; }
    if (this.segmentQueue.length >= MAX_SEGMENT_QUEUE) {
      const replace: number = this.segmentQueue.findIndex((it: QueuedTurn): boolean => !it.pauseTail);
      this.callbacks.onBackpressureChanged(true);
      if (replace >= 0) { this.segmentQueue.splice(replace, 1); }
      else if (!pauseTail) { return; }
    } else {
      this.callbacks.onBackpressureChanged(this.segmentQueue.length >= 3);
    }
    this.segmentQueue.push({ turn: turn, stamp: stamp, pauseTail: pauseTail });
    this.kickSegments();
  }

  private kickSegments(): void {
    if (this.processingTask !== null || this.segmentQueue.length === 0) { return; }
    this.processingTask = this.drainSegmentQueue().finally((): void => {
      this.processingTask = null;
      this.kickSegments();
    });
  }

  private async drainSegmentQueue(): Promise<void> {
    while (this.segmentQueue.length > 0) {
      const item: QueuedTurn = this.segmentQueue.shift()!;
      if (!this.owns(item.stamp)) { continue; }
      this.callbacks.onBackpressureChanged(this.segmentQueue.length >= 3);
      try {
        await this.processSingleTurn(item.turn, item.stamp);
      } catch (err) {
        hilog.error(DOMAIN, TAG, 'Turn processing failed: %{public}s', JSON.stringify(err));
      }
    }
  }

  private async processSingleTurn(turn: LocalTurnSegmentItem, stamp: WorkStamp): Promise<void> {
    const turnDurMs: number = Math.round((turn.samples.length / 16000.0) * 1000);
    const gapFromPrevMs: number = this.lastTurnCapture === stamp.capture && this.lastTurnEndMs > 0
      ? Math.max(0, (turn.capturedAtMs - turnDurMs) - this.lastTurnEndMs)
      : 99999;
    this.lastTurnEndMs = turn.capturedAtMs;
    this.lastTurnCapture = stamp.capture;

    const itemId: number = this.idCounter++;
    let asrMs: number = 0;
    let speakerMs: number = 0;
    let liveRecord: SubtitleRecord | null = null;
    let lastAsrUiMs: number = 0;
    let acceptAsrPartial: boolean = true;
    const hotwordRevision: number = this.hotwordRevision;

    // 1. 跨线程真并行：Fun-ASR 流式原文 ∥ 掩码提纯麒麟 NPU CAM++
    const asrPromise: Promise<AsrAdapterResult> = (async (): Promise<AsrAdapterResult> => {
      const t0: number = Date.now();
      const out: AsrAdapterResult = await this.asrEngine.recognize(
        turn.samples,
        this.lockedSourceLang,
        this.hotwordsCsv,
        (partialText: string): void => {
          if (!acceptAsrPartial || !this.owns(stamp)) { return; }
          const cleanPartial: string = partialText.trim();
          if (cleanPartial.length === 0) {
            return;
          }
          const now: number = Date.now();
          if (liveRecord === null) {
            liveRecord = new SubtitleRecord(
              itemId,
              'OTHER',
              this.lockedSourceLang === 'auto' ? 'und' : this.lockedSourceLang,
              cleanPartial,
              null,
              true,
              null,
              null,
              null,
              now
            );
            this.subtitles = this.subtitles.concat([liveRecord]);
            lastAsrUiMs = now;
            this.callbacks.onSubtitlesChanged(this.subtitles);
          } else if (now - lastAsrUiMs >= 45) {
            lastAsrUiMs = now;
            liveRecord.originalText = cleanPartial;
          }
        }
      );
      acceptAsrPartial = false;
      asrMs = Date.now() - t0;
      return out;
    })().catch((err: Object): AsrAdapterResult => {
      acceptAsrPartial = false;
      hilog.error(DOMAIN, TAG, 'ASR failed: %{public}s', JSON.stringify(err));
      return { text: '', detectedLang: 'und', backend: 'error' };
    });

    const spkPromise: Promise<SpeakerExtractOutput | null> = (async (): Promise<SpeakerExtractOutput | null> => {
      // 解绑本人声纹：只要启用本人过滤或多人聚类就提取纯净声纹
      const needSpeaker: boolean =
        this.speakerEngine.isReady() &&
        (this.multiSpeakerEnabled || (this.voiceprintEnabled && this.selfAnchors.length > 0));
      if (!needSpeaker) {
        return null;
      }
      const t0: number = Date.now();
      const out: SpeakerExtractOutput | null = await this.speakerEngine.extractMasked(
        turn.samples,
        turn.cleanMask,
        turn.frameHopSamples
      );
      speakerMs = Date.now() - t0;
      return out;
    })().catch((err: Object): SpeakerExtractOutput | null => {
      hilog.warn(DOMAIN, TAG, 'Speaker extraction failed: %{public}s', JSON.stringify(err));
      return null;
    });

    const results: [AsrAdapterResult, SpeakerExtractOutput | null] = await Promise.all([asrPromise, spkPromise]);
    if (!this.owns(stamp)) { return; }
    const asr: AsrAdapterResult = results[0];
    if (asr.notice !== undefined && this.hotwordRevision === hotwordRevision && this.lastRecognitionNotice !== asr.notice) {
      this.lastRecognitionNotice = asr.notice;
      if (this.callbacks.onRecognitionError !== undefined) { this.callbacks.onRecognitionError(asr.notice); }
    }
    const spkOut: SpeakerExtractOutput | null = results[1];

    if (asr.text.trim().length === 0) {
      if (liveRecord !== null) {
        this.subtitles = this.subtitles.filter((it: SubtitleRecord): boolean => it.id !== itemId);
        this.callbacks.onSubtitlesChanged(this.subtitles);
      }
      return;
    }

    // 2. 本人双语多锚点过滤 + LID 联合裁决
    const emb: Float32Array | null = spkOut !== null ? spkOut.embedding : null;
    const effectiveCleanSec: number = spkOut !== null && spkOut.cleanDurationSec > 0
      ? spkOut.cleanDurationSec
      : turn.cleanDurationSec;
    const selfSim: number | null = SpeakerTracker.maxAnchorSimilarity(emb, this.selfAnchors);
    const decision: SpeakerDecisionResult = SpeakerTracker.decideSelfOrOther(
      asr.detectedLang,
      this.targetLang.code,
      effectiveCleanSec,
      selfSim,
      this.voiceprintEnabled && this.selfAnchors.length > 0,
      this.sensitivity,
      asr.languageBasis === 'manual' || asr.languageBasis === 'script'
    );

    // 3. 双轨说话人聚类（快轨在线匹配 + 慢轨后台 AHC 重聚）
    let assignedSpeakerId: string | null = null;
    if (decision.role === 'OTHER' && this.multiSpeakerEnabled) {
      const outcome: SpeakerAssignOutcome = this.speakerTracker.assignOtherSpeaker(
        itemId,
        emb,
        effectiveCleanSec,
        turn.overlapRatio,
        spkOut !== null ? spkOut.lowQuality : false
      );
      assignedSpeakerId = outcome.speakerId;
      if (outcome.merges.length > 0) {
        this.applyClusterMergesToHistory(outcome.merges);
      }
      this.callbacks.onSpeakersChanged(this.speakerTracker.profileList());
    }

    // 4. 同说话人语义碎片续接：避免神经分割偶发过切把同一句话拆成两个气泡
    const prevRecord: SubtitleRecord | null = this.findPreviousCommittedRecord(itemId);
    const mergeIntoPrev: boolean = SpeakerTracker.shouldMergeWithPrevious(
      prevRecord,
      decision.role,
      assignedSpeakerId,
      gapFromPrevMs
    );

    let activeRecord: SubtitleRecord;
    let basePrevTranslation: string = '';
    const existingIdx: number = this.subtitles.findIndex((it: SubtitleRecord): boolean => it.id === itemId);
    const existingLive: SubtitleRecord | null = existingIdx >= 0 ? this.subtitles[existingIdx] : null;
    if (mergeIntoPrev && prevRecord !== null) {
      if (existingLive !== null) {
        this.subtitles = this.subtitles.filter((it: SubtitleRecord): boolean => it.id !== itemId);
      }
      const sep: string = asr.detectedLang === 'en' ? ' ' : '';
      prevRecord.originalText = `${prevRecord.originalText}${sep}${asr.text}`;
      prevRecord.isTranslating = decision.shouldTranslate;
      basePrevTranslation = prevRecord.translatedText !== null ? prevRecord.translatedText : '';
      activeRecord = prevRecord;
    } else if (existingLive !== null) {
      existingLive.role = decision.role;
      existingLive.detectedLang = asr.detectedLang;
      existingLive.originalText = asr.text;
      existingLive.isTranslating = decision.shouldTranslate;
      existingLive.speakerId = assignedSpeakerId;
      activeRecord = existingLive;
    } else {
      activeRecord = new SubtitleRecord(
        itemId,
        decision.role,
        asr.detectedLang,
        asr.text,
        null,
        decision.shouldTranslate,
        assignedSpeakerId,
        null,
        null,
        Date.now()
      );
      this.subtitles = this.subtitles.concat([activeRecord]);
    }
    this.callbacks.onSubtitlesChanged(this.subtitles.slice());

    if (decision.role === 'SELF' || !decision.shouldTranslate) {
      return;
    }

    // 5. Hy-MT3 流式直译（100% 命中静态指令前缀 LCP KV-Cache 复用）+ 首子句标点即刻并发播报
    const langSnap: LanguageOption = this.targetLang;
    const tMtStart: number = Date.now();
    // Several callbacks/clauses may refer to one turn, and distinct turns may merge into the same subtitle.
    const sourcePlayback: SourceTurnPlayback = { modelDeferred: false };
    let dispatchedLen: number = 0;
    let lastUiMs: number = 0;
    let acceptMtPartial: boolean = true;

    let translated: string;
    try {
      translated = await this.translatorEngine.translateStream(
        asr.text,
        langSnap,
        (partial: string): void => {
          if (!acceptMtPartial || !this.owns(stamp)) { return; }
          const now: number = Date.now();
          if (now - lastUiMs >= 40) {
            lastUiMs = now;
            activeRecord.translatedText = basePrevTranslation.length > 0
              ? `${basePrevTranslation} ${partial}`
              : partial;
          }
          const readyEnd: number = ClauseSplitter.findReadyClauseEnd(partial, dispatchedLen, langSnap.code);
          if (readyEnd > dispatchedLen) {
            const clause: string = partial.slice(dispatchedLen, readyEnd).trim();
            dispatchedLen = readyEnd;
            if (clause.length > 0) {
              this.enqueuePlayback({
                stamp: stamp,
                source: sourcePlayback,
                itemId: activeRecord.id,
                text: clause,
                lang: langSnap,
                enqueuedAtMs: turn.capturedAtMs,
              });
            }
          }
        }
      );
    } catch (err) {
      if (this.owns(stamp)) {
        activeRecord.isTranslating = false;
        this.callbacks.onSubtitlesChanged(this.subtitles.slice());
      }
      throw err;
    } finally {
      acceptMtPartial = false;
    }
    if (!this.owns(stamp)) { return; }
    const translateMs: number = Date.now() - tMtStart;
    const mtStats: TranslationMetricStats | null = this.translatorEngine.getLastStats();
    const totalSubtitleMs: number = Math.max(0, Date.now() - turn.capturedAtMs);
    activeRecord.translatedText = basePrevTranslation.length > 0
      ? `${basePrevTranslation} ${translated}`
      : translated;
    activeRecord.isTranslating = false;
    activeRecord.latencyMs = totalSubtitleMs;
    activeRecord.stageLatency = {
      asrMs: asrMs,
      speakerMs: speakerMs,
      translateMs: translateMs,
      translateTokensPerSec: mtStats !== null ? mtStats.tokensPerSec : null,
      totalSubtitleMs: totalSubtitleMs,
      totalAudioTtfaMs: null,
    };
    this.callbacks.onSubtitlesChanged(this.subtitles.slice());

    const remaining: string = dispatchedLen < translated.length
      ? translated.slice(dispatchedLen).trim()
      : (dispatchedLen === 0 ? translated.trim() : '');
    if (remaining.length > 0) {
      this.enqueuePlayback({
        stamp: stamp,
        source: sourcePlayback,
        itemId: activeRecord.id,
        text: remaining,
        lang: langSnap,
        enqueuedAtMs: turn.capturedAtMs,
      });
    }
  }

  private applyClusterMergesToHistory(merges: ClusterMergeEvent[]): void {
    for (let m = 0; m < merges.length; m++) {
      const ev: ClusterMergeEvent = merges[m];
      for (let i = 0; i < this.subtitles.length; i++) {
        if (this.subtitles[i].speakerId === ev.fromId) {
          this.subtitles[i].speakerId = ev.intoId;
        }
      }
    }
  }

  private findPreviousCommittedRecord(excludeId: number): SubtitleRecord | null {
    for (let i = this.subtitles.length - 1; i >= 0; i--) {
      if (this.subtitles[i].id !== excludeId) {
        return this.subtitles[i];
      }
    }
    return null;
  }

  private enqueuePlayback(task: PlaybackQueueItem): void {
    if (task.source.modelDeferred || !this.canSpeak(task.stamp) || !task.lang.supportsTts) { return; }
    this.playbackQueue.push(task);
    this.kickPlayback();
  }

  private kickPlayback(): void {
    if (!this.playingAudio && this.manualPlayback === 0 && this.playbackQueue.length > 0) {
      void this.drainPlaybackQueue();
    }
  }

  private isThermalHot(): boolean {
    return this.thermalTier === 'HOT';
  }

  private async drainPlaybackQueue(): Promise<void> {
    this.playingAudio = true;
    try {
      while (this.manualPlayback === 0 && this.playbackQueue.length > 0) {
        const task: PlaybackQueueItem = this.playbackQueue.shift()!;
        if (task.source.modelDeferred || !this.canSpeak(task.stamp) || Date.now() - task.enqueuedAtMs > BACKPRESSURE_DROP_MS) {
          continue;
        }
        let announcedPlaying: boolean = false;
        const clauses: string[] = ClauseSplitter.splitForStreaming(task.text);
        try {
          for (let idx = 0; idx < clauses.length; idx++) {
            if (!this.canSpeak(task.stamp) || task.source.modelDeferred) { break; }
            if (!this.ttsEngine.isReady()) {
              // Still make this first real request: TtsEngine emits the timer notice. Never retry
              // old clauses (including later MT callbacks) if the model becomes ready mid-turn.
              task.source.modelDeferred = true;
            } else if (!announcedPlaying) {
              announcedPlaying = true;
              this.callbacks.onPlayingSubtitleChanged(task.itemId);
            }
            const played: boolean = await this.ttsEngine.streamSynthesizeAndPlay(
              clauses[idx], task.lang, this.speechSpeed.rate, this.routeCtrl);
            if (!played) { break; }
          }
        } finally {
          if (announcedPlaying && this.canSpeak(task.stamp) && this.manualPlayback === 0) {
            this.callbacks.onPlayingSubtitleChanged(null);
          }
        }
      }
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'Playback failed: %{public}s', JSON.stringify(err));
    } finally {
      this.playingAudio = false;
      this.kickPlayback();
    }
  }

  async replayText(text: string, targetLang: LanguageOption, itemId: number | null = null): Promise<boolean> {
    if (text.trim().length === 0 || !targetLang.supportsTts || this.paused || this.isThermalHot()) { return false; }
    this.cancelPlayback();
    const ticket: number = this.playbackSerial;
    this.manualPlayback = ticket;
    if (itemId !== null) { this.callbacks.onPlayingSubtitleChanged(itemId); }
    try {
      const clauses: string[] = ClauseSplitter.splitForStreaming(text);
      for (let i = 0; i < clauses.length; i++) {
        if (this.manualPlayback !== ticket) { return false; }
        const played: boolean = await this.ttsEngine.streamSynthesizeAndPlay(
          clauses[i], targetLang, this.speechSpeed.rate, this.routeCtrl, undefined, true);
        if (!played) { return false; }
      }
      return this.manualPlayback === ticket;
    } finally {
      if (this.manualPlayback === ticket) {
        this.manualPlayback = 0;
        this.callbacks.onPlayingSubtitleChanged(null);
        this.kickPlayback();
      }
    }
  }

  renameSpeaker(speakerId: string, newName: string): void {
    if (this.speakerTracker.renameSpeaker(speakerId, newName)) {
      this.callbacks.onSpeakersChanged(this.speakerTracker.profileList());
      this.callbacks.onSubtitlesChanged(this.subtitles.slice());
    }
  }

  mergeSpeakers(fromId: string, intoId: string): void {
    if (this.speakerTracker.mergeSpeakers(fromId, intoId)) {
      for (let i = 0; i < this.subtitles.length; i++) {
        if (this.subtitles[i].speakerId === fromId) {
          this.subtitles[i].speakerId = intoId;
        }
      }
      this.callbacks.onSpeakersChanged(this.speakerTracker.profileList());
      this.callbacks.onSubtitlesChanged(this.subtitles.slice());
    }
  }

  clearSubtitles(): SessionClearSnapshot {
    const snap: SessionClearSnapshot = {
      subtitles: this.subtitles.slice(),
      clusterSnapshot: this.speakerTracker.snapshot(),
    };
    this.discardRecordWork();
    this.subtitles = [];
    this.speakerTracker.reset();
    this.callbacks.onSubtitlesChanged([]);
    this.callbacks.onSpeakersChanged([]);
    return snap;
  }

  private discardRecordWork(): void {
    this.recordSerial++;
    this.pendingPauseWindows = 0;
    this.segmentQueue = [];
    this.probeOwner = 0;
    this.lastTurnEndMs = 0;
    this.vadWatchdog.reset();
    this.cancelPlayback();
  }

  restoreClearedSession(snap: SessionClearSnapshot): void {
    this.discardRecordWork();
    this.subtitles = snap.subtitles.slice();
    this.speakerTracker.restore(snap.clusterSnapshot);
    this.callbacks.onSubtitlesChanged(this.subtitles);
    this.callbacks.onSpeakersChanged(this.speakerTracker.profileList());
  }

  loadSessionRecords(records: SubtitleRecord[], speakers: SessionSpeakerItem[]): void {
    // History belongs to the caller's confirmed Stop. Never fire-and-forget a physical mic close.
    if (this.running || this.startTask !== null || this.captureStopUnconfirmed) {
      throw new Error('请先确认麦克风已停止，再切换会话');
    }
    this.invalidateRun(); // Also revoke a manual replay of a stopped session.
    this.subtitles = records.slice();
    let maxId: number = 0;
    for (let i = 0; i < records.length; i++) {
      if (records[i].id > maxId) {
        maxId = records[i].id;
      }
    }
    this.idCounter = maxId + 1;
    this.speakerTracker.restoreProfiles(speakers);
    this.callbacks.onSubtitlesChanged(this.subtitles);
    this.callbacks.onSpeakersChanged(this.speakerTracker.profileList());
  }
}
