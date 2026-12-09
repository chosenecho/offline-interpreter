import { hilog } from '@kit.PerformanceAnalysisKit';
import {
  LanguageOption,
  SensitivityConfig,
  SessionSpeakerItem,
  SourceLangLockCode,
  SpeakerDecisionResult,
  SpeechSpeedConfig,
  ThermalTier,
  SubtitleRecord,
} from '../../model/InterpreterModels';
import { AudioRouteController } from '../../system/AudioRouteController';
import {
  PipelineCallbacks,
  RunIdentity,
  RunStamp,
  SessionClearSnapshot,
  SpeakerAnalysis,
  SpeakerClusterOutcome,
  SpeechSegment,
  Transcript,
  TranslationChunk,
  Utterance,
} from '../contracts/PipelineTypes';
import { AsrLayer, QwenSpeechStream } from '../layers/asr/AsrLayer';
import { SegmentationLayer } from '../layers/segmentation/SegmentationLayer';
import { SpeakerLayer } from '../layers/speaker/SpeakerLayer';
import { TranslationLayer } from '../layers/translation/TranslationLayer';
import { TtsLayer } from '../layers/tts/TtsLayer';
import { RoutingPolicy } from './RoutingPolicy';
import { RunContext } from './RunContext';
import { CommitTurnResult, TranscriptAssembler } from './TranscriptAssembler';

const DOMAIN: number = 0x3212;
const TAG: string = 'PipelineCoord';
const CONTINUATION_HOLD_MS: number = 800;

interface SpeechOptions {
  language: SourceLangLockCode;
  context: string;
  revision: number;
}

interface LiveRecognition {
  start: number;
  end: number;
  itemId: number;
  stamp: RunStamp;
  stream: QwenSpeechStream;
}

/**
 * 端侧离线同声传译核心编排器：
 * - 串联 5 个单职责层（切分层 → ASR ∥ 说话人层 → 翻译层 → TTS 播报层）；
 * - ASR+声纹完成后立刻投递 Utterance 到异步翻译队列，不再阻塞下一段识别；
 * - 集中承接跨层决策（RoutingPolicy 本人/翻译判定）与字幕碎片聚合（TranscriptAssembler）。
 */
export class PipelineCoordinator {
  private readonly routeCtrl: AudioRouteController;
  private readonly segmentationLayer: SegmentationLayer;
  private readonly asrLayer: AsrLayer;
  private readonly speakerLayer: SpeakerLayer;
  private readonly translationLayer: TranslationLayer;
  private readonly ttsLayer: TtsLayer;
  private readonly callbacks: PipelineCallbacks;

  private readonly runContext: RunContext = new RunContext();
  private readonly assembler: TranscriptAssembler;

  private targetLang: LanguageOption;
  private lockedSourceLang: SourceLangLockCode = 'auto';
  private hotwordsCsv: string = '';
  private sensitivity: SensitivityConfig;

  private smoothedLevel: number = 0;
  private lastLevelEmitMs: number = 0;
  private lastRecognitionNotice: string = '';
  private hotwordRevision: number = 0;
  private startTask: Promise<boolean> | null = null;
  private resumeTask: Promise<boolean> | null = null;
  private captureStopTask: Promise<void> | null = null;
  private captureStopUnconfirmed: boolean = false;
  private processingTask: Promise<void> | null = null;
  private segmentQueue: SpeechSegment[] = [];
  private live: Map<number, LiveRecognition> = new Map<number, LiveRecognition>();
  private decoding: Map<number, QwenSpeechStream> = new Map<number, QwenSpeechStream>();
  private speechOptions: WeakMap<RunStamp, SpeechOptions> = new WeakMap<RunStamp, SpeechOptions>();

  constructor(
    routeCtrl: AudioRouteController,
    segmentationLayer: SegmentationLayer,
    asrLayer: AsrLayer,
    speakerLayer: SpeakerLayer,
    translationLayer: TranslationLayer,
    ttsLayer: TtsLayer,
    initLang: LanguageOption,
    initSens: SensitivityConfig,
    initSpeed: SpeechSpeedConfig,
    callbacks: PipelineCallbacks
  ) {
    this.routeCtrl = routeCtrl;
    this.segmentationLayer = segmentationLayer;
    this.asrLayer = asrLayer;
    this.speakerLayer = speakerLayer;
    this.translationLayer = translationLayer;
    this.ttsLayer = ttsLayer;
    this.targetLang = initLang;
    this.sensitivity = initSens;
    this.callbacks = callbacks;

    this.ttsLayer.setSpeechSpeed(initSpeed);
    this.ttsLayer.setOnPlayingSubtitleChanged((itemId: number | null): void => {
      this.callbacks.onPlayingSubtitleChanged(itemId);
    });
    this.assembler = new TranscriptAssembler(CONTINUATION_HOLD_MS, (utt: Utterance): void => {
      this.enqueueTranslation(utt);
    });
    this.segmentationLayer.setLiveSpeechSink({
      append: (id: number, stamp: RunStamp, start: number, pcm: Float32Array): void => {
        this.acceptLive(id, stamp, start, pcm);
      },
      discard: (id: number): void => { this.dropLive(id); }
    });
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
    this.ttsLayer.setSpeechSpeed(speed);
  }

  private cancelPlayback(): void {
    this.runContext.bumpPlayback();
    this.ttsLayer.cancelPlayback();
  }

  setMuted(muted: boolean): void {
    this.runContext.setMuted(muted);
    this.ttsLayer.setMuted(muted);
    if (muted) {
      this.runContext.bumpPlayback();
    }
  }

  setSelfVoiceprints(anchors: Float32Array[]): void {
    this.speakerLayer.setSelfVoiceprints(anchors);
  }

  setVoiceprintEnabled(enabled: boolean): void {
    this.speakerLayer.setVoiceprintEnabled(enabled);
  }

  setMultiSpeakerEnabled(enabled: boolean): void {
    this.speakerLayer.setMultiSpeakerEnabled(enabled);
  }

  setThermalTier(tier: ThermalTier): void {
    this.runContext.setThermalTier(tier);
    this.ttsLayer.setThermalTier(tier);
    if (tier === 'HOT') {
      this.runContext.bumpPlayback();
    }
  }

  isRunning(): boolean {
    return this.runContext.isRunning();
  }

  async setPaused(paused: boolean): Promise<boolean> {
    const run: RunIdentity | null = this.runContext.getCurrentRun();
    if (!this.runContext.isRunning() || run === null) {
      return false;
    }
    if (this.runContext.isPaused() === paused) {
      if (paused && (this.resumeTask !== null || this.captureStopUnconfirmed)) {
        this.runContext.bumpCapture();
        this.resumeTask = null;
        await this.confirmCaptureStopped();
      }
      return this.runContext.getCurrentRun() === run;
    }
    if (paused) {
      const stamp: RunStamp = this.runContext.stamp(run);
      this.runContext.setPaused(true);
      this.runContext.bumpCapture();
      this.cancelPlayback();
      this.smoothedLevel = 0;
      this.callbacks.onAudioLevelChanged(0);
      const flushed: Utterance | null = this.assembler.flushHeld();
      if (flushed !== null) {
        this.enqueueTranslation(flushed);
      }
      const stopping: Promise<void> = this.confirmCaptureStopped();
      try {
        this.segmentationLayer.drainPauseTail(
          stamp,
          (): boolean => this.runContext.owns(stamp),
          (): boolean => this.runContext.matchesCapture(stamp),
          (seg: SpeechSegment): void => {
            this.enqueueSegment(seg);
          }
        );
      } finally {
        await stopping;
      }
      return this.runContext.getCurrentRun() === run;
    }
    if (this.resumeTask !== null) {
      return this.resumeTask;
    }
    this.segmentationLayer.reset();
    const task: Promise<boolean> = this.resumeOwned(run, this.runContext.bumpCapture());
    this.resumeTask = task;
    try {
      return await task;
    } finally {
      if (this.resumeTask === task) {
        this.resumeTask = null;
      }
    }
  }

  private async resumeOwned(run: RunIdentity, capture: number): Promise<boolean> {
    const ok: boolean = await this.openMic(run, capture);
    if (this.runContext.getCurrentRun() !== run || this.runContext.getCaptureSerial() !== capture) {
      return false;
    }
    this.runContext.setPaused(!ok);
    return ok;
  }

  private confirmCaptureStopped(): Promise<void> {
    if (this.captureStopTask !== null) {
      return this.captureStopTask;
    }
    this.captureStopUnconfirmed = true;
    const task: Promise<void> = this.routeCtrl.stopCapture().then((): void => {
      this.captureStopUnconfirmed = false;
    }).finally((): void => {
      this.captureStopTask = null;
    });
    this.captureStopTask = task;
    return task;
  }

  private async openMic(run: RunIdentity, capture: number): Promise<boolean> {
    if (this.captureStopUnconfirmed) {
      await this.confirmCaptureStopped();
    }
    if (this.runContext.getCurrentRun() !== run || this.runContext.getCaptureSerial() !== capture) {
      return false;
    }
    return this.routeCtrl.startCapture((frame: Float32Array): void => {
      if (
        !this.runContext.isRunning() ||
        this.runContext.isPaused() ||
        this.runContext.getCurrentRun() !== run ||
        this.runContext.getCaptureSerial() !== capture
      ) {
        return;
      }
      this.emitSmoothedAudioLevel(frame);
      const stamp: RunStamp = this.runContext.stamp(run);
      this.segmentationLayer.acceptFrame(
        frame,
        stamp,
        !this.runContext.isThermalHot(),
        (): boolean => this.runContext.owns(stamp),
        (): boolean => this.runContext.matchesCapture(stamp),
        (seg: SpeechSegment): void => {
          this.enqueueSegment(seg);
        }
      );
    });
  }

  async start(sessionId: string = ''): Promise<boolean> {
    if (this.startTask !== null) {
      return this.startTask;
    }
    if (this.runContext.isRunning()) {
      if (this.captureStopUnconfirmed) {
        await this.confirmCaptureStopped();
      }
      return this.runContext.isRunning();
    }
    const run: RunIdentity = this.runContext.beginRun(sessionId);
    this.segmentationLayer.reset();
    this.segmentQueue = [];
    this.translationLayer.clearPending();
    this.assembler.cancelHeld();
    this.assembler.resetTiming();
    this.lastRecognitionNotice = '';
    const task: Promise<boolean> = this.startOwned(run, this.runContext.bumpCapture());
    this.startTask = task;
    try {
      return await task;
    } catch (err) {
      this.runContext.clearRunIf(run);
      const failure: Error = err instanceof Error ? err : new Error(String(err));
      throw failure;
    } finally {
      if (this.startTask === task) {
        this.startTask = null;
      }
    }
  }

  private async startOwned(run: RunIdentity, capture: number): Promise<boolean> {
    const ok: boolean = await this.openMic(run, capture);
    return this.runContext.markRunning(ok, run);
  }

  private invalidateRun(): void {
    this.runContext.invalidateRun();
    this.cancelAsrWork();
    this.startTask = null;
    this.resumeTask = null;
    this.smoothedLevel = 0;
    this.segmentQueue = [];
    this.assembler.cancelHeld();
    this.assembler.resetTiming();
    this.translationLayer.clearPending();
    this.segmentationLayer.reset(true);
    this.ttsLayer.cancelPlayback();
  }

  async stop(): Promise<void> {
    this.invalidateRun();
    this.callbacks.onBackpressureChanged(false);
    this.callbacks.onAudioLevelChanged(0);
    await this.confirmCaptureStopped();
  }

  async waitForInferenceIdle(): Promise<void> {
    await this.segmentationLayer.waitIdle();
    if (this.processingTask !== null) {
      await this.processingTask;
    }
    await this.asrLayer.waitIdle();
    await this.translationLayer.waitIdle();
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

  private getOptions(stamp: RunStamp): SpeechOptions {
    let settings: SpeechOptions | undefined = this.speechOptions.get(stamp);
    if (settings === undefined) {
      settings = { language: this.lockedSourceLang, context: this.hotwordsCsv, revision: this.hotwordRevision };
      this.speechOptions.set(stamp, settings);
    }
    return settings;
  }

  private acceptLive(id: number, stamp: RunStamp, start: number, pcm: Float32Array): void {
    if (!this.runContext.owns(stamp)) { return; }
    let slot: LiveRecognition | undefined = this.live.get(id);
    if (slot === undefined) {
      const itemId: number = this.assembler.allocateRecordId();
      const settings: SpeechOptions = this.getOptions(stamp);
      const stream: QwenSpeechStream = this.asrLayer.open(itemId, settings.language, settings.context,
        (t: Transcript): void => {
          if (!this.live.has(id) || !this.runContext.owns(stamp) || !this.runContext.matchesCapture(stamp) ||
            this.runContext.isPaused()) { return; }
          if (this.assembler.upsertLivePartial(itemId, t.text, t.lang)) {
            this.callbacks.onSubtitlesChanged(this.assembler.getSubtitles());
          }
        });
      slot = { start: start, end: start, itemId: itemId, stamp: stamp, stream: stream };
      this.live.set(id, slot);
      this.decoding.set(itemId, stream);
    }
    if (slot.stamp !== stamp || slot.end !== start) {
      this.dropLive(id);
      throw new Error('Qwen ASR capture range is discontinuous');
    }
    slot.stream.append(pcm);
    slot.end += pcm.length;
  }

  private dropLive(id: number): void {
    const slot: LiveRecognition | undefined = this.live.get(id);
    if (slot === undefined) { return; }
    this.live.delete(id);
    slot.stream.cancel();
    this.decoding.delete(slot.itemId);
    if (this.assembler.discardLivePartial(slot.itemId)) {
      this.callbacks.onSubtitlesChanged(this.assembler.getSubtitles());
    }
  }

  private cancelAsrWork(): void {
    let changed: boolean = false;
    this.decoding.forEach((stream: QwenSpeechStream, id: number): void => {
      stream.cancel();
      if (this.assembler.discardLivePartial(id)) { changed = true; }
    });
    this.live.clear();
    this.decoding.clear();
    if (changed) { this.callbacks.onSubtitlesChanged(this.assembler.getSubtitles()); }
  }

  private exactStream(seg: SpeechSegment): LiveRecognition | undefined {
    const range = seg.asrRange;
    if (range === undefined || range.streamId <= 0) { return undefined; }
    const slot: LiveRecognition | undefined = this.live.get(range.streamId);
    if (slot === undefined) { return undefined; }
    if (seg.stamp !== slot.stamp || range.startSample !== slot.start || range.endSample !== slot.end ||
      seg.samples.length !== range.endSample - range.startSample) {
      this.dropLive(range.streamId);
      return undefined;
    }
    return slot;
  }

  private enqueueSegment(seg: SpeechSegment): void {
    if (!this.runContext.owns(seg.stamp)) { return; }
    // Flush tail audio even when a previous speaker is still being routed.
    const slot: LiveRecognition | undefined = this.exactStream(seg);
    if (slot !== undefined) { slot.stream.finish(); }
    this.callbacks.onBackpressureChanged(this.segmentQueue.length >= 3);
    this.segmentQueue.push(seg);
    this.kickSegments();
  }

  private kickSegments(): void {
    if (this.processingTask !== null || this.segmentQueue.length === 0) {
      return;
    }
    this.processingTask = this.drainSegmentQueue().finally((): void => {
      this.processingTask = null;
      this.kickSegments();
    });
  }

  private async drainSegmentQueue(): Promise<void> {
    while (this.segmentQueue.length > 0) {
      const seg: SpeechSegment = this.segmentQueue.shift()!;
      if (!this.runContext.owns(seg.stamp)) {
        continue;
      }
      this.callbacks.onBackpressureChanged(this.segmentQueue.length >= 3);
      try {
        await this.processSegment(seg);
      } catch (err) {
        hilog.error(DOMAIN, TAG, 'Segment processing failed: %{public}s', JSON.stringify(err));
      }
    }
  }

  private async processSegment(seg: SpeechSegment): Promise<void> {
    const turnDurMs: number = Math.round((seg.samples.length / 16000.0) * 1000);
    const slot: LiveRecognition | undefined = this.exactStream(seg);
    const itemId: number = slot !== undefined ? slot.itemId : this.assembler.allocateRecordId();
    const settings: SpeechOptions = this.getOptions(seg.stamp);
    const hotwordRevision: number = settings.revision;
    const stream: QwenSpeechStream = slot !== undefined ? slot.stream :
      this.asrLayer.open(itemId, settings.language, settings.context);
    if (slot === undefined) {
      // A delayed speaker split invalidated cumulative text; decode only the
      // real samples belonging to this turn, never slice text between people.
      this.decoding.set(itemId, stream);
      stream.append(seg.samples);
    }
    const asrPromise: Promise<Transcript> = stream.finish().catch((err: Object): Transcript => {
      const failed: Transcript = {
        segmentId: seg.segmentId, text: '', partial: false, lang: 'und', langBasis: 'unknown',
        backend: 'error', asrMs: 0, notice: String(err),
      };
      return failed;
    });

    const spkPromise: Promise<SpeakerAnalysis> = this.speakerLayer.analyze(seg).catch((err: Object): SpeakerAnalysis => {
      hilog.warn(DOMAIN, TAG, 'Speaker analysis failed: %{public}s', JSON.stringify(err));
      return {
        segmentId: seg.segmentId,
        embedding: null,
        selfSimilarity: null,
        cleanSec: seg.cleanDurationSec,
        overlapRatio: seg.overlapRatio,
        lowQuality: false,
        speakerMs: 0,
      };
    });

    const results: [Transcript, SpeakerAnalysis] = await Promise.all([asrPromise, spkPromise]);
    if (this.decoding.get(itemId) === stream) { this.decoding.delete(itemId); }
    if (slot !== undefined && seg.asrRange !== undefined && this.live.get(seg.asrRange.streamId) === slot) {
      this.live.delete(seg.asrRange.streamId);
    }
    if (!this.runContext.owns(seg.stamp)) {
      return;
    }
    const transcript: Transcript = results[0];
    const analysis: SpeakerAnalysis = results[1];

    if (
      transcript.notice !== undefined &&
      this.hotwordRevision === hotwordRevision &&
      this.lastRecognitionNotice !== transcript.notice
    ) {
      this.lastRecognitionNotice = transcript.notice;
      if (this.callbacks.onRecognitionError !== undefined) {
        this.callbacks.onRecognitionError(transcript.notice);
      }
    }

    if (transcript.text.trim().length === 0) {
      if (this.assembler.discardLivePartial(itemId)) {
        this.callbacks.onSubtitlesChanged(this.assembler.getSubtitles());
      }
      return;
    }

    // 2. 编排层跨层裁决：联合 ASR 语种 + 声纹相似度判定 SELF/OTHER 与是否翻译
    const decision: SpeakerDecisionResult = RoutingPolicy.decide(
      transcript,
      analysis,
      this.targetLang.code,
      this.speakerLayer.hasActiveSelfVoiceprint(),
      this.sensitivity
    );

    // 3. ③ 说话人层纯声学聚类
    let assignedSpeakerId: string | null = null;
    if (decision.role === 'OTHER') {
      const outcome: SpeakerClusterOutcome = this.speakerLayer.assignCluster(itemId, analysis);
      assignedSpeakerId = outcome.speakerId;
      this.assembler.applySpeakerRevisions(outcome.revisions);
      this.callbacks.onSpeakersChanged(this.speakerLayer.profileList());
    }

    // 4. 编排层字幕聚合与未闭合碎片短暂续接
    const commit: CommitTurnResult = this.assembler.commitTurn({
      itemId: itemId,
      transcript: transcript,
      decision: decision,
      speakerId: assignedSpeakerId,
      stamp: seg.stamp,
      targetLang: this.targetLang,
      turnDurMs: turnDurMs,
      turnCapturedAtMs: seg.capturedAtMs,
      speakerMs: analysis.speakerMs,
      pauseTail: seg.pauseTail,
    });
    if (commit.subtitlesChanged) {
      this.callbacks.onSubtitlesChanged(this.assembler.getSubtitles().slice());
    }

    if (commit.flushedHeld !== null) {
      this.enqueueTranslation(commit.flushedHeld);
    }
    if (commit.emitted !== null) {
      this.enqueueTranslation(commit.emitted);
    }
  }

  private enqueueTranslation(utt: Utterance): void {
    if (!this.runContext.owns(utt.stamp)) {
      return;
    }
    this.translationLayer.enqueue(
      utt,
      (): boolean => this.runContext.owns(utt.stamp),
      (chunk: TranslationChunk): void => {
        if (!this.runContext.owns(utt.stamp)) {
          return;
        }
        const shouldNotify: boolean = this.assembler.applyTranslationChunk(chunk);
        if (shouldNotify) {
          this.callbacks.onSubtitlesChanged(this.assembler.getSubtitles().slice());
        }
        this.ttsLayer.onTranslationChunk(
          chunk,
          utt.targetLang,
          utt.stamp,
          (s: RunStamp): boolean => this.runContext.canSpeak(s)
        );
      },
      (failedUtt: Utterance, err: Error): void => {
        hilog.error(DOMAIN, TAG, 'Translation failed: %{public}s', JSON.stringify(err));
        if (this.runContext.owns(failedUtt.stamp) && this.assembler.markTranslationFailed(failedUtt)) {
          this.callbacks.onSubtitlesChanged(this.assembler.getSubtitles().slice());
        }
      }
    );
  }

  async replayText(text: string, targetLang: LanguageOption, itemId: number | null = null): Promise<boolean> {
    return this.ttsLayer.replayText(
      text,
      targetLang,
      itemId,
      (): boolean => !this.runContext.isPaused() && !this.runContext.isThermalHot()
    );
  }

  renameSpeaker(speakerId: string, newName: string): void {
    if (this.speakerLayer.renameSpeaker(speakerId, newName)) {
      this.callbacks.onSpeakersChanged(this.speakerLayer.profileList());
      this.callbacks.onSubtitlesChanged(this.assembler.getSubtitles().slice());
    }
  }

  mergeSpeakers(fromId: string, intoId: string): void {
    if (this.speakerLayer.mergeSpeakers(fromId, intoId)) {
      this.assembler.applySpeakerRevisions([{ fromId: fromId, intoId: intoId }]);
      this.callbacks.onSpeakersChanged(this.speakerLayer.profileList());
      this.callbacks.onSubtitlesChanged(this.assembler.getSubtitles().slice());
    }
  }

  getCommittedSubtitles(): SubtitleRecord[] { return this.assembler.getCommittedSubtitles(); }

  clearSubtitles(): SessionClearSnapshot {
    this.discardRecordWork();
    const prevSubtitles: SubtitleRecord[] = this.assembler.clear();
    const snap: SessionClearSnapshot = {
      subtitles: prevSubtitles,
      clusterSnapshot: this.speakerLayer.snapshot(),
    };
    this.speakerLayer.reset();
    this.callbacks.onSubtitlesChanged([]);
    this.callbacks.onSpeakersChanged([]);
    return snap;
  }

  private discardRecordWork(): void {
    this.runContext.bumpRecords();
    this.cancelAsrWork();
    this.segmentQueue = [];
    this.assembler.cancelHeld();
    this.assembler.resetTiming();
    this.translationLayer.clearPending();
    this.segmentationLayer.reset(true);
    this.cancelPlayback();
  }

  restoreClearedSession(snap: SessionClearSnapshot): void {
    this.discardRecordWork();
    this.assembler.restore(snap.subtitles);
    this.speakerLayer.restore(snap.clusterSnapshot);
    this.callbacks.onSubtitlesChanged(this.assembler.getSubtitles());
    this.callbacks.onSpeakersChanged(this.speakerLayer.profileList());
  }

  loadSessionRecords(records: SubtitleRecord[], speakers: SessionSpeakerItem[]): void {
    if (this.runContext.isRunning() || this.startTask !== null || this.captureStopUnconfirmed) {
      throw new Error('请先确认麦克风已停止，再切换会话');
    }
    this.invalidateRun();
    this.assembler.load(records);
    this.speakerLayer.restoreProfiles(speakers);
    this.callbacks.onSubtitlesChanged(this.assembler.getSubtitles());
    this.callbacks.onSpeakersChanged(this.speakerLayer.profileList());
  }
}
