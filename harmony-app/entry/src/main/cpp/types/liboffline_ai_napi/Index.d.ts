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

export interface NativeFunAsrInitResult {
  handle: number;
  encoderBackend: string;
  llmBackend: string;
  errorMessage: string;
}

export interface NativeFunAsrResult {
  text: string;
  encoderMs: number;
  decodeMs: number;
  genTokens: number;
  latencyMs: number;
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
  backend: string;
  errorMessage: string;
}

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

export const initFunAsrAsync: (
  encoderOnnxPath: string,
  llmGgufPath: string,
  decodeThreads: number,
  prefillThreads: number
) => Promise<NativeFunAsrInitResult>;

export const recognizeFunAsrStreamAsync: (
  handle: number,
  samples: Float32Array,
  lockedLang: string,
  hotwordsCsv: string,
  useItn: boolean,
  onToken?: (piece: string) => void
) => Promise<NativeFunAsrResult>;

export const releaseFunAsr: (handle: number) => void;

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

export const releaseTranslator: (handle: number) => void;
