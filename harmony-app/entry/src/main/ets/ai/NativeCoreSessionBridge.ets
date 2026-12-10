import { hilog } from '@kit.PerformanceAnalysisKit';
import nativeAi, {
  NativeAudioRouteInfo,
  NativeCoreEngineStatus,
  NativeCoreModelConfig,
  NativeEnrollResult,
  NativeReplayRunResult,
  NativeSentenceInput,
  NativeSessionConfig,
  NativeSpeakerInput,
  NativeSubtitleInput,
  NativeTtsModelConfig,
} from 'liboffline_ai_napi.so';
import { OfflineModelManager } from '../download/OfflineModelManager';
import {
  AudioRouteInfo,
  EngineStatusSummary,
  SentenceTranslateState,
  SessionSpeakerItem,
  SpeakerRoleType,
  StageLatencyInfo,
  SubtitleRecord,
  SubtitleSentenceItem,
} from '../model/InterpreterModels';

const DOMAIN: number = 0x3214;
const TAG: string = 'NativeCoreBridge';

interface RawStageLatencyJson {
  asrMs?: number;
  speakerMs?: number;
  translateMs?: number;
  translateTokensPerSec?: number | null;
  totalSubtitleMs?: number;
  totalAudioTtfaMs?: number | null;
}

interface RawSentenceJson {
  idx?: number;
  source?: string;
  translation?: string;
  state?: string;
  speakerId?: string | null;
  startSec?: number;
  endSec?: number;
  utteranceId?: number;
}

interface RawSubtitleJson {
  id?: number;
  role?: string;
  detectedLang?: string;
  originalText?: string;
  translatedText?: string | null;
  isTranslating?: boolean;
  speakerId?: string | null;
  latencyMs?: number | null;
  stageLatency?: RawStageLatencyJson | null;
  timestampMs?: number;
  unstableTail?: string;
  isStreamingAsr?: boolean;
  sentences?: RawSentenceJson[];
}

interface RawSpeakerJson {
  id?: string;
  defaultLabel?: string;
  customName?: string | null;
  colorIndex?: number;
  sampleCount?: number;
}

interface RawEngineStatusJson {
  segmenterBackend?: string;
  asrBackend?: string;
  speakerBackend?: string;
  translatorBackend?: string;
  ttsBackend?: string;
  asrReady?: boolean;
  translatorReady?: boolean;
  speakerReady?: boolean;
  ttsReady?: boolean;
}

export interface CoreSessionEventCallbacks {
  onSubtitlesChanged: (items: SubtitleRecord[]) => void;
  onSpeakersChanged: (profiles: SessionSpeakerItem[]) => void;
  onEngineStatusChanged: (status: NativeCoreEngineStatus) => void;
  onAudioLevelChanged: (level: number) => void;
  onPlayingSubtitleChanged: (itemId: number | null) => void;
  onBackpressureChanged: (warning: boolean) => void;
  onNotice: (message: string) => void;
  onPlaybackModelPending: () => void;
}

function normalizeRole(raw: string | undefined): SpeakerRoleType {
  return raw === 'SELF' ? 'SELF' : 'OTHER';
}

function normalizeSentenceState(raw: string | undefined): SentenceTranslateState {
  if (raw === 'done') {
    return 'done';
  }
  if (raw === 'failed') {
    return 'failed';
  }
  return 'translating';
}

function parseStageLatency(raw: RawStageLatencyJson | null | undefined): StageLatencyInfo | null {
  if (raw === null || raw === undefined) {
    return null;
  }
  return {
    asrMs: raw.asrMs ?? 0,
    speakerMs: raw.speakerMs ?? 0,
    translateMs: raw.translateMs ?? 0,
    translateTokensPerSec: raw.translateTokensPerSec !== undefined ? raw.translateTokensPerSec : null,
    totalSubtitleMs: raw.totalSubtitleMs ?? 0,
    totalAudioTtfaMs: raw.totalAudioTtfaMs !== undefined ? raw.totalAudioTtfaMs : null,
  };
}

function stageLatencyEquals(a: StageLatencyInfo | null, b: StageLatencyInfo | null): boolean {
  if (a === null && b === null) {
    return true;
  }
  if (a === null || b === null) {
    return false;
  }
  return (
    a.asrMs === b.asrMs &&
    a.speakerMs === b.speakerMs &&
    a.translateMs === b.translateMs &&
    a.translateTokensPerSec === b.translateTokensPerSec &&
    a.totalSubtitleMs === b.totalSubtitleMs &&
    a.totalAudioTtfaMs === b.totalAudioTtfaMs
  );
}

/**
 * Reconciles C++ CoreSession subtitle JSON snapshot into ArkUI V2 @ObservedV2 SubtitleRecord instances.
 * Existing SubtitleRecord (keyed by id) and SubtitleSentenceItem (keyed by idx) objects are mutated
 * in place so ArkUI V2 ForEach items preserve object identity and update @Trace fields smoothly.
 */
export function reconcileSubtitlesFromJson(
  existing: SubtitleRecord[],
  payloadJson: string
): SubtitleRecord[] {
  const rawList: RawSubtitleJson[] = JSON.parse(payloadJson) as RawSubtitleJson[];
  if (!Array.isArray(rawList)) {
    return [];
  }
  const existingById: Map<number, SubtitleRecord> = new Map<number, SubtitleRecord>();
  for (let i = 0; i < existing.length; i++) {
    existingById.set(existing[i].id, existing[i]);
  }

  const next: SubtitleRecord[] = [];
  for (let i = 0; i < rawList.length; i++) {
    const r: RawSubtitleJson = rawList[i];
    const id: number = r.id ?? 0;
    const role: SpeakerRoleType = normalizeRole(r.role);
    const detectedLang: string = r.detectedLang ?? '';
    const originalText: string = r.originalText ?? '';
    const translatedText: string | null = r.translatedText !== undefined ? r.translatedText : null;
    const isTranslating: boolean = r.isTranslating === true;
    const speakerId: string | null = r.speakerId !== undefined && r.speakerId !== null && r.speakerId.length > 0
      ? r.speakerId
      : null;
    const latencyMs: number | null = r.latencyMs !== undefined ? r.latencyMs : null;
    const stageLatency: StageLatencyInfo | null = parseStageLatency(r.stageLatency);
    const timestampMs: number = r.timestampMs ?? Date.now();
    const unstableTail: string = r.unstableTail ?? '';
    const isStreamingAsr: boolean = r.isStreamingAsr === true;
    const rawSents: RawSentenceJson[] = Array.isArray(r.sentences) ? r.sentences : [];

    const prev: SubtitleRecord | undefined = existingById.get(id);
    if (prev !== undefined) {
      if (prev.role !== role) {
        prev.role = role;
      }
      if (prev.detectedLang !== detectedLang) {
        prev.detectedLang = detectedLang;
      }
      if (prev.originalText !== originalText) {
        prev.originalText = originalText;
      }
      if (prev.unstableTail !== unstableTail) {
        prev.unstableTail = unstableTail;
      }
      if (prev.isStreamingAsr !== isStreamingAsr) {
        prev.isStreamingAsr = isStreamingAsr;
      }
      if (prev.translatedText !== translatedText) {
        prev.translatedText = translatedText;
      }
      if (prev.isTranslating !== isTranslating) {
        prev.isTranslating = isTranslating;
      }
      if (prev.speakerId !== speakerId) {
        prev.speakerId = speakerId;
      }
      if (prev.latencyMs !== latencyMs) {
        prev.latencyMs = latencyMs;
      }
      if (!stageLatencyEquals(prev.stageLatency, stageLatency)) {
        prev.stageLatency = stageLatency;
      }
      prev.timestampMs = timestampMs;
      reconcileSentencesInPlace(prev, rawSents);
      next.push(prev);
    } else {
      const rec: SubtitleRecord = new SubtitleRecord(
        id,
        role,
        detectedLang,
        originalText,
        translatedText,
        isTranslating,
        speakerId,
        latencyMs,
        stageLatency,
        timestampMs
      );
      rec.unstableTail = unstableTail;
      rec.isStreamingAsr = isStreamingAsr;
      const sents: SubtitleSentenceItem[] = [];
      for (let j = 0; j < rawSents.length; j++) {
        sents.push(makeSentenceItem(rawSents[j]));
      }
      rec.sentences = sents;
      next.push(rec);
    }
  }
  return next;
}

function makeSentenceItem(rs: RawSentenceJson): SubtitleSentenceItem {
  const spk: string | null = rs.speakerId !== undefined && rs.speakerId !== null && rs.speakerId.length > 0
    ? rs.speakerId
    : null;
  return new SubtitleSentenceItem(
    rs.idx ?? 0,
    rs.source ?? '',
    rs.translation ?? '',
    normalizeSentenceState(rs.state),
    spk,
    rs.startSec ?? 0,
    rs.endSec ?? 0,
    rs.utteranceId ?? 0
  );
}

function reconcileSentencesInPlace(rec: SubtitleRecord, rawSents: RawSentenceJson[]): void {
  const prevByIdx: Map<number, SubtitleSentenceItem> = new Map<number, SubtitleSentenceItem>();
  for (let i = 0; i < rec.sentences.length; i++) {
    prevByIdx.set(rec.sentences[i].idx, rec.sentences[i]);
  }
  let structureChanged: boolean = rec.sentences.length !== rawSents.length;
  const nextSents: SubtitleSentenceItem[] = [];
  for (let i = 0; i < rawSents.length; i++) {
    const rs: RawSentenceJson = rawSents[i];
    const idx: number = rs.idx ?? i;
    const source: string = rs.source ?? '';
    const translation: string = rs.translation ?? '';
    const state: SentenceTranslateState = normalizeSentenceState(rs.state);
    const spk: string | null = rs.speakerId !== undefined && rs.speakerId !== null && rs.speakerId.length > 0
      ? rs.speakerId
      : null;
    const startSec: number = rs.startSec ?? 0;
    const endSec: number = rs.endSec ?? 0;
    const uttId: number = rs.utteranceId ?? 0;

    const existingSent: SubtitleSentenceItem | undefined = prevByIdx.get(idx);
    if (existingSent !== undefined) {
      if (existingSent.source !== source) {
        existingSent.source = source;
      }
      if (existingSent.translation !== translation) {
        existingSent.translation = translation;
      }
      if (existingSent.state !== state) {
        existingSent.state = state;
      }
      if (existingSent.speakerId !== spk) {
        existingSent.speakerId = spk;
      }
      existingSent.startSec = startSec;
      existingSent.endSec = endSec;
      existingSent.utteranceId = uttId;
      if (i >= rec.sentences.length || rec.sentences[i] !== existingSent) {
        structureChanged = true;
      }
      nextSents.push(existingSent);
    } else {
      structureChanged = true;
      nextSents.push(makeSentenceItem(rs));
    }
  }
  if (structureChanged) {
    rec.sentences = nextSents;
  }
}

export function parseSpeakersFromJson(payloadJson: string): SessionSpeakerItem[] {
  const rawList: RawSpeakerJson[] = JSON.parse(payloadJson) as RawSpeakerJson[];
  if (!Array.isArray(rawList)) {
    return [];
  }
  const out: SessionSpeakerItem[] = [];
  for (let i = 0; i < rawList.length; i++) {
    const r: RawSpeakerJson = rawList[i];
    const id: string = r.id ?? '';
    if (id.length === 0) {
      continue;
    }
    const custom: string | null = r.customName !== undefined && r.customName !== null && r.customName.trim().length > 0
      ? r.customName.trim()
      : null;
    out.push({
      id: id,
      defaultLabel: r.defaultLabel ?? `说话人 ${id}`,
      customName: custom,
      colorIndex: r.colorIndex ?? i,
      sampleCount: r.sampleCount ?? 0,
    });
  }
  return out;
}

export function parseEngineStatusFromJson(payloadJson: string): NativeCoreEngineStatus {
  const raw: RawEngineStatusJson = JSON.parse(payloadJson) as RawEngineStatusJson;
  return {
    segmenterBackend: raw.segmenterBackend ?? '未初始化',
    asrBackend: raw.asrBackend ?? '未初始化',
    speakerBackend: raw.speakerBackend ?? '未初始化',
    translatorBackend: raw.translatorBackend ?? '未初始化',
    ttsBackend: raw.ttsBackend ?? '未初始化',
    asrReady: raw.asrReady === true,
    translatorReady: raw.translatorReady === true,
    speakerReady: raw.speakerReady === true,
    ttsReady: raw.ttsReady === true,
  };
}

export function toEngineStatusSummary(st: NativeCoreEngineStatus): EngineStatusSummary {
  return {
    segmenterBackend: st.segmenterBackend,
    asrBackend: st.asrBackend,
    speakerBackend: st.speakerBackend,
    translatorBackend: st.translatorBackend,
    ttsBackend: st.ttsBackend,
  };
}

export function toAudioRouteInfo(info: NativeAudioRouteInfo): AudioRouteInfo {
  return {
    builtInMicName: info.builtInMicName.length > 0 ? info.builtInMicName : null,
    isBuiltInMicAvailable: info.isBuiltInMicAvailable,
    isMicLocked: info.isMicLocked,
  };
}

export function buildCoreModelConfig(modelManager: OfflineModelManager): NativeCoreModelConfig {
  const vadRel: string = 'silero-vad-v5/silero_vad.onnx';
  const vadPath: string = modelManager.hasFile(vadRel) ? modelManager.filePath(vadRel) : '';
  return {
    vadOnnxPath: vadPath,
    asrEncoderOnnxPath: modelManager.getQwen3AsrEncoderOnnxPath() ?? '',
    asrEncoderOmcPath: modelManager.getQwen3AsrEncoderOmcPath() ?? '',
    asrEncoderCacheDir: modelManager.getQwen3AsrEncoderCacheDir(),
    asrLlmGgufPath: modelManager.getQwen3AsrLlmGgufPath() ?? '',
    camppOmcPath: modelManager.getCamppOmcPath() ?? '',
    camppOnnxPath: modelManager.getCamppOnnxPath() ?? '',
    camppCacheDir: modelManager.getCamppCacheDir(),
    translatorGgufPath: modelManager.getTranslatorGgufPath() ?? '',
    asrDecodeThreads: 4,
    asrPrefillThreads: 4,
    translatorDecodeThreads: 4,
    translatorPrefillThreads: 4,
    translatorCtxLen: 768,
  };
}

export function buildTtsModelConfig(modelManager: OfflineModelManager): NativeTtsModelConfig {
  return {
    talkerGgufPath: modelManager.getQwen3TtsTalkerGgufPath() ?? '',
    cpGgufPath: modelManager.getQwen3TtsCpGgufPath() ?? '',
    tablesBinPath: modelManager.getQwen3TtsTablesPath() ?? '',
    decoderOnnxPath: modelManager.getQwen3TtsDecoderOnnxPath() ?? '',
    decoderOmcPath: modelManager.getQwen3TtsDecoderOmcPath() ?? '',
    vocabJsonPath: modelManager.getQwen3TtsVocabPath() ?? '',
    mergesTxtPath: modelManager.getQwen3TtsMergesPath() ?? '',
    decodeThreads: 3,
    prefillThreads: 4,
    decoderThreads: 4,
  };
}

export function toNativeSubtitles(records: SubtitleRecord[]): NativeSubtitleInput[] {
  const out: NativeSubtitleInput[] = [];
  for (let i = 0; i < records.length; i++) {
    const r: SubtitleRecord = records[i];
    const sents: NativeSentenceInput[] = [];
    for (let j = 0; j < r.sentences.length; j++) {
      const s: SubtitleSentenceItem = r.sentences[j];
      sents.push({
        idx: s.idx,
        source: s.source,
        translation: s.translation,
        state: s.state,
        speakerId: s.speakerId !== null ? s.speakerId : '',
        startSec: s.startSec,
        endSec: s.endSec,
        utteranceId: s.utteranceId,
      });
    }
    out.push({
      id: r.id,
      role: r.role,
      detectedLang: r.detectedLang,
      originalText: r.originalText,
      translatedText: r.translatedText,
      speakerId: r.speakerId !== null ? r.speakerId : '',
      timestampMs: r.timestampMs,
      sentences: sents,
    });
  }
  return out;
}

export function toNativeSpeakers(speakers: SessionSpeakerItem[]): NativeSpeakerInput[] {
  const out: NativeSpeakerInput[] = [];
  for (let i = 0; i < speakers.length; i++) {
    const p: SessionSpeakerItem = speakers[i];
    out.push({
      id: p.id,
      defaultLabel: p.defaultLabel,
      customName: p.customName !== null ? p.customName : '',
      colorIndex: p.colorIndex,
      sampleCount: p.sampleCount,
    });
  }
  return out;
}

/**
 * Thin ArkTS bridge over the cross-platform C++17 CoreSession + OHOS OHAudio N-API layer.
 * Zero PCM audio frames cross the N-API boundary; only low-frequency state/subtitle snapshots
 * and scalar UI events arrive via threadsafe callbacks.
 */
export class NativeCoreSessionBridge {
  private handle: number = 0;
  private cachedSubtitles: SubtitleRecord[] = [];
  private cachedEngineStatus: NativeCoreEngineStatus = {
    segmenterBackend: '未初始化',
    asrBackend: '未初始化',
    speakerBackend: '未初始化',
    translatorBackend: '未初始化',
    ttsBackend: '未初始化',
    asrReady: false,
    translatorReady: false,
    speakerReady: false,
    ttsReady: false,
  };
  private readonly callbacks: CoreSessionEventCallbacks;

  constructor(callbacks: CoreSessionEventCallbacks) {
    this.callbacks = callbacks;
  }

  ensureCreated(): boolean {
    if (this.handle > 0) {
      return true;
    }
    try {
      this.handle = nativeAi.coreSessionCreate((eventType: string, payloadJson: string): void => {
        this.dispatchEvent(eventType, payloadJson);
      });
      return this.handle > 0;
    } catch (err) {
      hilog.error(DOMAIN, TAG, 'coreSessionCreate failed: %{public}s', JSON.stringify(err));
      this.handle = 0;
      return false;
    }
  }

  private dispatchEvent(eventType: string, payloadJson: string): void {
    try {
      if (eventType === 'subtitles') {
        this.cachedSubtitles = reconcileSubtitlesFromJson(this.cachedSubtitles, payloadJson);
        this.callbacks.onSubtitlesChanged(this.cachedSubtitles);
      } else if (eventType === 'speakers') {
        this.callbacks.onSpeakersChanged(parseSpeakersFromJson(payloadJson));
      } else if (eventType === 'engineStatus') {
        this.cachedEngineStatus = parseEngineStatusFromJson(payloadJson);
        this.callbacks.onEngineStatusChanged(this.cachedEngineStatus);
      } else if (eventType === 'audioLevel') {
        const v: number = Number(payloadJson);
        this.callbacks.onAudioLevelChanged(Number.isFinite(v) ? v : 0);
      } else if (eventType === 'playingSubtitle') {
        const id: number = Number(payloadJson);
        this.callbacks.onPlayingSubtitleChanged(Number.isFinite(id) && id >= 0 ? id : null);
      } else if (eventType === 'backpressure') {
        this.callbacks.onBackpressureChanged(payloadJson === 'true');
      } else if (eventType === 'notice') {
        const msg: string = JSON.parse(payloadJson) as string;
        if (typeof msg === 'string' && msg.length > 0) {
          this.callbacks.onNotice(msg);
        }
      } else if (eventType === 'playbackModelPending') {
        this.callbacks.onPlaybackModelPending();
      }
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'dispatchEvent(%{public}s) failed: %{public}s', eventType, JSON.stringify(err));
    }
  }

  getEngineStatus(): NativeCoreEngineStatus {
    return this.cachedEngineStatus;
  }

  async initCore(modelManager: OfflineModelManager): Promise<NativeCoreEngineStatus> {
    if (!this.ensureCreated()) {
      return this.cachedEngineStatus;
    }
    const cfg: NativeCoreModelConfig = buildCoreModelConfig(modelManager);
    const st: NativeCoreEngineStatus = await nativeAi.coreSessionInitCoreAsync(this.handle, cfg);
    this.cachedEngineStatus = st;
    this.callbacks.onEngineStatusChanged(st);
    return st;
  }

  async initTts(modelManager: OfflineModelManager): Promise<NativeCoreEngineStatus> {
    if (!this.ensureCreated()) {
      return this.cachedEngineStatus;
    }
    const cfg: NativeTtsModelConfig = buildTtsModelConfig(modelManager);
    const st: NativeCoreEngineStatus = await nativeAi.coreSessionInitTtsAsync(this.handle, cfg);
    this.cachedEngineStatus = st;
    this.callbacks.onEngineStatusChanged(st);
    return st;
  }

  updateConfig(config: NativeSessionConfig): void {
    if (this.handle > 0) {
      nativeAi.coreSessionUpdateConfig(this.handle, config);
    }
  }

  setSelfVoiceprints(anchors: Float32Array[]): void {
    if (this.handle > 0) {
      nativeAi.coreSessionSetSelfVoiceprints(this.handle, anchors);
    }
  }

  setUiPreviewSuppressed(suppressed: boolean): void {
    if (this.handle > 0) {
      nativeAi.coreSessionSetUiPreviewSuppressed(this.handle, suppressed);
    }
  }

  setThermalTier(tier: string): void {
    if (this.handle > 0) {
      nativeAi.coreSessionSetThermalTier(this.handle, tier);
    }
  }

  handleMemoryPressure(severe: boolean): void {
    if (this.handle > 0) {
      nativeAi.coreSessionHandleMemoryPressure(this.handle, severe);
    }
  }

  queryRouteInfo(): AudioRouteInfo {
    if (this.handle <= 0 && !this.ensureCreated()) {
      return { builtInMicName: null, isBuiltInMicAvailable: false, isMicLocked: false };
    }
    return toAudioRouteInfo(nativeAi.coreSessionQueryRouteInfo(this.handle));
  }

  startMic(sessionId: string): Promise<boolean> {
    if (!this.ensureCreated()) {
      return Promise.resolve(false);
    }
    return nativeAi.coreSessionStartMicAsync(this.handle, sessionId);
  }

  setPaused(paused: boolean): Promise<boolean> {
    if (this.handle <= 0) {
      return Promise.resolve(false);
    }
    return nativeAi.coreSessionSetPausedAsync(this.handle, paused);
  }

  stop(): Promise<boolean> {
    if (this.handle <= 0) {
      return Promise.resolve(true);
    }
    return nativeAi.coreSessionStopAsync(this.handle);
  }

  cancelPendingCapture(): void {
    if (this.handle > 0) {
      nativeAi.coreSessionCancelPendingCapture(this.handle);
    }
  }

  waitIdle(): Promise<void> {
    if (this.handle <= 0) {
      return Promise.resolve();
    }
    return nativeAi.coreSessionWaitIdleAsync(this.handle);
  }

  replayText(text: string, targetLangCode: string, recordId: number): Promise<boolean> {
    if (this.handle <= 0) {
      return Promise.resolve(false);
    }
    return nativeAi.coreSessionReplayTextAsync(this.handle, text, targetLangCode, recordId);
  }

  previewVoice(speakerKey: string, sampleLang: string, sampleText: string): Promise<boolean> {
    if (this.handle <= 0) {
      return Promise.resolve(false);
    }
    return nativeAi.coreSessionPreviewVoiceAsync(this.handle, speakerKey, sampleLang, sampleText);
  }

  cancelPlayback(): void {
    if (this.handle > 0) {
      nativeAi.coreSessionCancelPlayback(this.handle);
    }
  }

  enrollVoiceprint(
    durationMs: number,
    onProgress: (progress: number, rms: number) => void
  ): Promise<NativeEnrollResult> {
    if (!this.ensureCreated()) {
      const fail: NativeEnrollResult = { ok: false, errorMessage: '核心引擎未初始化', anchors: [] };
      return Promise.resolve<NativeEnrollResult>(fail);
    }
    return nativeAi.coreSessionEnrollVoiceprintAsync(this.handle, durationMs, onProgress);
  }

  renameSpeaker(speakerId: string, newName: string): boolean {
    if (this.handle <= 0) {
      return false;
    }
    return nativeAi.coreSessionRenameSpeaker(this.handle, speakerId, newName);
  }

  mergeSpeakers(fromId: string, intoId: string): boolean {
    if (this.handle <= 0) {
      return false;
    }
    return nativeAi.coreSessionMergeSpeakers(this.handle, fromId, intoId);
  }

  loadRecords(records: SubtitleRecord[], speakers: SessionSpeakerItem[]): void {
    if (this.handle <= 0) {
      return;
    }
    this.cachedSubtitles = records.slice();
    nativeAi.coreSessionLoadRecords(
      this.handle,
      toNativeSubtitles(records),
      toNativeSpeakers(speakers)
    );
  }

  clearWithUndo(): boolean {
    if (this.handle <= 0) {
      return false;
    }
    return nativeAi.coreSessionClearWithUndo(this.handle);
  }

  undoClear(): boolean {
    if (this.handle <= 0) {
      return false;
    }
    return nativeAi.coreSessionUndoClear(this.handle);
  }

  discardUndo(): void {
    if (this.handle > 0) {
      nativeAi.coreSessionDiscardUndo(this.handle);
    }
  }

  runReplayFile(
    filePath: string,
    fileName: string,
    targetLangCode: string,
    realTimePacing: boolean
  ): Promise<NativeReplayRunResult> {
    if (!this.ensureCreated()) {
      const fail: NativeReplayRunResult = {
        ok: false,
        errorMessage: 'CoreSession not created',
        metricsJson: '',
        turnCount: 0,
        speakerCount: 0,
        promptLeakCount: 0,
        p50LatencyMs: 0,
        p90LatencyMs: 0,
        maxPartialGapMs: 0,
        avgCachedTokens: 0,
        procCpuMs: 0,
        rssEndMb: 0,
      };
      return Promise.resolve<NativeReplayRunResult>(fail);
    }
    return nativeAi.coreSessionRunReplayAsync(
      this.handle,
      filePath,
      fileName,
      targetLangCode,
      realTimePacing
    );
  }

  release(): void {
    if (this.handle > 0) {
      const h: number = this.handle;
      this.handle = 0;
      this.cachedSubtitles = [];
      try {
        nativeAi.coreSessionRelease(h);
      } catch (err) {
        hilog.warn(DOMAIN, TAG, 'coreSessionRelease warning: %{public}s', JSON.stringify(err));
      }
    }
  }
}
