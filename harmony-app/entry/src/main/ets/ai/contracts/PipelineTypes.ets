import {
  LanguageOption,
  SessionSpeakerItem,
  SubtitleRecord,
  TranslationMetricStats,
} from '../../model/InterpreterModels';

export type SegmentCause = 'silence' | 'speakerSwitch' | 'maxLength' | 'pause';

export type LanguageBasis = 'manual' | 'model' | 'script' | 'tentative' | 'unknown';

export interface RunIdentity {
  sessionId: string;
  epoch: number;
}

export interface RunStamp {
  run: RunIdentity;
  records: number;
  capture: number;
  playback: number;
}

export interface SpeechSegment {
  segmentId: number;
  stamp: RunStamp;
  startMs: number;
  endMs: number;
  capturedAtMs: number;
  samples: Float32Array;
  cleanMask: Uint8Array;
  frameHopSamples: number;
  cleanDurationSec: number;
  overlapRatio: number;
  cause: SegmentCause;
  pauseTail: boolean;
}

export interface Transcript {
  segmentId: number;
  text: string;
  partial: boolean;
  lang: string;
  langBasis: LanguageBasis;
  backend: string;
  asrMs: number;
  encoderMs?: number;
  decodeMs?: number;
  genTokens?: number;
  notice?: string;
}

export interface SpeakerAnalysis {
  segmentId: number;
  embedding: Float32Array | null;
  selfSimilarity: number | null;
  cleanSec: number;
  overlapRatio: number;
  lowQuality: boolean;
  speakerMs: number;
}

export interface SpeakerRevision {
  fromId: string;
  intoId: string;
}

export interface SpeakerClusterOutcome {
  speakerId: string | null;
  revisions: SpeakerRevision[];
  bestSim?: number;
  secondBestSim?: number;
}

export interface SpeakerClusterNode {
  id: string;
  defaultLabel: string;
  customName: string | null;
  colorIndex: number;
  centroid: Float32Array;
  sampleCount: number;
  userLocked: boolean;
}

export interface ClusterSnapshotState {
  clusters: SpeakerClusterNode[];
  lastSpeakerId: string | null;
  nextSlotIndex: number;
}

export interface Utterance {
  utteranceId: number;
  recordId: number;
  sentenceIdx?: number;
  stamp: RunStamp;
  text: string;
  sourceLang: string;
  targetLang: LanguageOption;
  capturedAtMs: number;
  asrMs: number;
  speakerMs: number;
  basePrevTranslation: string;
}

export interface TranslationChunk {
  utteranceId: number;
  recordId: number;
  sentenceIdx?: number;
  text: string;
  final: boolean;
  translateMs?: number;
  echoedPrompt?: boolean;
  stats?: TranslationMetricStats | null;
}

export interface PipelinePartialTelemetry {
  itemId: number;
  stepIndex: number;
  wallMs: number;
  skippedBusy: boolean;
  stableLen: number;
  unstableLen: number;
  encoderMs?: number;
  lockWaitMs?: number;
  queueWaitMs?: number;
  prefillMs?: number;
  decodeMs?: number;
  cachedKvTokens?: number;
  asrTotalMs?: number;
}

export interface PipelineCommitTelemetry {
  recordId: number;
  utteranceId?: number;
  segmentId: number;
  role: string;
  speakerId: string | null;
  sourceText: string;
  audioStartMs: number;
  audioEndMs: number;
  asrMs: number;
  speakerMs: number;
  cause: SegmentCause;
  wallMs: number;
}

export interface PipelineTranslationTelemetry {
  recordId: number;
  utteranceId: number;
  sourceText: string;
  translatedText: string;
  echoedPrompt: boolean;
  translateMs: number;
  prefillMs: number;
  decodeMs: number;
  promptTokens: number;
  cachedTokens: number;
  genTokens: number;
  wallMs: number;
  queueWaitMs?: number;
  cacheHit?: boolean;
}

export interface PipelineTelemetrySink {
  onPartialStep(ev: PipelinePartialTelemetry): void;
  onTurnCommitted(ev: PipelineCommitTelemetry): void;
  onTranslationCompleted(ev: PipelineTranslationTelemetry): void;
}

export interface PipelineCallbacks {
  onRecognitionError?: (message: string) => void;
  onSubtitlesChanged: (items: SubtitleRecord[]) => void;
  onSpeakersChanged: (profiles: SessionSpeakerItem[]) => void;
  onBackpressureChanged: (warning: boolean) => void;
  onAudioLevelChanged: (level: number) => void;
  onPlayingSubtitleChanged: (itemId: number | null) => void;
}

export interface SessionClearSnapshot {
  subtitles: SubtitleRecord[];
  clusterSnapshot: ClusterSnapshotState;
}
