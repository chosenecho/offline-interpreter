import BuildProfile from 'BuildProfile';
import { preferences } from '@kit.ArkData';
import { common } from '@kit.AbilityKit';
import { BusinessError, request } from '@kit.BasicServicesKit';
import { SPEECH_FILES } from './SpeechFiles';
import { modelDownloadUrls, validModelFile } from './ModelIntegrity';
import { fileIo, hash } from '@kit.CoreFileKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { ModelDownloadStatus, ModelRemoteFile, OfflineModelCatalogItem, OfflineModelKind } from '../model/InterpreterModels';

const DOMAIN: number = 0x3205;
const TAG: string = 'OfflineModelMgr';
const MS_BASE: string = 'https://www.modelscope.cn/models';
// Q4 is generated locally from Q8 or provisioned via the SDK. Never request an unpublished URL.
const Q4: ModelRemoteFile = { relativePath: 'qwen3-asr-0.6b/qwen3-asr-0.6b-q4_k_m.gguf', url: '',
  bytes: 396701184, sha256: 'c4917d4e1895577139f7414dfff8b85175d6e30927494115f1855d7d7f2c3000' };
const Q8_PATH: string = 'qwen3-asr-0.6b/qwen3-asr-0.6b-q8_0.gguf';
const OBSOLETE_PATHS: string[] = [
  'funasr-mlt-nano', 'qwen3-tts-0.6b', 'kokoro-tts', 'supertonic-tts', 'speaker-segmentation', 'debug_trunc_seg.pcm',
];

export type ModelStatusChangeListener = (states: Map<string, ModelDownloadStatus>) => void;

export class ModelFiles {
  stamp(path: string): string {
    const info = fileIo.statSync(path);
    return [String(info.ino), String(info.size), String(info.mtimeNs ?? info.mtime),
      String(info.ctimeNs ?? info.ctime)].join(':');
  }

  migrate(source: string, dest: string): void {
    if (!fileIo.accessSync(dest)) fileIo.renameSync(source, dest);
  }

  async matches(item: ModelRemoteFile, path: string): Promise<boolean> {
    const size = (await fileIo.stat(path)).size;
    return size === item.bytes && validModelFile(item, size, await hash.hash(path, 'sha256'));
  }
}

export class OfflineModelManager {
  private verified: Map<string, string> = new Map<string, string>();
  private cache: preferences.Preferences | null = null;
  private files: ModelFiles;

  constructor(files: ModelFiles = new ModelFiles()) { this.files = files; }

  private remember(item: ModelRemoteFile, stamp: string): void {
    this.verified.set(item.relativePath, stamp);
    try { this.cache?.putSync(item.relativePath, item.sha256 + ':' + stamp); }
    catch (_err) { /* Recheck on next launch. */ }
  }

  private checkingInstalled: boolean = false;

  isCheckingInstalled(): boolean { return this.checkingInstalled; }

  async verifyInstalled(force: boolean = false): Promise<void> {
    if (this.checkingInstalled) return;
    this.checkingInstalled = true;
    try { await this.verifyCatalog(force); }
    finally {
      this.checkingInstalled = false;
      this.refreshStates();
    }
  }

  private installedFiles(spec: OfflineModelCatalogItem): ModelRemoteFile[] {
    return spec.kind === 'QWEN3_ASR_0_6B' ? [Q4].concat(spec.files) : spec.files;
  }

  private async migrateLegacyQ4(): Promise<void> {
    const path = this.filePath(Q8_PATH);
    try {
      const before = this.files.stamp(path);
      if (await this.files.matches(Q4, path) && before === this.files.stamp(path)) {
        this.files.migrate(path, this.filePath(Q4.relativePath));
      }
    } catch (_err) { /* Absent or unavailable files are handled by verification. */ }
  }

  protected checkCache(item: ModelRemoteFile, stamp: string, force: boolean): boolean {
    if (force) {
      this.cache?.deleteSync(item.relativePath);
      return false;
    }
    return this.cache?.getSync(item.relativePath, '') === item.sha256 + ':' + stamp;
  }

  private async verifyCatalog(force: boolean): Promise<void> {
    for (const spec of this.catalog) {
      const state = this.getStatus(spec.id).status;
      if (state === 'DOWNLOADING' || state === 'VERIFYING') continue;
      this.setStatus(spec.id, { status: 'VERIFYING', progress: 0, errorMessage: '' });
      let invalid = false;
      if (spec.kind === 'QWEN3_ASR_0_6B') await this.migrateLegacyQ4();
      for (const item of this.installedFiles(spec)) {
        const path = this.filePath(item.relativePath);
        this.verified.delete(item.relativePath);
        try {
          const before = this.files.stamp(path);
          let cached = false;
          try { cached = this.checkCache(item, before, force); }
          catch (_err) { /* Preferences unavailable. Verify the file directly. */ }
          if ((cached || await this.files.matches(item, path)) && before === this.files.stamp(path)) {
            this.remember(item, before);
          } else {
            invalid = true;
          }
        } catch (_err) { /* Missing or unreadable files stay unavailable. */ }
      }
      this.states.set(spec.id, { status: invalid ? 'ERROR' : 'NOT_DOWNLOADED', progress: 0,
        errorMessage: invalid ? '文件校验失败，请重新下载。' : '' });
    }
    try { await this.cache?.flush(); } catch (_err) { /* Recheck on next launch. */ }
  }

  private context: common.UIAbilityContext | null = null;
  private modelsRoot: string = '';
  private states: Map<string, ModelDownloadStatus> = new Map<string, ModelDownloadStatus>();
  private listeners: ModelStatusChangeListener[] = [];

  public readonly catalog: OfflineModelCatalogItem[] = [
    {
      kind: 'SILERO_VAD', id: 'silero_vad_v5', name: '人声检测',
      description: '自动识别什么时候开始说话、什么时候停顿', sizeMb: 2, required: true,
      files: [{ url: `${MS_BASE}/manyeyes/silero-vad-v5-onnx/resolve/master/silero_vad.onnx`,
          huggingFaceUrl: 'https://huggingface.co/bsri350/silero_vad/resolve/main/silero_vad.onnx',
          relativePath: 'silero-vad-v5/silero_vad.onnx',
          bytes: 2313101, sha256: '6b99cbfd39246b6706f98ec13c7c50c6b299181f2474fa05cbc8046acc274396' }],
    },
    {
      kind: 'QWEN3_ASR_0_6B', id: 'qwen3_asr_0_6b', name: '多语种听写（Qwen3-ASR）',
      description: '离线识别语音并生成原文字幕', sizeMb: 801, required: true,
      files: [
        { url: `${MS_BASE}/chosenecho/qwen3-asr-0.6b-hybrid/resolve/master/qwen3_asr_encoder.int8.onnx`, relativePath: 'qwen3-asr-0.6b/qwen3_asr_encoder.int8.onnx',
          bytes: 199926654, sha256: '73ee0b672abdcbd30a37dca75855bb17a98f9022ee96ba14f405a62fced69fe8' },
        { url: `${MS_BASE}/chosenecho/qwen3-asr-0.6b-hybrid/resolve/master/qwen3-asr-0.6b-q8_0.gguf`, relativePath: Q8_PATH,
          bytes: 639443456, sha256: '1a702a136edc769f20f56376f4c1aac0597e56b8518d6644bd700bad27ea45e7' },
      ],
    },
    {
      kind: 'CAMPP_SPEAKER', id: 'campp_3dspeaker', name: '声音识别',
      description: '识别你自己的声音，并在多人讨论时区分不同发言人', sizeMb: 27, required: true,
      files: [{ url: `${MS_BASE}/fengge2024/3dspeaker_speech_campplus_sv_zh_en_16k-common_advanced.onnx/resolve/master/3dspeaker_speech_campplus_sv_zh_en_16k-common_advanced.onnx`,
          huggingFaceUrl: 'https://huggingface.co/ldov/campplus-zh-en-onnx/resolve/main/campplus_zh_en_fp32.onnx',
          relativePath: 'campp/3dspeaker_speech_campplus_sv_zh_en_16k-common_advanced.onnx',
          bytes: 28281164, sha256: 'aa3cfc16963a10586a9393f5035d6d6b57e98d358b347f80c2a30bf4f00ceba2' }],
    },
    {
      kind: 'HY_MT3_TRANSLATOR', id: 'hy_mt3_1_8b_q4_k_m', name: '离线翻译引擎',
      description: '将识别出的语音实时翻译为你选择的目标语言', sizeMb: 1286, required: true,
      files: [{ url: `${MS_BASE}/Tencent-Hunyuan/Hy-MT3-1.8B-GGUF/resolve/master/Hy-MT3-1.8B-Q4_K_M.gguf`,
          huggingFaceUrl: 'https://huggingface.co/tencent/Hy-MT3-1.8B-GGUF/resolve/main/Hy-MT3-1.8B-Q4_K_M.gguf',
          relativePath: 'hy-mt3-1.8b/Hy-MT3-1.8B-Q4_K_M.gguf',
          bytes: 1348432160, sha256: 'bae6e591103654ff43ef0de7d1492f6e6df1f955505f6bb2cc52e86fc399a942' }],
    },
    {
      kind: 'QWEN3_TTS_0_6B', id: 'matcha_tts_zh_en', name: '超快自然播报（Matcha-TTS）',
      description: '中英双语流匹配 16kHz 语音合成（Vocos 声码器），CPU 实时率 ~0.12x、首音低延迟',
      sizeMb: 131, required: true, files: SPEECH_FILES,
    },
  ];

  async init(context: common.UIAbilityContext): Promise<void> {
    this.context = context;
    this.modelsRoot = `${context.filesDir}/models`;
    this.ensureDir(this.modelsRoot);
    this.cleanupObsoleteModelPaths();
    this.verified.clear();
    try { this.cache = preferences.getPreferencesSync(context, { name: 'model_verification' }); }
    catch (_err) { this.cache = null; }
    await this.verifyInstalled();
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
    const stamp = this.verified.get(relativePath);
    if (stamp !== undefined) {
      try { return this.files.stamp(this.filePath(relativePath)) === stamp; }
      catch (_err) { return false; }
    }
    // Only development builds accept the legacy HDC-only variants outside the pinned catalog.
    if (relativePath === Q4.relativePath || !BuildProfile.DEBUG || !this.modelsRoot || this.catalog.some((spec: OfflineModelCatalogItem): boolean =>
      spec.files.some((item: ModelRemoteFile): boolean => item.relativePath === relativePath))) return false;
    try { return fileIo.statSync(this.filePath(relativePath)).size > 0; }
    catch (_e) { return false; }
  }

  private firstExisting(relPaths: string[]): string | null {
    for (let i = 0; i < relPaths.length; i++) if (this.hasFile(relPaths[i])) return this.filePath(relPaths[i]);
    return null;
  }

  getQwen3AsrEncoderOmcPath(): string | null { return this.firstExisting(['qwen3-asr-0.6b/qwen3_asr_encoder_2s.omc']); }
  getQwen3AsrEncoderCacheDir(): string { return this.filePath('qwen3-asr-0.6b/omc_cache'); }
  getQwen3AsrEncoderOnnxPath(): string | null { return this.firstExisting(['qwen3-asr-0.6b/qwen3_asr_encoder.int8.onnx', 'qwen3-asr-0.6b/qwen3_asr_encoder.onnx']); }
  getQwen3AsrLlmGgufPath(): string | null { return this.firstExisting([Q4.relativePath, Q8_PATH]); }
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
    return SPEECH_FILES.every((item: ModelRemoteFile): boolean => this.hasFile(item.relativePath));
  }

  addListener(cb: ModelStatusChangeListener): void { this.listeners.push(cb); cb(this.states); }

  refreshStates(): void {
    for (let i = 0; i < this.catalog.length; i++) {
      const spec: OfflineModelCatalogItem = this.catalog[i];
      const existing: ModelDownloadStatus | undefined = this.states.get(spec.id);
      if (existing !== undefined && (existing.status === 'DOWNLOADING' || existing.status === 'VERIFYING')) continue;
      let ready: boolean = false;
      if (spec.kind === 'QWEN3_ASR_0_6B') ready = this.getQwen3AsrEncoderOnnxPath() !== null && this.getQwen3AsrLlmGgufPath() !== null;
      else if (spec.kind === 'CAMPP_SPEAKER') ready = this.getCamppOmcPath() !== null || this.getCamppOnnxPath() !== null;
      else if (spec.kind === 'HY_MT3_TRANSLATOR') ready = this.getTranslatorGgufPath() !== null;
      else if (spec.kind === 'QWEN3_TTS_0_6B') ready = this.isKokoroTtsModelReady();
      else ready = spec.files.every((f: ModelRemoteFile): boolean => this.hasFile(f.relativePath));
      if (!ready && existing?.status === 'ERROR') continue;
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

  modelSizeMb(spec: OfflineModelCatalogItem): number {
    if (spec.kind !== 'QWEN3_ASR_0_6B' || !this.hasFile(Q4.relativePath)) return spec.sizeMb;
    const encoder = spec.files.find((item: ModelRemoteFile): boolean => item.relativePath !== Q8_PATH);
    return Math.ceil(((encoder?.bytes ?? 0) + Q4.bytes) / (1024 * 1024));
  }

  totalRequiredMb(): number {
    let sum: number = 0;
    for (let i = 0; i < this.catalog.length; i++) if (this.catalog[i].required) sum += this.modelSizeMb(this.catalog[i]);
    return sum;
  }

  completedRequiredMb(): number {
    let sum: number = 0;
    for (let i = 0; i < this.catalog.length; i++) {
      const spec: OfflineModelCatalogItem = this.catalog[i];
      if (!spec.required) continue;
      const st: ModelDownloadStatus = this.getStatus(spec.id);
      if (st.status === 'READY') sum += this.modelSizeMb(spec);
      else if (st.status === 'DOWNLOADING' || st.status === 'VERIFYING' || st.status === 'ERROR') sum += Math.floor(this.modelSizeMb(spec) * st.progress);
    }
    return sum;
  }

  async downloadAllRequired(preferHuggingFace: boolean): Promise<void> {
    for (let i = 0; i < this.catalog.length; i++) {
      const spec: OfflineModelCatalogItem = this.catalog[i];
      if (spec.required && this.getStatus(spec.id).status !== 'READY') await this.downloadModel(spec, preferHuggingFace);
    }
  }

  async downloadModel(spec: OfflineModelCatalogItem, preferHuggingFace: boolean): Promise<boolean> {
    if (this.context === null || this.checkingInstalled) return false;
    const state = this.getStatus(spec.id).status;
    if (state === 'DOWNLOADING' || state === 'VERIFYING') return false;
    const total = spec.files.reduce((sum: number, file: ModelRemoteFile): number => sum + file.bytes, 0);
    let done: number = 0;
    try {
      for (let idx = 0; idx < spec.files.length; idx++) {
        const item = spec.files[idx];
        const weight = item.bytes;
        if (item.relativePath === Q8_PATH && this.hasFile(Q4.relativePath)) {
          done += weight;
          continue;
        }
        const target = this.filePath(item.relativePath);
        const progress = (part: number, verifying: boolean = false): void => {
          this.setStatus(spec.id, { status: verifying ? 'VERIFYING' : 'DOWNLOADING',
            progress: (done + weight * part) / total, errorMessage: '' });
        };
        progress(0);
        if (this.hasFile(item.relativePath) && await this.files.matches(item, target)) {
          done += weight;
          continue;
        }
        this.ensureDir(target.substring(0, target.lastIndexOf('/')));
        const urls: string[] = modelDownloadUrls(item, preferHuggingFace);
        for (let attempt = 0; attempt < urls.length; attempt++) {
          try {
            await this.downloadViaRequestAgent(urls[attempt], target, spec.id + '_' + idx, progress, item);
            break;
          } catch (err) {
            if (attempt + 1 === urls.length) throw new Error(err instanceof Error ? err.message : '下载失败');
            hilog.warn(DOMAIN, TAG, 'Using fallback for %{public}s after %{public}s', item.relativePath,
              err instanceof Error && err.message === '校验失败' ? 'verification failure' : 'download failure');
            progress(0);
          }
        }
        done += weight;
      }
      try { await this.cache?.flush(); } catch (_err) { /* Recheck on next launch. */ }
      this.setStatus(spec.id, { status: 'READY', progress: 1.0, errorMessage: '' });
      return true;
    } catch (err) {
      const msg: string = err instanceof Error ? err.message : JSON.stringify(err);
      hilog.error(DOMAIN, TAG, 'Download %{public}s failed: %{public}s', spec.id, msg);
      this.setStatus(spec.id, { status: 'ERROR', progress: done / total, errorMessage: msg === '校验失败' ?
        '文件校验失败，请重新下载。' : '下载未完成，请检查网络和存储空间后重试。已完成的文件会保留。' });
      return false;
    }
  }

  deleteModel(spec: OfflineModelCatalogItem): void {
    for (const item of this.installedFiles(spec)) {
      this.verified.delete(item.relativePath);
      const full: string = this.filePath(item.relativePath);
      try { if (fileIo.accessSync(full)) fileIo.unlinkSync(full); } catch (_e) { /* ignore */ }
    }
    this.setStatus(spec.id, { status: 'NOT_DOWNLOADED', progress: 0, errorMessage: '' });
  }

  private async downloadViaRequestAgent(url: string, targetPath: string, taskTag: string, onProgress: (p: number, verifying?: boolean) => void, item: ModelRemoteFile): Promise<void> {
    if (this.context === null) throw new Error('Context not initialized');
    const ctx: common.UIAbilityContext = this.context;
    const tempFileName: string = `${taskTag}_${Date.now()}.dl`;
    const cacheTempPath: string = `${ctx.cacheDir}/${tempFileName}`;
    const config: request.agent.Config = {
      action: request.agent.Action.DOWNLOAD, url: url, title: `download_${taskTag}`, saveas: tempFileName,
      overwrite: true, gauge: true, network: request.agent.Network.ANY, retry: true, redirect: true,
      headers: { 'User-Agent': 'Mozilla/5.0 (HarmonyOS; Mobile)' },
    };
    if (url.startsWith('https://huggingface.co/')) {
      config.retry = false;
      config.timeout = { connectionTimeout: 12 };
    }
    const task: request.agent.Task = await request.agent.create(ctx, config);
    try {
      await new Promise<void>((resolve: () => void, reject: (reason: Error) => void) => {
        let settled: boolean = false;
        // A redirect can connect but stall before the first byte. Only time out idle HF transfers.
        let timer: number = -1;
        let received: number = 0;
        const watch = (): void => {
          if (!url.startsWith('https://huggingface.co/')) return;
          clearTimeout(timer);
          timer = setTimeout((): void => {
            if (settled) return;
            settled = true;
            reject(new Error('下载源长时间无响应'));
          }, 20000);
        };
        watch();
        task.on('progress', (prog: request.agent.Progress) => {
          if (settled) return;
          if (prog.processed > received) {
            received = prog.processed;
            watch();
          }
          const totalSize: number = prog.sizes.length > 0 ? prog.sizes[0] : -1;
          if (totalSize > 0) onProgress(Math.min(0.99, prog.processed / totalSize));
        });
        task.on('completed', (_prog: request.agent.Progress) => {
          if (settled) return;
          settled = true;
          clearTimeout(timer);
          resolve();
        });
        task.on('failed', (prog: request.agent.Progress) => {
          if (settled || prog.state === request.agent.State.RETRYING) return;
          settled = true;
          clearTimeout(timer);
          reject(new Error(`Download failed (state=${prog.state})`));
        });
        task.start((err: BusinessError) => {
          if (err && !settled) { settled = true; clearTimeout(timer); reject(new Error(`Download start error: ${err.code} ${err.message}`)); }
        });
      });
      onProgress(1, true);
      const before = this.files.stamp(cacheTempPath);
      if (!(await this.files.matches(item, cacheTempPath)) || before !== this.files.stamp(cacheTempPath)) throw new Error('校验失败');
      fileIo.renameSync(cacheTempPath, targetPath);
      this.remember(item, this.files.stamp(targetPath));
    } finally {
      try { await request.agent.remove(task.tid); } catch (_err) { /* already removed */ }
      try { if (fileIo.accessSync(cacheTempPath)) fileIo.unlinkSync(cacheTempPath); } catch (_err) { /* best effort */ }
    }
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
