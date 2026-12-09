import { common } from '@kit.AbilityKit';
import { BusinessError, request } from '@kit.BasicServicesKit';
import { fileIo, hash } from '@kit.CoreFileKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import {
  ModelDownloadStatus,
  ModelRemoteFile,
  OfflineModelCatalogItem,
  OfflineModelKind,
} from '../model/InterpreterModels';

const DOMAIN: number = 0x3205;
const TAG: string = 'OfflineModelMgr';
const MS_BASE: string = 'https://www.modelscope.cn/models';

// Use both GGUFs from the same immutable ggml-org conversion. Keep old FunASR
// downloads untouched and outside this directory: the files are not compatible.
const QWEN3_ASR_REV: string = 'b98bf4381df3b400b929dcaff0dc83b6dafe221b';
const QWEN3_ASR_BASE: string = `https://huggingface.co/ggml-org/Qwen3-ASR-0.6B-GGUF/resolve/${QWEN3_ASR_REV}`;
const QWEN3_ASR_DIR: string = `qwen3-asr-0.6b/${QWEN3_ASR_REV}`;
const QWEN3_ASR_MODEL_NAME: string = 'Qwen3-ASR-0.6B-Q8_0.gguf';
const QWEN3_ASR_MMPROJ_NAME: string = 'mmproj-Qwen3-ASR-0.6B-Q8_0.gguf';
const QWEN3_ASR_MODEL: ModelRemoteFile = {
  url: `${QWEN3_ASR_BASE}/${QWEN3_ASR_MODEL_NAME}`,
  relativePath: `${QWEN3_ASR_DIR}/${QWEN3_ASR_MODEL_NAME}`,
  expectedBytes: 804749536,
  sha256: '05c9e10cecb37f6fc0cac0e786195dba82f12c15021f0b8a09473dbf3b6f090d',
};
const QWEN3_ASR_MMPROJ: ModelRemoteFile = {
  url: `${QWEN3_ASR_BASE}/${QWEN3_ASR_MMPROJ_NAME}`,
  relativePath: `${QWEN3_ASR_DIR}/${QWEN3_ASR_MMPROJ_NAME}`,
  expectedBytes: 214392544,
  sha256: '3b5e371a03e7d14bc1b5a66f38ff3c5eec3a99b3f96deb72b3814da9adafb16d',
};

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
      kind: 'SPEAKER_SEGMENTATION',
      id: 'speaker_segmentation',
      name: '多人抢话增强',
      description: '多人连续发言或插话时，更准确区分谁说了哪句',
      sizeMb: 6,
      required: true,
      files: [
        {
          url: `${MS_BASE}/pengzhendong/sherpa-onnx-reverb-diarization-v1/resolve/master/model.onnx`,
          relativePath: 'speaker-segmentation/reverb_diarization_v1.onnx',
        },
      ],
    },
    {
      kind: 'QWEN3_ASR',
      id: 'qwen3_asr_0_6b_q8_0',
      name: '多语种听写（Qwen3-ASR-0.6B）',
      description: '将现场语音离线转为文字，需要配套的声音编码器和文字解码器',
      sizeMb: 1019,
      required: true,
      files: [QWEN3_ASR_MODEL, QWEN3_ASR_MMPROJ],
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
      kind: 'SUPERTONIC_MULTILINGUAL_TTS',
      id: 'supertonic_3_multilingual_tts',
      name: '多语种离线语音包（Supertonic 3）',
      description: '英/日/韩/法/德/西/俄/葡/意/越 10 语种 44kHz 离线播报（中文直走系统 NPU）',
      sizeMb: 145,
      required: true,
      files: [
        {
          url: `${MS_BASE}/chosenecho/supertonic-3-tts-int8/resolve/master/duration_predictor.int8.onnx`,
          relativePath: 'supertonic-tts/duration_predictor.int8.onnx',
        },
        {
          url: `${MS_BASE}/chosenecho/supertonic-3-tts-int8/resolve/master/text_encoder.int8.onnx`,
          relativePath: 'supertonic-tts/text_encoder.int8.onnx',
        },
        {
          url: `${MS_BASE}/chosenecho/supertonic-3-tts-int8/resolve/master/vector_estimator.int8.onnx`,
          relativePath: 'supertonic-tts/vector_estimator.int8.onnx',
        },
        {
          url: `${MS_BASE}/chosenecho/supertonic-3-tts-int8/resolve/master/vocoder.int8.onnx`,
          relativePath: 'supertonic-tts/vocoder.int8.onnx',
        },
        {
          url: `${MS_BASE}/chosenecho/supertonic-3-tts-int8/resolve/master/tts.json`,
          relativePath: 'supertonic-tts/tts.json',
        },
        {
          url: `${MS_BASE}/chosenecho/supertonic-3-tts-int8/resolve/master/unicode_indexer.bin`,
          relativePath: 'supertonic-tts/unicode_indexer.bin',
        },
        {
          url: `${MS_BASE}/chosenecho/supertonic-3-tts-int8/resolve/master/voice.bin`,
          relativePath: 'supertonic-tts/voice.bin',
        },
      ],
    },
  ];

  init(context: common.UIAbilityContext): void {
    this.context = context;
    this.modelsRoot = `${context.filesDir}/models`;
    this.ensureDir(this.modelsRoot);
    this.refreshStates();
  }

  getModelsRoot(): string {
    return this.modelsRoot;
  }

  filePath(relativePath: string): string {
    return `${this.modelsRoot}/${relativePath}`;
  }

  hasFile(relativePath: string, expectedBytes?: number): boolean {
    if (this.modelsRoot.length === 0) {
      return false;
    }
    const full: string = this.filePath(relativePath);
    try {
      if (!fileIo.accessSync(full)) {
        return false;
      }
      const bytes: number = fileIo.statSync(full).size;
      return expectedBytes !== undefined ? bytes === expectedBytes : bytes > 0;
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

  getQwen3AsrModelPath(): string | null {
    return this.hasFile(QWEN3_ASR_MODEL.relativePath, QWEN3_ASR_MODEL.expectedBytes) ?
      this.filePath(QWEN3_ASR_MODEL.relativePath) : null;
  }

  getQwen3AsrMmprojPath(): string | null {
    return this.hasFile(QWEN3_ASR_MMPROJ.relativePath, QWEN3_ASR_MMPROJ.expectedBytes) ?
      this.filePath(QWEN3_ASR_MMPROJ.relativePath) : null;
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
      } else if (spec.kind === 'CAMPP_SPEAKER') {
        ready = this.getCamppOmcPath() !== null || this.getCamppOnnxPath() !== null;
      } else if (spec.kind === 'HY_MT3_TRANSLATOR') {
        ready = this.getTranslatorGgufPath() !== null;
      } else {
        ready = true;
        for (let j = 0; j < spec.files.length; j++) {
          if (!this.hasFile(spec.files[j].relativePath, spec.files[j].expectedBytes)) {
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
        if (this.hasFile(item.relativePath, item.expectedBytes)) {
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

        await this.downloadViaRequestAgent(item, targetPath, `${spec.id}_${idx}`, (fileProg: number) => {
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
    item: ModelRemoteFile,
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
      url: item.url,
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
    try {
      await new Promise<void>((resolve: () => void, reject: (reason: Error) => void) => {
        let settled: boolean = false;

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
          resolve();
        });

        task.on('failed', (prog: request.agent.Progress) => {
          if (settled || prog.state === request.agent.State.RETRYING) {
            return;
          }
          settled = true;
          reject(new Error(`Download failed (state=${prog.state})`));
        });

        task.start((err: BusinessError) => {
          if (err && !settled) {
            settled = true;
            reject(new Error(`Download start error: ${err.code} ${err.message}`));
          }
        });
      });
      if (item.expectedBytes !== undefined && fileIo.statSync(cacheTempPath).size !== item.expectedBytes) {
        throw new Error(`模型下载不完整：${item.relativePath}`);
      }
      if (item.sha256 !== undefined && (await hash.hash(cacheTempPath, 'sha256')).toLowerCase() !== item.sha256) {
        throw new Error(`模型内容与发布版本不符：${item.relativePath}`);
      }
      if (fileIo.accessSync(targetPath)) {
        fileIo.unlinkSync(targetPath);
      }
      fileIo.moveFileSync(cacheTempPath, targetPath);
      onProgress(1.0);
    } finally {
      // Keep the completed task (and its output) until verification and the move finish.
      try {
        await request.agent.remove(task.tid);
      } catch (_e) {
        // The OS may already have removed the task.
      }
      try {
        if (fileIo.accessSync(cacheTempPath)) {
          fileIo.unlinkSync(cacheTempPath);
        }
      } catch (_e) {
        // Do not mask a download or integrity error with a cleanup error.
      }
    }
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
