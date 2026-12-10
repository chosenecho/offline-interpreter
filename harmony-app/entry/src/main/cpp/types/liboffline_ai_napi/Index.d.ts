export interface NativeVadInitResult {
  handle: number;
  backend: string;
  errorMessage: string;
}

export interface NativePerfSnapshot {
  wallMs: number;
  procCpuMs: number;
  rssKb: number;
  schedSubmitted: number;
  schedCompleted: number;
  schedCancelled: number;
  schedMaxWaitMs: number;
  schedAsrDepth: number;
  schedTranslateDepth: number;
  schedNpuDepth: number;
}

export interface NativeSegmenterInitResult {
  handle: number;
  backend: string;
  errorMessage: string;
}

export interface NativeLocalTurnSegment {
  startSample: number;
  endSample: number;
  frameHopSamples: number;
  localSpeaker: number;
  cleanDurationSec: number;
  overlapRatio: number;
  cleanMask: Uint8Array;
}

export interface NativeSegmentTurnsResult {
  turns: NativeLocalTurnSegment[];
  cutSample: number;
  latencyMs: number;
  errorMessage: string;
}

export interface NativeQwen3AsrInitResult {
  handle: number;
  encoderBackend: string;
  llmBackend: string;
  errorMessage: string;
}

export interface NativeQwen3AsrResult {
  language: string;
  text: string;
  encoderMs: number;
  lockWaitMs?: number;
  queueWaitMs?: number;
  prefillMs: number;
  decodeMs: number;
  genTokens: number;
  latencyMs: number;
  backend: string;
  errorMessage: string;
}

export interface NativeQwen3StreamStepResult {
  streamId: number;
  stepIndex: number;
  skippedBusy: boolean;
  audioSec: number;
  melFrames?: number;
  audioTokens?: number;
  cachedAudioTokens?: number;
  cachedKvTokens?: number;
  language: string;
  stableText: string;
  unstableText: string;
  fullText: string;
  encoderMs: number;
  lockWaitMs?: number;
  queueWaitMs?: number;
  prefillMs: number;
  decodeMs: number;
  totalMs: number;
  backend: string;
  errorMessage: string;
}

export interface NativeSpeakerInitResult {
  handle: number;
  backend: string;
  deviceName: string;
  errorMessage: string;
}

export interface NativeSpeakerEmbeddingResult {
  embedding: Float32Array;
  cleanDurationSec: number;
  lowQuality: boolean;
  latencyMs: number;
  queueWaitMs?: number;
  backend: string;
  errorMessage: string;
}

export interface NativeTranslatorInitResult {
  handle: number;
  backend: string;
  errorMessage: string;
}

export interface NativeTranslateResult {
  text: string;
  prefillMs: number;
  decodeMs: number;
  promptTokens: number;
  cachedTokens: number;
  genTokens: number;
  totalMs: number;
  queueWaitMs?: number;
  cacheHit?: boolean;
  backend: string;
  errorMessage: string;
}

export const initVadAsync: (
  onnxPath: string,
  threshold: number,
  minSpeechSec: number,
  minSilenceSec: number
) => Promise<NativeVadInitResult>;

export const vadAcceptFrame: (
  handle: number,
  samples: Float32Array
) => boolean;

export const vadConfigure: (
  handle: number,
  threshold: number,
  minSpeechSec: number,
  minSilenceSec: number
) => void;

export const vadReset: (handle: number) => void;

export const releaseVad: (handle: number) => void;

export const initSegmenterAsync: (
  onnxPath: string,
  numThreads: number
) => Promise<NativeSegmenterInitResult>;

export const segmentTurnsAsync: (
  handle: number,
  samples: Float32Array,
  sampleRate: number,
  streamingProbe: boolean
) => Promise<NativeSegmentTurnsResult>;

export const releaseSegmenter: (handle: number) => void;

export const initQwen3AsrAsync: (
  encoderOnnxPath: string,
  llmGgufPath: string,
  decodeThreads: number,
  prefillThreads: number,
  encoderOmcPath?: string,
  encoderCacheDir?: string
) => Promise<NativeQwen3AsrInitResult>;

export const recognizeQwen3AsrStreamAsync: (
  handle: number,
  samples: Float32Array,
  lockedLang: string,
  contextText: string,
  onToken?: (piece: string) => void
) => Promise<NativeQwen3AsrResult>;

export const asrStreamBeginAsync: (
  handle: number,
  lockedLang: string,
  contextText: string
) => Promise<number>;

export const asrStreamStepAsync: (
  handle: number,
  streamId: number,
  newSamples: Float32Array,
  isFinal: boolean,
  onPartial?: (stableText: string, unstableText: string) => void
) => Promise<NativeQwen3StreamStepResult>;

export const asrStreamCommitPrefixAsync: (
  handle: number,
  streamId: number,
  committedText: string
) => Promise<boolean>;

export const asrStreamResetAsync: (
  handle: number,
  streamId: number
) => Promise<void>;

export const setAsrThreads: (
  handle: number,
  decodeThreads: number,
  prefillThreads: number
) => void;

export const releaseQwen3Asr: (handle: number) => void;

export const initSpeakerAsync: (
  modelPath: string,
  cacheDir: string,
  useNpu: boolean,
  numThreads: number
) => Promise<NativeSpeakerInitResult>;

export const extractSpeakerMaskedAsync: (
  handle: number,
  samples: Float32Array,
  cleanMask: Uint8Array,
  frameHopSamples: number,
  sampleRate: number
) => Promise<NativeSpeakerEmbeddingResult>;

export const releaseSpeaker: (handle: number) => void;

export const initTranslatorAsync: (
  ggufPath: string,
  decodeThreads: number,
  prefillThreads: number,
  contextLen: number
) => Promise<NativeTranslatorInitResult>;

export const translateStreamAsync: (
  handle: number,
  prompt: string,
  temperature: number,
  maxTokens: number,
  onToken?: (piece: string) => void
) => Promise<NativeTranslateResult>;

export const setTranslatorThreads: (
  handle: number,
  decodeThreads: number,
  prefillThreads: number
) => void;

export const clearTranslatorCache: (handle: number) => void;

export const releaseTranslator: (handle: number) => void;

export interface NativeQwen3TtsInitResult {
  handle: number;
  sampleRate: number;
  backend: string;
  errorMessage: string;
}

export interface NativeQwen3TtsResult {
  sampleRate: number;
  textTokens: number;
  numFrames: number;
  numSamples: number;
  prefillMs: number;
  talkerMs: number;
  codePredictorMs: number;
  decoderMs: number;
  firstChunkMs: number;
  totalMs: number;
  cancelled: boolean;
  backend: string;
  errorMessage: string;
}

export const initQwen3TtsAsync: (
  talkerGgufPath: string,
  cpGgufPath: string,
  tablesBinPath: string,
  decoderOnnxPath: string,
  vocabJsonPath: string,
  mergesTxtPath: string,
  decodeThreads: number,
  prefillThreads: number,
  decoderThreads: number,
  decoderOmcPath?: string
) => Promise<NativeQwen3TtsInitResult>;

export const synthesizeQwen3TtsStreamAsync: (
  handle: number,
  text: string,
  language: string,
  speaker: string,
  greedy: boolean,
  onChunk?: (pcmInt16Buf: ArrayBuffer, chunkIndex: number, isFinal: boolean) => void
) => Promise<NativeQwen3TtsResult>;

export const cancelQwen3Tts: (handle: number) => void;

export const setQwen3TtsThreads: (
  handle: number,
  decodeThreads: number,
  prefillThreads: number
) => void;

export const releaseQwen3Tts: (handle: number) => void;

export const getPerfSnapshot: () => NativePerfSnapshot;
