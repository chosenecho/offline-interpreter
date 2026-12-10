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
  LanguageBasis,
  PipelineCallbacks,
  PipelineTelemetrySink,
  RunIdentity,
  RunStamp,
  SegmentCause,
  SessionClearSnapshot,
  SpeakerAnalysis,
  SpeakerClusterOutcome,
  SpeechSegment,
  Transcript,
  TranslationChunk,
  Utterance,
} from '../contracts/PipelineTypes';
import { AsrLayer, StreamingAsrStepOutput } from '../layers/asr/AsrLayer';
import { SegmentationLayer } from '../layers/segmentation/SegmentationLayer';
import { SpeakerLayer } from '../layers/speaker/SpeakerLayer';
import { TranslationLayer } from '../layers/translation/TranslationLayer';
import { TtsLayer } from '../layers/tts/TtsLayer';
import { AudioSource, MicAudioSource } from './AudioSource';
import { RoutingPolicy } from './RoutingPolicy';
import { RunContext } from './RunContext';
import { CommittedSentence, SentenceCommitter, SentenceCommitUpdate, SoftResetHint } from './SentenceCommitter';
import { CommitSentenceResult, TranscriptAssembler } from './TranscriptAssembler';

const DOMAIN: number = 0x3212;
const TAG: string = 'PipelineCoord';
const MAX_SEGMENT_QUEUE: number = 6;
const CONTINUATION_HOLD_MS: number = 180;
const SAMPLE_RATE: number = 16000;
const FIRST_STREAM_HOP_SAMPLES: number = 12800;         // 0.8 s 首字极速上屏步长
const STEADY_STREAM_HOP_SAMPLES: number = 16000;        // 1.0 s 常规空闲刷新步长（P3 降占空比）
const BUSY_STREAM_HOP_SAMPLES: number = 24000;          // 1.5 s 常规翻译进行中步长，留足大核时间窗口防饥饿
const BUSY_ASR_COOLDOWN_MS: number = 700;               // 常规翻译进行中让出 >=700ms 窗口
const WARM_STEADY_STREAM_HOP_SAMPLES: number = 24000;   // 1.5 s 机身偏温态空闲步长
const WARM_BUSY_STREAM_HOP_SAMPLES: number = 32000;     // 2.0 s 机身偏温态忙时步长
const WARM_BUSY_ASR_COOLDOWN_MS: number = 950;          // 机身偏温态忙时冷却窗口
const SOFT_RESET_TRIGGER_SEC: number = 10.0;            // 常规态流累积 >=10s 且已有句级提交时软重置
const SOFT_RESET_MIN_SHED_SEC: number = 6.0;            // 常规态每次软重置至少剥离 >=6s 已提交音频
const WARM_SOFT_RESET_TRIGGER_SEC: number = 8.0;        // 偏温态提前至 >=8s 软重置以压低 prefill 算力
const WARM_SOFT_RESET_MIN_SHED_SEC: number = 5.0;       // 偏温态至少剥离 >=5s 已提交音频
const SOFT_RESET_MIN_CARRY_SAMPLES: number = 2400;      // 软重置保留 >=150ms 尾部音频，防止越界
const SOFT_RESET_MAX_CARRY_SEC: number = 5.0;           // 软重置重编码结转音频上限，避免大段无标点长句白算
const MAX_LIVE_PARTIAL_PUSHED_SAMPLES: number = 432000; // 27.0 s 后等待 28s 安全阀/静音收口
const MID_PROBE_FALLBACK_NO_COMMIT_SEC: number = 6.0;   // 连续 6s 无句末标点且无已提交句时才启用旧中段探测兜底

interface LiveUtteranceState {
  segmentId: number;
  itemId: number;
  activeSpeakerId: string | null;
  activeCardHasSentences: boolean;
  stamp: RunStamp;
  lockedLang: SourceLangLockCode;
  hotwordsCsv: string;
  hotwordRevision: number;
  nativeStreamId: number;
  ended: boolean;
  hadValleySplit: boolean;
  pendingChunks: Float32Array[];
  pendingSamples: number;
  pendingCarrySamples: number;
  streamBaseSample: number;
  pushedSamples: number;
  audioChunks: Float32Array[];
  audioSamples: number;
  committer: SentenceCommitter;
  lastCommitAudioSec: number;
  lastCommittedSentenceText: string;
  lastStepEndWallMs: number;
  stepsCompleted: number;
  startedAtMs: number;
}

interface PendingFinalItem {
  segment: SpeechSegment | null;
  live: LiveUtteranceState | null;
  splitDone?: boolean;
}

/**
 * 端侧离线同声传译核心编排器：
 * - 串联 5 个单职责层（切分层 → ASR ∥ 说话人层 → 翻译层 → TTS 播报层）；
 * - ASR+声纹完成后立刻投递 Utterance 到异步翻译队列，不再阻塞下一段识别；
 * - 集中承接跨层决策（RoutingPolicy 本人/翻译判定）与字幕碎片聚合（TranscriptAssembler）。
 */
export class PipelineCoordinator {
  private readonly routeCtrl: AudioRouteController;
  private readonly defaultMicSource: MicAudioSource;
  private activeAudioSource: AudioSource;
  private telemetrySink: PipelineTelemetrySink | null = null;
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
  private uiPreviewSuppressed: boolean = false;
  private startTask: Promise<boolean> | null = null;
  private resumeTask: Promise<boolean> | null = null;
  private captureStopTask: Promise<void> | null = null;
  private captureStopUnconfirmed: boolean = false;
  private processingTask: Promise<void> | null = null;
  private segmentQueue: PendingFinalItem[] = [];
  private activeUtterance: LiveUtteranceState | null = null;
  private livePartialTask: Promise<void> | null = null;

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
    this.defaultMicSource = new MicAudioSource(routeCtrl);
    this.activeAudioSource = this.defaultMicSource;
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
    this.translationLayer.setOnIdleCallback((): void => {
      this.maybeKickLivePartial();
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

  setAudioSource(source: AudioSource | null): void {
    this.activeAudioSource = source !== null ? source : this.defaultMicSource;
  }

  setTelemetrySink(sink: PipelineTelemetrySink | null): void {
    this.telemetrySink = sink;
  }

  setUiPreviewSuppressed(suppressed: boolean): void {
    if (this.uiPreviewSuppressed === suppressed) {
      return;
    }
    this.uiPreviewSuppressed = suppressed;
    if (!suppressed) {
      this.callbacks.onSubtitlesChanged(this.assembler.getSubtitles().slice());
    }
  }

  handleMemoryPressure(severe: boolean): void {
    this.translationLayer.clearCache();
    if (severe) {
      this.cancelPlayback();
    }
  }

  flushHeldForReplay(): void {
    const flushed: Utterance | null = this.assembler.flushHeld();
    if (flushed !== null) {
      this.enqueueTranslation(flushed);
    }
  }

  getCurrentSubtitles(): SubtitleRecord[] {
    return this.assembler.getSubtitles().slice();
  }

  getCurrentSpeakers(): SessionSpeakerItem[] {
    return this.speakerLayer.profileList();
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
        if (this.canUseInUtteranceStreaming()) {
          const tailSeg: SpeechSegment | null = this.segmentationLayer.drainStreamingPauseTail(stamp);
          const live: LiveUtteranceState | null = this.activeUtterance;
          this.activeUtterance = null;
          if (live !== null) {
            live.ended = true;
            this.enqueueFinalItem({ segment: tailSeg, live: live });
          } else if (tailSeg !== null) {
            this.enqueueSegment(tailSeg);
          }
        } else {
          this.segmentationLayer.drainPauseTail(
            stamp,
            (): boolean => this.runContext.owns(stamp),
            (): boolean => this.runContext.matchesCapture(stamp),
            (seg: SpeechSegment): void => {
              this.enqueueSegment(seg);
            }
          );
        }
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
    let reserved: number = this.segmentationLayer.getPendingPauseWindows();
    for (let i = 0; i < this.segmentQueue.length; i++) {
      const seg: SpeechSegment | null = this.segmentQueue[i].segment;
      if (seg !== null && seg.pauseTail) {
        reserved++;
      }
    }
    if (reserved >= MAX_SEGMENT_QUEUE) {
      await this.waitForInferenceIdle();
    }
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
    const source: AudioSource = this.activeAudioSource;
    const task: Promise<void> = source.stop().then((): void => {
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
    return this.activeAudioSource.start((frame: Float32Array): void => {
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
      if (this.canUseInUtteranceStreaming()) {
        this.segmentationLayer.acceptStreamingFrame(
          frame,
          stamp,
          {
            onUtteranceStart: (segmentId: number, uttStamp: RunStamp, preRollAudio: Float32Array): void => {
              this.handleUtteranceStart(segmentId, uttStamp, preRollAudio);
            },
            onUtteranceAudio: (segmentId: number, _uttStamp: RunStamp, liveFrame: Float32Array): void => {
              this.handleUtteranceAudio(segmentId, liveFrame);
            },
            onUtteranceEnd: (segmentId: number, seg: SpeechSegment | null, hadValleySplit: boolean): void => {
              this.handleUtteranceEnd(segmentId, seg, hadValleySplit);
            },
            onSpeakerSwitchProbe: this.speakerLayer.probeMidStreamSpeakerSwitch !== undefined
              ? (probeAudio: Float32Array): Promise<number> => {
                  const active: LiveUtteranceState | null = this.activeUtterance;
                  if (active !== null) {
                    // 一旦本轮已有句级提交，说话人切换由句界 CAM++ 精准处理；禁止中段探针回切已提交音频导致整句重复与 5s 重识别！
                    if (active.committer.getCommittedCount() > 0) {
                      return Promise.resolve(0);
                    }
                    const audioSec: number = probeAudio.length / SAMPLE_RATE;
                    if (audioSec - active.lastCommitAudioSec < MID_PROBE_FALLBACK_NO_COMMIT_SEC) {
                      return Promise.resolve(0);
                    }
                  }
                  return this.speakerLayer.probeMidStreamSpeakerSwitch!(probeAudio);
                }
              : undefined,
          },
          (): boolean => this.runContext.owns(stamp) && this.runContext.matchesCapture(stamp)
        );
      } else {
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
      }
    });
  }

  private canUseInUtteranceStreaming(): boolean {
    return this.segmentationLayer.isStreamingEndpointMode() &&
      this.asrLayer.beginStream !== undefined &&
      this.asrLayer.stepStream !== undefined;
  }

  private handleUtteranceStart(segmentId: number, stamp: RunStamp, preRollAudio: Float32Array): void {
    if (!this.runContext.owns(stamp)) {
      return;
    }
    if (this.activeUtterance !== null) {
      const stale: LiveUtteranceState = this.activeUtterance;
      this.activeUtterance = null;
      stale.ended = true;
      const changed: boolean = stale.activeCardHasSentences
        ? this.assembler.finishLiveCard(stale.itemId)
        : this.assembler.discardLivePartial(stale.itemId);
      if (changed) {
        this.callbacks.onSubtitlesChanged(this.assembler.getSubtitles().slice());
      }
      if (stale.nativeStreamId > 0 && this.asrLayer.resetStream !== undefined) {
        void this.asrLayer.resetStream(stale.nativeStreamId);
      }
    }
    const copy: Float32Array = new Float32Array(preRollAudio.length);
    copy.set(preRollAudio);
    const preRollMs: number = Math.round((copy.length / SAMPLE_RATE) * 1000);
    this.activeUtterance = {
      segmentId: segmentId,
      itemId: this.assembler.allocateRecordId(),
      activeSpeakerId: null,
      activeCardHasSentences: false,
      stamp: stamp,
      lockedLang: this.lockedSourceLang,
      hotwordsCsv: this.hotwordsCsv,
      hotwordRevision: this.hotwordRevision,
      nativeStreamId: 0,
      ended: false,
      hadValleySplit: false,
      pendingChunks: copy.length > 0 ? [copy] : [],
      pendingSamples: copy.length,
      pendingCarrySamples: 0,
      streamBaseSample: 0,
      pushedSamples: 0,
      audioChunks: copy.length > 0 ? [copy] : [],
      audioSamples: copy.length,
      committer: new SentenceCommitter(segmentId),
      lastCommitAudioSec: 0,
      lastCommittedSentenceText: '',
      lastStepEndWallMs: 0,
      stepsCompleted: 0,
      startedAtMs: Math.max(0, Date.now() - preRollMs),
    };
  }

  private handleUtteranceAudio(segmentId: number, frame: Float32Array): void {
    const live: LiveUtteranceState | null = this.activeUtterance;
    if (live === null || live.segmentId !== segmentId || live.ended || !this.runContext.owns(live.stamp)) {
      return;
    }
    const copy: Float32Array = new Float32Array(frame.length);
    copy.set(frame);
    live.pendingChunks.push(copy);
    live.pendingSamples += copy.length;
    live.audioChunks.push(copy);
    live.audioSamples += copy.length;
    this.maybeKickLivePartial();
  }

  private handleUtteranceEnd(segmentId: number, seg: SpeechSegment | null, hadValleySplit: boolean): void {
    const live: LiveUtteranceState | null = this.activeUtterance;
    if (live !== null && live.segmentId === segmentId) {
      this.activeUtterance = null;
      live.ended = true;
      live.hadValleySplit = hadValleySplit;
      this.enqueueFinalItem({ segment: seg, live: live });
      return;
    }
    if (seg !== null) {
      this.enqueueSegment(seg);
    }
  }

  private currentPartialHopSamples(live: LiveUtteranceState): number {
    if (live.stepsCompleted === 0) {
      return FIRST_STREAM_HOP_SAMPLES;
    }
    const warm: boolean = this.runContext.isThermalWarm();
    if (this.translationLayer.isBusy()) {
      return warm ? WARM_BUSY_STREAM_HOP_SAMPLES : BUSY_STREAM_HOP_SAMPLES;
    }
    return warm ? WARM_STEADY_STREAM_HOP_SAMPLES : STEADY_STREAM_HOP_SAMPLES;
  }

  private currentBusyCooldownMs(): number {
    return this.runContext.isThermalWarm() ? WARM_BUSY_ASR_COOLDOWN_MS : BUSY_ASR_COOLDOWN_MS;
  }

  private drainLivePendingSamples(live: LiveUtteranceState): Float32Array {
    const total: number = live.pendingSamples;
    if (total <= 0) {
      live.pendingChunks = [];
      live.pendingSamples = 0;
      live.pendingCarrySamples = 0;
      return new Float32Array(0);
    }
    const out: Float32Array = new Float32Array(total);
    let offset: number = 0;
    for (let i = 0; i < live.pendingChunks.length && offset < total; i++) {
      const c: Float32Array = live.pendingChunks[i];
      const take: number = Math.min(c.length, total - offset);
      out.set(c.subarray(0, take), offset);
      offset += take;
    }
    live.pendingChunks = [];
    live.pendingSamples = 0;
    live.pendingCarrySamples = 0;
    return out;
  }

  private maybeKickLivePartial(): void {
    const live: LiveUtteranceState | null = this.activeUtterance;
    if (
      live === null ||
      live.ended ||
      this.livePartialTask !== null ||
      this.processingTask !== null ||
      this.segmentQueue.length > 0 ||
      (live.streamBaseSample + live.pushedSamples) >= MAX_LIVE_PARTIAL_PUSHED_SAMPLES ||
      this.runContext.isThermalHot() ||
      !this.runContext.owns(live.stamp) ||
      !this.asrLayer.isReady()
    ) {
      return;
    }
    const needed: number = this.currentPartialHopSamples(live);
    const newPendingSamples: number = Math.max(0, live.pendingSamples - live.pendingCarrySamples);
    if (newPendingSamples < needed) {
      return;
    }
    if (
      this.translationLayer.isBusy() &&
      live.lastStepEndWallMs > 0 &&
      (Date.now() - live.lastStepEndWallMs) < this.currentBusyCooldownMs()
    ) {
      return;
    }
    const task: Promise<void> = this.runSingleLivePartial(live).finally((): void => {
      live.lastStepEndWallMs = Date.now();
      if (this.livePartialTask === task) {
        this.livePartialTask = null;
      }
      if (this.segmentQueue.length > 0) {
        this.kickSegments();
      } else {
        this.maybeKickLivePartial();
      }
    });
    this.livePartialTask = task;
  }

  private findCardSpeaker(cardId: number): string | null {
    const subs: SubtitleRecord[] = this.assembler.getSubtitles();
    for (let i = subs.length - 1; i >= 0; i--) {
      if (subs[i].id === cardId) {
        return subs[i].speakerId;
      }
    }
    return null;
  }

  private extractUncommittedTail(committedPrefix: string, fullText: string): string {
    const cleanFull: string = fullText.trimStart();
    if (committedPrefix.length === 0) {
      return cleanFull;
    }
    if (cleanFull.startsWith(committedPrefix)) {
      return cleanFull.slice(committedPrefix.length).trimStart();
    }
    const trimCommitted: string = committedPrefix.trim();
    if (cleanFull.startsWith(trimCommitted)) {
      return cleanFull.slice(trimCommitted.length).trimStart();
    }
    return '';
  }

  private sliceAudioExactSamples(
    chunks: Float32Array[],
    totalSamples: number,
    startSample: number,
    endSample: number
  ): Float32Array {
    if (totalSamples <= 0 || chunks.length === 0) {
      return new Float32Array(0);
    }
    const startIdx: number = Math.max(0, Math.min(totalSamples, Math.floor(startSample)));
    const endIdx: number = Math.max(startIdx, Math.min(totalSamples, Math.floor(endSample)));
    const len: number = endIdx - startIdx;
    if (len <= 0) {
      return new Float32Array(0);
    }
    const out: Float32Array = new Float32Array(len);
    let globalPos: number = 0;
    let writePos: number = 0;
    for (let i = 0; i < chunks.length && writePos < len; i++) {
      const c: Float32Array = chunks[i];
      const chunkEnd: number = globalPos + c.length;
      if (chunkEnd > startIdx && globalPos < endIdx) {
        const localStart: number = Math.max(0, startIdx - globalPos);
        const localEnd: number = Math.min(c.length, endIdx - globalPos);
        const copyLen: number = localEnd - localStart;
        if (copyLen > 0) {
          out.set(c.subarray(localStart, localEnd), writePos);
          writePos += copyLen;
        }
      }
      globalPos = chunkEnd;
    }
    return out;
  }

  /**
   * 在 [minSample, maxSample) 区间内扫描 40ms 滑窗（步进 20ms）能量谷，返回最低 RMS 窗口中心样本点。
   */
  private findLowestEnergyValleySample(
    chunks: Float32Array[],
    totalSamples: number,
    minSample: number,
    maxSample: number,
    fallbackSample: number
  ): number {
    const winLen: number = 640;  // 40 ms @ 16 kHz
    const hopLen: number = 320;  // 20 ms
    if (maxSample - minSample < winLen) {
      return fallbackSample;
    }
    const region: Float32Array = this.sliceAudioExactSamples(chunks, totalSamples, minSample, maxSample);
    if (region.length < winLen) {
      return fallbackSample;
    }
    let bestEnergy: number = Number.POSITIVE_INFINITY;
    let bestOffset: number = Math.max(0, Math.min(region.length - 1, fallbackSample - minSample));
    for (let off = 0; off + winLen <= region.length; off += hopLen) {
      let sumSq: number = 0;
      for (let i = 0; i < winLen; i++) {
        const s: number = region[off + i];
        sumSq += s * s;
      }
      if (sumSq < bestEnergy) {
        bestEnergy = sumSq;
        bestOffset = off + (winLen >> 1);
      }
    }
    return minSample + bestOffset;
  }

  /**
   * P3 长轮次无感软重置：
   * 当单条原生 ASR 流已累积 >= 10s（偏温态 >= 8s）且存在已提交整句时，
   * 在上一已提交句的估算声学边界附近找最低能量谷点重置流，剥离已提交历史音频以压低每步 prefill 算力与发热，
   * 同时把 [newBaseSample..oldPushedEnd) 样本级精确结转回新流 pendingChunks 头部，不丢失任意一帧语音。
   */
  private async maybeSoftResetStream(live: LiveUtteranceState): Promise<void> {
    if (
      live.nativeStreamId <= 0 ||
      live.ended ||
      !this.runContext.owns(live.stamp) ||
      this.asrLayer.resetStream === undefined ||
      this.asrLayer.beginStream === undefined ||
      live.committer.getCommittedText().length === 0
    ) {
      return;
    }
    const warm: boolean = this.runContext.isThermalWarm();
    const triggerSec: number = warm ? WARM_SOFT_RESET_TRIGGER_SEC : SOFT_RESET_TRIGGER_SEC;
    const minShedSec: number = warm ? WARM_SOFT_RESET_MIN_SHED_SEC : SOFT_RESET_MIN_SHED_SEC;
    const streamAudioSec: number = live.pushedSamples / SAMPLE_RATE;
    if (streamAudioSec < triggerSec) {
      return;
    }

    const oldBase: number = live.streamBaseSample;
    const oldPushedEnd: number = oldBase + live.pushedSamples;
    const hint: SoftResetHint = live.committer.getSoftResetHint();
    const shedSec: number = hint.estBoundarySec - (oldBase / SAMPLE_RATE);
    if (shedSec < minShedSec) {
      return;
    }

    const hardMin: number = oldBase + Math.max(64000, Math.round((minShedSec - 1.0) * SAMPLE_RATE));
    const hardMax: number = oldPushedEnd - SOFT_RESET_MIN_CARRY_SAMPLES;
    if (hardMin >= hardMax) {
      return;
    }
    const searchMin: number = Math.max(hardMin, Math.min(hardMax, Math.floor(hint.minSearchSec * SAMPLE_RATE)));
    const searchMax: number = Math.max(searchMin, Math.min(hardMax, Math.ceil(hint.maxSearchSec * SAMPLE_RATE)));
    const fallbackSample: number = Math.max(hardMin, Math.min(hardMax, Math.round(hint.estBoundarySec * SAMPLE_RATE)));
    const newBaseSample: number = this.findLowestEnergyValleySample(
      live.audioChunks,
      live.audioSamples,
      searchMin,
      searchMax,
      fallbackSample
    );

    const carrySamples: number = oldPushedEnd - newBaseSample;
    if (carrySamples < SOFT_RESET_MIN_CARRY_SAMPLES || (carrySamples / SAMPLE_RATE) > SOFT_RESET_MAX_CARRY_SEC) {
      return;
    }

    const carryAudio: Float32Array = this.sliceAudioExactSamples(
      live.audioChunks,
      live.audioSamples,
      newBaseSample,
      oldPushedEnd
    );
    const oldStreamId: number = live.nativeStreamId;
    live.nativeStreamId = 0;
    await this.asrLayer.resetStream(oldStreamId);
    if (live.ended || !this.runContext.owns(live.stamp)) {
      return;
    }
    const newStreamId: number = await this.asrLayer.beginStream(live.lockedLang, live.hotwordsCsv);
    if (newStreamId <= 0) {
      return;
    }
    if (live.ended || !this.runContext.owns(live.stamp)) {
      await this.asrLayer.resetStream(newStreamId);
      return;
    }

    live.nativeStreamId = newStreamId;
    if (carryAudio.length > 0) {
      live.pendingChunks.unshift(carryAudio);
      live.pendingSamples += carryAudio.length;
    }
    live.pendingCarrySamples = carryAudio.length;
    live.streamBaseSample = newBaseSample;
    live.pushedSamples = 0;
    const newBaseSec: number = newBaseSample / SAMPLE_RATE;
    live.lastCommitAudioSec = newBaseSec;
    live.committer.rebaseAfterSoftReset(newBaseSec, live.lastCommittedSentenceText);

    hilog.info(
      DOMAIN,
      TAG,
      '[SoftReset] seg=%{public}d oldBase=%{public}dms newBase=%{public}dms shed=%{public}dms carry=%{public}dms resets=%{public}d warm=%{public}s',
      live.segmentId,
      Math.round((oldBase / SAMPLE_RATE) * 1000),
      Math.round(newBaseSec * 1000),
      Math.round(((newBaseSample - oldBase) / SAMPLE_RATE) * 1000),
      Math.round((carryAudio.length / SAMPLE_RATE) * 1000),
      live.committer.getSoftResetCount(),
      String(warm)
    );
  }

  private sliceAudioFromChunks(chunks: Float32Array[], totalSamples: number, startSec: number, endSec: number): Float32Array {
    if (totalSamples <= 0 || chunks.length === 0) {
      return new Float32Array(0);
    }
    let startIdx: number = Math.max(0, Math.floor(startSec * SAMPLE_RATE));
    let endIdx: number = Math.min(totalSamples, Math.ceil(endSec * SAMPLE_RATE));
    if (endIdx <= startIdx) {
      endIdx = Math.min(totalSamples, startIdx + 3200);
    }
    const len: number = endIdx - startIdx;
    if (len <= 0) {
      return new Float32Array(0);
    }
    const out: Float32Array = new Float32Array(len);
    let globalPos: number = 0;
    let writePos: number = 0;
    for (let i = 0; i < chunks.length && writePos < len; i++) {
      const c: Float32Array = chunks[i];
      const chunkEnd: number = globalPos + c.length;
      if (chunkEnd > startIdx && globalPos < endIdx) {
        const localStart: number = Math.max(0, startIdx - globalPos);
        const localEnd: number = Math.min(c.length, endIdx - globalPos);
        const copyLen: number = localEnd - localStart;
        if (copyLen > 0) {
          out.set(c.subarray(localStart, localEnd), writePos);
          writePos += copyLen;
        }
      }
      globalPos = chunkEnd;
    }
    return out;
  }

  /**
   * 句级核心派发（里程碑 2）：
   * 1) 对单句音频切片跑 CAM++（~30-50ms），即时判定本人不翻译与多说话人句界分卡；
   * 2) 写入目标卡片的 SubtitleSentenceItem 并入队单句纯直译 + 遥测打点。
   */
  private async dispatchCommittedSentence(
    live: LiveUtteranceState,
    cs: CommittedSentence,
    audioSlice: Float32Array,
    lang: string,
    langBasis: LanguageBasis,
    asrMs: number,
    remainingTail: string,
    isFinalTurnEnd: boolean,
    cause: SegmentCause,
    precomputedAnalysis?: SpeakerAnalysis
  ): Promise<void> {
    if (!this.runContext.owns(live.stamp)) {
      return;
    }
    let analysis: SpeakerAnalysis;
    if (precomputedAnalysis !== undefined) {
      analysis = precomputedAnalysis;
    } else if (this.speakerLayer.analyzeAudioSlice !== undefined && audioSlice.length >= 400) {
      analysis = await this.speakerLayer.analyzeAudioSlice(live.segmentId, audioSlice).catch((): SpeakerAnalysis => ({
        segmentId: live.segmentId,
        embedding: null,
        selfSimilarity: null,
        cleanSec: Math.max(0, cs.endSec - cs.startSec),
        overlapRatio: 0,
        lowQuality: true,
        speakerMs: 0,
      }));
    } else {
      analysis = {
        segmentId: live.segmentId,
        embedding: null,
        selfSimilarity: null,
        cleanSec: Math.max(0, cs.endSec - cs.startSec),
        overlapRatio: 0,
        lowQuality: true,
        speakerMs: 0,
      };
    }
    if (!this.runContext.owns(live.stamp)) {
      return;
    }

    const sentTranscript: Transcript = {
      segmentId: live.segmentId,
      text: cs.text,
      partial: false,
      lang: lang,
      langBasis: langBasis,
      backend: this.asrLayer.getBackendLabel(),
      asrMs: asrMs,
    };
    const decision: SpeakerDecisionResult = RoutingPolicy.decide(
      sentTranscript,
      analysis,
      this.targetLang.code,
      this.speakerLayer.hasActiveSelfVoiceprint(),
      this.sensitivity
    );

    const prevCardId: number = live.itemId;
    let isNewCard: boolean = false;
    let assignedSpeakerId: string | null = live.activeSpeakerId;
    const allowCentroidUpdate: boolean = (cs.endSec - cs.startSec) <= 12.0;

    if (decision.role === 'OTHER') {
      if (!live.activeCardHasSentences || live.activeSpeakerId === null) {
        const outcome: SpeakerClusterOutcome = this.speakerLayer.assignCluster(live.itemId, analysis, allowCentroidUpdate);
        assignedSpeakerId = outcome.speakerId;
        if (assignedSpeakerId !== null) {
          live.activeSpeakerId = assignedSpeakerId;
          if (live.activeCardHasSentences) {
            this.assembler.backfillCardSpeaker(live.itemId, assignedSpeakerId);
          }
        }
        this.assembler.applySpeakerRevisions(outcome.revisions);
        this.callbacks.onSpeakersChanged(this.speakerLayer.profileList());
      } else if (
        this.speakerLayer.shouldSplitSentenceCard !== undefined &&
        this.speakerLayer.shouldSplitSentenceCard(live.activeSpeakerId, analysis)
      ) {
        // 检测到句界换人：立即开新卡片并用该句单句声纹分配说话人
        isNewCard = true;
        live.itemId = this.assembler.allocateRecordId();
        live.activeCardHasSentences = false;
        live.activeSpeakerId = null;
        // 仅在单句满足建簇纯度(>=1.4s)或命中已有簇时立刻赋值，否则暂留 null 等下句回填
        const outcome: SpeakerClusterOutcome = this.speakerLayer.assignCluster(live.itemId, analysis, allowCentroidUpdate);
        const switchedToSame: boolean = outcome.speakerId !== null && outcome.speakerId === this.findCardSpeaker(prevCardId);
        assignedSpeakerId = switchedToSame ? null : outcome.speakerId;
        live.activeSpeakerId = assignedSpeakerId;
        this.assembler.applySpeakerRevisions(outcome.revisions);
        this.callbacks.onSpeakersChanged(this.speakerLayer.profileList());
      } else if (allowCentroidUpdate && analysis.embedding !== null && !analysis.lowQuality && analysis.cleanSec >= 1.60) {
        // 同说话人续句：仅在单句高纯度时温和更新质心，但不切卡
        const outcome: SpeakerClusterOutcome = this.speakerLayer.assignCluster(live.itemId, analysis, true);
        this.assembler.applySpeakerRevisions(outcome.revisions);
        this.callbacks.onSpeakersChanged(this.speakerLayer.profileList());
      }
    } else if (live.activeCardHasSentences) {
      // 本人插话：不混入对方卡，为后续对方发言准备新卡 ID
      isNewCard = true;
      live.itemId = this.assembler.allocateRecordId();
      live.activeCardHasSentences = false;
      live.activeSpeakerId = null;
    }

    const audioStartMs: number = live.startedAtMs + Math.round(cs.startSec * 1000);
    const audioEndMs: number = live.startedAtMs + Math.round(cs.endSec * 1000);

    const res: CommitSentenceResult = this.assembler.commitSentenceToCard({
      cardId: live.itemId,
      isNewCard: isNewCard,
      prevCardId: prevCardId,
      role: decision.role,
      speakerId: decision.role === 'OTHER' ? assignedSpeakerId : null,
      lang: lang,
      sentenceText: cs.text,
      sentenceIdx: cs.sentenceIdx,
      startSec: cs.startSec,
      endSec: cs.endSec,
      shouldTranslate: decision.shouldTranslate,
      stamp: live.stamp,
      targetLang: this.targetLang,
      capturedAtMs: audioEndMs,
      asrMs: asrMs,
      speakerMs: analysis.speakerMs,
      remainingTail: remainingTail,
      isFinalTurnEnd: isFinalTurnEnd,
    });

    if (decision.role === 'OTHER') {
      live.activeCardHasSentences = true;
    } else {
      // SELF 卡独立定稿后，重置为新卡 ID 供后续语音使用
      live.itemId = this.assembler.allocateRecordId();
      live.activeCardHasSentences = false;
      live.activeSpeakerId = null;
    }

    if (res.subtitlesChanged) {
      this.callbacks.onSubtitlesChanged(this.assembler.getSubtitles().slice());
    }

    if (this.telemetrySink !== null) {
      this.telemetrySink.onTurnCommitted({
        recordId: res.recordId,
        utteranceId: res.utterance !== null ? res.utterance.utteranceId : 0,
        segmentId: live.segmentId,
        role: decision.role,
        speakerId: decision.role === 'OTHER' ? assignedSpeakerId : null,
        sourceText: cs.text,
        audioStartMs: audioStartMs,
        audioEndMs: audioEndMs,
        asrMs: asrMs,
        speakerMs: analysis.speakerMs,
        cause: cause,
        wallMs: Date.now(),
      });
    }

    if (res.utterance !== null) {
      this.enqueueTranslation(res.utterance);
    }
  }

  private async runSingleLivePartial(live: LiveUtteranceState): Promise<void> {
    if (live.ended || !this.runContext.owns(live.stamp)) {
      return;
    }
    if (live.nativeStreamId <= 0 && this.asrLayer.beginStream !== undefined) {
      const streamId: number = await this.asrLayer.beginStream(live.lockedLang, live.hotwordsCsv);
      if (streamId <= 0) {
        return;
      }
      live.nativeStreamId = streamId;
      if (live.ended || !this.runContext.owns(live.stamp)) {
        return;
      }
    }
    if (live.nativeStreamId <= 0 || this.asrLayer.stepStream === undefined) {
      return;
    }
    const delta: Float32Array = this.drainLivePendingSamples(live);
    if (delta.length === 0) {
      return;
    }
    live.pushedSamples += delta.length;
    const defaultLang: string = live.lockedLang === 'auto' ? 'und' : live.lockedLang;
    try {
      const step: StreamingAsrStepOutput = await this.asrLayer.stepStream(
        live.nativeStreamId,
        delta,
        false,
        live.lockedLang,
        (stableText: string, unstableText: string): void => {
          if (live.ended || !this.runContext.owns(live.stamp)) {
            return;
          }
          const tail: string = live.committer.extractLivePreviewTail(`${stableText}${unstableText}`);
          if (tail.length > 0 && this.assembler.upsertLiveTail(live.itemId, tail, defaultLang, Date.now(), false)) {
            if (!this.uiPreviewSuppressed) {
              this.callbacks.onSubtitlesChanged(this.assembler.getSubtitles().slice());
            }
          }
        }
      );
      if (live.ended || !this.runContext.owns(live.stamp)) {
        return;
      }
      if (this.telemetrySink !== null) {
        this.telemetrySink.onPartialStep({
          itemId: live.itemId,
          stepIndex: live.stepsCompleted,
          wallMs: Date.now(),
          skippedBusy: step.skippedBusy,
          stableLen: step.stableText.length,
          unstableLen: step.unstableText.length,
          encoderMs: step.encoderMs,
          lockWaitMs: step.lockWaitMs,
          queueWaitMs: step.queueWaitMs,
          prefillMs: step.prefillMs,
          decodeMs: step.decodeMs,
          cachedKvTokens: step.cachedKvTokens,
          asrTotalMs: step.asrMs,
        });
      }
      if (!step.skippedBusy) {
        live.stepsCompleted++;
        const resolvedLang: string = step.lang !== 'und' ? step.lang : defaultLang;
        const audioSec: number = step.audioSec > 0 ? step.audioSec : (live.pushedSamples / SAMPLE_RATE);
        const update: SentenceCommitUpdate = live.committer.onPartial(step.fullText, audioSec);

        if (update.committed.length > 0) {
          if (this.asrLayer.commitStreamPrefix !== undefined) {
            await this.asrLayer.commitStreamPrefix(live.nativeStreamId, live.committer.getNativeCommittedPrefix());
          }
          const lastCs: CommittedSentence = update.committed[update.committed.length - 1];
          live.lastCommitAudioSec = lastCs.endSec;
          live.lastCommittedSentenceText = lastCs.text;
          for (let i = 0; i < update.committed.length; i++) {
            const cs: CommittedSentence = update.committed[i];
            const isLastInBatch: boolean = i === update.committed.length - 1;
            const slice: Float32Array = this.sliceAudioFromChunks(
              live.audioChunks,
              live.audioSamples,
              cs.startSec,
              cs.endSec
            );
            await this.dispatchCommittedSentence(
              live,
              cs,
              slice,
              resolvedLang,
              step.langBasis,
              step.asrMs,
              isLastInBatch ? update.uncommittedText : '',
              false,
              'silence'
            );
          }
        } else if (update.uncommittedText.trim().length > 0) {
          if (this.assembler.upsertLiveTail(live.itemId, update.uncommittedText, resolvedLang, Date.now(), true)) {
            if (!this.uiPreviewSuppressed) {
              this.callbacks.onSubtitlesChanged(this.assembler.getSubtitles().slice());
            }
          }
        }
        await this.maybeSoftResetStream(live);
      }
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'Live partial step failed: %{public}s', JSON.stringify(err));
    }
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
    this.startTask = null;
    this.resumeTask = null;
    this.smoothedLevel = 0;
    this.segmentQueue = [];
    this.discardActiveUtterance();
    this.assembler.cancelHeld();
    this.assembler.resetTiming();
    this.translationLayer.clearPending();
    this.segmentationLayer.reset(true);
    this.ttsLayer.cancelPlayback();
  }

  private discardActiveUtterance(): void {
    const live: LiveUtteranceState | null = this.activeUtterance;
    this.activeUtterance = null;
    if (live !== null) {
      live.ended = true;
      live.pendingChunks = [];
      live.pendingSamples = 0;
      live.audioChunks = [];
      live.audioSamples = 0;
      const changed: boolean = live.activeCardHasSentences
        ? this.assembler.finishLiveCard(live.itemId)
        : this.assembler.discardLivePartial(live.itemId);
      if (changed) {
        this.callbacks.onSubtitlesChanged(this.assembler.getSubtitles().slice());
      }
    }
    if (this.asrLayer.resetStream !== undefined) {
      void this.asrLayer.resetStream(0);
    }
  }

  async stop(): Promise<void> {
    this.invalidateRun();
    this.callbacks.onBackpressureChanged(false);
    this.callbacks.onAudioLevelChanged(0);
    await this.confirmCaptureStopped();
  }

  async waitForInferenceIdle(): Promise<void> {
    await this.segmentationLayer.waitIdle();
    if (this.livePartialTask !== null) {
      await this.livePartialTask;
    }
    if (this.processingTask !== null) {
      await this.processingTask;
    }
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

  private enqueueSegment(seg: SpeechSegment): void {
    this.enqueueFinalItem({ segment: seg, live: null });
  }

  private enqueueFinalItem(item: PendingFinalItem): void {
    const stamp: RunStamp | null = item.segment !== null
      ? item.segment.stamp
      : (item.live !== null ? item.live.stamp : null);
    if (stamp === null || !this.runContext.owns(stamp)) {
      return;
    }
    let dropped: boolean = false;
    const isPauseTail: boolean = item.segment !== null && item.segment.pauseTail;
    if (this.segmentQueue.length >= MAX_SEGMENT_QUEUE) {
      const replace: number = this.segmentQueue.findIndex(
        (it: PendingFinalItem): boolean => it.segment === null || !it.segment.pauseTail
      );
      this.callbacks.onBackpressureChanged(true);
      dropped = true;
      if (replace >= 0) {
        const evicted: PendingFinalItem = this.segmentQueue.splice(replace, 1)[0];
        if (evicted.live !== null && this.assembler.discardLivePartial(evicted.live.itemId)) {
          this.callbacks.onSubtitlesChanged(this.assembler.getSubtitles().slice());
        }
      } else if (!isPauseTail) {
        if (item.live !== null && this.assembler.discardLivePartial(item.live.itemId)) {
          this.callbacks.onSubtitlesChanged(this.assembler.getSubtitles().slice());
        }
        return;
      }
    } else {
      this.callbacks.onBackpressureChanged(this.segmentQueue.length >= 3);
    }
    this.segmentQueue.push(item);
    if (item.segment !== null) {
      hilog.info(DOMAIN, TAG, 'Enqueued seg=%{public}d cause=%{public}s dur=%{public}dms qLen=%{public}d droppedOld=%{public}s',
        item.segment.segmentId, item.segment.cause, Math.round((item.segment.samples.length / SAMPLE_RATE) * 1000),
        this.segmentQueue.length, String(dropped));
    }
    this.kickSegments();
  }

  private kickSegments(): void {
    if (this.processingTask !== null || this.segmentQueue.length === 0) {
      return;
    }
    this.processingTask = this.drainSegmentQueue().finally((): void => {
      this.processingTask = null;
      if (this.segmentQueue.length > 0) {
        this.kickSegments();
      } else {
        this.maybeKickLivePartial();
      }
    });
  }

  private async drainSegmentQueue(): Promise<void> {
    while (this.segmentQueue.length > 0) {
      const item: PendingFinalItem = this.segmentQueue.shift()!;
      const stamp: RunStamp | null = item.segment !== null
        ? item.segment.stamp
        : (item.live !== null ? item.live.stamp : null);
      if (stamp === null || !this.runContext.owns(stamp)) {
        continue;
      }
      this.callbacks.onBackpressureChanged(this.segmentQueue.length >= 3);
      try {
        await this.processFinalItem(item);
      } catch (err) {
        hilog.error(DOMAIN, TAG, 'Segment processing failed: %{public}s', JSON.stringify(err));
      }
    }
  }

  private async processFinalItem(item: PendingFinalItem): Promise<void> {
    if (this.livePartialTask !== null) {
      await this.livePartialTask;
    }
    const live: LiveUtteranceState | null = item.live;
    let seg: SpeechSegment | null = item.segment;
    if (seg === null) {
      if (live !== null) {
        const changed: boolean = live.activeCardHasSentences
          ? this.assembler.finishLiveCard(live.itemId)
          : this.assembler.discardLivePartial(live.itemId);
        if (changed) {
          this.callbacks.onSubtitlesChanged(this.assembler.getSubtitles().slice());
        }
        if (live.nativeStreamId > 0 && this.asrLayer.resetStream !== undefined) {
          await this.asrLayer.resetStream(live.nativeStreamId);
        }
      }
      return;
    }
    if (!this.runContext.owns(seg.stamp)) {
      return;
    }

    const hadMidStreamCommits: boolean = live !== null && live.committer.getCommittedCount() > 0;

    // 兜底 CAM++ 滑窗声纹突变切分：
    // - 若句中已触发按句提交，说话人边界已在句界由 CAM++ 精准切分，不再事后硬切整段；
    // - 仅当整段无句中提交（例如短段粘连或无标点长段）时启用滑窗切分兜底。
    if (
      !hadMidStreamCommits &&
      item.splitDone !== true &&
      seg.cause !== 'speakerSwitch' &&
      this.segmentationLayer.isStreamingEndpointMode() &&
      this.speakerLayer.splitBySpeakerChange !== undefined
    ) {
      const splitTurns: SpeechSegment[] = await this.speakerLayer.splitBySpeakerChange(seg);
      if (!this.runContext.owns(seg.stamp)) {
        return;
      }
      if (splitTurns.length > 0) {
        seg = splitTurns[0];
        if (splitTurns.length > 1) {
          for (let i = splitTurns.length - 1; i >= 1; i--) {
            this.segmentQueue.unshift({ segment: splitTurns[i], live: null, splitDone: true });
          }
          hilog.info(DOMAIN, TAG, 'CAM++ split seg=%{public}d into %{public}d single-speaker turns',
            seg.segmentId, splitTurns.length);
        }
      }
    }

    const finalSeg: SpeechSegment = seg;
    const itemId: number = live !== null ? live.itemId : this.assembler.allocateRecordId();
    let acceptAsrPartial: boolean = true;
    const hotwordRevision: number = live !== null ? live.hotwordRevision : this.hotwordRevision;
    const lockedLang: SourceLangLockCode = live !== null ? live.lockedLang : this.lockedSourceLang;
    const hotwordsCsv: string = live !== null ? live.hotwordsCsv : this.hotwordsCsv;
    const defaultLang: string = lockedLang === 'auto' ? 'und' : lockedLang;

    const totalStreamedSamples: number = live !== null ? (live.streamBaseSample + live.pushedSamples) : 0;
    const canFinalizeStream: boolean =
      live !== null &&
      live.nativeStreamId > 0 &&
      totalStreamedSamples <= finalSeg.samples.length &&
      this.asrLayer.stepStream !== undefined;

    if (!canFinalizeStream && live !== null && live.nativeStreamId > 0 && this.asrLayer.resetStream !== undefined) {
      await this.asrLayer.resetStream(live.nativeStreamId);
      live.nativeStreamId = 0;
    }

    // 当已发生句中提交且 maxLength/探针切点略早于 totalStreamedSamples（无法直接 finalize stream）时，
    // 只对未提交尾部 [lastCommitAudioSec..end] 做一次轻量识别（~400ms），避免重跑整段 25s 全量识别（~5.3s）！
    let tailOnlyTranscribed: boolean = false;
    let skipTailAsr: boolean = false;
    const asrTargetSeg: SpeechSegment = (() => {
      if (!canFinalizeStream && hadMidStreamCommits && live !== null && live.lastCommitAudioSec > 0.5) {
        const tailStart: number = Math.max(0, Math.floor(live.lastCommitAudioSec * SAMPLE_RATE));
        tailOnlyTranscribed = true;
        if (tailStart >= finalSeg.samples.length - 1600) {
          skipTailAsr = true;
          return finalSeg;
        }
        const tailSlice: Float32Array = finalSeg.samples.slice(tailStart);
        return {
          segmentId: finalSeg.segmentId,
          stamp: finalSeg.stamp,
          startMs: finalSeg.startMs + Math.round((tailStart / SAMPLE_RATE) * 1000),
          endMs: finalSeg.endMs,
          capturedAtMs: finalSeg.capturedAtMs,
          samples: tailSlice,
          cleanMask: new Uint8Array(0),
          frameHopSamples: finalSeg.frameHopSamples,
          cleanDurationSec: tailSlice.length / SAMPLE_RATE,
          overlapRatio: 0,
          cause: finalSeg.cause,
          pauseTail: finalSeg.pauseTail,
        };
      }
      return finalSeg;
    })();

    // 1. 最终转写（复用已缓存 Mel/2s 块 + KV + 已冻结前缀）；无句中提交时并行提取整段声纹以省去额外等待
    const asrPromise: Promise<Transcript> = (async (): Promise<Transcript> => {
      if (skipTailAsr) {
        return {
          segmentId: finalSeg.segmentId,
          text: '',
          partial: false,
          lang: defaultLang,
          langBasis: lockedLang !== 'auto' ? 'manual' : 'unknown',
          backend: this.asrLayer.getBackendLabel(),
          asrMs: 0,
        };
      }
      if (canFinalizeStream && live !== null && this.asrLayer.stepStream !== undefined) {
        const delta: Float32Array = live.hadValleySplit
          ? finalSeg.samples.slice(totalStreamedSamples)
          : this.drainLivePendingSamples(live);
        live.pendingChunks = [];
        live.pendingSamples = 0;
        live.pendingCarrySamples = 0;
        live.pushedSamples += delta.length;
        const finalStep: StreamingAsrStepOutput = await this.asrLayer.stepStream(
          live.nativeStreamId,
          delta,
          true,
          lockedLang,
          (stableText: string, unstableText: string): void => {
            if (!acceptAsrPartial || !this.runContext.owns(finalSeg.stamp)) {
              return;
            }
            const tail: string = live.committer.extractLivePreviewTail(`${stableText}${unstableText}`);
            if (tail.length > 0 && this.assembler.upsertLiveTail(live.itemId, tail, defaultLang, Date.now(), false)) {
              this.callbacks.onSubtitlesChanged(this.assembler.getSubtitles().slice());
            }
          }
        );
        acceptAsrPartial = false;
        if (
          finalStep.fullText.length > 0 ||
          finalStep.notice !== undefined ||
          hadMidStreamCommits ||
          finalSeg.samples.length < 3200
        ) {
          return {
            segmentId: finalSeg.segmentId,
            text: finalStep.fullText,
            partial: false,
            lang: finalStep.fullText.length > 0 ? finalStep.lang : defaultLang,
            langBasis: finalStep.fullText.length > 0 ? finalStep.langBasis : (lockedLang !== 'auto' ? 'manual' : 'unknown'),
            backend: finalStep.backend,
            asrMs: finalStep.asrMs,
            notice: finalStep.notice,
          };
        }
      }
      return this.asrLayer.transcribe(
        asrTargetSeg,
        lockedLang,
        hotwordsCsv,
        (partial: Transcript): void => {
          if (!acceptAsrPartial || !this.runContext.owns(finalSeg.stamp)) {
            return;
          }
          const committedPrefix: string = (!tailOnlyTranscribed && live !== null) ? live.committer.getCommittedText() : '';
          const tail: string = this.extractUncommittedTail(committedPrefix, partial.text);
          if (tail.length > 0 && this.assembler.upsertLiveTail(itemId, tail, defaultLang, Date.now(), false)) {
            this.callbacks.onSubtitlesChanged(this.assembler.getSubtitles().slice());
          }
        }
      );
    })().then((res: Transcript): Transcript => {
      acceptAsrPartial = false;
      return res;
    }).catch((err: Object): Transcript => {
      acceptAsrPartial = false;
      hilog.error(DOMAIN, TAG, 'ASR failed: %{public}s', JSON.stringify(err));
      return {
        segmentId: finalSeg.segmentId,
        text: '',
        partial: false,
        lang: 'und',
        langBasis: 'unknown',
        backend: 'error',
        asrMs: 0,
      };
    });

    const spkPromise: Promise<SpeakerAnalysis | undefined> = !hadMidStreamCommits
      ? this.speakerLayer.analyze(finalSeg).catch((err: Object): SpeakerAnalysis => {
          hilog.warn(DOMAIN, TAG, 'Speaker analysis failed: %{public}s', JSON.stringify(err));
          return {
            segmentId: finalSeg.segmentId,
            embedding: null,
            selfSimilarity: null,
            cleanSec: finalSeg.cleanDurationSec,
            overlapRatio: finalSeg.overlapRatio,
            lowQuality: false,
            speakerMs: 0,
          };
        })
      : Promise.resolve(undefined);

    const results: [Transcript, SpeakerAnalysis | undefined] = await Promise.all([asrPromise, spkPromise]);
    if (!this.runContext.owns(finalSeg.stamp)) {
      return;
    }
    const transcript: Transcript = results[0];
    const wholeAnalysis: SpeakerAnalysis | undefined = results[1];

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

    // 2. 统一通过 SentenceCommitter 冲刷剩余未冻结尾部，保证每张卡均为结构化 SentenceItem[]
    const targetLive: LiveUtteranceState = live !== null
      ? live
      : {
          segmentId: finalSeg.segmentId,
          itemId: itemId,
          activeSpeakerId: null,
          activeCardHasSentences: false,
          stamp: finalSeg.stamp,
          lockedLang: lockedLang,
          hotwordsCsv: hotwordsCsv,
          hotwordRevision: hotwordRevision,
          nativeStreamId: 0,
          ended: true,
          hadValleySplit: false,
          pendingChunks: [],
          pendingSamples: 0,
          pendingCarrySamples: 0,
          streamBaseSample: 0,
          pushedSamples: finalSeg.samples.length,
          audioChunks: [finalSeg.samples],
          audioSamples: finalSeg.samples.length,
          committer: new SentenceCommitter(finalSeg.segmentId),
          lastCommitAudioSec: 0,
          lastCommittedSentenceText: '',
          lastStepEndWallMs: 0,
          stepsCompleted: 0,
          startedAtMs: finalSeg.startMs,
        };

    const finalAudioSec: number = finalSeg.samples.length / SAMPLE_RATE;
    let tailTextCleaned: string = transcript.text.trim();
    if (tailOnlyTranscribed && tailTextCleaned.length > 0) {
      const committedTrim: string = targetLive.committer.getCommittedText().trim().length > 0
        ? targetLive.committer.getCommittedText().trim()
        : targetLive.lastCommittedSentenceText.trim();
      const lastWordMatch: RegExpMatchArray | null = committedTrim.match(/([A-Za-z0-9]+)[^A-Za-z0-9]*$/);
      if (lastWordMatch !== null) {
        const lastWord: string = lastWordMatch[1].toLowerCase();
        const leadingWordMatch: RegExpMatchArray | null = tailTextCleaned.match(/^([A-Za-z0-9]+)[.,!?;:\s]+/);
        if (leadingWordMatch !== null && leadingWordMatch[1].toLowerCase() === lastWord) {
          tailTextCleaned = tailTextCleaned.slice(leadingWordMatch[0].length).trim();
        }
      }
    }
    const finalTextForFlush: string = tailOnlyTranscribed && tailTextCleaned.length > 0
      ? `${targetLive.committer.getCommittedText()} ${tailTextCleaned}`.trim()
      : (tailOnlyTranscribed ? '' : transcript.text);
    const finalUpdate: SentenceCommitUpdate = finalTextForFlush.trim().length > 0
      ? targetLive.committer.flushFinal(finalTextForFlush, finalAudioSec)
      : { committed: [], committedFullText: targetLive.committer.getCommittedText(), uncommittedText: '' };

    if (finalUpdate.committed.length === 0) {
      if (this.assembler.finishLiveCard(targetLive.itemId)) {
        this.callbacks.onSubtitlesChanged(this.assembler.getSubtitles().slice());
      }
      return;
    }

    const useWholeAnalysis: boolean =
      !hadMidStreamCommits &&
      finalUpdate.committed.length === 1 &&
      wholeAnalysis !== undefined;

    for (let i = 0; i < finalUpdate.committed.length; i++) {
      const cs: CommittedSentence = finalUpdate.committed[i];
      const isLast: boolean = i === finalUpdate.committed.length - 1;
      const startSample: number = Math.max(0, Math.floor(cs.startSec * SAMPLE_RATE));
      const endSample: number = Math.min(finalSeg.samples.length, Math.ceil(cs.endSec * SAMPLE_RATE));
      const slice: Float32Array = endSample > startSample
        ? finalSeg.samples.slice(startSample, endSample)
        : finalSeg.samples.slice();

      await this.dispatchCommittedSentence(
        targetLive,
        cs,
        slice,
        transcript.lang,
        transcript.langBasis,
        transcript.asrMs,
        '',
        isLast,
        finalSeg.cause,
        useWholeAnalysis ? wholeAnalysis : undefined
      );
    }

    if (this.assembler.finishLiveCard(targetLive.itemId)) {
      this.callbacks.onSubtitlesChanged(this.assembler.getSubtitles().slice());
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
        if (chunk.final && this.telemetrySink !== null) {
          const st = chunk.stats !== undefined && chunk.stats !== null ? chunk.stats : null;
          this.telemetrySink.onTranslationCompleted({
            recordId: chunk.recordId,
            utteranceId: chunk.utteranceId,
            sourceText: utt.text,
            translatedText: chunk.text,
            echoedPrompt: chunk.echoedPrompt === true,
            translateMs: chunk.translateMs !== undefined ? chunk.translateMs : 0,
            prefillMs: st !== null ? st.prefillMs : 0,
            decodeMs: st !== null ? st.decodeMs : 0,
            promptTokens: st !== null ? st.promptTokens : 0,
            cachedTokens: st !== null ? st.cachedTokens : 0,
            genTokens: st !== null ? st.genTokens : 0,
            wallMs: Date.now(),
          });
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
    this.segmentQueue = [];
    this.discardActiveUtterance();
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
