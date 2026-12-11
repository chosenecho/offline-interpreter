import { common } from '@kit.AbilityKit';
import { BusinessError, request } from '@kit.BasicServicesKit';
import { fileIo } from '@kit.CoreFileKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { ModelDownloadStatus, ModelRemoteFile, OfflineModelCatalogItem, OfflineModelKind } from '../model/InterpreterModels';

const DOMAIN: number = 0x3205;
const TAG: string = 'OfflineModelMgr';
const MS_BASE: string = 'https://www.modelscope.cn/models';
const OBSOLETE_PATHS: string[] = [
  'funasr-mlt-nano', 'qwen3-tts-0.6b', 'kokoro-tts', 'supertonic-tts', 'speaker-segmentation', 'debug_trunc_seg.pcm',
];

export type ModelStatusChangeListener = (states: Map<string, ModelDownloadStatus>) => void;

export class OfflineModelManager {
  private context: common.UIAbilityContext | null = null;
  private modelsRoot: string = '';
  private states: Map<string, ModelDownloadStatus> = new Map<string, ModelDownloadStatus>();
  private listeners: ModelStatusChangeListener[] = [];

  public readonly catalog: OfflineModelCatalogItem[] = [
    {
      kind: 'SILERO_VAD', id: 'silero_vad_v5', name: '人声检测',
      description: '自动识别什么时候开始说话、什么时候停顿', sizeMb: 2, required: true,
      files: [{ url: `${MS_BASE}/manyeyes/silero-vad-v5-onnx/resolve/master/silero_vad.onnx`, relativePath: 'silero-vad-v5/silero_vad.onnx' }],
    },
    {
      kind: 'QWEN3_ASR_0_6B', id: 'qwen3_asr_0_6b', name: '多语种听写（Qwen3-ASR）',
      description: '离线识别 30 种语言与 22 种中文方言', sizeMb: 995, required: true,
      files: [
        { url: `${MS_BASE}/chosenecho/qwen3-asr-0.6b-hybrid/resolve/master/qwen3_asr_encoder.int8.onnx`, relativePath: 'qwen3-asr-0.6b/qwen3_asr_encoder.int8.onnx' },
        { url: `${MS_BASE}/chosenecho/qwen3-asr-0.6b-hybrid/resolve/master/qwen3-asr-0.6b-q8_0.gguf`, relativePath: 'qwen3-asr-0.6b/qwen3-asr-0.6b-q8_0.gguf' },
      ],
    },
    {
      kind: 'CAMPP_SPEAKER', id: 'campp_3dspeaker', name: '声音识别',
      description: '识别你自己的声音，并在多人讨论时区分不同发言人', sizeMb: 27, required: true,
      files: [{ url: `${MS_BASE}/fengge2024/3dspeaker_speech_campplus_sv_zh_en_16k-common_advanced.onnx/resolve/master/3dspeaker_speech_campplus_sv_zh_en_16k-common_advanced.onnx`, relativePath: 'campp/3dspeaker_speech_campplus_sv_zh_en_16k-common_advanced.onnx' }],
    },
    {
      kind: 'HY_MT3_TRANSLATOR', id: 'hy_mt3_1_8b_q4_k_m', name: '离线翻译引擎',
      description: '将识别出的语音实时翻译为你选择的目标语言', sizeMb: 1286, required: true,
      files: [{ url: `${MS_BASE}/Tencent-Hunyuan/Hy-MT3-1.8B-GGUF/resolve/master/Hy-MT3-1.8B-Q4_K_M.gguf`, relativePath: 'hy-mt3-1.8b/Hy-MT3-1.8B-Q4_K_M.gguf' }],
    },
    {
      kind: 'QWEN3_TTS_0_6B', id: 'matcha_tts_zh_en', name: '超快自然播报（Matcha-TTS）',
      description: '中英双语流匹配 16kHz 语音合成（Vocos 声码器），CPU 实时率 ~0.12x、首音低延迟',
      sizeMb: 112, required: true,
      files: [
        { url: '', relativePath: 'matcha-zh-en/model-steps-3.onnx' },
        { url: '', relativePath: 'matcha-zh-en/vocos-16khz-univ.onnx' },
        { url: '', relativePath: 'matcha-zh-en/tokens.txt' },
        { url: '', relativePath: 'matcha-zh-en/lexicon.txt' },
        { url: '', relativePath: 'matcha-zh-en/lexicon-us-en.txt' },
      ],
    },
  ];

  init(context: common.UIAbilityContext): void {
    this.context = context;
    this.modelsRoot = `${context.filesDir}/models`;
    this.ensureDir(this.modelsRoot);
    this.cleanupObsoleteModelPaths();
    this.refreshStates();
  }

  private cleanupObsoleteModelPaths(): void {
    if (this.modelsRoot.length === 0) return;
    for (let i = 0; i < OBSOLETE_PATHS.length; i++) {
      const fullPath: string = `${this.modelsRoot}/${OBSOLETE_PATHS[i]}`;
      try {
        if (fileIo.accessSync(fullPath)) {
          this.removePathRecursive(fullPath);
          hilog.info(DOMAIN, TAG, 'Cleaned up obsolete model path: %{public}s', OBSOLETE_PATHS[i]);
        }
      } catch (err) {
        hilog.warn(DOMAIN, TAG, 'cleanupObsoleteModelPaths(%{public}s) warning: %{public}s', OBSOLETE_PATHS[i], JSON.stringify(err));
      }
    }
  }

  private removePathRecursive(target: string): void {
    if (!fileIo.statSync(target).isDirectory()) { fileIo.unlinkSync(target); return; }
    const entries: string[] = fileIo.listFileSync(target);
    for (let i = 0; i < entries.length; i++) this.removePathRecursive(`${target}/${entries[i]}`);
    fileIo.rmdirSync(target);
  }

  getModelsRoot(): string { return this.modelsRoot; }
  filePath(relativePath: string): string { return `${this.modelsRoot}/${relativePath}`; }

  hasFile(relativePath: string): boolean {
    if (this.modelsRoot.length === 0) return false;
    try { const f: string = this.filePath(relativePath); return fileIo.accessSync(f) && fileIo.statSync(f).size > 0; }
    catch (_e) { return false; }
  }

  private firstExisting(relPaths: string[]): string | null {
    for (let i = 0; i < relPaths.length; i++) if (this.hasFile(relPaths[i])) return this.filePath(relPaths[i]);
    return null;
  }

  getQwen3AsrEncoderOmcPath(): string | null { return this.firstExisting(['qwen3-asr-0.6b/qwen3_asr_encoder_2s.omc']); }
  getQwen3AsrEncoderCacheDir(): string { return this.filePath('qwen3-asr-0.6b/omc_cache'); }
  getQwen3AsrEncoderOnnxPath(): string | null { return this.firstExisting(['qwen3-asr-0.6b/qwen3_asr_encoder.int8.onnx', 'qwen3-asr-0.6b/qwen3_asr_encoder.onnx']); }
  getQwen3AsrLlmGgufPath(): string | null { return this.firstExisting(['qwen3-asr-0.6b/qwen3-asr-0.6b-q8_0.gguf', 'qwen3-asr-0.6b/qwen3-asr-0.6b-q4_0.gguf']); }
  getCamppOmcPath(): string | null { return this.firstExisting(['campp/campplus_3s.omc']); }
  getCamppOnnxPath(): string | null { return this.firstExisting(['campp/3dspeaker_speech_campplus_sv_zh_en_16k-common_advanced.onnx']); }
  getCamppCacheDir(): string { return this.filePath('campp/omc_cache'); }
  getTranslatorGgufPath(): string | null { return this.firstExisting(['hy-mt3-1.8b/Hy-MT3-1.8B-Q4_K_M.gguf']); }
  getKokoroOnnxPath(): string | null { return this.firstExisting(['matcha-zh-en/model-steps-3.onnx']); }
  getKokoroVoicesPath(): string | null { return this.firstExisting(['matcha-zh-en/vocos-16khz-univ.onnx']); }
  getKokoroTokensPath(): string | null { return this.firstExisting(['matcha-zh-en/tokens.txt']); }
  getKokoroLexiconZhPath(): string | null { return this.firstExisting(['matcha-zh-en/lexicon.txt']); }
  getKokoroLexiconEnPath(): string | null { return this.firstExisting(['matcha-zh-en/lexicon-us-en.txt']); }

  isKokoroTtsModelReady(): boolean {
    return this.getKokoroOnnxPath() !== null && this.getKokoroVoicesPath() !== null &&
      this.getKokoroTokensPath() !== null && this.getKokoroLexiconZhPath() !== null &&
      this.getKokoroLexiconEnPath() !== null;
  }

  addListener(cb: ModelStatusChangeListener): void { this.listeners.push(cb); cb(this.states); }

  refreshStates(): void {
    for (let i = 0; i < this.catalog.length; i++) {
      const spec: OfflineModelCatalogItem = this.catalog[i];
      const existing: ModelDownloadStatus | undefined = this.states.get(spec.id);
      if (existing !== undefined && existing.status === 'DOWNLOADING') continue;
      let ready: boolean = false;
      if (spec.kind === 'QWEN3_ASR_0_6B') ready = this.getQwen3AsrEncoderOnnxPath() !== null && this.getQwen3AsrLlmGgufPath() !== null;
      else if (spec.kind === 'CAMPP_SPEAKER') ready = this.getCamppOmcPath() !== null || this.getCamppOnnxPath() !== null;
      else if (spec.kind === 'HY_MT3_TRANSLATOR') ready = this.getTranslatorGgufPath() !== null;
      else if (spec.kind === 'QWEN3_TTS_0_6B') ready = this.isKokoroTtsModelReady();
      else ready = spec.files.every((f: ModelRemoteFile): boolean => this.hasFile(f.relativePath));
      this.states.set(spec.id, { status: ready ? 'READY' : 'NOT_DOWNLOADED', progress: ready ? 1.0 : 0.0, errorMessage: '' });
    }
    this.notify();
  }

  getStatus(modelId: string): ModelDownloadStatus {
    return this.states.get(modelId) ?? { status: 'NOT_DOWNLOADED', progress: 0, errorMessage: '' };
  }

  isKindReady(kind: OfflineModelKind): boolean {
    const spec: OfflineModelCatalogItem | undefined = this.catalog.find((c: OfflineModelCatalogItem): boolean => c.kind === kind);
    return spec !== undefined && this.getStatus(spec.id).status === 'READY';
  }

  areRequiredModelsReady(): boolean {
    return this.catalog.every((s: OfflineModelCatalogItem): boolean => !s.required || this.getStatus(s.id).status === 'READY');
  }

  totalRequiredMb(): number {
    let sum: number = 0;
    for (let i = 0; i < this.catalog.length; i++) if (this.catalog[i].required) sum += this.catalog[i].sizeMb;
    return sum;
  }

  completedRequiredMb(): number {
    let sum: number = 0;
    for (let i = 0; i < this.catalog.length; i++) {
      const spec: OfflineModelCatalogItem = this.catalog[i];
      if (!spec.required) continue;
      const st: ModelDownloadStatus = this.getStatus(spec.id);
      if (st.status === 'READY') sum += spec.sizeMb;
      else if (st.status === 'DOWNLOADING') sum += Math.floor(spec.sizeMb * st.progress);
    }
    return sum;
  }

  async downloadAllRequired(): Promise<void> {
    for (let i = 0; i < this.catalog.length; i++) {
      const spec: OfflineModelCatalogItem = this.catalog[i];
      if (spec.required && this.getStatus(spec.id).status !== 'READY') await this.downloadModel(spec);
    }
  }

  async downloadModel(spec: OfflineModelCatalogItem): Promise<boolean> {
    if (this.context === null) return false;
    this.setStatus(spec.id, { status: 'DOWNLOADING', progress: 0, errorMessage: '' });
    const totalFiles: number = spec.files.length;
    try {
      for (let idx = 0; idx < totalFiles; idx++) {
        const item = spec.files[idx];
        if (this.hasFile(item.relativePath)) {
          this.setStatus(spec.id, { status: 'DOWNLOADING', progress: (idx + 1) / totalFiles, errorMessage: '' });
          continue;
        }
        if (item.url.trim().length === 0) {
          this.setStatus(spec.id, { status: 'ERROR', progress: 0, errorMessage: '请运行 push_models_hdc.ps1 推送至设备沙箱' });
          return false;
        }
        const targetPath: string = this.filePath(item.relativePath);
        this.ensureDir(targetPath.substring(0, targetPath.lastIndexOf('/')));
        await this.downloadViaRequestAgent(item.url, targetPath, `${spec.id}_${idx}`, (fileProg: number) => {
          this.setStatus(spec.id, { status: 'DOWNLOADING', progress: Math.min(1.0, Math.max(0.0, (idx + fileProg) / totalFiles)), errorMessage: '' });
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
      try { if (fileIo.accessSync(full)) fileIo.unlinkSync(full); } catch (_e) { /* ignore */ }
    }
    this.setStatus(spec.id, { status: 'NOT_DOWNLOADED', progress: 0, errorMessage: '' });
  }

  private async downloadViaRequestAgent(url: string, targetPath: string, taskTag: string, onProgress: (p: number) => void): Promise<void> {
    if (this.context === null) throw new Error('Context not initialized');
    const ctx: common.UIAbilityContext = this.context;
    const tempFileName: string = `${taskTag}_${Date.now()}.dl`;
    const cacheTempPath: string = `${ctx.cacheDir}/${tempFileName}`;
    const config: request.agent.Config = {
      action: request.agent.Action.DOWNLOAD, url: url, title: `download_${taskTag}`, saveas: tempFileName,
      overwrite: true, gauge: true, network: request.agent.Network.ANY, retry: true, redirect: true,
      headers: { 'User-Agent': 'Mozilla/5.0 (HarmonyOS; Mobile)' },
    };
    const task: request.agent.Task = await request.agent.create(ctx, config);
    await new Promise<void>((resolve: () => void, reject: (reason: Error) => void) => {
      let settled: boolean = false;
      const cleanup = (): void => { try { request.agent.remove(task.tid); } catch (_e) { /* ignore */ } };
      task.on('progress', (prog: request.agent.Progress) => {
        const totalSize: number = prog.sizes.length > 0 ? prog.sizes[0] : -1;
        if (totalSize > 0) onProgress(Math.min(0.99, prog.processed / totalSize));
      });
      task.on('completed', (_prog: request.agent.Progress) => {
        if (settled) return;
        settled = true; cleanup();
        try {
          if (fileIo.accessSync(targetPath)) fileIo.unlinkSync(targetPath);
          fileIo.moveFileSync(cacheTempPath, targetPath);
          onProgress(1.0); resolve();
        } catch (moveErr) { reject(new Error(`Move downloaded model failed: ${JSON.stringify(moveErr)}`)); }
      });
      task.on('failed', (prog: request.agent.Progress) => {
        if (settled || prog.state === request.agent.State.RETRYING) return;
        settled = true; cleanup();
        reject(new Error(`Download failed (state=${prog.state})`));
      });
      task.start((err: BusinessError) => {
        if (err && !settled) { settled = true; cleanup(); reject(new Error(`Download start error: ${err.code} ${err.message}`)); }
      });
    });
  }

  private setStatus(modelId: string, st: ModelDownloadStatus): void { this.states.set(modelId, st); this.notify(); }
  private notify(): void { for (let i = 0; i < this.listeners.length; i++) this.listeners[i](this.states); }

  private ensureDir(path: string): void {
    if (path.length === 0) return;
    const parts: string[] = path.split('/');
    let acc: string = '';
    for (let i = 0; i < parts.length; i++) {
      if (parts[i].length === 0) { acc += '/'; continue; }
      acc = acc.endsWith('/') ? `${acc}${parts[i]}` : `${acc}/${parts[i]}`;
      try { if (!fileIo.accessSync(acc)) fileIo.mkdirSync(acc); } catch (_e) { /* ignore */ }
    }
  }
}
