export type TargetLangCode = 'zh' | 'en' | 'ja' | 'ko' | 'fr' | 'de' | 'es' | 'ru' | 'pt' | 'it' | 'th' | 'vi';
export type SourceLangLockCode = 'auto' | TargetLangCode;
export type SpeakerRoleType = 'SELF' | 'OTHER';
export type VadSegmentationPresetId = 'FAST' | 'BALANCED' | 'LONG';
export type ThermalTier = 'NORMAL' | 'WARM' | 'HOT';
export type SentenceTranslateState = 'translating' | 'done' | 'failed';
export type OfflineModelKind = 'SILERO_VAD' | 'SPEAKER_SEGMENTATION' | 'QWEN3_ASR_0_6B' | 'CAMPP_SPEAKER' | 'HY_MT3_TRANSLATOR' | 'QWEN3_TTS_0_6B';
export type ModelDownloadStatusType = 'NOT_DOWNLOADED' | 'DOWNLOADING' | 'VERIFYING' | 'READY' | 'ERROR';
export type SessionExportFormat = 'TRANSLATION_ONLY' | 'BILINGUAL' | 'MARKDOWN_FULL';

export interface SourceLangOption { code: SourceLangLockCode; flag: string; shortLabel: string; label: string; }
export interface LanguageOption { code: TargetLangCode; flag: string; displayName: string; shortLabel: string; supportsTts: boolean; }
export interface TtsVoiceOption { id: string; speakerKey: string; gender: 'F' | 'M'; name: string; tag: string; sampleLang: TargetLangCode; sampleText: string; }
export interface SensitivityConfig { id: 'LOOSE' | 'STANDARD' | 'STRICT'; label: string; highThreshold: number; lowThreshold: number; }
export interface SpeechSpeedConfig { id: 'SLOW' | 'NORMAL' | 'FAST'; label: string; rateLabel: string; rate: number; }
export interface VadSegmentationConfig { id: VadSegmentationPresetId; label: string; detail: string; threshold: number; minSpeechSec: number; minSilenceSec: number; maxSpeechSec: number; }
export interface StageLatencyInfo { asrMs: number; speakerMs: number; translateMs: number; translateTokensPerSec: number | null; totalSubtitleMs: number; totalAudioTtfaMs: number | null; }
export interface SessionSpeakerItem { id: string; defaultLabel: string; customName: string | null; colorIndex: number; sampleCount: number; }
export interface AudioRouteInfo { builtInMicName: string | null; isBuiltInMicAvailable: boolean; isMicLocked: boolean; }
export interface EngineStatusSummary { segmenterBackend: string; asrBackend: string; speakerBackend: string; translatorBackend: string; ttsBackend: string; }
export interface ModelRemoteFile {
  url: string;
  relativePath: string;
  fallbackUrl?: string;
  huggingFaceUrl?: string;
  bytes: number;
  sha256: string;
}
export interface OfflineModelCatalogItem { kind: OfflineModelKind; id: string; name: string; description: string; sizeMb: number; required: boolean; files: ModelRemoteFile[]; }
export interface ModelDownloadStatus { status: ModelDownloadStatusType; progress: number; errorMessage: string; }
export interface SpeakerColorSwatch { accentHex: string; bgLightHex: string; bgDarkHex: string; }
export interface InterpretationSessionMeta {
  id: string; title: string; createdAtMs: number; updatedAtMs: number;
  targetLangCode: TargetLangCode; itemCount: number; previewText: string; durationSec: number;
  favorite?: boolean; folder?: string; trashed?: boolean;
}
export interface SessionGroupSection { label: string; items: InterpretationSessionMeta[]; }
export interface StoredSubtitleSentenceItem { idx: number; source: string; translation: string; speakerId: string | null; startSec: number; endSec: number; }
export interface StoredSubtitleItem { id: number; role: SpeakerRoleType; detectedLang: string; originalText: string; translatedText: string | null; speakerId: string | null; timestampMs: number; sentences?: StoredSubtitleSentenceItem[]; }
export interface StoredSessionPayload { meta: InterpretationSessionMeta; subtitles: StoredSubtitleItem[]; speakers: SessionSpeakerItem[]; }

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

export const QWEN3_TTS_VOICES: TtsVoiceOption[] = [
  { id: 'zf_001', speakerKey: 'zf_001', gender: 'F', name: '清亮女声', tag: '普通话·推荐', sampleLang: 'zh', sampleText: '你好，今年营收增长了1.6亿，同比增长23.5%，离线同声传译已就绪。' },
  { id: 'zf_002', speakerKey: 'zf_002', gender: 'F', name: '温柔女声', tag: '柔和清晰', sampleLang: 'zh', sampleText: '你好，声音柔和自然，适合长时间会议同声传译播报。' },
  { id: 'zf_003', speakerKey: 'zf_003', gender: 'F', name: '知性女声', tag: '专业播音', sampleLang: 'zh', sampleText: '你好，端侧离线同声传译引擎运行平稳，实时响应流畅。' },
  { id: 'zm_009', speakerKey: 'zm_009', gender: 'M', name: '沉稳男声', tag: '普通话·推荐', sampleLang: 'zh', sampleText: '你好，沉稳播音男声，为你提供低延迟离线同声传译。' },
  { id: 'zm_010', speakerKey: 'zm_010', gender: 'M', name: '磁性男声', tag: '清晰有力', sampleLang: 'zh', sampleText: '你好，离线语音引擎已就绪，随时可以开始实时翻译。' },
  { id: 'af_maple', speakerKey: 'af_maple', gender: 'F', name: 'Maple', tag: '美式女声·推荐', sampleLang: 'en', sampleText: 'Hello, I am Maple. Revenue reached 1.6 billion dollars this quarter, up 23.5%.' },
  { id: 'af_sol', speakerKey: 'af_sol', gender: 'F', name: 'Sol', tag: '明快美音', sampleLang: 'en', sampleText: 'Hello, I am Sol. Fast offline simultaneous interpretation is ready.' },
  { id: 'bf_vale', speakerKey: 'bf_vale', gender: 'F', name: 'Vale', tag: '英式女声', sampleLang: 'en', sampleText: 'Hello, I am Vale. Natural British offline voice synthesis is ready.' },
];

export const SENSITIVITY_PRESETS: SensitivityConfig[] = [
  { id: 'LOOSE', label: '宽松', highThreshold: 0.62, lowThreshold: 0.45 },
  { id: 'STANDARD', label: '标准', highThreshold: 0.55, lowThreshold: 0.40 },
  { id: 'STRICT', label: '严格', highThreshold: 0.48, lowThreshold: 0.35 },
];

export const SPEECH_SPEED_OPTIONS: SpeechSpeedConfig[] = [
  { id: 'SLOW', label: '偏慢', rateLabel: '0.9x', rate: 0.90 },
  { id: 'NORMAL', label: '标准', rateLabel: '1.2x', rate: 1.20 },
  { id: 'FAST', label: '较快', rateLabel: '1.4x', rate: 1.40 },
];

export const VAD_SEGMENTATION_PRESETS: VadSegmentationConfig[] = [
  { id: 'FAST', label: '较快', detail: '0.65s 停顿', threshold: 0.42, minSpeechSec: 0.30, minSilenceSec: 0.65, maxSpeechSec: 28.0 },
  { id: 'BALANCED', label: '标准整句', detail: '1.15s 停顿', threshold: 0.40, minSpeechSec: 0.35, minSilenceSec: 1.15, maxSpeechSec: 28.0 },
  { id: 'LONG', label: '长句连贯', detail: '1.60s 停顿', threshold: 0.38, minSpeechSec: 0.45, minSilenceSec: 1.60, maxSpeechSec: 28.0 },
];

export const SPEAKER_PALETTE: SpeakerColorSwatch[] = [
  { accentHex: '#0A59F7', bgLightHex: '#EAF1FF', bgDarkHex: '#182848' },
  { accentHex: '#008B8B', bgLightHex: '#E6F7F7', bgDarkHex: '#143336' },
  { accentHex: '#D97706', bgLightHex: '#FEF3E2', bgDarkHex: '#3B2A14' },
  { accentHex: '#7C3AED', bgLightHex: '#F2ECFE', bgDarkHex: '#2C1E4A' },
  { accentHex: '#DB2777', bgLightHex: '#FCEAF3', bgDarkHex: '#421C31' },
  { accentHex: '#16A34A', bgLightHex: '#E8F8EE', bgDarkHex: '#153823' },
];

const LEGACY_VOICE_MAP: Map<string, string> = new Map<string, string>([
  ['vivian', 'zf_001'], ['serena', 'zf_002'], ['uncle_fu', 'zm_009'],
  ['dylan', 'zm_010'], ['eric', 'zm_010'], ['ryan', 'af_maple'], ['aiden', 'af_sol'],
]);

export function normalizeSourceLangLock(code: string): SourceLangLockCode {
  const c: string = code.trim().toLowerCase();
  const found: SourceLangOption | undefined = SOURCE_LANG_OPTIONS.find((x: SourceLangOption): boolean => x.code === c);
  return found !== undefined ? found.code : 'auto';
}

export function findLanguageOption(code: string): LanguageOption {
  const c: string = code.trim().toLowerCase();
  return SUPPORTED_LANGUAGES.find((x: LanguageOption): boolean => x.code === c) ?? SUPPORTED_LANGUAGES[0];
}

export function supportsOfflineSpeech(code: string): boolean {
  const c: string = code.trim().toLowerCase();
  const found: LanguageOption | undefined = SUPPORTED_LANGUAGES.find((x: LanguageOption): boolean => x.code === c);
  return found !== undefined && found.supportsTts;
}

export function findTtsVoice(id: string): TtsVoiceOption {
  const raw: string = id.trim().toLowerCase();
  const normalized: string = LEGACY_VOICE_MAP.get(raw) ?? raw;
  return QWEN3_TTS_VOICES.find((v: TtsVoiceOption): boolean => v.id === normalized) ?? QWEN3_TTS_VOICES[0];
}

export function findSensitivityConfig(id: string): SensitivityConfig {
  return SENSITIVITY_PRESETS.find((x: SensitivityConfig): boolean => x.id === id) ?? SENSITIVITY_PRESETS[1];
}

export function findSpeechSpeedConfig(id: string): SpeechSpeedConfig {
  return SPEECH_SPEED_OPTIONS.find((x: SpeechSpeedConfig): boolean => x.id === id) ?? SPEECH_SPEED_OPTIONS[1];
}

export function findVadSegmentationConfig(id: string): VadSegmentationConfig {
  return VAD_SEGMENTATION_PRESETS.find((x: VadSegmentationConfig): boolean => x.id === id) ?? VAD_SEGMENTATION_PRESETS[1];
}

export function getSpeakerDisplayName(profile: SessionSpeakerItem): string {
  return (profile.customName !== null && profile.customName.trim().length > 0)
    ? profile.customName.trim()
    : profile.defaultLabel;
}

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
    idx: number, source: string, translation: string = '',
    state: SentenceTranslateState = 'translating', speakerId: string | null = null,
    startSec: number = 0, endSec: number = 0, utteranceId: number = 0
  ) {
    this.idx = idx; this.utteranceId = utteranceId; this.source = source; this.translation = translation;
    this.state = state; this.speakerId = speakerId; this.startSec = startSec; this.endSec = endSec;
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
    id: number, role: SpeakerRoleType, detectedLang: string, originalText: string,
    translatedText: string | null = null, isTranslating: boolean = false,
    speakerId: string | null = null, latencyMs: number | null = null,
    stageLatency: StageLatencyInfo | null = null, timestampMs: number = Date.now()
  ) {
    this.id = id; this.role = role; this.detectedLang = detectedLang; this.originalText = originalText;
    this.translatedText = translatedText; this.isTranslating = isTranslating; this.speakerId = speakerId;
    this.latencyMs = latencyMs; this.stageLatency = stageLatency; this.timestampMs = timestampMs;
  }
}
