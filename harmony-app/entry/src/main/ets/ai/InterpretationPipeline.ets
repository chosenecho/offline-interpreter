import { hilog } from '@kit.PerformanceAnalysisKit';
import {
  AsrRecognizedOutput,
  BenchmarkReportData,
  LanguageOption,
  PipelinePerfStats,
  SensitivityConfig,
  SessionSpeakerItem,
  SpeakerDecisionResult,
  SpeechSpeedConfig,
  StageLatencyInfo,
  SubtitleRecord,
  ThermalTier,
  TranslationMetricStats,
} from '../model/InterpreterModels';
import { AudioRouteController } from '../system/AudioRouteController';
import { ClauseSplitter } from './ClauseSplitter';
import { HybridNpuTtsEngine, SynthesizedPcmAudio } from './CoreSpeechNpuTts';
import {
  AsrEngineAdapter,
  SpeakerEngineAdapter,
  TranslatorEngineAdapter,
  VadEngineAdapter,
} from './NativeAiEngines';
import { ClusterSnapshotState, OnlineSpeakerClusterer } from './OnlineSpeakerClusterer';
import { SpeakerDecisionEngine } from './SpeakerDecisionEngine';

const DOMAIN: number = 0x3212;
const TAG: string = 'InterpretPipeline';
const VAD_TAIL_SILENCE_MS: number = 450;
const BACKPRESSURE_DROP_MS: number = 10000;
const MAX_PERF_SAMPLES: number = 50;

export interface SessionClearSnapshot {
  subtitles: SubtitleRecord[];
  clusterSnapshot: ClusterSnapshotState;
}

interface QueuedSegmentItem {
  samples: Float32Array;
  enqueuedAtMs: number;
}

interface PlaybackQueueItem {
  itemId: number;
  text: string;
  lang: LanguageOption;
  enqueuedAtMs: number;
  isFirstClause: boolean;
}

interface PerfHistoryEntry {
  itemId: number;
  breakdown: StageLatencyInfo;
}

export interface PipelineCallbacks {
  onSubtitlesChanged: (items: SubtitleRecord[]) => void;
  onSpeakersChanged: (profiles: SessionSpeakerItem[]) => void;
  onPerfChanged: (summary: PipelinePerfStats) => void;
  onBackpressureChanged: (warning: boolean) => void;
  onAudioLevelChanged: (level: number) => void;
  onPlayingSubtitleChanged: (itemId: number | null) => void;
}

/**
 * 全离线端侧同声传译主调度器（1:1 对齐 Android v2.1）：
 * - Built-in MIC (单流硬锁) -> Silero-VAD (800ms / 15s)
 * - 并行：SenseVoice-Small (NNRt/sherpa) + CAM++ (NNRt/sherpa)
 * - 串行保序：Hy-MT3-1.8B (CANN/KleidiAI) -> 按子句切分 -> CoreSpeechKit NPU / Kokoro -> A2DP 耳机
 * - 完整 6 阶段耗时打点与背压保护
 */
export class InterpretationPipeline {
  private routeCtrl: AudioRouteController;
  private vadEngine: VadEngineAdapter;
  private asrEngine: AsrEngineAdapter;
  private speakerEngine: SpeakerEngineAdapter;
  private translatorEngine: TranslatorEngineAdapter;
  private ttsEngine: HybridNpuTtsEngine;
  private callbacks: PipelineCallbacks;

  private clusterer: OnlineSpeakerClusterer = new OnlineSpeakerClusterer();
  private subtitles: SubtitleRecord[] = [];
  private perfHistory: PerfHistoryEntry[] = [];
  private idCounter: number = 1;

  private running: boolean = false;
  private paused: boolean = false;
  private muted: boolean = false;
  private allowSpeakerPlayback: boolean = false;
  private thermalTier: ThermalTier = 'NORMAL';
  private multiSpeakerEnabled: boolean = true;
  private voiceprintEnabled: boolean = true;
  private selfVoiceprint: Float32Array | null = null;
  private targetLang: LanguageOption;
  private sensitivity: SensitivityConfig;
  private speechSpeed: SpeechSpeedConfig;
  private smoothedLevel: number = 0;
  private lastLevelEmitMs: number = 0;

  private segmentQueue: QueuedSegmentItem[] = [];
  private processingSegments: boolean = false;
  private playbackQueue: PlaybackQueueItem[] = [];
  private playingAudio: boolean = false;
  private pendingTtsMetrics: Map<number, [number, number]> = new Map<number, [number, number]>();

  constructor(
    routeCtrl: AudioRouteController,
    vadEngine: VadEngineAdapter,
    asrEngine: AsrEngineAdapter,
    speakerEngine: SpeakerEngineAdapter,
    translatorEngine: TranslatorEngineAdapter,
    ttsEngine: HybridNpuTtsEngine,
    initLang: LanguageOption,
    initSens: SensitivityConfig,
    initSpeed: SpeechSpeedConfig,
    callbacks: PipelineCallbacks
  ) {
    this.routeCtrl = routeCtrl;
    this.vadEngine = vadEngine;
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

  setAllowSpeakerPlayback(enabled: boolean): void {
    this.allowSpeakerPlayback = enabled;
    this.routeCtrl.setAbortOnHeadphoneDisconnect(!enabled);
  }

  setPaused(paused: boolean): void {
    this.paused = paused;
    if (paused) {
      this.smoothedLevel = 0;
      this.callbacks.onAudioLevelChanged(0);
    }
  }

  setSelfVoiceprint(emb: Float32Array | null): void {
    this.selfVoiceprint = emb;
  }

  setVoiceprintEnabled(enabled: boolean): void {
    this.voiceprintEnabled = enabled;
  }

  setMultiSpeakerEnabled(enabled: boolean): void {
    this.multiSpeakerEnabled = enabled;
  }

  setThermalTier(tier: ThermalTier): void {
    this.thermalTier = tier;
    this.asrEngine.applyThermalTier(tier);
    this.speakerEngine.applyThermalTier(tier);
    this.translatorEngine.applyThermalTier(tier);
    if (tier === 'HOT') {
      this.routeCtrl.abortPlayback();
    }
  }

  isRunning(): boolean {
    return this.running;
  }

  private isThermalHot(): boolean {
    return this.thermalTier === 'HOT';
  }

  async start(): Promise<boolean> {
    if (this.running) {
      return true;
    }
    this.vadEngine.reset();
    this.segmentQueue = [];
    this.playbackQueue = [];

    const ok: boolean = await this.routeCtrl.startCapture((frame: Float32Array) => {
      if (!this.running || this.paused) {
        return;
      }
      // Compute smoothed RMS for 60/120Hz fluid aura and live waveform bars (~22 Hz updates)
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

      const segments: Float32Array[] = this.vadEngine.acceptAndPopSegments(frame);
      for (let i = 0; i < segments.length; i++) {
        this.enqueueSegment(segments[i]);
      }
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

  private enqueueSegment(samples: Float32Array): void {
    if (this.segmentQueue.length >= 6) {
      this.segmentQueue.shift();
      this.callbacks.onBackpressureChanged(true);
    } else {
      this.callbacks.onBackpressureChanged(this.segmentQueue.length >= 3);
    }
    this.segmentQueue.push({ samples: samples, enqueuedAtMs: Date.now() });
    if (!this.processingSegments) {
      this.drainSegmentQueue();
    }
  }

  private async drainSegmentQueue(): Promise<void> {
    this.processingSegments = true;
    try {
      while (this.running && this.segmentQueue.length > 0) {
        const queued: QueuedSegmentItem = this.segmentQueue.shift()!;
        this.callbacks.onBackpressureChanged(this.segmentQueue.length >= 3);
        await this.processSingleSegment(queued);
      }
    } finally {
      this.processingSegments = false;
    }
  }

  private async processSingleSegment(queued: QueuedSegmentItem): Promise<void> {
    const tDequeued: number = Date.now();
    const queueWaitMs: number = Math.max(0, tDequeued - queued.enqueuedAtMs);
    const durationSec: number = queued.samples.length / 16000.0;

    // 1. 并行执行 SenseVoice ASR 与 CAM++ 声纹提取
    const tVoiceStart: number = Date.now();
    let asrMs: number = 0;
    let speakerMs: number = 0;

    const asrPromise: Promise<AsrRecognizedOutput> = (async (): Promise<AsrRecognizedOutput> => {
      const t0: number = Date.now();
      const out: AsrRecognizedOutput = await this.asrEngine.recognize(queued.samples, 16000);
      asrMs = Date.now() - t0;
      return out;
    })();

    const embPromise: Promise<Float32Array | null> = (async (): Promise<Float32Array | null> => {
      // 未录入本人声纹时不空跑 CAM++（多说话人聚类亦依赖本人声纹），每句直省 ~80ms
      const shouldRunCampp: boolean =
        this.selfVoiceprint !== null && (this.voiceprintEnabled || this.multiSpeakerEnabled);
      if (!shouldRunCampp) {
        return null;
      }
      const t0: number = Date.now();
      const out: Float32Array | null = await this.speakerEngine.extractEmbedding(queued.samples, 16000);
      speakerMs = Date.now() - t0;
      return out;
    })();

    const results: [AsrRecognizedOutput, Float32Array | null] = await Promise.all([asrPromise, embPromise]);
    const asr: AsrRecognizedOutput = results[0];
    const emb: Float32Array | null = results[1];
    const parallelVoiceMs: number = Date.now() - tVoiceStart;

    if (asr.text.trim().length === 0) {
      return;
    }

    // 2. CAM++ + LID 说话人裁决
    const sim: number | null =
      this.selfVoiceprint !== null && emb !== null
        ? SpeakerDecisionEngine.cosineSimilarity(this.selfVoiceprint, emb)
        : null;

    const decision: SpeakerDecisionResult = SpeakerDecisionEngine.decide(
      asr.detectedLang,
      this.targetLang.code,
      durationSec,
      sim,
      this.voiceprintEnabled && this.selfVoiceprint !== null,
      this.sensitivity
    );

    // 3. 在线多人聚类（仅在对方发言且已启用多人区分时）
    let assignedSpeakerId: string | null = null;
    let speakerLabelForPrompt: string | null = null;
    if (decision.role === 'OTHER' && this.multiSpeakerEnabled && this.selfVoiceprint !== null) {
      assignedSpeakerId = this.clusterer.assignSpeaker(emb, durationSec);
      speakerLabelForPrompt = this.clusterer.displayNameFor(assignedSpeakerId);
      this.callbacks.onSpeakersChanged(this.clusterer.profileList());
    }

    const itemId: number = this.idCounter++;
    const record: SubtitleRecord = new SubtitleRecord(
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
    this.subtitles = this.subtitles.concat([record]);
    this.callbacks.onSubtitlesChanged(this.subtitles);

    if (decision.role === 'SELF') {
      this.translatorEngine.recordSelfUtterance(asr.text);
      return;
    }
    if (!decision.shouldTranslate) {
      return;
    }

    // 4. Hy-MT3 逐词流式翻译 + 首个子句标点即刻并发触发 NPU TTS（边译边播）
    const langSnap: LanguageOption = this.targetLang;
    const tMtStart: number = Date.now();
    let dispatchedLen: number = 0;
    let firstClauseDispatched: boolean = false;
    let lastUiPushMs: number = 0;

    const findReadyClauseEnd = (fullText: string, fromIdx: number): number => {
      const slice: string = fullText.slice(fromIdx);
      const minLen: number = langSnap.code === 'zh' || langSnap.code === 'ja' || langSnap.code === 'yue' ? 6 : 16;
      if (slice.length < minLen) {
        return -1;
      }
      for (let i = minLen - 1; i < slice.length; i++) {
        const ch: string = slice.charAt(i);
        if (
          ch === '。' || ch === '！' || ch === '？' || ch === '；' || ch === '，' ||
          ch === '.' || ch === '!' || ch === '?' || ch === ';' || ch === ',' || ch === '\n'
        ) {
          return fromIdx + i + 1;
        }
      }
      return -1;
    };

    const translated: string = await this.translatorEngine.translateStream(
      asr.text,
      langSnap,
      speakerLabelForPrompt,
      (partial: string): void => {
        const now: number = Date.now();
        if (record.isTranslating || now - lastUiPushMs >= 40) {
          lastUiPushMs = now;
          record.translatedText = partial;
          record.isTranslating = false;
        }
        // 流式检测首个完整子句边界，立即推入播报队列（与 Hy-MT3 后半句解码并行）
        let endIdx: number = findReadyClauseEnd(partial, dispatchedLen);
        while (endIdx > dispatchedLen) {
          const clause: string = partial.slice(dispatchedLen, endIdx).trim();
          dispatchedLen = endIdx;
          if (clause.length > 0) {
            this.enqueuePlayback({
              itemId: itemId,
              text: clause,
              lang: langSnap,
              enqueuedAtMs: queued.enqueuedAtMs,
              isFirstClause: !firstClauseDispatched,
            });
            firstClauseDispatched = true;
          }
          endIdx = findReadyClauseEnd(partial, dispatchedLen);
        }
      }
    );
    const tMtEnd: number = Date.now();
    const translateMs: number = tMtEnd - tMtStart;
    const mtStats: TranslationMetricStats | null = this.translatorEngine.getLastStats();
    const totalSubtitleMs: number = Math.max(0, tMtEnd - queued.enqueuedAtMs);

    const earlyTts: [number, number] | undefined = this.pendingTtsMetrics.get(itemId);
    if (earlyTts !== undefined) {
      this.pendingTtsMetrics.delete(itemId);
    }
    const breakdown: StageLatencyInfo = {
      vadTailSilenceMs: VAD_TAIL_SILENCE_MS,
      queueWaitMs: queueWaitMs,
      asrMs: asrMs,
      speakerMs: speakerMs,
      parallelVoiceMs: parallelVoiceMs,
      translateMs: translateMs,
      translatePrefillMs: mtStats !== null ? mtStats.prefillMs : null,
      translateDecodeMs: mtStats !== null ? mtStats.decodeMs : null,
      translateGenTokens: mtStats !== null ? mtStats.genTokens : null,
      translateTokensPerSec: mtStats !== null ? mtStats.tokensPerSec : null,
      ttsFirstClauseMs: earlyTts !== undefined ? earlyTts[0] : null,
      totalSubtitleMs: totalSubtitleMs,
      totalAudioTtfaMs: earlyTts !== undefined ? earlyTts[1] : null,
    };

    record.translatedText = translated;
    record.isTranslating = false;
    record.latencyMs = totalSubtitleMs;
    record.stageLatency = breakdown;
    this.recordPerf(itemId, breakdown);
    this.callbacks.onSubtitlesChanged(this.subtitles.slice());

    // 冲刷流式翻译结束后尚未派发的尾部残句
    const remaining: string = dispatchedLen < translated.length
      ? translated.slice(dispatchedLen).trim()
      : (firstClauseDispatched ? '' : translated.trim());
    if (remaining.length > 0) {
      this.enqueuePlayback({
        itemId: itemId,
        text: remaining,
        lang: langSnap,
        enqueuedAtMs: queued.enqueuedAtMs,
        isFirstClause: !firstClauseDispatched,
      });
    }
  }

  private enqueuePlayback(task: PlaybackQueueItem): void {
    this.playbackQueue.push(task);
    if (!this.playingAudio) {
      this.drainPlaybackQueue();
    }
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
        const canPlayOut: boolean =
          this.routeCtrl.getRouteInfo().isHeadphoneConnected || this.allowSpeakerPlayback;
        if (this.muted || this.isThermalHot() || !canPlayOut) {
          continue;
        }

        this.callbacks.onPlayingSubtitleChanged(task.itemId);
        const clauses: string[] = ClauseSplitter.splitForStreaming(task.text);
        for (let idx = 0; idx < clauses.length; idx++) {
          const stillAllowed: boolean =
            this.routeCtrl.getRouteInfo().isHeadphoneConnected || this.allowSpeakerPlayback;
          if (!this.running || this.muted || this.isThermalHot() || !stillAllowed) {
            break;
          }
          const tTtsStart: number = Date.now();
          const recordFirst: boolean = task.isFirstClause && idx === 0;
          await this.ttsEngine.streamSynthesizeAndPlay(
            clauses[idx],
            task.lang,
            this.speechSpeed.rate,
            this.routeCtrl,
            this.allowSpeakerPlayback,
            recordFirst
              ? (): void => {
                const nowMs: number = Date.now();
                const ttsFirstMs: number = nowMs - tTtsStart;
                const ttfaMs: number = Math.max(0, nowMs - task.enqueuedAtMs);
                this.patchItemTtsLatency(task.itemId, ttsFirstMs, ttfaMs);
              }
              : undefined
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
          this.routeCtrl,
          true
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
    if (this.clusterer.renameSpeaker(speakerId, newName)) {
      this.callbacks.onSpeakersChanged(this.clusterer.profileList());
      this.callbacks.onSubtitlesChanged(this.subtitles.slice());
    }
  }

  mergeSpeakers(fromId: string, intoId: string): void {
    if (this.clusterer.mergeSpeakers(fromId, intoId)) {
      for (let i = 0; i < this.subtitles.length; i++) {
        if (this.subtitles[i].speakerId === fromId) {
          this.subtitles[i].speakerId = intoId;
        }
      }
      this.callbacks.onSpeakersChanged(this.clusterer.profileList());
      this.callbacks.onSubtitlesChanged(this.subtitles.slice());
    }
  }

  clearSubtitles(): SessionClearSnapshot {
    const snap: SessionClearSnapshot = {
      subtitles: this.subtitles.slice(),
      clusterSnapshot: this.clusterer.snapshot(),
    };
    this.subtitles = [];
    this.clusterer.reset();
    this.translatorEngine.clearContext();
    this.callbacks.onSubtitlesChanged([]);
    this.callbacks.onSpeakersChanged([]);
    return snap;
  }

  restoreClearedSession(snap: SessionClearSnapshot): void {
    this.subtitles = snap.subtitles.slice();
    this.clusterer.restore(snap.clusterSnapshot);
    this.callbacks.onSubtitlesChanged(this.subtitles);
    this.callbacks.onSpeakersChanged(this.clusterer.profileList());
  }

  injectPreviewMultiSpeakerDialogue(): void {
    const pair = this.clusterer.seedPreviewSpeakers();
    this.callbacks.onSpeakersChanged(this.clusterer.profileList());
    const now: number = Date.now();
    const samples: SubtitleRecord[] = [
      new SubtitleRecord(
        this.idCounter++,
        'OTHER',
        'en',
        'Thanks for joining today. Should we lock the HarmonyOS NPU architecture first?',
        '感谢今天参会，我们先锁定鸿蒙 NPU 架构方案吗？',
        false,
        pair.firstId,
        420,
        null,
        now - 18000
      ),
      new SubtitleRecord(
        this.idCounter++,
        'SELF',
        'zh',
        '好的，中英文播报直连系统 CoreSpeechKit NPU，翻译继续用 Hy-MT3。',
        null,
        false,
        null,
        null,
        null,
        now - 11000
      ),
      new SubtitleRecord(
        this.idCounter++,
        'OTHER',
        'en',
        'Sounds great! Let us verify the multi-speaker color badges and merge flow right now.',
        '太好了！我们现在就验收多说话人色标和一键合并纠错流程。',
        false,
        pair.secondId,
        385,
        null,
        now - 4000
      ),
    ];
    this.subtitles = this.subtitles.concat(samples);
    this.callbacks.onSubtitlesChanged(this.subtitles);
  }

  async runOfflineBenchmark(targetLang: LanguageOption): Promise<BenchmarkReportData> {
    // 合成 2.5s 16kHz 探测音频（纯内存），端到端跑完 ASR + CAM++ + Hy-MT3 + TTS 首子句打点
    const sampleDurationSec: number = 2.5;
    const totalSamples: number = Math.floor(16000 * sampleDurationSec);
    const wave: Float32Array = new Float32Array(totalSamples);
    for (let i = 0; i < totalSamples; i++) {
      wave[i] = 0.08 * Math.sin((2 * Math.PI * 220 * i) / 16000);
    }

    const tVoice0: number = Date.now();
    const tAsr0: number = Date.now();
    const asrOut: AsrRecognizedOutput = await this.asrEngine.recognize(wave, 16000);
    const asrMs: number = Date.now() - tAsr0;

    const tSpk0: number = Date.now();
    await this.speakerEngine.extractEmbedding(wave, 16000);
    const spkMs: number = Date.now() - tSpk0;
    const parallelVoiceMs: number = Math.max(asrMs, spkMs);

    const benchSource: string = targetLang.code === 'en'
      ? '各位下午好，我们来查看鸿蒙端侧离线同声传译的延迟测速结果。'
      : 'Good afternoon everyone, let us review the offline simultaneous interpretation latency benchmark on HarmonyOS.';
    const tMt0: number = Date.now();
    const translated: string = await this.translatorEngine.translate(benchSource, targetLang, null);
    const mtMs: number = Date.now() - tMt0;
    const mtStats: TranslationMetricStats | null = this.translatorEngine.getLastStats();

    const clauses: string[] = ClauseSplitter.splitForStreaming(
      translated.length > 0 ? translated : '大家下午好，我们来查看鸿蒙离线同传的端到端延迟测速结果。'
    );
    let ttsFirstMs: number | null = null;
    let ttsFullMs: number = 0;
    for (let i = 0; i < clauses.length; i++) {
      const t0: number = Date.now();
      const synth: SynthesizedPcmAudio | null = await this.ttsEngine.synthesize(clauses[i], targetLang, 1.05);
      const dt: number = Date.now() - t0;
      if (synth !== null) {
        if (i === 0) {
          ttsFirstMs = dt;
        }
        ttsFullMs += dt;
      }
    }

    const totalSubtitleMs: number = parallelVoiceMs + mtMs;
    const breakdown: StageLatencyInfo = {
      vadTailSilenceMs: VAD_TAIL_SILENCE_MS,
      queueWaitMs: 0,
      asrMs: asrMs,
      speakerMs: spkMs,
      parallelVoiceMs: parallelVoiceMs,
      translateMs: mtMs,
      translatePrefillMs: mtStats !== null ? mtStats.prefillMs : null,
      translateDecodeMs: mtStats !== null ? mtStats.decodeMs : null,
      translateGenTokens: mtStats !== null ? mtStats.genTokens : null,
      translateTokensPerSec: mtStats !== null ? mtStats.tokensPerSec : null,
      ttsFirstClauseMs: ttsFirstMs,
      totalSubtitleMs: totalSubtitleMs,
      totalAudioTtfaMs: ttsFirstMs !== null ? totalSubtitleMs + ttsFirstMs : null,
    };

    const summary: string =
      `ASR=${this.asrEngine.getBackendLabel()} | 声纹=${this.speakerEngine.getBackendLabel()} | ` +
      `翻译=${this.translatorEngine.getBackendLabel()} | TTS=${this.ttsEngine.getBackendLabel()}`;

    const _unused: number = tVoice0;
    return {
      runAtMs: Date.now(),
      sampleDurationSec: sampleDurationSec,
      asrRecognizedPreview: asrOut.text.length > 0 ? asrOut.text : '(合成测试波无语义文本)',
      sourceText: benchSource,
      translatedText: translated,
      breakdown: breakdown,
      ttsFullSentenceMs: ttsFullMs,
      backendSummary: summary,
    };
  }

  private patchItemTtsLatency(itemId: number, ttsFirstMs: number, ttfaMs: number): void {
    let patchedRecord: boolean = false;
    for (let i = 0; i < this.subtitles.length; i++) {
      const it: SubtitleRecord = this.subtitles[i];
      if (it.id === itemId && it.stageLatency !== null) {
        it.stageLatency = {
          vadTailSilenceMs: it.stageLatency.vadTailSilenceMs,
          queueWaitMs: it.stageLatency.queueWaitMs,
          asrMs: it.stageLatency.asrMs,
          speakerMs: it.stageLatency.speakerMs,
          parallelVoiceMs: it.stageLatency.parallelVoiceMs,
          translateMs: it.stageLatency.translateMs,
          translatePrefillMs: it.stageLatency.translatePrefillMs,
          translateDecodeMs: it.stageLatency.translateDecodeMs,
          translateGenTokens: it.stageLatency.translateGenTokens,
          translateTokensPerSec: it.stageLatency.translateTokensPerSec,
          ttsFirstClauseMs: ttsFirstMs,
          totalSubtitleMs: it.stageLatency.totalSubtitleMs,
          totalAudioTtfaMs: ttfaMs,
        };
        patchedRecord = true;
        break;
      }
    }
    if (!patchedRecord) {
      this.pendingTtsMetrics.set(itemId, [ttsFirstMs, ttfaMs]);
      return;
    }
    for (let i = 0; i < this.perfHistory.length; i++) {
      if (this.perfHistory[i].itemId === itemId) {
        this.perfHistory[i].breakdown.ttsFirstClauseMs = ttsFirstMs;
        this.perfHistory[i].breakdown.totalAudioTtfaMs = ttfaMs;
        break;
      }
    }
    this.emitPerfSummary();
    this.callbacks.onSubtitlesChanged(this.subtitles.slice());
  }

  private recordPerf(itemId: number, breakdown: StageLatencyInfo): void {
    this.perfHistory.push({ itemId: itemId, breakdown: breakdown });
    while (this.perfHistory.length > MAX_PERF_SAMPLES) {
      this.perfHistory.shift();
    }
    this.emitPerfSummary();
  }

  private emitPerfSummary(): void {
    const n: number = this.perfHistory.length;
    if (n === 0) {
      return;
    }
    let qSum: number = 0;
    let aSum: number = 0;
    let sSum: number = 0;
    let mSum: number = 0;
    let subSum: number = 0;
    let tpsSum: number = 0;
    let tpsCnt: number = 0;
    let ttsSum: number = 0;
    let ttsCnt: number = 0;
    let ttfaSum: number = 0;
    let ttfaCnt: number = 0;

    for (let i = 0; i < n; i++) {
      const b: StageLatencyInfo = this.perfHistory[i].breakdown;
      qSum += b.queueWaitMs;
      aSum += b.asrMs;
      sSum += b.speakerMs;
      mSum += b.translateMs;
      subSum += b.totalSubtitleMs;
      if (b.translateTokensPerSec !== null && b.translateTokensPerSec > 0) {
        tpsSum += b.translateTokensPerSec;
        tpsCnt += 1;
      }
      if (b.ttsFirstClauseMs !== null) {
        ttsSum += b.ttsFirstClauseMs;
        ttsCnt += 1;
      }
      if (b.totalAudioTtfaMs !== null) {
        ttfaSum += b.totalAudioTtfaMs;
        ttfaCnt += 1;
      }
    }

    const summary: PipelinePerfStats = {
      sampleCount: n,
      latest: this.perfHistory[n - 1].breakdown,
      avgQueueWaitMs: Math.round(qSum / n),
      avgAsrMs: Math.round(aSum / n),
      avgSpeakerMs: Math.round(sSum / n),
      avgTranslateMs: Math.round(mSum / n),
      avgTokensPerSec: tpsCnt > 0 ? tpsSum / tpsCnt : 0,
      avgTtsFirstClauseMs: ttsCnt > 0 ? Math.round(ttsSum / ttsCnt) : null,
      avgSubtitleTotalMs: Math.round(subSum / n),
      avgAudioTtfaMs: ttfaCnt > 0 ? Math.round(ttfaSum / ttfaCnt) : null,
    };
    this.callbacks.onPerfChanged(summary);
  }
}
