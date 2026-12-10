import { common } from '@kit.AbilityKit';
import { BusinessError, request } from '@kit.BasicServicesKit';
import { fileIo } from '@kit.CoreFileKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import {
  ModelDownloadStatus,
  OfflineModelCatalogItem,
  OfflineModelKind,
} from '../model/InterpreterModels';

const DOMAIN: number = 0x3205;
const TAG: string = 'OfflineModelMgr';
const MS_BASE: string = 'https://www.modelscope.cn/models';

export type ModelStatusChangeListener = (states: Map<string, ModelDownloadStatus>) => void;

/**
 * 精简版离线模型资产管理（v2.0）：
 * - 清单收敛为确定性主力模型（移除 MindSpore .ms / CANN LLM / IQ2_M / 4 档分桶 .omc 历史分支）；
 * - 大文件应用内下载改用鸿蒙原生 @kit.BasicServicesKit request.agent（支持后台与断点续传）。
 */
export class OfflineModelManager {
  private context: common.UIAbilityContext | null = null;
  private modelsRoot: string = '';
  private states: Map<string, ModelDownloadStatus> = new Map<string, ModelDownloadStatus>();
  private listeners: ModelStatusChangeListener[] = [];

  public readonly catalog: OfflineModelCatalogItem[] = [
    {
      kind: 'SILERO_VAD',
      id: 'silero_vad_v5',
      name: '人声检测',
      description: '自动识别什么时候开始说话、什么时候停顿',
      sizeMb: 2,
      required: true,
      files: [
        {
          url: `${MS_BASE}/manyeyes/silero-vad-v5-onnx/resolve/master/silero_vad.onnx`,
          relativePath: 'silero-vad-v5/silero_vad.onnx',
        },
      ],
    },
    {
      kind: 'QWEN3_ASR_0_6B',
      id: 'qwen3_asr_0_6b',
      name: '多语种听写（Qwen3-ASR）',
      description: '离线识别 30 种语言与 22 种中文方言',
      sizeMb: 995,
      required: true,
      files: [
        {
          url: `${MS_BASE}/chosenecho/qwen3-asr-0.6b-hybrid/resolve/master/qwen3_asr_encoder.int8.onnx`,
          relativePath: 'qwen3-asr-0.6b/qwen3_asr_encoder.int8.onnx',
        },
        {
          url: `${MS_BASE}/chosenecho/qwen3-asr-0.6b-hybrid/resolve/master/qwen3-asr-0.6b-q8_0.gguf`,
          relativePath: 'qwen3-asr-0.6b/qwen3-asr-0.6b-q8_0.gguf',
        },
      ],
    },
    {
      kind: 'CAMPP_SPEAKER',
      id: 'campp_3dspeaker',
      name: '声音识别',
      description: '识别你自己的声音，并在多人讨论时区分不同发言人',
      sizeMb: 27,
      required: true,
      files: [
        {
          url: `${MS_BASE}/fengge2024/3dspeaker_speech_campplus_sv_zh_en_16k-common_advanced.onnx/resolve/master/3dspeaker_speech_campplus_sv_zh_en_16k-common_advanced.onnx`,
          relativePath: 'campp/3dspeaker_speech_campplus_sv_zh_en_16k-common_advanced.onnx',
        },
      ],
    },
    {
      kind: 'HY_MT3_TRANSLATOR',
      id: 'hy_mt3_1_8b_q4_k_m',
      name: '离线翻译引擎',
      description: '将识别出的语音实时翻译为你选择的目标语言',
      sizeMb: 1286,
      required: true,
      files: [
        {
          url: `${MS_BASE}/Tencent-Hunyuan/Hy-MT3-1.8B-GGUF/resolve/master/Hy-MT3-1.8B-Q4_K_M.gguf`,
          relativePath: 'hy-mt3-1.8b/Hy-MT3-1.8B-Q4_K_M.gguf',
        },
      ],
    },
    {
      kind: 'QWEN3_TTS_0_6B',
      id: 'qwen3_tts_0_6b',
      name: '多语种真人播报（Qwen3-TTS）',
      description: '中/英/日/韩/欧 10 语种 24kHz 真人级流式播报，原生正确读出小数与混读',
      sizeMb: 841,
      required: true,
      files: [
        {
          url: '',
          relativePath: 'qwen3-tts-0.6b/qwen3_tts_talker_q4_0.gguf',
        },
        {
          url: '',
          relativePath: 'qwen3-tts-0.6b/qwen3_tts_cp_q4_0.gguf',
        },
        {
          url: '',
          relativePath: 'qwen3-tts-0.6b/qwen3_tts_tables.bin',
        },
        {
          url: '',
          relativePath: 'qwen3-tts-0.6b/qwen3_tts_decoder_stateful_fast_mmint8.onnx',
        },
        {
          url: '',
          relativePath: 'qwen3-tts-0.6b/vocab.json',
        },
        {
          url: '',
          relativePath: 'qwen3-tts-0.6b/merges.txt',
        },
      ],
    },
  ];

  init(context: common.UIAbilityContext): void {
    this.context = context;
    this.modelsRoot = `${context.filesDir}/models`;
    this.ensureDir(this.modelsRoot);
    this.cleanupLegacyFunAsrDir();
    this.refreshStates();
  }

  private cleanupLegacyFunAsrDir(): void {
    if (this.modelsRoot.length === 0) {
      return;
    }
    const legacyDir: string = `${this.modelsRoot}/funasr-mlt-nano`;
    try {
      if (!fileIo.accessSync(legacyDir)) {
        return;
      }
      this.removePathRecursive(legacyDir);
      hilog.info(DOMAIN, TAG, 'Cleaned up legacy Fun-ASR model directory');
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'cleanupLegacyFunAsrDir warning: %{public}s', JSON.stringify(err));
    }
  }

  private removePathRecursive(target: string): void {
    const st: fileIo.Stat = fileIo.statSync(target);
    if (!st.isDirectory()) {
      fileIo.unlinkSync(target);
      return;
    }
    const entries: string[] = fileIo.listFileSync(target);
    for (let i = 0; i < entries.length; i++) {
      this.removePathRecursive(`${target}/${entries[i]}`);
    }
    fileIo.rmdirSync(target);
  }

  getModelsRoot(): string {
    return this.modelsRoot;
  }

  filePath(relativePath: string): string {
    return `${this.modelsRoot}/${relativePath}`;
  }

  hasFile(relativePath: string): boolean {
    if (this.modelsRoot.length === 0) {
      return false;
    }
    const full: string = this.filePath(relativePath);
    try {
      return fileIo.accessSync(full) && fileIo.statSync(full).size > 0;
    } catch (_e) {
      return false;
    }
  }

  getSegmenterOnnxPath(): string | null {
    const candidates: string[] = [
      'speaker-segmentation/reverb_diarization_v1.onnx',
      'speaker-segmentation/pyannote_segmentation_3_0.onnx',
    ];
    for (let i = 0; i < candidates.length; i++) {
      if (this.hasFile(candidates[i])) {
        return this.filePath(candidates[i]);
      }
    }
    return null;
  }

  getQwen3AsrEncoderOmcPath(): string | null {
    const rel: string = 'qwen3-asr-0.6b/qwen3_asr_encoder_2s.omc';
    return this.hasFile(rel) ? this.filePath(rel) : null;
  }

  getQwen3AsrEncoderCacheDir(): string {
    return this.filePath('qwen3-asr-0.6b/omc_cache');
  }

  getQwen3AsrEncoderOnnxPath(): string | null {
    const candidates: string[] = [
      'qwen3-asr-0.6b/qwen3_asr_encoder.int8.onnx',
      'qwen3-asr-0.6b/qwen3_asr_encoder.onnx',
    ];
    for (let i = 0; i < candidates.length; i++) {
      if (this.hasFile(candidates[i])) {
        return this.filePath(candidates[i]);
      }
    }
    return null;
  }

  getQwen3AsrLlmGgufPath(): string | null {
    const candidates: string[] = [
      'qwen3-asr-0.6b/qwen3-asr-0.6b-q8_0.gguf',
      'qwen3-asr-0.6b/qwen3-asr-0.6b-q4_0.gguf',
    ];
    for (let i = 0; i < candidates.length; i++) {
      if (this.hasFile(candidates[i])) {
        return this.filePath(candidates[i]);
      }
    }
    return null;
  }

  getCamppOmcPath(): string | null {
    const rel: string = 'campp/campplus_3s.omc';
    return this.hasFile(rel) ? this.filePath(rel) : null;
  }

  getCamppOnnxPath(): string | null {
    const rel: string = 'campp/3dspeaker_speech_campplus_sv_zh_en_16k-common_advanced.onnx';
    return this.hasFile(rel) ? this.filePath(rel) : null;
  }

  getCamppCacheDir(): string {
    return this.filePath('campp/omc_cache');
  }

  getTranslatorGgufPath(): string | null {
    const rel: string = 'hy-mt3-1.8b/Hy-MT3-1.8B-Q4_K_M.gguf';
    return this.hasFile(rel) ? this.filePath(rel) : null;
  }

  getQwen3TtsTalkerGgufPath(): string | null {
    const candidates: string[] = [
      'qwen3-tts-0.6b/qwen3_tts_talker_q4_0.gguf',
      'qwen3-tts-0.6b/qwen3_tts_talker_q4_k_m.gguf',
    ];
    for (let i = 0; i < candidates.length; i++) {
      if (this.hasFile(candidates[i])) {
        return this.filePath(candidates[i]);
      }
    }
    return null;
  }

  getQwen3TtsCpGgufPath(): string | null {
    const candidates: string[] = [
      'qwen3-tts-0.6b/qwen3_tts_cp_q4_0.gguf',
      'qwen3-tts-0.6b/qwen3_tts_cp_q4_k_m.gguf',
    ];
    for (let i = 0; i < candidates.length; i++) {
      if (this.hasFile(candidates[i])) {
        return this.filePath(candidates[i]);
      }
    }
    return null;
  }

  getQwen3TtsTablesPath(): string | null {
    const rel: string = 'qwen3-tts-0.6b/qwen3_tts_tables.bin';
    return this.hasFile(rel) ? this.filePath(rel) : null;
  }

  getQwen3TtsDecoderOnnxPath(): string | null {
    const candidates: string[] = [
      'qwen3-tts-0.6b/qwen3_tts_decoder_stateful_fast_mmint8.onnx',
      'qwen3-tts-0.6b/qwen3_tts_decoder_stateful_mmint8.onnx',
      'qwen3-tts-0.6b/qwen3_tts_decoder_stateful.onnx',
      'qwen3-tts-0.6b/qwen3_tts_decoder_dyn.onnx',
    ];
    for (let i = 0; i < candidates.length; i++) {
      if (this.hasFile(candidates[i])) {
        return this.filePath(candidates[i]);
      }
    }
    return null;
  }

  getQwen3TtsDecoderOmcPath(): string | null {
    const rel: string = 'qwen3-tts-0.6b/qwen3_tts_decoder_24f.omc';
    return this.hasFile(rel) ? this.filePath(rel) : null;
  }

  getQwen3TtsVocabPath(): string | null {
    const rel: string = 'qwen3-tts-0.6b/vocab.json';
    return this.hasFile(rel) ? this.filePath(rel) : null;
  }

  getQwen3TtsMergesPath(): string | null {
    const rel: string = 'qwen3-tts-0.6b/merges.txt';
    return this.hasFile(rel) ? this.filePath(rel) : null;
  }

  isQwen3TtsModelReady(): boolean {
    return (
      this.getQwen3TtsTalkerGgufPath() !== null &&
      this.getQwen3TtsCpGgufPath() !== null &&
      this.getQwen3TtsTablesPath() !== null &&
      this.getQwen3TtsDecoderOnnxPath() !== null &&
      this.getQwen3TtsVocabPath() !== null &&
      this.getQwen3TtsMergesPath() !== null
    );
  }

  addListener(cb: ModelStatusChangeListener): void {
    this.listeners.push(cb);
    cb(this.states);
  }

  refreshStates(): void {
    for (let i = 0; i < this.catalog.length; i++) {
      const spec: OfflineModelCatalogItem = this.catalog[i];
      let ready: boolean = false;
      if (spec.kind === 'SPEAKER_SEGMENTATION') {
        ready = this.getSegmenterOnnxPath() !== null;
      } else if (spec.kind === 'QWEN3_ASR_0_6B') {
        ready = this.getQwen3AsrEncoderOnnxPath() !== null && this.getQwen3AsrLlmGgufPath() !== null;
      } else if (spec.kind === 'CAMPP_SPEAKER') {
        ready = this.getCamppOmcPath() !== null || this.getCamppOnnxPath() !== null;
      } else if (spec.kind === 'HY_MT3_TRANSLATOR') {
        ready = this.getTranslatorGgufPath() !== null;
      } else if (spec.kind === 'QWEN3_TTS_0_6B') {
        ready = this.isQwen3TtsModelReady();
      } else {
        ready = true;
        for (let j = 0; j < spec.files.length; j++) {
          if (!this.hasFile(spec.files[j].relativePath)) {
            ready = false;
            break;
          }
        }
      }
      const existing: ModelDownloadStatus | undefined = this.states.get(spec.id);
      if (existing !== undefined && existing.status === 'DOWNLOADING') {
        continue;
      }
      this.states.set(spec.id, {
        status: ready ? 'READY' : 'NOT_DOWNLOADED',
        progress: ready ? 1.0 : 0.0,
        errorMessage: '',
      });
    }
    this.notify();
  }

  getStatus(modelId: string): ModelDownloadStatus {
    return this.states.get(modelId) ?? { status: 'NOT_DOWNLOADED', progress: 0, errorMessage: '' };
  }

  isKindReady(kind: OfflineModelKind): boolean {
    for (let i = 0; i < this.catalog.length; i++) {
      if (this.catalog[i].kind === kind) {
        return this.getStatus(this.catalog[i].id).status === 'READY';
      }
    }
    return false;
  }

  areRequiredModelsReady(): boolean {
    for (let i = 0; i < this.catalog.length; i++) {
      const spec: OfflineModelCatalogItem = this.catalog[i];
      if (spec.required && this.getStatus(spec.id).status !== 'READY') {
        return false;
      }
    }
    return true;
  }

  totalRequiredMb(): number {
    let sum: number = 0;
    for (let i = 0; i < this.catalog.length; i++) {
      if (this.catalog[i].required) {
        sum += this.catalog[i].sizeMb;
      }
    }
    return sum;
  }

  completedRequiredMb(): number {
    let sum: number = 0;
    for (let i = 0; i < this.catalog.length; i++) {
      const spec: OfflineModelCatalogItem = this.catalog[i];
      if (!spec.required) {
        continue;
      }
      const st: ModelDownloadStatus = this.getStatus(spec.id);
      if (st.status === 'READY') {
        sum += spec.sizeMb;
      } else if (st.status === 'DOWNLOADING') {
        sum += Math.floor(spec.sizeMb * st.progress);
      }
    }
    return sum;
  }

  async downloadAllRequired(): Promise<void> {
    for (let i = 0; i < this.catalog.length; i++) {
      const spec: OfflineModelCatalogItem = this.catalog[i];
      if (spec.required && this.getStatus(spec.id).status !== 'READY') {
        await this.downloadModel(spec);
      }
    }
  }

  async downloadModel(spec: OfflineModelCatalogItem): Promise<boolean> {
    if (this.context === null) {
      return false;
    }
    this.setStatus(spec.id, { status: 'DOWNLOADING', progress: 0, errorMessage: '' });
    const totalFiles: number = spec.files.length;

    try {
      for (let idx = 0; idx < totalFiles; idx++) {
        const item = spec.files[idx];
        if (this.hasFile(item.relativePath)) {
          this.setStatus(spec.id, {
            status: 'DOWNLOADING',
            progress: (idx + 1) / totalFiles,
            errorMessage: '',
          });
          continue;
        }
        if (item.url.trim().length === 0) {
          this.setStatus(spec.id, {
            status: 'ERROR',
            progress: 0,
            errorMessage: '请运行 push_models_hdc.ps1 推送至设备沙箱',
          });
          return false;
        }
        const targetPath: string = this.filePath(item.relativePath);
        const parentDir: string = targetPath.substring(0, targetPath.lastIndexOf('/'));
        this.ensureDir(parentDir);

        await this.downloadViaRequestAgent(item.url, targetPath, `${spec.id}_${idx}`, (fileProg: number) => {
          const overall: number = Math.min(1.0, Math.max(0.0, (idx + fileProg) / totalFiles));
          this.setStatus(spec.id, {
            status: 'DOWNLOADING',
            progress: overall,
            errorMessage: '',
          });
        });
      }
      this.setStatus(spec.id, { status: 'READY', progress: 1.0, errorMessage: '' });
      return true;
    } catch (err) {
      const msg: string = err instanceof Error ? err.message : JSON.stringify(err);
      hilog.error(DOMAIN, TAG, 'Download %{public}s failed: %{public}s', spec.id, msg);
      this.setStatus(spec.id, { status: 'ERROR', progress: 0, errorMessage: msg });
      return false;
    }
  }

  deleteModel(spec: OfflineModelCatalogItem): void {
    for (let i = 0; i < spec.files.length; i++) {
      const full: string = this.filePath(spec.files[i].relativePath);
      try {
        if (fileIo.accessSync(full)) {
          fileIo.unlinkSync(full);
        }
      } catch (_e) {
        // ignore
      }
    }
    this.setStatus(spec.id, { status: 'NOT_DOWNLOADED', progress: 0, errorMessage: '' });
  }

  /**
   * 鸿蒙原生 request.agent 大文件下载（支持断点续传与后台下载，完成后移动至沙箱模型目录）。
   */
  private async downloadViaRequestAgent(
    url: string,
    targetPath: string,
    taskTag: string,
    onProgress: (p: number) => void
  ): Promise<void> {
    if (this.context === null) {
      throw new Error('Context not initialized');
    }
    const ctx: common.UIAbilityContext = this.context;
    const tempFileName: string = `${taskTag}_${Date.now()}.dl`;
    const cacheTempPath: string = `${ctx.cacheDir}/${tempFileName}`;

    const config: request.agent.Config = {
      action: request.agent.Action.DOWNLOAD,
      url: url,
      title: `download_${taskTag}`,
      saveas: tempFileName,
      overwrite: true,
      gauge: true,
      network: request.agent.Network.ANY,
      retry: true,
      redirect: true,
      headers: {
        'User-Agent': 'Mozilla/5.0 (HarmonyOS; Mobile)',
      },
    };

    const task: request.agent.Task = await request.agent.create(ctx, config);
    await new Promise<void>((resolve: () => void, reject: (reason: Error) => void) => {
      let settled: boolean = false;
      const cleanup = (): void => {
        try {
          request.agent.remove(task.tid);
        } catch (_e) {
          // ignore
        }
      };

      task.on('progress', (prog: request.agent.Progress) => {
        const totalSize: number = prog.sizes.length > 0 ? prog.sizes[0] : -1;
        if (totalSize > 0) {
          onProgress(Math.min(0.99, prog.processed / totalSize));
        }
      });

      task.on('completed', (_prog: request.agent.Progress) => {
        if (settled) {
          return;
        }
        settled = true;
        cleanup();
        try {
          if (fileIo.accessSync(targetPath)) {
            fileIo.unlinkSync(targetPath);
          }
          fileIo.moveFileSync(cacheTempPath, targetPath);
          onProgress(1.0);
          resolve();
        } catch (moveErr) {
          reject(new Error(`Move downloaded model failed: ${JSON.stringify(moveErr)}`));
        }
      });

      task.on('failed', (prog: request.agent.Progress) => {
        if (settled || prog.state === request.agent.State.RETRYING) {
          return;
        }
        settled = true;
        cleanup();
        reject(new Error(`Download failed (state=${prog.state})`));
      });

      task.start((err: BusinessError) => {
        if (err && !settled) {
          settled = true;
          cleanup();
          reject(new Error(`Download start error: ${err.code} ${err.message}`));
        }
      });
    });
  }

  private setStatus(modelId: string, st: ModelDownloadStatus): void {
    this.states.set(modelId, st);
    this.notify();
  }

  private notify(): void {
    for (let i = 0; i < this.listeners.length; i++) {
      this.listeners[i](this.states);
    }
  }

  private ensureDir(path: string): void {
    if (path.length === 0) {
      return;
    }
    const parts: string[] = path.split('/');
    let acc: string = '';
    for (let i = 0; i < parts.length; i++) {
      if (parts[i].length === 0) {
        acc += '/';
        continue;
      }
      acc = acc.endsWith('/') ? `${acc}${parts[i]}` : `${acc}/${parts[i]}`;
      try {
        if (!fileIo.accessSync(acc)) {
          fileIo.mkdirSync(acc);
        }
      } catch (_e) {
        // ignore existing intermediate path
      }
    }
  }
}
