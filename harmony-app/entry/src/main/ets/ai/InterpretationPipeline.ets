import { hilog } from '@kit.PerformanceAnalysisKit';
import {
  AsrRecognizedOutput,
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

interface PlaybackQueueItem {
  itemId: number;
  text: string;
  lang: LanguageOption;
  enqueuedAtMs: number;
}

export interface PipelineCallbacks {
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
  private probeInFlight: boolean = false;
  private lastTurnEndMs: number = 0;

  private segmentQueue: LocalTurnSegmentItem[] = [];
  private processingSegments: boolean = false;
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
    this.hotwordsCsv = hotwords.trim();
  }

  setSensitivity(sens: SensitivityConfig): void {
    this.sensitivity = sens;
  }

  setSpeechSpeed(speed: SpeechSpeedConfig): void {
    this.speechSpeed = speed;
  }

  setMuted(muted: boolean): void {
    this.muted = muted;
    if (muted) {
      this.routeCtrl.abortPlayback();
      this.callbacks.onPlayingSubtitleChanged(null);
    }
  }

  setPaused(paused: boolean): void {
    this.paused = paused;
    if (paused) {
      this.vadWatchdog.reset();
      this.smoothedLevel = 0;
      this.callbacks.onAudioLevelChanged(0);
    }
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
      this.routeCtrl.abortPlayback();
    }
  }

  isRunning(): boolean {
    return this.running;
  }

  async start(): Promise<boolean> {
    if (this.running) {
      return true;
    }
    this.vadWatchdog.reset();
    this.segmentQueue = [];
    this.playbackQueue = [];
    this.probeInFlight = false;
    this.lastTurnEndMs = 0;

    const ok: boolean = await this.routeCtrl.startCapture((frame: Float32Array) => {
      if (!this.running || this.paused) {
        return;
      }
      this.emitSmoothedAudioLevel(frame);
      this.handleCapturedFrame(frame);
    });
    this.running = ok;
    return ok;
  }

  async stop(): Promise<void> {
    this.running = false;
    this.paused = false;
    this.smoothedLevel = 0;
    this.segmentQueue = [];
    this.playbackQueue = [];
    this.callbacks.onBackpressureChanged(false);
    this.callbacks.onAudioLevelChanged(0);
    this.callbacks.onPlayingSubtitleChanged(null);
    this.routeCtrl.abortPlayback();
    await this.routeCtrl.stopCapture();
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

  private handleCapturedFrame(frame: Float32Array): void {
    // 无神经分割模型时自动退化为纯 Silero-VAD 整句弹出
    if (!this.segmenter.isReady()) {
      const rawSegs: Float32Array[] = this.vadWatchdog.popFallbackVadSegments(frame);
      const nowMs: number = Date.now();
      for (let i = 0; i < rawSegs.length; i++) {
        const s: Float32Array = rawSegs[i];
        this.enqueueTurn({
          samples: s,
          cleanMask: new Uint8Array(0),
          frameHopSamples: 270,
          cleanDurationSec: s.length / 16000.0,
          overlapRatio: 0.0,
          capturedAtMs: nowMs,
        });
      }
      return;
    }

    // v2.0 看门狗 + 无状态局部神经分割（HOT 温控时关闭 0.75s 周期抢切）
    const allowProbe: boolean = this.thermalTier !== 'HOT' && !this.probeInFlight;
    const tick: WatchdogTickResult = this.vadWatchdog.acceptWatchdogFrame(frame, allowProbe);
    if (tick.flushAudio !== null) {
      this.dispatchSegmentation(tick.flushAudio, false);
    } else if (tick.probeAudio !== null) {
      this.dispatchSegmentation(tick.probeAudio, true);
    }
  }

  private dispatchSegmentation(audio: Float32Array, streamingProbe: boolean): void {
    if (streamingProbe) {
      this.probeInFlight = true;
    }
    this.segmenter.segment(audio, streamingProbe).then((out: SegmenterOutput | null): void => {
      if (streamingProbe) {
        this.probeInFlight = false;
      }
      if (!this.running) {
        return;
      }
      if (out === null) {
        if (!streamingProbe) {
          this.enqueueTurn({
            samples: audio,
            cleanMask: new Uint8Array(0),
            frameHopSamples: 270,
            cleanDurationSec: audio.length / 16000.0,
            overlapRatio: 0.0,
            capturedAtMs: Date.now(),
          });
        }
        return;
      }
      if (streamingProbe && out.cutSample > 0 && out.turns.length > 0) {
        this.vadWatchdog.consumePrefix(out.cutSample);
      }
      for (let i = 0; i < out.turns.length; i++) {
        this.enqueueTurn(out.turns[i]);
      }
    }).catch((err: Object): void => {
      if (streamingProbe) {
        this.probeInFlight = false;
      }
      hilog.warn(DOMAIN, TAG, 'Segmentation dispatch error: %{public}s', JSON.stringify(err));
    });
  }

  private enqueueTurn(turn: LocalTurnSegmentItem): void {
    if (this.segmentQueue.length >= MAX_SEGMENT_QUEUE) {
      this.segmentQueue.shift();
      this.callbacks.onBackpressureChanged(true);
    } else {
      this.callbacks.onBackpressureChanged(this.segmentQueue.length >= 3);
    }
    this.segmentQueue.push(turn);
    if (!this.processingSegments) {
      this.drainSegmentQueue();
    }
  }

  private async drainSegmentQueue(): Promise<void> {
    this.processingSegments = true;
    try {
      while (this.running && this.segmentQueue.length > 0) {
        const turn: LocalTurnSegmentItem = this.segmentQueue.shift()!;
        this.callbacks.onBackpressureChanged(this.segmentQueue.length >= 3);
        await this.processSingleTurn(turn);
      }
    } finally {
      this.processingSegments = false;
    }
  }

  private async processSingleTurn(turn: LocalTurnSegmentItem): Promise<void> {
    const turnDurMs: number = Math.round((turn.samples.length / 16000.0) * 1000);
    const gapFromPrevMs: number = this.lastTurnEndMs > 0
      ? Math.max(0, (turn.capturedAtMs - turnDurMs) - this.lastTurnEndMs)
      : 99999;
    this.lastTurnEndMs = turn.capturedAtMs;

    const itemId: number = this.idCounter++;
    let asrMs: number = 0;
    let speakerMs: number = 0;
    let liveRecord: SubtitleRecord | null = null;
    let lastAsrUiMs: number = 0;

    // 1. 跨线程真并行：Fun-ASR 流式原文 ∥ 掩码提纯麒麟 NPU CAM++
    const asrPromise: Promise<AsrRecognizedOutput> = (async (): Promise<AsrRecognizedOutput> => {
      const t0: number = Date.now();
      const out: AsrRecognizedOutput = await this.asrEngine.recognize(
        turn.samples,
        this.lockedSourceLang,
        this.hotwordsCsv,
        (partialText: string): void => {
          const cleanPartial: string = partialText.trim();
          if (cleanPartial.length === 0) {
            return;
          }
          const now: number = Date.now();
          if (liveRecord === null) {
            liveRecord = new SubtitleRecord(
              itemId,
              'OTHER',
              this.lockedSourceLang === 'auto' ? 'zh' : this.lockedSourceLang,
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
      asrMs = Date.now() - t0;
      return out;
    })();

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
    })();

    const results: [AsrRecognizedOutput, SpeakerExtractOutput | null] = await Promise.all([asrPromise, spkPromise]);
    const asr: AsrRecognizedOutput = results[0];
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
      this.sensitivity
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
    let dispatchedLen: number = 0;
    let lastUiMs: number = 0;

    const translated: string = await this.translatorEngine.translateStream(
      asr.text,
      langSnap,
      (partial: string): void => {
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
              itemId: activeRecord.id,
              text: clause,
              lang: langSnap,
              enqueuedAtMs: turn.capturedAtMs,
            });
          }
        }
      }
    );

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
    this.playbackQueue.push(task);
    if (!this.playingAudio) {
      this.drainPlaybackQueue();
    }
  }

  private isThermalHot(): boolean {
    return this.thermalTier === 'HOT';
  }

  private async drainPlaybackQueue(): Promise<void> {
    this.playingAudio = true;
    try {
      while (this.running && this.playbackQueue.length > 0) {
        const task: PlaybackQueueItem = this.playbackQueue.shift()!;
        if (Date.now() - task.enqueuedAtMs > BACKPRESSURE_DROP_MS) {
          hilog.warn(DOMAIN, TAG, 'Playback lagged > 10s, dropping stale utterance');
          continue;
        }
        if (this.muted || this.isThermalHot()) {
          continue;
        }
        this.callbacks.onPlayingSubtitleChanged(task.itemId);
        const clauses: string[] = ClauseSplitter.splitForStreaming(task.text);
        for (let idx = 0; idx < clauses.length; idx++) {
          if (!this.running || this.muted || this.isThermalHot()) {
            break;
          }
          await this.ttsEngine.streamSynthesizeAndPlay(
            clauses[idx],
            task.lang,
            this.speechSpeed.rate,
            this.routeCtrl
          );
        }
        this.callbacks.onPlayingSubtitleChanged(null);
      }
    } finally {
      this.playingAudio = false;
      this.callbacks.onPlayingSubtitleChanged(null);
    }
  }

  async replayText(text: string, targetLang: LanguageOption, itemId: number | null = null): Promise<boolean> {
    if (text.trim().length === 0) {
      return false;
    }
    if (itemId !== null) {
      this.callbacks.onPlayingSubtitleChanged(itemId);
    }
    try {
      const clauses: string[] = ClauseSplitter.splitForStreaming(text);
      for (let i = 0; i < clauses.length; i++) {
        const played: boolean = await this.ttsEngine.streamSynthesizeAndPlay(
          clauses[i],
          targetLang,
          this.speechSpeed.rate,
          this.routeCtrl
        );
        if (!played) {
          return false;
        }
      }
      return true;
    } finally {
      this.callbacks.onPlayingSubtitleChanged(null);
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
    this.subtitles = [];
    this.speakerTracker.reset();
    this.callbacks.onSubtitlesChanged([]);
    this.callbacks.onSpeakersChanged([]);
    return snap;
  }

  restoreClearedSession(snap: SessionClearSnapshot): void {
    this.subtitles = snap.subtitles.slice();
    this.speakerTracker.restore(snap.clusterSnapshot);
    this.callbacks.onSubtitlesChanged(this.subtitles);
    this.callbacks.onSpeakersChanged(this.speakerTracker.profileList());
  }

  loadSessionRecords(records: SubtitleRecord[], speakers: SessionSpeakerItem[]): void {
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
