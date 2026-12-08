export type TargetLangCode = 'zh' | 'en' | 'ja' | 'ko' | 'yue';
export type SourceLangLockCode = 'auto' | TargetLangCode;

export interface SourceLangOption {
  code: SourceLangLockCode;
  label: string;
}

export const SOURCE_LANG_OPTIONS: SourceLangOption[] = [
  { code: 'auto', label: '自动' },
  { code: 'zh', label: '中文' },
  { code: 'en', label: '英语' },
  { code: 'ja', label: '日语' },
  { code: 'ko', label: '韩语' },
  { code: 'yue', label: '粤语' },
];

export function normalizeSourceLangLock(code: string): SourceLangLockCode {
  const c: string = code.trim().toLowerCase();
  if (c === 'zh' || c === 'en' || c === 'ja' || c === 'ko' || c === 'yue') {
    return c as SourceLangLockCode;
  }
  return 'auto';
}

export interface LanguageOption {
  code: TargetLangCode;
  displayName: string;
  shortLabel: string;
  coreSpeechCode: string;
  supportsSystemNpuTts: boolean;
}

export const SUPPORTED_LANGUAGES: LanguageOption[] = [
  { code: 'zh', displayName: '中文', shortLabel: '中', coreSpeechCode: 'zh-CN', supportsSystemNpuTts: true },
  { code: 'en', displayName: '英语', shortLabel: '英', coreSpeechCode: 'en-US', supportsSystemNpuTts: true },
  { code: 'ja', displayName: '日语', shortLabel: '日', coreSpeechCode: '', supportsSystemNpuTts: false },
  { code: 'ko', displayName: '韩语', shortLabel: '韩', coreSpeechCode: '', supportsSystemNpuTts: false },
  { code: 'yue', displayName: '粤语', shortLabel: '粤', coreSpeechCode: '', supportsSystemNpuTts: false },
];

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

export const SPEAKER_PALETTE: SpeakerColorSwatch[] = [
  { accentHex: '#0A59F7', bgLightHex: '#EAF1FF', bgDarkHex: '#182848' },
  { accentHex: '#008B8B', bgLightHex: '#E6F7F7', bgDarkHex: '#143336' },
  { accentHex: '#D97706', bgLightHex: '#FEF3E2', bgDarkHex: '#3B2A14' },
  { accentHex: '#7C3AED', bgLightHex: '#F2ECFE', bgDarkHex: '#2C1E4A' },
  { accentHex: '#DB2777', bgLightHex: '#FCEAF3', bgDarkHex: '#421C31' },
  { accentHex: '#16A34A', bgLightHex: '#E8F8EE', bgDarkHex: '#153823' },
];
