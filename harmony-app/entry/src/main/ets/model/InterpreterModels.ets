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
  { code: 'vi', flag: '🇻🇳', displayName: '越南语', shortLabel: '越', supportsTts: false },
];

export interface TtsVoiceOption {
  id: string;
  speakerKey: string;
  gender: 'F' | 'M';
  name: string;
  tag: string;
  sampleLang: TargetLangCode;
  sampleText: string;
}

/**
 * Qwen3-TTS-12Hz-0.6B-CustomVoice 统一多语种离线音色（9 个内置说话人，均支持中/英/日/韩/法/德/西/俄/葡/意 10 语种）。
 */
export const QWEN3_TTS_VOICES: TtsVoiceOption[] = [
  {
    id: 'vivian',
    speakerKey: 'vivian',
    gender: 'F',
    name: 'Vivian',
    tag: '明亮女声·推荐',
    sampleLang: 'zh',
    sampleText: '你好，我是 Vivian，今年营收增长了1.6亿，离线同声传译已就绪。',
  },
  {
    id: 'serena',
    speakerKey: 'serena',
    gender: 'F',
    name: 'Serena',
    tag: '温柔女声',
    sampleLang: 'zh',
    sampleText: '你好，我是 Serena，声音柔和清晰，适合会议长时间播报。',
  },
  {
    id: 'uncle_fu',
    speakerKey: 'uncle_fu',
    gender: 'M',
    name: 'Uncle Fu',
    tag: '沉稳男声·推荐',
    sampleLang: 'zh',
    sampleText: '你好，我是 Uncle Fu，沉稳播音腔，为你提供流畅离线同传。',
  },
  {
    id: 'ryan',
    speakerKey: 'ryan',
    gender: 'M',
    name: 'Ryan',
    tag: '英文男声·推荐',
    sampleLang: 'en',
    sampleText: 'Hello, I am Ryan. Revenue reached 1.6 billion dollars this quarter.',
  },
  {
    id: 'aiden',
    speakerKey: 'aiden',
    gender: 'M',
    name: 'Aiden',
    tag: '阳光美音',
    sampleLang: 'en',
    sampleText: 'Hello, I am Aiden. Natural multilingual offline voice synthesis is ready.',
  },
  {
    id: 'ono_anna',
    speakerKey: 'ono_anna',
    gender: 'F',
    name: 'Ono Anna',
    tag: '轻快女声·日语',
    sampleLang: 'ja',
    sampleText: 'こんにちは、Ono Anna です。オフライン同時通訳の準備ができました。',
  },
  {
    id: 'sohee',
    speakerKey: 'sohee',
    gender: 'F',
    name: 'Sohee',
    tag: '温暖女声·韩语',
    sampleLang: 'ko',
    sampleText: '안녕하세요, Sohee입니다. 오프라인 동시통역이 준비되었습니다.',
  },
  {
    id: 'dylan',
    speakerKey: 'dylan',
    gender: 'M',
    name: 'Dylan',
    tag: '京味男声',
    sampleLang: 'zh',
    sampleText: '你好，我是 Dylan，带点北京腔的自然男声，随时可以开始同传。',
  },
  {
    id: 'eric',
    speakerKey: 'eric',
    gender: 'M',
    name: 'Eric',
    tag: '川渝男声',
    sampleLang: 'zh',
    sampleText: '你好，我是 Eric，轻松自然的四川风味男声，离线播报已就绪。',
  },
];

export function isQwen3TtsSupportedLang(code: string): boolean {
  const c: string = code.trim().toLowerCase();
  return (
    c === 'zh' || c === 'en' || c === 'ja' || c === 'ko' ||
    c === 'fr' || c === 'de' || c === 'es' ||
    c === 'ru' || c === 'pt' || c === 'it'
  );
}

export function findTtsVoice(id: string): TtsVoiceOption {
  const normalized: string = id.trim().toLowerCase();
  for (let i = 0; i < QWEN3_TTS_VOICES.length; i++) {
    if (QWEN3_TTS_VOICES[i].id === normalized) {
      return QWEN3_TTS_VOICES[i];
    }
  }
  return QWEN3_TTS_VOICES[0];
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
  | 'QWEN3_TTS_0_6B';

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
