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
  { code: 'ja', flag: '🇯🇵', displayName: '日语', shortLabel: '日', supportsTts: false },
  { code: 'ko', flag: '🇰🇷', displayName: '韩语', shortLabel: '韩', supportsTts: false },
  { code: 'fr', flag: '🇫🇷', displayName: '法语', shortLabel: '法', supportsTts: false },
  { code: 'de', flag: '🇩🇪', displayName: '德语', shortLabel: '德', supportsTts: false },
  { code: 'es', flag: '🇪🇸', displayName: '西班牙语', shortLabel: '西', supportsTts: false },
  { code: 'ru', flag: '🇷🇺', displayName: '俄语', shortLabel: '俄', supportsTts: false },
  { code: 'pt', flag: '🇵🇹', displayName: '葡萄牙语', shortLabel: '葡', supportsTts: false },
  { code: 'it', flag: '🇮🇹', displayName: '意大利语', shortLabel: '意', supportsTts: false },
  { code: 'th', flag: '🇹🇭', displayName: '泰语', shortLabel: '泰', supportsTts: false },
  { code: 'vi', flag: '🇻🇳', displayName: '越南语', shortLabel: '越', supportsTts: false },
];

export type TtsVoiceLangGroup = 'zh' | 'en';

export interface KokoroVoiceOption {
  id: string;
  sid: number;
  langGroup: TtsVoiceLangGroup;
  gender: 'F' | 'M';
  name: string;
  tag: string;
  sampleText: string;
}

/**
 * Kokoro-82M v1.1-zh 精选中文音色（sid 严格对应 sherpa-onnx voices.bin 103 音色表）。
 */
export const KOKORO_ZH_VOICES: KokoroVoiceOption[] = [
  { id: 'zf_001', sid: 3, langGroup: 'zh', gender: 'F', name: '清雅女声', tag: '推荐', sampleText: '你好，这是清雅女声，离线同声传译已就绪。' },
  { id: 'zf_002', sid: 4, langGroup: 'zh', gender: 'F', name: '温柔女声', tag: '柔和', sampleText: '你好，这是温柔女声，听起来更轻松自然。' },
  { id: 'zf_003', sid: 5, langGroup: 'zh', gender: 'F', name: '明快女声', tag: '干练', sampleText: '你好，这是明快女声，适合快节奏会议播报。' },
  { id: 'zf_006', sid: 8, langGroup: 'zh', gender: 'F', name: '知性女声', tag: '大方', sampleText: '你好，这是知性女声，适合商务沟通与演讲。' },
  { id: 'zm_010', sid: 59, langGroup: 'zh', gender: 'M', name: '沉稳男声', tag: '推荐', sampleText: '你好，这是沉稳男声，离线同声传译已就绪。' },
  { id: 'zm_009', sid: 58, langGroup: 'zh', gender: 'M', name: '醇厚男声', tag: '磁性', sampleText: '你好，这是醇厚男声，声音浑厚清晰。' },
  { id: 'zm_011', sid: 60, langGroup: 'zh', gender: 'M', name: '清晰男声', tag: '播音', sampleText: '你好，这是清晰男声，适合会议实时同传。' },
  { id: 'zm_013', sid: 62, langGroup: 'zh', gender: 'M', name: '温和男声', tag: '亲切', sampleText: '你好，这是温和男声，适合面对面交流。' },
];

/**
 * Kokoro-82M v1.1-zh 官方英语音色（sid 0~2）。
 */
export const KOKORO_EN_VOICES: KokoroVoiceOption[] = [
  { id: 'af_maple', sid: 0, langGroup: 'en', gender: 'F', name: 'Maple', tag: '美式女声', sampleText: 'Hello, I am Maple. Offline voice interpretation is ready.' },
  { id: 'af_sol', sid: 1, langGroup: 'en', gender: 'F', name: 'Sol', tag: '美式清亮', sampleText: 'Hello, I am Sol. Clear and crisp for live meetings.' },
  { id: 'bf_vale', sid: 2, langGroup: 'en', gender: 'F', name: 'Vale', tag: '英式沉稳', sampleText: 'Hello, I am Vale. Speaking in a calm British accent.' },
];

export function findKokoroZhVoice(id: string): KokoroVoiceOption {
  const normalized: string = id.trim().toLowerCase();
  for (let i = 0; i < KOKORO_ZH_VOICES.length; i++) {
    if (KOKORO_ZH_VOICES[i].id === normalized) {
      return KOKORO_ZH_VOICES[i];
    }
  }
  return KOKORO_ZH_VOICES[0];
}

export function findKokoroEnVoice(id: string): KokoroVoiceOption {
  const normalized: string = id.trim().toLowerCase();
  for (let i = 0; i < KOKORO_EN_VOICES.length; i++) {
    if (KOKORO_EN_VOICES[i].id === normalized) {
      return KOKORO_EN_VOICES[i];
    }
  }
  return KOKORO_EN_VOICES[0];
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
  { id: 'FAST', label: '较快', detail: '0.45s 停顿', threshold: 0.42, minSpeechSec: 0.30, minSilenceSec: 0.45, maxSpeechSec: 10.0 },
  { id: 'BALANCED', label: '标准整句', detail: '0.65s 停顿', threshold: 0.40, minSpeechSec: 0.35, minSilenceSec: 0.65, maxSpeechSec: 10.0 },
  { id: 'LONG', label: '长句连贯', detail: '1.00s 停顿', threshold: 0.38, minSpeechSec: 0.45, minSilenceSec: 1.00, maxSpeechSec: 10.0 },
];

export function findVadSegmentationConfig(id: string): VadSegmentationConfig {
  for (let i = 0; i < VAD_SEGMENTATION_PRESETS.length; i++) {
    if (VAD_SEGMENTATION_PRESETS[i].id === id) {
      return VAD_SEGMENTATION_PRESETS[i];
    }
  }
  return VAD_SEGMENTATION_PRESETS[1];
}

export type ThermalTier = 'NORMAL' | 'HOT';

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

@ObservedV2
export class SubtitleRecord {
  public id: number;
  @Trace public role: SpeakerRoleType;
  @Trace public detectedLang: string;
  @Trace public originalText: string;
  @Trace public translatedText: string | null;
  @Trace public isTranslating: boolean;
  @Trace public speakerId: string | null;
  @Trace public latencyMs: number | null;
  @Trace public stageLatency: StageLatencyInfo | null;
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
  | 'FUN_ASR_MLT_NANO'
  | 'CAMPP_SPEAKER'
  | 'HY_MT3_TRANSLATOR'
  | 'KOKORO_MULTILINGUAL_TTS';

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

export interface StoredSubtitleItem {
  id: number;
  role: SpeakerRoleType;
  detectedLang: string;
  originalText: string;
  translatedText: string | null;
  speakerId: string | null;
  timestampMs: number;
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
