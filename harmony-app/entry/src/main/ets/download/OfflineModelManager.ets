import { common } from '@kit.AbilityKit';
import { fileIo } from '@kit.CoreFileKit';
import { http } from '@kit.NetworkKit';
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
 * 鸿蒙版离线模型管理中心（瘦身至 ~924 MB 首次必装）：
 * - 必装 4 套件：Silero-VAD (2 MB) + SenseVoice-Small INT8 (229 MB) + 3D-Speaker CAM++ (27 MB) + Hy-MT3-1.8B IQ2_M (666 MB)
 * - 中/英文播报直调系统内置 @kit.CoreSpeechKit 离线 NPU TTS（零额外下载）
 * - 可选按需下载：Kokoro-82M INT8 多语种端侧 TTS（约 160 MB，日/韩语种或自定义备选）
 * - 自动检测同目录 NPU 转换权重（*.ms MindSpore NNRt 与 hy-mt3-1.8b/cann/context.json CANN LLM）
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
      name: 'Silero-VAD v5（整句端点检测）',
      description: '必选 · 尾静音 ≥ 450ms 低延迟整句切分',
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
      kind: 'SENSE_VOICE_ASR',
      id: 'sensevoice_small_int8',
      name: '阿里 SenseVoice-Small (INT8)',
      description: '必选 · 中/英/日/韩/粤 多语种识别（存在 .ms 时自动走麒麟 NNRt NPU）',
      sizeMb: 229,
      required: true,
      files: [
        {
          url: `${MS_BASE}/pengzhendong/sherpa-onnx-sense-voice-zh-en-ja-ko-yue/resolve/master/model.int8.onnx`,
          relativePath: 'sensevoice-small/model.int8.onnx',
        },
        {
          url: `${MS_BASE}/pengzhendong/sherpa-onnx-sense-voice-zh-en-ja-ko-yue/resolve/master/tokens.txt`,
          relativePath: 'sensevoice-small/tokens.txt',
        },
      ],
    },
    {
      kind: 'CAMPP_SPEAKER',
      id: 'campp_3dspeaker',
      name: '阿里 3D-Speaker CAM++（声纹与多人聚类）',
      description: '必选 · 5 秒本人过滤 + 2~6 人自动聚类（存在 .ms 时自动走麒麟 NNRt NPU）',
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
      name: 'Hy-MT3-1.8B (Q4_K_M · KleidiAI 加速)',
      description: '必选 · 4-bit 专精翻译，原生激活 ARM64 KleidiAI 硬件矩阵加速',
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
      kind: 'KOKORO_MULTILINGUAL_TTS',
      id: 'kokoro_multilingual_tts',
      name: 'Kokoro-82M 多语种 TTS（日/韩按需）',
      description: '可选 · 中/英已直调系统 CoreSpeechKit NPU 零下载；仅日/韩播报需下载',
      sizeMb: 160,
      required: false,
      files: [
        {
          url: `${MS_BASE}/k2-fsa/kokoro-multi-lang-v1_0/resolve/master/model.int8.onnx`,
          relativePath: 'kokoro-tts/model.int8.onnx',
        },
        {
          url: `${MS_BASE}/k2-fsa/kokoro-multi-lang-v1_0/resolve/master/voices.bin`,
          relativePath: 'kokoro-tts/voices.bin',
        },
        {
          url: `${MS_BASE}/k2-fsa/kokoro-multi-lang-v1_0/resolve/master/tokens.txt`,
          relativePath: 'kokoro-tts/tokens.txt',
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

  hasFile(relativePath: string): boolean {
    if (this.modelsRoot.length === 0) {
      return false;
    }
    const full: string = this.filePath(relativePath);
    try {
      if (!fileIo.accessSync(full)) {
        return false;
      }
      const st: fileIo.Stat = fileIo.statSync(full);
      return st.size > 0;
    } catch (_e) {
      return false;
    }
  }

  getCamppMindSporePath(): string | null {
    const rel: string = 'campp/campplus.ms';
    return this.hasFile(rel) ? this.filePath(rel) : null;
  }

  getSenseVoiceMindSporePath(): string | null {
    const rel: string = 'sensevoice-small/sensevoice.ms';
    return this.hasFile(rel) ? this.filePath(rel) : null;
  }

  getCannLlmConfigDir(): string {
    const dirRel: string = 'hy-mt3-1.8b/cann';
    if (this.hasFile(`${dirRel}/context.json`) && this.hasFile(`${dirRel}/executor.json`)) {
      return this.filePath(dirRel);
    }
    return '';
  }

  /**
   * 优先选择支持 ARM64 KleidiAI 硬件加速的 4-bit 权重（Q4_0 > Q4_K_M > IQ2_M）
   */
  getBestTranslatorGgufPath(): string | null {
    const candidates: string[] = [
      'hy-mt3-1.8b/Hy-MT3-1.8B-Q4_0.gguf',
      'hy-mt3-1.8b/Hy-MT3-1.8B-Q4_K_M.gguf',
      'hy-mt3-1.8b/Hy-MT3-1.8B-imatrix-IQ2_M.gguf',
    ];
    for (let i = 0; i < candidates.length; i++) {
      if (this.hasFile(candidates[i])) {
        return this.filePath(candidates[i]);
      }
    }
    return null;
  }

  addListener(cb: ModelStatusChangeListener): void {
    this.listeners.push(cb);
    cb(this.states);
  }

  refreshStates(): void {
    for (let i = 0; i < this.catalog.length; i++) {
      const spec: OfflineModelCatalogItem = this.catalog[i];
      let ready: boolean = true;
      if (spec.kind === 'HY_MT3_TRANSLATOR') {
        ready = this.getBestTranslatorGgufPath() !== null || this.getCannLlmConfigDir().length > 0;
      } else {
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
        const targetPath: string = this.filePath(item.relativePath);
        const parentDir: string = targetPath.substring(0, targetPath.lastIndexOf('/'));
        this.ensureDir(parentDir);

        await this.downloadSingleFile(item.url, targetPath, (fileProg: number) => {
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

  private async downloadSingleFile(
    url: string,
    targetPath: string,
    onProgress: (p: number) => void
  ): Promise<void> {
    if (this.context === null) {
      throw new Error('Context not initialized');
    }
    const partPath: string = `${targetPath}.part`;
    try {
      if (fileIo.accessSync(partPath)) {
        fileIo.unlinkSync(partPath);
      }
    } catch (_e) {
      // ignore
    }

    const req: http.HttpRequest = http.createHttp();
    let outFile: fileIo.File | null = null;
    let writeErrorMsg: string = '';
    let totalWritten: number = 0;

    try {
      outFile = fileIo.openSync(
        partPath,
        fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC | fileIo.OpenMode.WRITE_ONLY
      );
      req.on('dataReceive', (chunk: ArrayBuffer) => {
        if (writeErrorMsg.length > 0 || outFile === null || chunk.byteLength === 0) {
          return;
        }
        try {
          fileIo.writeSync(outFile.fd, chunk);
          totalWritten += chunk.byteLength;
        } catch (err) {
          writeErrorMsg = `写入本地模型失败: ${JSON.stringify(err)}`;
        }
      });
      req.on('dataReceiveProgress', (info: http.DataReceiveProgressInfo) => {
        if (info.totalSize > 0) {
          onProgress(Math.min(0.99, info.receiveSize / info.totalSize));
        }
      });

      const respCode: number = await req.requestInStream(url, {
        method: http.RequestMethod.GET,
        connectTimeout: 30000,
        readTimeout: 180000,
        header: {
          'User-Agent': 'OfflineInterpreter-HarmonyOS/1.0',
        },
      });

      if (writeErrorMsg.length > 0) {
        throw new Error(writeErrorMsg);
      }
      if (respCode < 200 || respCode >= 300) {
        throw new Error(`下载失败 (HTTP ${respCode})`);
      }
      if (totalWritten <= 0) {
        throw new Error('下载内容为空');
      }

      fileIo.closeSync(outFile);
      outFile = null;

      try {
        if (fileIo.accessSync(targetPath)) {
          fileIo.unlinkSync(targetPath);
        }
      } catch (_e) {
        // ignore
      }
      fileIo.renameSync(partPath, targetPath);
      onProgress(1.0);
    } catch (err) {
      if (outFile !== null) {
        try {
          fileIo.closeSync(outFile);
        } catch (_e) {
          // ignore
        }
      }
      try {
        if (fileIo.accessSync(partPath)) {
          fileIo.unlinkSync(partPath);
        }
      } catch (_e) {
        // ignore
      }
      if (err instanceof Error) {
        throw err;
      }
      throw new Error(`下载异常: ${JSON.stringify(err)}`);
    } finally {
      try {
        req.off('dataReceive');
        req.off('dataReceiveProgress');
        req.destroy();
      } catch (_e) {
        // ignore
      }
    }
  }

  private ensureDir(dirPath: string): void {
    if (dirPath.length === 0) {
      return;
    }
    const parts: string[] = dirPath.split('/');
    let cur: string = '';
    for (let i = 0; i < parts.length; i++) {
      if (parts[i].length === 0) {
        continue;
      }
      cur += '/' + parts[i];
      try {
        if (!fileIo.accessSync(cur)) {
          fileIo.mkdirSync(cur);
        }
      } catch (_e) {
        // ignore existing dir races
      }
    }
  }

  private setStatus(id: string, st: ModelDownloadStatus): void {
    this.states.set(id, st);
    this.notify();
  }

  private notify(): void {
    for (let i = 0; i < this.listeners.length; i++) {
      this.listeners[i](this.states);
    }
  }
}
