export interface NpuDeviceEntry {
  deviceId: number;
  deviceName: string;
  deviceType: string;
}

export interface NpuHardwareProbeResult {
  arch: string;
  cpuFeatures: string;
  hasNnrtAccelerator: boolean;
  nnrtDevices: NpuDeviceEntry[];
  hasCannLlmLibrary: boolean;
  hasMindSporeNdk: boolean;
  llamaBackendLabel: string;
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
  cachedTokens?: number;
  genTokens: number;
  totalMs: number;
  backend: string;
  errorMessage: string;
}

export interface NativeMindSporeInitResult {
  handle: number;
  backend: string;
  deviceName: string;
  errorMessage: string;
}

export interface NativeEmbeddingResult {
  embedding: Float32Array;
  latencyMs: number;
  backend: string;
  errorMessage: string;
}

export interface NativeAsrResult {
  text: string;
  detectedLang: string;
  latencyMs: number;
  backend: string;
  errorMessage: string;
}

export const probeNpuHardware: () => NpuHardwareProbeResult;

export const initTranslatorAsync: (
  modelPath: string,
  decodeThreads: number,
  prefillThreads: number,
  contextLen: number,
  cannConfigDir: string
) => Promise<NativeTranslatorInitResult>;

export const translateAsync: (
  handle: number,
  prompt: string,
  temperature: number,
  maxTokens: number
) => Promise<NativeTranslateResult>;

export const translateStreamAsync: (
  handle: number,
  prompt: string,
  temperature: number,
  maxTokens: number,
  onToken: (piece: string) => void
) => Promise<NativeTranslateResult>;

export const setTranslatorThreads: (
  handle: number,
  decodeThreads: number,
  prefillThreads: number
) => boolean;

export const releaseTranslator: (handle: number) => void;

export const initMindSporeSpeakerAsync: (
  msModelPath: string,
  perfMode: number
) => Promise<NativeMindSporeInitResult>;

export const extractSpeakerEmbeddingAsync: (
  handle: number,
  samples: Float32Array,
  sampleRate: number
) => Promise<NativeEmbeddingResult>;

export const initMindSporeAsrAsync: (
  msModelPath: string,
  tokensPath: string,
  perfMode: number
) => Promise<NativeMindSporeInitResult>;

export const recognizeAsrAsync: (
  handle: number,
  samples: Float32Array,
  sampleRate: number
) => Promise<NativeAsrResult>;

export const setMindSporePerfMode: (handle: number, perfMode: number) => boolean;

export const releaseMindSporeModel: (handle: number) => void;
