export type TargetLangCode =
  | 'zh' | 'en' | 'ja' | 'ko'
  | 'fr' | 'de' | 'es' | 'ru'
  | 'pt' | 'it' | 'th' | 'vi';
export type SourceLangLockCode = 'auto' | TargetLangCode;

export interface SourceLangOption {
  code: SourceLangLockCode;
  flag: string;
  shortLabel: string;
  label: string;
}

export const SOURCE_LANG_OPTIONS: SourceLangOption[] = [
  { code: 'auto', flag: '🌐', shortLabel: '自动', label: '自动识别' },
  { code: 'zh', flag: '🇨🇳', shortLabel: '中', label: '中文' },
  { code: 'en', flag: '🇺🇸', shortLabel: '英', label: '英语' },
  { code: 'ja', flag: '🇯🇵', shortLabel: '日', label: '日语' },
  { code: 'ko', flag: '🇰🇷', shortLabel: '韩', label: '韩语' },
  { code: 'fr', flag: '🇫🇷', shortLabel: '法', label: '法语' },
  { code: 'de', flag: '🇩🇪', shortLabel: '德', label: '德语' },
  { code: 'es', flag: '🇪🇸', shortLabel: '西', label: '西班牙语' },
  { code: 'ru', flag: '🇷🇺', shortLabel: '俄', label: '俄语' },
  { code: 'pt', flag: '🇵🇹', shortLabel: '葡', label: '葡萄牙语' },
  { code: 'it', flag: '🇮🇹', shortLabel: '意', label: '意大利语' },
  { code: 'th', flag: '🇹🇭', shortLabel: '泰', label: '泰语' },
  { code: 'vi', flag: '🇻🇳', shortLabel: '越', label: '越南语' },
];

export function normalizeSourceLangLock(code: string): SourceLangLockCode {
  const c: string = code.trim().toLowerCase();
  for (let i = 0; i < SOURCE_LANG_OPTIONS.length; i++) {
    if (SOURCE_LANG_OPTIONS[i].code === c) {
      return SOURCE_LANG_OPTIONS[i].code;
    }
  }
  return 'auto';
}

export interface LanguageOption {
  code: TargetLangCode;
  flag: string;
  displayName: string;
  shortLabel: string;
  supportsTts: boolean;
}

export const SUPPORTED_LANGUAGES: LanguageOption[] = [
  { code: 'zh', flag: '🇨🇳', displayName: '中文', shortLabel: '中', supportsTts: true },
  { code: 'en', flag: '🇺🇸', displayName: '英语', shortLabel: '英', supportsTts: true },
  { code: 'ja', flag: '🇯🇵', displayName: '日语', shortLabel: '日', supportsTts: true },
  { code: 'ko', flag: '🇰🇷', displayName: '韩语', shortLabel: '韩', supportsTts: true },
  { code: 'fr', flag: '🇫🇷', displayName: '法语', shortLabel: '法', supportsTts: true },
  { code: 'de', flag: '🇩🇪', displayName: '德语', shortLabel: '德', supportsTts: true },
  { code: 'es', flag: '🇪🇸', displayName: '西班牙语', shortLabel: '西', supportsTts: true },
  { code: 'ru', flag: '🇷🇺', displayName: '俄语', shortLabel: '俄', supportsTts: true },
  { code: 'pt', flag: '🇵🇹', displayName: '葡萄牙语', shortLabel: '葡', supportsTts: true },
  { code: 'it', flag: '🇮🇹', displayName: '意大利语', shortLabel: '意', supportsTts: true },
  { code: 'th', flag: '🇹🇭', displayName: '泰语', shortLabel: '泰', supportsTts: false },
  { code: 'vi', flag: '🇻🇳', displayName: '越南语', shortLabel: '越', supportsTts: true },
];

export type TtsVoiceLangGroup = 'zh' | 'foreign';

export interface TtsVoiceOption {
  id: string;
  sid: number;
  langGroup: TtsVoiceLangGroup;
  gender: 'F' | 'M';
  name: string;
  tag: string;
  sampleText: string;
}

/**
 * 华为 CoreSpeechKit 离线中文 NPU 音色（person: 13 内置聆小珊，21 凌飞哲）。
 */
export const ZH_CORE_VOICES: TtsVoiceOption[] = [
  {
    id: 'zh_xiaoshan',
    sid: 13,
    langGroup: 'zh',
    gender: 'F',
    name: '聆小珊',
    tag: '系统NPU·推荐',
    sampleText: '你好，这是华为系统离线女声，正在麒麟芯片上流畅播报。',
  },
  {
    id: 'zh_feizhe',
    sid: 21,
    langGroup: 'zh',
    gender: 'M',
    name: '凌飞哲',
    tag: '系统NPU·男声',
    sampleText: '你好，这是华为系统离线男声，适合会议实时同声传译。',
  },
];

/**
 * Supertonic 3 多语种离线音色（sid 0~9 对应 voice.bin 中的 F1~F5, M1~M5）。
 */
export const SUPERTONIC_VOICES: TtsVoiceOption[] = [
  { id: 'st_f1', sid: 0, langGroup: 'foreign', gender: 'F', name: 'Aria (F1)', tag: '自然女声·推荐', sampleText: 'Hello, I am Aria. Supertonic offline voice synthesis is ready.' },
  { id: 'st_f2', sid: 1, langGroup: 'foreign', gender: 'F', name: 'Luna (F2)', tag: '柔和女声', sampleText: 'Hello, I am Luna. Clear and gentle for live meetings.' },
  { id: 'st_f3', sid: 2, langGroup: 'foreign', gender: 'F', name: 'Nora (F3)', tag: '清晰女声', sampleText: 'Hello, I am Nora. Natural multilingual interpretation is active.' },
  { id: 'st_f4', sid: 3, langGroup: 'foreign', gender: 'F', name: 'Moka (F4)', tag: '明快女声', sampleText: 'Hello, I am Moka. Crisp pacing for real-time speech.' },
  { id: 'st_f5', sid: 4, langGroup: 'foreign', gender: 'F', name: 'Clara (F5)', tag: '知性女声', sampleText: 'Hello, I am Clara. Ready for conferences and talks.' },
  { id: 'st_m1', sid: 5, langGroup: 'foreign', gender: 'M', name: 'Leo (M1)', tag: '沉稳男声·推荐', sampleText: 'Hello, I am Leo. Supertonic offline voice synthesis is ready.' },
  { id: 'st_m2', sid: 6, langGroup: 'foreign', gender: 'M', name: 'Keld (M2)', tag: '醇厚男声', sampleText: 'Hello, I am Keld. Warm and steady for simultaneous translation.' },
  { id: 'st_m3', sid: 7, langGroup: 'foreign', gender: 'M', name: 'Watson (M3)', tag: '播音男声', sampleText: 'Hello, I am Watson. Speaking clearly with low latency.' },
  { id: 'st_m4', sid: 8, langGroup: 'foreign', gender: 'M', name: 'Alphonse (M4)', tag: '温和男声', sampleText: 'Hello, I am Alphonse. Ready for face-to-face conversations.' },
  { id: 'st_m5', sid: 9, langGroup: 'foreign', gender: 'M', name: 'Max (M5)', tag: '活力男声', sampleText: 'Hello, I am Max. Fast and natural offline speech output.' },
];

export function isSupertonicSupportedLang(code: string): boolean {
  const c: string = code.trim().toLowerCase();
  return (
    c === 'en' || c === 'ja' || c === 'ko' ||
    c === 'fr' || c === 'de' || c === 'es' ||
    c === 'ru' || c === 'pt' || c === 'it' ||
    c === 'vi'
  );
}

export function findZhVoice(id: string): TtsVoiceOption {
  const normalized: string = id.trim().toLowerCase();
  for (let i = 0; i < ZH_CORE_VOICES.length; i++) {
    if (ZH_CORE_VOICES[i].id === normalized) {
      return ZH_CORE_VOICES[i];
    }
  }
  return ZH_CORE_VOICES[0];
}

export function findForeignVoice(id: string): TtsVoiceOption {
  const normalized: string = id.trim().toLowerCase();
  for (let i = 0; i < SUPERTONIC_VOICES.length; i++) {
    if (SUPERTONIC_VOICES[i].id === normalized) {
      return SUPERTONIC_VOICES[i];
    }
  }
  return SUPERTONIC_VOICES[0];
}

export function findLanguageOption(code: string): LanguageOption {
  const normalized: string = code.trim().toLowerCase();
  for (let i = 0; i < SUPPORTED_LANGUAGES.length; i++) {
    if (SUPPORTED_LANGUAGES[i].code === normalized) {
      return SUPPORTED_LANGUAGES[i];
    }
  }
  return SUPPORTED_LANGUAGES[0];
}

export type SpeakerRoleType = 'SELF' | 'OTHER';

export interface SensitivityConfig {
  id: 'LOOSE' | 'STANDARD' | 'STRICT';
  label: string;
  highThreshold: number;
  lowThreshold: number;
}

export const SENSITIVITY_PRESETS: SensitivityConfig[] = [
  { id: 'LOOSE', label: '宽松', highThreshold: 0.62, lowThreshold: 0.45 },
  { id: 'STANDARD', label: '标准', highThreshold: 0.55, lowThreshold: 0.40 },
  { id: 'STRICT', label: '严格', highThreshold: 0.48, lowThreshold: 0.35 },
];

export function findSensitivityConfig(id: string): SensitivityConfig {
  for (let i = 0; i < SENSITIVITY_PRESETS.length; i++) {
    if (SENSITIVITY_PRESETS[i].id === id) {
      return SENSITIVITY_PRESETS[i];
    }
  }
  return SENSITIVITY_PRESETS[1];
}

export interface SpeechSpeedConfig {
  id: 'SLOW' | 'NORMAL' | 'FAST';
  label: string;
  rateLabel: string;
  rate: number;
}

export const SPEECH_SPEED_OPTIONS: SpeechSpeedConfig[] = [
  { id: 'SLOW', label: '偏慢', rateLabel: '0.9x', rate: 0.90 },
  { id: 'NORMAL', label: '标准', rateLabel: '1.05x', rate: 1.05 },
  { id: 'FAST', label: '较快', rateLabel: '1.2x', rate: 1.20 },
];

export function findSpeechSpeedConfig(id: string): SpeechSpeedConfig {
  for (let i = 0; i < SPEECH_SPEED_OPTIONS.length; i++) {
    if (SPEECH_SPEED_OPTIONS[i].id === id) {
      return SPEECH_SPEED_OPTIONS[i];
    }
  }
  return SPEECH_SPEED_OPTIONS[1];
}

export type VadSegmentationPresetId = 'FAST' | 'BALANCED' | 'LONG';

export interface VadSegmentationConfig {
  id: VadSegmentationPresetId;
  label: string;
  detail: string;
  threshold: number;
  minSpeechSec: number;
  minSilenceSec: number;
  maxSpeechSec: number;
}

export const VAD_SEGMENTATION_PRESETS: VadSegmentationConfig[] = [
  { id: 'FAST', label: '较快', detail: '0.65s 停顿', threshold: 0.42, minSpeechSec: 0.30, minSilenceSec: 0.65, maxSpeechSec: 28.0 },
  { id: 'BALANCED', label: '标准整句', detail: '1.15s 停顿', threshold: 0.40, minSpeechSec: 0.35, minSilenceSec: 1.15, maxSpeechSec: 28.0 },
  { id: 'LONG', label: '长句连贯', detail: '1.60s 停顿', threshold: 0.38, minSpeechSec: 0.45, minSilenceSec: 1.60, maxSpeechSec: 28.0 },
];

export function findVadSegmentationConfig(id: string): VadSegmentationConfig {
  for (let i = 0; i < VAD_SEGMENTATION_PRESETS.length; i++) {
    if (VAD_SEGMENTATION_PRESETS[i].id === id) {
      return VAD_SEGMENTATION_PRESETS[i];
    }
  }
  return VAD_SEGMENTATION_PRESETS[1];
}

export type ThermalTier = 'NORMAL' | 'WARM' | 'HOT';

export interface LocalTurnSegmentItem {
  samples: Float32Array;
  cleanMask: Uint8Array;
  frameHopSamples: number;
  cleanDurationSec: number;
  overlapRatio: number;
  capturedAtMs: number;
}

export interface AsrRecognizedOutput {
  text: string;
  detectedLang: string;
  backend: string;
  encoderMs?: number;
  decodeMs?: number;
  genTokens?: number;
}

export interface SpeakerExtractOutput {
  embedding: Float32Array;
  cleanDurationSec: number;
  lowQuality: boolean;
}

export interface SpeakerDecisionResult {
  role: SpeakerRoleType;
  similarity: number | null;
  reason: string;
  shouldTranslate: boolean;
}

export interface TranslationMetricStats {
  prefillMs: number;
  decodeMs: number;
  promptTokens: number;
  cachedTokens: number;
  genTokens: number;
  totalMs: number;
  tokensPerSec: number;
  backend: string;
}

export interface StageLatencyInfo {
  asrMs: number;
  speakerMs: number;
  translateMs: number;
  translateTokensPerSec: number | null;
  totalSubtitleMs: number;
  totalAudioTtfaMs: number | null;
}

export interface SessionSpeakerItem {
  id: string;
  defaultLabel: string;
  customName: string | null;
  colorIndex: number;
  sampleCount: number;
}

export function getSpeakerDisplayName(profile: SessionSpeakerItem): string {
  if (profile.customName !== null && profile.customName.trim().length > 0) {
    return profile.customName.trim();
  }
  return profile.defaultLabel;
}

export type SentenceTranslateState = 'translating' | 'done' | 'failed';

@ObservedV2
export class SubtitleSentenceItem {
  public idx: number;
  public utteranceId: number;
  @Trace public source: string;
  @Trace public translation: string;
  @Trace public state: SentenceTranslateState;
  @Trace public speakerId: string | null;
  public startSec: number;
  public endSec: number;

  constructor(
    idx: number,
    source: string,
    translation: string = '',
    state: SentenceTranslateState = 'translating',
    speakerId: string | null = null,
    startSec: number = 0,
    endSec: number = 0,
    utteranceId: number = 0
  ) {
    this.idx = idx;
    this.utteranceId = utteranceId;
    this.source = source;
    this.translation = translation;
    this.state = state;
    this.speakerId = speakerId;
    this.startSec = startSec;
    this.endSec = endSec;
  }
}

@ObservedV2
export class SubtitleRecord {
  public id: number;
  @Trace public role: SpeakerRoleType;
  @Trace public detectedLang: string;
  @Trace public originalText: string;
  @Trace public unstableTail: string = '';
  @Trace public isStreamingAsr: boolean = false;
  @Trace public translatedText: string | null;
  @Trace public isTranslating: boolean;
  @Trace public speakerId: string | null;
  @Trace public latencyMs: number | null;
  @Trace public stageLatency: StageLatencyInfo | null;
  @Trace public sentences: SubtitleSentenceItem[] = [];
  public timestampMs: number;

  constructor(
    id: number,
    role: SpeakerRoleType,
    detectedLang: string,
    originalText: string,
    translatedText: string | null = null,
    isTranslating: boolean = false,
    speakerId: string | null = null,
    latencyMs: number | null = null,
    stageLatency: StageLatencyInfo | null = null,
    timestampMs: number = Date.now()
  ) {
    this.id = id;
    this.role = role;
    this.detectedLang = detectedLang;
    this.originalText = originalText;
    this.translatedText = translatedText;
    this.isTranslating = isTranslating;
    this.speakerId = speakerId;
    this.latencyMs = latencyMs;
    this.stageLatency = stageLatency;
    this.timestampMs = timestampMs;
  }
}

export interface AudioRouteInfo {
  builtInMicName: string | null;
  isBuiltInMicAvailable: boolean;
  isMicLocked: boolean;
}

export interface EngineStatusSummary {
  segmenterBackend: string;
  asrBackend: string;
  speakerBackend: string;
  translatorBackend: string;
  ttsBackend: string;
}

export type OfflineModelKind =
  | 'SILERO_VAD'
  | 'SPEAKER_SEGMENTATION'
  | 'QWEN3_ASR_0_6B'
  | 'CAMPP_SPEAKER'
  | 'HY_MT3_TRANSLATOR'
  | 'SUPERTONIC_MULTILINGUAL_TTS';

export interface ModelRemoteFile {
  url: string;
  relativePath: string;
}

export interface OfflineModelCatalogItem {
  kind: OfflineModelKind;
  id: string;
  name: string;
  description: string;
  sizeMb: number;
  required: boolean;
  files: ModelRemoteFile[];
}

export type ModelDownloadStatusType = 'NOT_DOWNLOADED' | 'DOWNLOADING' | 'VERIFYING' | 'READY' | 'ERROR';

export interface ModelDownloadStatus {
  status: ModelDownloadStatusType;
  progress: number;
  errorMessage: string;
}

export interface SpeakerColorSwatch {
  accentHex: string;
  bgLightHex: string;
  bgDarkHex: string;
}

export interface InterpretationSessionMeta {
  id: string;
  title: string;
  createdAtMs: number;
  updatedAtMs: number;
  targetLangCode: TargetLangCode;
  itemCount: number;
  previewText: string;
  durationSec: number;
}

export type SessionExportFormat = 'TRANSLATION_ONLY' | 'BILINGUAL' | 'MARKDOWN_FULL';

export interface SessionGroupSection {
  label: string;
  items: InterpretationSessionMeta[];
}

export interface StoredSubtitleSentenceItem {
  idx: number;
  source: string;
  translation: string;
  speakerId: string | null;
  startSec: number;
  endSec: number;
}

export interface StoredSubtitleItem {
  id: number;
  role: SpeakerRoleType;
  detectedLang: string;
  originalText: string;
  translatedText: string | null;
  speakerId: string | null;
  timestampMs: number;
  sentences?: StoredSubtitleSentenceItem[];
}

export interface StoredSessionPayload {
  meta: InterpretationSessionMeta;
  subtitles: StoredSubtitleItem[];
  speakers: SessionSpeakerItem[];
}

export const SPEAKER_PALETTE: SpeakerColorSwatch[] = [
  { accentHex: '#0A59F7', bgLightHex: '#EAF1FF', bgDarkHex: '#182848' },
  { accentHex: '#008B8B', bgLightHex: '#E6F7F7', bgDarkHex: '#143336' },
  { accentHex: '#D97706', bgLightHex: '#FEF3E2', bgDarkHex: '#3B2A14' },
  { accentHex: '#7C3AED', bgLightHex: '#F2ECFE', bgDarkHex: '#2C1E4A' },
  { accentHex: '#DB2777', bgLightHex: '#FCEAF3', bgDarkHex: '#421C31' },
  { accentHex: '#16A34A', bgLightHex: '#E8F8EE', bgDarkHex: '#153823' },
];
