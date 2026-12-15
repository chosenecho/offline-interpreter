import { deviceInfo } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import nativeAi, {
  NativeAudioRouteInfo, NativeCoreEngineStatus, NativeCoreModelConfig, NativeEnrollResult,
  NativeManualPlaybackRequest, NativeReplayRunResult, NativeSentenceInput, NativeSessionConfig, NativeSpeakerInput,
  NativeSubtitleInput, NativeTtsModelConfig,
} from 'offline-interpreter-engine';
import { OfflineModelManager } from '../download/OfflineModelManager';
import {
  AudioRouteInfo, EngineStatusSummary, SentenceTranslateState, SessionSpeakerItem,
  SpeakerRoleType, StageLatencyInfo, SubtitleRecord, SubtitleSentenceItem,
} from '../model/InterpreterModels';

const DOMAIN: number = 0x3214;
const TAG: string = 'NativeCoreBridge';

interface RawStageLatencyJson { asrMs?: number; speakerMs?: number; translateMs?: number; translateTokensPerSec?: number | null; totalSubtitleMs?: number; totalAudioTtfaMs?: number | null; }
interface RawSentenceJson { idx?: number; source?: string; translation?: string; state?: string; speakerId?: string | null; startSec?: number; endSec?: number; utteranceId?: number; }
interface RawSubtitleJson { id?: number; role?: string; detectedLang?: string; originalText?: string; translatedText?: string | null; isTranslating?: boolean; speakerId?: string | null; latencyMs?: number | null; stageLatency?: RawStageLatencyJson | null; timestampMs?: number; unstableTail?: string; isStreamingAsr?: boolean; sentences?: RawSentenceJson[]; }
interface RawSpeakerJson { id?: string; defaultLabel?: string; customName?: string | null; colorIndex?: number; sampleCount?: number; }
interface RawEngineStatusJson { segmenterBackend?: string; asrBackend?: string; speakerBackend?: string; translatorBackend?: string; ttsBackend?: string; vadReady?: boolean; asrReady?: boolean; translatorReady?: boolean; speakerReady?: boolean; ttsReady?: boolean; }
interface RawSubtitleUpsertJson { persist?: boolean; card?: RawSubtitleJson; }

export interface CoreSessionEventCallbacks {
  onSubtitlesChanged: (items: SubtitleRecord[], skipPersist?: boolean) => void;
  onSpeakersChanged: (profiles: SessionSpeakerItem[]) => void;
  onEngineStatusChanged: (status: NativeCoreEngineStatus) => void;
  onAudioLevelChanged: (level: number) => void;
  onPlayingSubtitleChanged: (itemId: number | null) => void;
  onBackpressureChanged: (warning: boolean) => void;
  onNotice: (message: string) => void;
  onOutputMuted: () => void;
  onPlaybackModelPending: () => void;
}

export interface SubtitlePatchResult { items: SubtitleRecord[]; persist: boolean; structureChanged: boolean; }

function normRole(raw: string | undefined): SpeakerRoleType { return raw === 'SELF' ? 'SELF' : 'OTHER'; }
function normState(raw: string | undefined): SentenceTranslateState { return raw === 'done' ? 'done' : (raw === 'failed' ? 'failed' : 'translating'); }
function normSpk(raw: string | null | undefined): string | null { return raw !== undefined && raw !== null && raw.length > 0 ? raw : null; }

function parseStageLatency(raw: RawStageLatencyJson | null | undefined): StageLatencyInfo | null {
  if (raw === null || raw === undefined) return null;
  return {
    asrMs: raw.asrMs ?? 0, speakerMs: raw.speakerMs ?? 0, translateMs: raw.translateMs ?? 0,
    translateTokensPerSec: raw.translateTokensPerSec !== undefined ? raw.translateTokensPerSec : null,
    totalSubtitleMs: raw.totalSubtitleMs ?? 0,
    totalAudioTtfaMs: raw.totalAudioTtfaMs !== undefined ? raw.totalAudioTtfaMs : null,
  };
}

function stageLatencyEquals(a: StageLatencyInfo | null, b: StageLatencyInfo | null): boolean {
  if (a === b) return true;
  if (a === null || b === null) return false;
  return a.asrMs === b.asrMs && a.speakerMs === b.speakerMs && a.translateMs === b.translateMs &&
    a.translateTokensPerSec === b.translateTokensPerSec && a.totalSubtitleMs === b.totalSubtitleMs &&
    a.totalAudioTtfaMs === b.totalAudioTtfaMs;
}

function makeSentenceItem(rs: RawSentenceJson): SubtitleSentenceItem {
  return new SubtitleSentenceItem(
    rs.idx ?? 0, rs.source ?? '', rs.translation ?? '', normState(rs.state),
    normSpk(rs.speakerId), rs.startSec ?? 0, rs.endSec ?? 0, rs.utteranceId ?? 0
  );
}

function reconcileSentencesInPlace(rec: SubtitleRecord, rawSents: RawSentenceJson[]): void {
  const prevByIdx: Map<number, SubtitleSentenceItem> = new Map<number, SubtitleSentenceItem>();
  for (let i = 0; i < rec.sentences.length; i++) prevByIdx.set(rec.sentences[i].idx, rec.sentences[i]);
  let structureChanged: boolean = rec.sentences.length !== rawSents.length;
  const nextSents: SubtitleSentenceItem[] = [];
  for (let i = 0; i < rawSents.length; i++) {
    const rs: RawSentenceJson = rawSents[i];
    const ex: SubtitleSentenceItem | undefined = prevByIdx.get(rs.idx ?? i);
    if (ex !== undefined) {
      const src: string = rs.source ?? ''; const tr: string = rs.translation ?? '';
      const st: SentenceTranslateState = normState(rs.state); const spk: string | null = normSpk(rs.speakerId);
      if (ex.source !== src) ex.source = src;
      if (ex.translation !== tr) ex.translation = tr;
      if (ex.state !== st) ex.state = st;
      if (ex.speakerId !== spk) ex.speakerId = spk;
      ex.startSec = rs.startSec ?? 0; ex.endSec = rs.endSec ?? 0; ex.utteranceId = rs.utteranceId ?? 0;
      if (i >= rec.sentences.length || rec.sentences[i] !== ex) structureChanged = true;
      nextSents.push(ex);
    } else {
      structureChanged = true;
      nextSents.push(makeSentenceItem(rs));
    }
  }
  if (structureChanged) rec.sentences = nextSents;
}

function applyRawSubtitleInPlace(prev: SubtitleRecord, r: RawSubtitleJson): void {
  const role: SpeakerRoleType = normRole(r.role); const lang: string = r.detectedLang ?? '';
  const orig: string = r.originalText ?? ''; const tr: string | null = r.translatedText !== undefined ? r.translatedText : null;
  const isTr: boolean = r.isTranslating === true; const spk: string | null = normSpk(r.speakerId);
  const lat: number | null = r.latencyMs !== undefined ? r.latencyMs : null;
  const stage: StageLatencyInfo | null = parseStageLatency(r.stageLatency);
  const tail: string = r.unstableTail ?? ''; const streaming: boolean = r.isStreamingAsr === true;
  if (prev.role !== role) prev.role = role;
  if (prev.detectedLang !== lang) prev.detectedLang = lang;
  if (prev.originalText !== orig) prev.originalText = orig;
  if (prev.unstableTail !== tail) prev.unstableTail = tail;
  if (prev.isStreamingAsr !== streaming) prev.isStreamingAsr = streaming;
  if (prev.translatedText !== tr) prev.translatedText = tr;
  if (prev.isTranslating !== isTr) prev.isTranslating = isTr;
  if (prev.speakerId !== spk) prev.speakerId = spk;
  if (prev.latencyMs !== lat) prev.latencyMs = lat;
  if (!stageLatencyEquals(prev.stageLatency, stage)) prev.stageLatency = stage;
  prev.timestampMs = r.timestampMs ?? Date.now();
  reconcileSentencesInPlace(prev, Array.isArray(r.sentences) ? r.sentences : []);
}

function buildSubtitleRecord(r: RawSubtitleJson): SubtitleRecord {
  const rec: SubtitleRecord = new SubtitleRecord(
    r.id ?? 0, normRole(r.role), r.detectedLang ?? '', r.originalText ?? '',
    r.translatedText !== undefined ? r.translatedText : null, r.isTranslating === true,
    normSpk(r.speakerId), r.latencyMs !== undefined ? r.latencyMs : null,
    parseStageLatency(r.stageLatency), r.timestampMs ?? Date.now()
  );
  rec.unstableTail = r.unstableTail ?? '';
  rec.isStreamingAsr = r.isStreamingAsr === true;
  const rawSents: RawSentenceJson[] = Array.isArray(r.sentences) ? r.sentences : [];
  rec.sentences = rawSents.map((rs: RawSentenceJson): SubtitleSentenceItem => makeSentenceItem(rs));
  return rec;
}

export function reconcileSingleSubtitlePatch(existing: SubtitleRecord[], payloadJson: string): SubtitlePatchResult {
  const env: RawSubtitleUpsertJson = JSON.parse(payloadJson) as RawSubtitleUpsertJson;
  const rawCard: RawSubtitleJson | undefined = env.card;
  const persist: boolean = env.persist !== false;
  if (rawCard === undefined || rawCard.id === undefined) return { items: existing, persist: false, structureChanged: false };
  for (let i = existing.length - 1; i >= 0; i--) {
    if (existing[i].id === rawCard.id) {
      applyRawSubtitleInPlace(existing[i], rawCard);
      return { items: existing, persist: persist, structureChanged: false };
    }
  }
  const next: SubtitleRecord[] = existing.slice();
  next.push(buildSubtitleRecord(rawCard));
  return { items: next, persist: persist, structureChanged: true };
}

export function reconcileSubtitlesFromJson(existing: SubtitleRecord[], payloadJson: string): SubtitleRecord[] {
  const rawList: RawSubtitleJson[] = JSON.parse(payloadJson) as RawSubtitleJson[];
  if (!Array.isArray(rawList)) return [];
  const byId: Map<number, SubtitleRecord> = new Map<number, SubtitleRecord>();
  for (let i = 0; i < existing.length; i++) byId.set(existing[i].id, existing[i]);
  const next: SubtitleRecord[] = [];
  for (let i = 0; i < rawList.length; i++) {
    const r: RawSubtitleJson = rawList[i];
    const prev: SubtitleRecord | undefined = byId.get(r.id ?? 0);
    if (prev !== undefined) { applyRawSubtitleInPlace(prev, r); next.push(prev); }
    else next.push(buildSubtitleRecord(r));
  }
  return next;
}

export function parseSpeakersFromJson(payloadJson: string): SessionSpeakerItem[] {
  const rawList: RawSpeakerJson[] = JSON.parse(payloadJson) as RawSpeakerJson[];
  if (!Array.isArray(rawList)) return [];
  const out: SessionSpeakerItem[] = [];
  for (let i = 0; i < rawList.length; i++) {
    const r: RawSpeakerJson = rawList[i];
    const id: string = r.id ?? '';
    if (id.length === 0) continue;
    const custom: string | null = r.customName !== undefined && r.customName !== null && r.customName.trim().length > 0 ? r.customName.trim() : null;
    out.push({ id: id, defaultLabel: r.defaultLabel ?? `说话人 ${id}`, customName: custom, colorIndex: r.colorIndex ?? i, sampleCount: r.sampleCount ?? 0 });
  }
  return out;
}

export function parseEngineStatusFromJson(payloadJson: string): NativeCoreEngineStatus {
  const raw: RawEngineStatusJson = JSON.parse(payloadJson) as RawEngineStatusJson;
  return {
    segmenterBackend: raw.segmenterBackend ?? '未初始化', asrBackend: raw.asrBackend ?? '未初始化',
    speakerBackend: raw.speakerBackend ?? '未初始化', translatorBackend: raw.translatorBackend ?? '未初始化',
    ttsBackend: raw.ttsBackend ?? '未初始化',
    vadReady: raw.vadReady === true, asrReady: raw.asrReady === true, translatorReady: raw.translatorReady === true,
    speakerReady: raw.speakerReady === true, ttsReady: raw.ttsReady === true,
  };
}

export function toEngineStatusSummary(st: NativeCoreEngineStatus): EngineStatusSummary {
  return { segmenterBackend: st.segmenterBackend, asrBackend: st.asrBackend, speakerBackend: st.speakerBackend, translatorBackend: st.translatorBackend, ttsBackend: st.ttsBackend };
}

export function toAudioRouteInfo(info: NativeAudioRouteInfo): AudioRouteInfo {
  return { builtInMicName: info.builtInMicName.length > 0 ? info.builtInMicName : null, isBuiltInMicAvailable: info.isBuiltInMicAvailable, isMicLocked: info.isMicLocked };
}

// Qualified with the 512-token translation context and two decode threads.
export function prefillThreads(model: string, decoder: string): number {
  return model.trim() === 'SGT-AL00' && decoder.endsWith('/qwen3-asr-0.6b-q4_k_m.gguf') ? 6 : 4;
}

export function buildCoreModelConfig(mm: OfflineModelManager): NativeCoreModelConfig {
  const decoder = mm.getQwen3AsrLlmGgufPath() ?? '';
  const prefill = prefillThreads(deviceInfo.productModel, decoder);
  const vadRel: string = 'silero-vad-v5/silero_vad.onnx';
  return {
    vadOnnxPath: mm.hasFile(vadRel) ? mm.filePath(vadRel) : '',
    asrEncoderOnnxPath: mm.getQwen3AsrEncoderOnnxPath() ?? '', asrEncoderOmcPath: mm.getQwen3AsrEncoderOmcPath() ?? '',
    asrEncoderCacheDir: mm.getQwen3AsrEncoderCacheDir(), asrLlmGgufPath: decoder,
    camppOmcPath: mm.getCamppOmcPath() ?? '', camppOnnxPath: mm.getCamppOnnxPath() ?? '', camppCacheDir: mm.getCamppCacheDir(),
    translatorGgufPath: mm.getTranslatorGgufPath() ?? '',
    asrDecodeThreads: 2, asrPrefillThreads: prefill, translatorDecodeThreads: 2, translatorPrefillThreads: prefill, translatorCtxLen: 512,
  };
}

export function buildTtsModelConfig(mm: OfflineModelManager): NativeTtsModelConfig {
  return {
    kokoroOnnxPath: mm.getKokoroOnnxPath() ?? '', kokoroVoicesPath: mm.getKokoroVoicesPath() ?? '',
    kokoroTokensPath: mm.getKokoroTokensPath() ?? '', kokoroLexiconZhPath: mm.getKokoroLexiconZhPath() ?? '',
    kokoroLexiconEnPath: mm.getKokoroLexiconEnPath() ?? '', kokoroThreads: 4,
  };
}

export function toNativeSubtitles(records: SubtitleRecord[]): NativeSubtitleInput[] {
  return records.map((r: SubtitleRecord): NativeSubtitleInput => ({
    id: r.id, role: r.role, detectedLang: r.detectedLang, originalText: r.originalText,
    translatedText: r.translatedText, speakerId: r.speakerId ?? '', timestampMs: r.timestampMs,
    sentences: r.sentences.map((s: SubtitleSentenceItem): NativeSentenceInput => ({
      idx: s.idx, source: s.source, translation: s.translation, state: s.state,
      speakerId: s.speakerId ?? '', startSec: s.startSec, endSec: s.endSec, utteranceId: s.utteranceId,
    })),
  }));
}

export function toNativeSpeakers(speakers: SessionSpeakerItem[]): NativeSpeakerInput[] {
  return speakers.map((p: SessionSpeakerItem): NativeSpeakerInput => ({
    id: p.id, defaultLabel: p.defaultLabel, customName: p.customName ?? '', colorIndex: p.colorIndex, sampleCount: p.sampleCount,
  }));
}

export class NativeCoreSessionBridge {
  private handle: number = 0;
  private cachedSubtitles: SubtitleRecord[] = [];
  private activeConfig: string = '';
  getActiveConfig(): string { return this.activeConfig; }
  private cachedEngineStatus: NativeCoreEngineStatus = {
    segmenterBackend: '未初始化', asrBackend: '未初始化', speakerBackend: '未初始化',
    translatorBackend: '未初始化', ttsBackend: '未初始化',
    vadReady: false, asrReady: false, translatorReady: false, speakerReady: false, ttsReady: false,
  };
  private readonly callbacks: CoreSessionEventCallbacks;

  constructor(callbacks: CoreSessionEventCallbacks) { this.callbacks = callbacks; }

  ensureCreated(): boolean {
    if (this.handle > 0) return true;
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
        this.callbacks.onSubtitlesChanged(this.cachedSubtitles, false);
      } else if (eventType === 'subtitleUpsert') {
        const patched: SubtitlePatchResult = reconcileSingleSubtitlePatch(this.cachedSubtitles, payloadJson);
        this.cachedSubtitles = patched.items;
        this.callbacks.onSubtitlesChanged(this.cachedSubtitles, !patched.persist);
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
        if (typeof msg === 'string' && msg.length > 0) this.callbacks.onNotice(msg);
      } else if (eventType === 'outputMuted' && payloadJson === 'true') {
        this.callbacks.onOutputMuted();
      } else if (eventType === 'playbackModelPending') {
        this.callbacks.onPlaybackModelPending();
      }
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'dispatchEvent(%{public}s) failed: %{public}s', eventType, JSON.stringify(err));
    }
  }

  getEngineStatus(): NativeCoreEngineStatus { return this.cachedEngineStatus; }

  async initCore(mm: OfflineModelManager): Promise<NativeCoreEngineStatus> {
    if (!this.ensureCreated()) return this.cachedEngineStatus;
    const config = buildCoreModelConfig(mm);
    const init: Promise<NativeCoreEngineStatus> = nativeAi.coreSessionInitCoreAsync(this.handle, config);
    const st: NativeCoreEngineStatus = await init;
    const quant = config.asrLlmGgufPath.endsWith('q4_k_m.gguf') ? 'Q4' :
      (config.asrLlmGgufPath.endsWith('q8_0.gguf') ? 'Q8' : 'unknown');
    this.activeConfig = st.asrReady && st.translatorReady ?
      `听写 ${quant} · 预填充 ${config.asrPrefillThreads} / ${config.translatorPrefillThreads} · 解码 ${config.asrDecodeThreads} / ${config.translatorDecodeThreads}` : '';
    this.cachedEngineStatus = st;
    this.callbacks.onEngineStatusChanged(st);
    return st;
  }

  async initTts(mm: OfflineModelManager): Promise<NativeCoreEngineStatus> {
    if (!this.ensureCreated()) return this.cachedEngineStatus;
    const init: Promise<NativeCoreEngineStatus> = nativeAi.coreSessionInitTtsAsync(this.handle, buildTtsModelConfig(mm));
    const st: NativeCoreEngineStatus = await init;
    this.cachedEngineStatus = st;
    this.callbacks.onEngineStatusChanged(st);
    return st;
  }

  updateConfig(config: NativeSessionConfig): void { if (this.handle > 0) nativeAi.coreSessionUpdateConfig(this.handle, config); }
  setSelfVoiceprints(anchors: Float32Array[]): void { if (this.handle > 0) nativeAi.coreSessionSetSelfVoiceprints(this.handle, anchors); }
  setUiPreviewSuppressed(suppressed: boolean): void { if (this.handle > 0) nativeAi.coreSessionSetUiPreviewSuppressed(this.handle, suppressed); }
  setThermalTier(tier: string): void { if (this.handle > 0) nativeAi.coreSessionSetThermalTier(this.handle, tier); }
  handleMemoryPressure(severe: boolean): void { if (this.handle > 0) nativeAi.coreSessionHandleMemoryPressure(this.handle, severe); }
  unloadModelsIfIdle(): Promise<boolean> { return this.handle > 0 ? nativeAi.coreSessionUnloadModelsAsync(this.handle) : Promise.resolve<boolean>(false); }
  queryRouteInfo(): AudioRouteInfo { return (this.handle > 0 || this.ensureCreated()) ? toAudioRouteInfo(nativeAi.coreSessionQueryRouteInfo(this.handle)) : { builtInMicName: null, isBuiltInMicAvailable: false, isMicLocked: false }; }
  startMic(sessionId: string): Promise<boolean> { return this.ensureCreated() ? nativeAi.coreSessionStartMicAsync(this.handle, sessionId) : Promise.resolve<boolean>(false); }
  setPaused(paused: boolean): Promise<boolean> { return this.handle > 0 ? nativeAi.coreSessionSetPausedAsync(this.handle, paused) : Promise.resolve<boolean>(false); }
  stop(): Promise<boolean> { return this.handle > 0 ? nativeAi.coreSessionStopAsync(this.handle) : Promise.resolve<boolean>(true); }
  cancelPendingCapture(): void { if (this.handle > 0) nativeAi.coreSessionCancelPendingCapture(this.handle); }
  waitIdle(): Promise<void> { return this.handle > 0 ? nativeAi.coreSessionWaitIdleAsync(this.handle) : Promise.resolve(); }
  replayText(text: string, targetLangCode: string, recordId: number): NativeManualPlaybackRequest {
    return nativeAi.coreSessionReplayTextWithResult(this.handle, text, targetLangCode, recordId);
  }

  previewVoice(speakerKey: string, sampleLang: string, sampleText: string): NativeManualPlaybackRequest {
    return nativeAi.coreSessionPreviewVoiceWithResult(this.handle, speakerKey, sampleLang, sampleText);
  }

  cancelPlayback(): void { if (this.handle > 0) nativeAi.coreSessionCancelPlayback(this.handle); }
  renameSpeaker(speakerId: string, newName: string): boolean { return this.handle > 0 ? nativeAi.coreSessionRenameSpeaker(this.handle, speakerId, newName) : false; }
  mergeSpeakers(fromId: string, intoId: string): boolean { return this.handle > 0 ? nativeAi.coreSessionMergeSpeakers(this.handle, fromId, intoId) : false; }
  clearWithUndo(): boolean { return this.handle > 0 ? nativeAi.coreSessionClearWithUndo(this.handle) : false; }
  undoClear(): boolean { return this.handle > 0 ? nativeAi.coreSessionUndoClear(this.handle) : false; }
  discardUndo(): void { if (this.handle > 0) nativeAi.coreSessionDiscardUndo(this.handle); }

  enrollVoiceprint(durationMs: number, onProgress: (progress: number, rms: number) => void): Promise<NativeEnrollResult> {
    if (!this.ensureCreated()) return Promise.resolve<NativeEnrollResult>({ ok: false, errorMessage: '核心引擎未初始化', anchors: [] });
    return nativeAi.coreSessionEnrollVoiceprintAsync(this.handle, durationMs, onProgress);
  }

  loadRecords(records: SubtitleRecord[], speakers: SessionSpeakerItem[]): void {
    if (this.handle <= 0) return;
    this.cachedSubtitles = records.slice();
    nativeAi.coreSessionLoadRecords(this.handle, toNativeSubtitles(records), toNativeSpeakers(speakers));
  }

  runReplayFile(filePath: string, fileName: string, targetLangCode: string, realTimePacing: boolean, enableTts: boolean = false): Promise<NativeReplayRunResult> {
    if (!this.ensureCreated()) {
      return Promise.resolve<NativeReplayRunResult>({
        ok: false, errorMessage: 'CoreSession not created', metricsJson: '', turnCount: 0, speakerCount: 0,
        promptLeakCount: 0, p50LatencyMs: 0, p90LatencyMs: 0, maxPartialGapMs: 0, avgCachedTokens: 0, procCpuMs: 0, rssEndMb: 0,
      });
    }
    return nativeAi.coreSessionRunReplayAsync(this.handle, filePath, fileName, targetLangCode, realTimePacing, enableTts);
  }

  release(): void {
    if (this.handle <= 0) return;
    const h: number = this.handle;
    this.handle = 0; this.cachedSubtitles = [];
    try { nativeAi.coreSessionRelease(h); } catch (err) { hilog.warn(DOMAIN, TAG, 'coreSessionRelease warning: %{public}s', JSON.stringify(err)); }
  }
}
