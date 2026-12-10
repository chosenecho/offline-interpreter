import { fileIo } from '@kit.CoreFileKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import nativeAi, {
  NativePerfSnapshot,
  NativeQwen3AsrInitResult,
  NativeQwen3AsrResult,
  NativeQwen3TtsInitResult,
  NativeQwen3TtsResult,
} from 'liboffline_ai_napi.so';

const DOMAIN: number = 0x3212;
const TAG: string = 'Qwen3TtsBench';

export interface TtsBenchCaseResult {
  name: string;
  text: string;
  language: string;
  speaker: string;
  greedy: boolean;
  backend: string;
  textTokens: number;
  numFrames: number;
  numSamples: number;
  audioSec: number;
  ttfaMs: number;
  prefillMs: number;
  talkerMs: number;
  codePredictorMs: number;
  decoderMs: number;
  totalMs: number;
  rtf: number;
  chunkCount: number;
  roundtripAsrText: string;
  roundtripAsrMs: number;
  rssAfterMb: number;
  wavPath: string;
  errorMessage: string;
}

export interface TtsBenchVariantResult {
  variant: string;
  initMs: number;
  backend: string;
  rssBeforeMb: number;
  rssAfterInitMb: number;
  errorMessage: string;
  cases: TtsBenchCaseResult[];
}

export interface TtsBenchReport {
  generatedAtMs: number;
  variants: TtsBenchVariantResult[];
}

function readRssMb(): number {
  try {
    const snap: NativePerfSnapshot = nativeAi.getPerfSnapshot();
    return Math.round(snap.rssKb / 1024);
  } catch (_e) {
    return 0;
  }
}

function fileExists(path: string): boolean {
  try {
    return fileIo.accessSync(path) && fileIo.statSync(path).size > 0;
  } catch (_e) {
    return false;
  }
}

function writeWav24k(path: string, chunks: ArrayBuffer[]): Int16Array {
  let totalBytes: number = 0;
  for (let i = 0; i < chunks.length; i++) {
    totalBytes += chunks[i].byteLength;
  }
  const totalSamples: number = Math.floor(totalBytes / 2);
  const merged: Int16Array = new Int16Array(totalSamples);
  let sampleOff: number = 0;
  for (let i = 0; i < chunks.length; i++) {
    const view: Int16Array = new Int16Array(chunks[i]);
    merged.set(view, sampleOff);
    sampleOff += view.length;
  }

  const wavBuf: ArrayBuffer = new ArrayBuffer(44 + totalSamples * 2);
  const dv: DataView = new DataView(wavBuf);
  const writeStr = (off: number, s: string): void => {
    for (let i = 0; i < s.length; i++) {
      dv.setUint8(off + i, s.charCodeAt(i));
    }
  };
  writeStr(0, 'RIFF');
  dv.setUint32(4, 36 + totalSamples * 2, true);
  writeStr(8, 'WAVEfmt ');
  dv.setUint32(16, 16, true);
  dv.setUint16(20, 1, true);
  dv.setUint16(22, 1, true);
  dv.setUint32(24, 24000, true);
  dv.setUint32(28, 48000, true);
  dv.setUint16(32, 2, true);
  dv.setUint16(34, 16, true);
  writeStr(36, 'data');
  dv.setUint32(40, totalSamples * 2, true);
  new Int16Array(wavBuf, 44).set(merged);

  const file = fileIo.openSync(path, fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC | fileIo.OpenMode.WRITE_ONLY);
  try {
    fileIo.writeSync(file.fd, wavBuf);
  } finally {
    fileIo.closeSync(file);
  }
  return merged;
}

function downsample24kTo16kF32(pcm24: Int16Array): Float32Array {
  const n16: number = Math.round((pcm24.length * 16000) / 24000);
  const out: Float32Array = new Float32Array(n16);
  const maxIdx: number = Math.max(0, pcm24.length - 1);
  for (let i = 0; i < n16; i++) {
    const src: number = i * 1.5;
    const i0: number = Math.min(maxIdx, Math.floor(src));
    const i1: number = Math.min(maxIdx, i0 + 1);
    const frac: number = src - i0;
    const s0: number = pcm24[i0] / 32768.0;
    const s1: number = pcm24[i1] / 32768.0;
    out[i] = s0 * (1.0 - frac) + s1 * frac;
  }
  return out;
}

interface BenchCaseSpec {
  name: string;
  text: string;
  language: string;
  speaker: string;
  greedy: boolean;
}

interface BenchVariantSpec {
  variant: string;
  talkerFile: string;
  cpFile: string;
  decoderFile: string;
  omcFile: string;
  decodeThreads: number;
  prefillThreads: number;
  decoderThreads: number;
  greedy: boolean;
}

export async function runQwen3TtsBenchSuite(
  appFilesDir: string,
  mode: string
): Promise<TtsBenchReport> {
  const ttsDir: string = `${appFilesDir}/models/qwen3-tts-0.6b`;
  const asrDir: string = `${appFilesDir}/models/qwen3-asr-0.6b`;
  const replayDir: string = `${appFilesDir}/replay`;
  try {
    if (!fileIo.accessSync(replayDir)) {
      fileIo.mkdirSync(replayDir, true);
    }
  } catch (_e) {
    try {
      fileIo.mkdirSync(replayDir, true);
    } catch (_e2) {
      // ignore if exists
    }
  }

  let asrHandle: number = 0;
  const asrEncPath: string = `${asrDir}/qwen3_asr_encoder.int8.onnx`;
  const asrLlmPath: string = `${asrDir}/qwen3-asr-0.6b-q8_0.gguf`;
  if (fileExists(asrEncPath) && fileExists(asrLlmPath)) {
    try {
      const asrInit: NativeQwen3AsrInitResult = await nativeAi.initQwen3AsrAsync(
        asrEncPath, asrLlmPath, 4, 4, '', `${asrDir}/omc_cache`
      );
      if (asrInit.handle > 0) {
        asrHandle = asrInit.handle;
      }
    } catch (_e) {
      asrHandle = 0;
    }
  }

  const cases: BenchCaseSpec[] = [
    {
      name: 'zh_decimal',
      text: '今年营收增长了1.6亿，同比增长23.5%。',
      language: 'chinese',
      speaker: 'vivian',
      greedy: true,
    },
    {
      name: 'en_decimal',
      text: 'Revenue reached 1.6 billion dollars this quarter.',
      language: 'english',
      speaker: 'ryan',
      greedy: true,
    },
  ];

  const variants: BenchVariantSpec[] = mode === 'opt'
    ? [
      {
        variant: 'opt_t2_d4_calm',
        talkerFile: 'qwen3_tts_talker_q4_0.gguf',
        cpFile: 'qwen3_tts_cp_q4_0.gguf',
        decoderFile: 'qwen3_tts_decoder_stateful_fast_mmint8.onnx',
        omcFile: 'NO_OMC',
        decodeThreads: 2,
        prefillThreads: 4,
        decoderThreads: 4,
        greedy: false,
      },
      {
        variant: 'opt_t3_d4_calm',
        talkerFile: 'qwen3_tts_talker_q4_0.gguf',
        cpFile: 'qwen3_tts_cp_q4_0.gguf',
        decoderFile: 'qwen3_tts_decoder_stateful_fast_mmint8.onnx',
        omcFile: 'NO_OMC',
        decodeThreads: 3,
        prefillThreads: 4,
        decoderThreads: 4,
        greedy: false,
      },
      {
        variant: 'opt_t4_d4_calm',
        talkerFile: 'qwen3_tts_talker_q4_0.gguf',
        cpFile: 'qwen3_tts_cp_q4_0.gguf',
        decoderFile: 'qwen3_tts_decoder_stateful_fast_mmint8.onnx',
        omcFile: 'NO_OMC',
        decodeThreads: 4,
        prefillThreads: 4,
        decoderThreads: 4,
        greedy: false,
      },
      {
        variant: 'opt_t4_d6_greedy',
        talkerFile: 'qwen3_tts_talker_q4_0.gguf',
        cpFile: 'qwen3_tts_cp_q4_0.gguf',
        decoderFile: 'qwen3_tts_decoder_stateful_fast_mmint8.onnx',
        omcFile: 'NO_OMC',
        decodeThreads: 4,
        prefillThreads: 4,
        decoderThreads: 6,
        greedy: true,
      },
    ]
    : [
      {
        variant: 'prod_q4_0_fast_mmint8_t3_d4',
        talkerFile: 'qwen3_tts_talker_q4_0.gguf',
        cpFile: 'qwen3_tts_cp_q4_0.gguf',
        decoderFile: 'qwen3_tts_decoder_stateful_fast_mmint8.onnx',
        omcFile: mode === 'npu' ? 'qwen3_tts_decoder_24f.omc' : 'NO_OMC',
        decodeThreads: 3,
        prefillThreads: 4,
        decoderThreads: 4,
        greedy: true,
      },
    ];

  const report: TtsBenchReport = {
    generatedAtMs: Date.now(),
    variants: [],
  };

  try {
    for (let vi = 0; vi < variants.length; vi++) {
      const vSpec: BenchVariantSpec = variants[vi];
      const rssBeforeMb: number = readRssMb();
      const tInit0: number = Date.now();
      const omcArg: string = vSpec.omcFile.length > 0 && vSpec.omcFile !== 'NO_OMC'
        ? `${ttsDir}/${vSpec.omcFile}`
        : (vSpec.omcFile === 'NO_OMC' ? '/nonexistent_disable_omc' : '');

      hilog.info(DOMAIN, TAG, '[TtsBench] Init variant=%{public}s rssBefore=%{public}dMB', vSpec.variant, rssBeforeMb);
      const initRes: NativeQwen3TtsInitResult = await nativeAi.initQwen3TtsAsync(
        `${ttsDir}/${vSpec.talkerFile}`,
        `${ttsDir}/${vSpec.cpFile}`,
        `${ttsDir}/qwen3_tts_tables.bin`,
        `${ttsDir}/${vSpec.decoderFile}`,
        `${ttsDir}/vocab.json`,
        `${ttsDir}/merges.txt`,
        vSpec.decodeThreads,
        vSpec.prefillThreads,
        vSpec.decoderThreads,
        omcArg
      );
      const initMs: number = Date.now() - tInit0;
      const rssAfterInitMb: number = readRssMb();
      const vOut: TtsBenchVariantResult = {
        variant: vSpec.variant,
        initMs: initMs,
        backend: initRes.backend,
        rssBeforeMb: rssBeforeMb,
        rssAfterInitMb: rssAfterInitMb,
        errorMessage: initRes.errorMessage,
        cases: [],
      };
      hilog.info(
        DOMAIN,
        TAG,
        '[TtsBench] Variant=%{public}s handle=%{public}d backend=%{public}s initMs=%{public}d rss=%{public}d->%{public}dMB err=%{public}s',
        vSpec.variant,
        initRes.handle,
        initRes.backend,
        initMs,
        rssBeforeMb,
        rssAfterInitMb,
        initRes.errorMessage
      );

      if (initRes.handle > 0) {
        try {
          for (let ci = 0; ci < cases.length; ci++) {
            const cSpec: BenchCaseSpec = cases[ci];
            const chunks: ArrayBuffer[] = [];
            const useGreedy: boolean = mode === 'opt' ? vSpec.greedy : cSpec.greedy;
            const res: NativeQwen3TtsResult = await nativeAi.synthesizeQwen3TtsStreamAsync(
              initRes.handle,
              cSpec.text,
              cSpec.language,
              cSpec.speaker,
              useGreedy,
              (buf: ArrayBuffer, _cidx: number, _isFinal: boolean): void => {
                if (buf.byteLength > 0) {
                  chunks.push(buf);
                }
              }
            );
            const wavPath: string = `${replayDir}/tts_bench_${vSpec.variant}_${cSpec.name}.wav`;
            let asrText: string = '';
            let asrMs: number = 0;
            if (chunks.length > 0 && res.errorMessage.length === 0) {
              const pcm24: Int16Array = writeWav24k(wavPath, chunks);
              if (asrHandle > 0) {
                const pcm16: Float32Array = downsample24kTo16kF32(pcm24);
                const asrRes: NativeQwen3AsrResult = await nativeAi.recognizeQwen3AsrStreamAsync(
                  asrHandle, pcm16, '', ''
                );
                asrText = asrRes.text.trim();
                asrMs = asrRes.latencyMs;
              }
            }
            const audioSec: number = res.numSamples > 0 ? Math.round((res.numSamples * 100) / 24000) / 100 : 0;
            const rtf: number = audioSec > 0 ? Math.round(((res.totalMs / 1000.0) / audioSec) * 100) / 100 : 0;
            const rssAfterMb: number = readRssMb();
            vOut.cases.push({
              name: cSpec.name,
              text: cSpec.text,
              language: cSpec.language,
              speaker: cSpec.speaker,
              greedy: cSpec.greedy,
              backend: res.backend,
              textTokens: res.textTokens,
              numFrames: res.numFrames,
              numSamples: res.numSamples,
              audioSec: audioSec,
              ttfaMs: res.firstChunkMs,
              prefillMs: res.prefillMs,
              talkerMs: res.talkerMs,
              codePredictorMs: res.codePredictorMs,
              decoderMs: res.decoderMs,
              totalMs: res.totalMs,
              rtf: rtf,
              chunkCount: chunks.length,
              roundtripAsrText: asrText,
              roundtripAsrMs: asrMs,
              rssAfterMb: rssAfterMb,
              wavPath: wavPath,
              errorMessage: res.errorMessage,
            });
            hilog.info(
              DOMAIN,
              TAG,
              '[TtsBench] %{public}s/%{public}s frames=%{public}d audio=%{public}ss ttfa=%{public}dms pf=%{public}dms talker=%{public}dms cp=%{public}dms dec=%{public}dms total=%{public}dms rtf=%{public}sx rss=%{public}dMB asr="%{public}s"',
              vSpec.variant,
              cSpec.name,
              res.numFrames,
              audioSec.toFixed(2),
              res.firstChunkMs,
              res.prefillMs,
              res.talkerMs,
              res.codePredictorMs,
              res.decoderMs,
              res.totalMs,
              rtf.toFixed(2),
              rssAfterMb,
              asrText
            );
          }
        } finally {
          nativeAi.releaseQwen3Tts(initRes.handle);
        }
      }
      report.variants.push(vOut);
    }
  } finally {
    if (asrHandle > 0) {
      nativeAi.releaseQwen3Asr(asrHandle);
    }
  }

  const reportPath: string = `${replayDir}/tts_bench_report.json`;
  const rf = fileIo.openSync(reportPath, fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC | fileIo.OpenMode.WRITE_ONLY);
  try {
    fileIo.writeSync(rf.fd, JSON.stringify(report, null, 2));
  } finally {
    fileIo.closeSync(rf);
  }
  hilog.info(DOMAIN, TAG, '[TtsBench] Report written -> %{public}s', reportPath);
  return report;
}
