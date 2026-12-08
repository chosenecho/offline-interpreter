import { abilityAccessCtrl, bundleManager, common, Permissions } from '@kit.AbilityKit';
import { window } from '@kit.ArkUI';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { HybridNpuTtsEngine } from '../ai/CoreSpeechNpuTts';
import { InterpretationPipeline, SessionClearSnapshot } from '../ai/InterpretationPipeline';
import {
  AsrEngineAdapter,
  NpuHardwareInspector,
  SpeakerEngineAdapter,
  TranslatorEngineAdapter,
  VadEngineAdapter,
} from '../ai/NativeAiEngines';
import { OfflineModelManager } from '../download/OfflineModelManager';
import {
  AudioRouteInfo,
  BenchmarkReportData,
  findLanguageOption,
  findSensitivityConfig,
  findSpeechSpeedConfig,
  LanguageOption,
  ModelDownloadStatus,
  NpuRuntimeInfo,
  OfflineModelCatalogItem,
  PipelinePerfStats,
  SensitivityConfig,
  SessionSpeakerItem,
  SpeechSpeedConfig,
  SubtitleRecord,
  TargetLangCode,
  ThermalTier,
} from '../model/InterpreterModels';
import { AudioRouteController } from '../system/AudioRouteController';
import { BackgroundSessionController } from '../system/BackgroundSessionController';
import { ThermalMonitor } from '../system/ThermalMonitor';
import { PersistedUiSettings, VoiceprintStorage } from '../system/VoiceprintStorage';

const DOMAIN: number = 0x3220;
const TAG: string = 'InterpreterStore';

@ObservedV2
export class InterpreterAppStore {
  @Trace public initialized: boolean = false;
  @Trace public onboardingDone: boolean = true;
  @Trace public hasMicPermission: boolean = false;

  @Trace public isRunning: boolean = false;
  @Trace public isPaused: boolean = false;
  @Trace public isMuted: boolean = false;
  @Trace public allowSpeakerPlayback: boolean = false;
  @Trace public liveAudioLevel: number = 0;
  @Trace public sessionElapsedSec: number = 0;
  @Trace public playingSubtitleId: number | null = null;
  @Trace public transientNotice: string = '';
  @Trace public transientNoticeKind: 'info' | 'warn' | 'ok' = 'info';
  @Trace public enginesReady: boolean = false;
  @Trace public loadingEngines: boolean = false;
  @Trace public backpressureWarning: boolean = false;
  @Trace public thermalTier: ThermalTier = 'NORMAL';
  @Trace public headphoneDisconnectedNotice: boolean = false;

  @Trace public targetLang: LanguageOption = findLanguageOption('zh');
  @Trace public sensitivity: SensitivityConfig = findSensitivityConfig('STANDARD');
  @Trace public speechSpeed: SpeechSpeedConfig = findSpeechSpeedConfig('NORMAL');
  @Trace public largeSubtitleFont: boolean = false;
  @Trace public showLatencyDebug: boolean = false;

  @Trace public hasVoiceprint: boolean = false;
  @Trace public voiceprintEnabled: boolean = true;
  @Trace public multiSpeakerEnabled: boolean = true;

  @Trace public enrolling: boolean = false;
  @Trace public enrollProgress: number = 0;
  @Trace public enrollLevel: number = 0;
  @Trace public enrollStatus: string = '点击下方按钮，用正常语速朗读 5 秒';
  @Trace public enrollError: boolean = false;

  @Trace public subtitles: SubtitleRecord[] = [];
  @Trace public speakerProfiles: SessionSpeakerItem[] = [];
  @Trace public canUndoClear: boolean = false;

  @Trace public routeInfo: AudioRouteInfo = {
    builtInMicName: null,
    headphoneName: null,
    headphoneTypeLabel: null,
    isHeadphoneConnected: false,
    isBuiltInMicAvailable: false,
    isSingleStreamLocked: false,
  };

  @Trace public npuInfo: NpuRuntimeInfo = {
    arch: 'unknown',
    cpuFeatures: '-',
    hasNnrtAccelerator: false,
    nnrtDeviceSummary: '正在探测设备硬件...',
    hasCannLlmLibrary: false,
    asrBackend: '未初始化',
    speakerBackend: '未初始化',
    translatorBackend: '未初始化',
    ttsBackend: '未初始化',
  };

  @Trace public perfSummary: PipelinePerfStats = {
    sampleCount: 0,
    latest: null,
    avgQueueWaitMs: 0,
    avgAsrMs: 0,
    avgSpeakerMs: 0,
    avgTranslateMs: 0,
    avgTokensPerSec: 0,
    avgTtsFirstClauseMs: null,
    avgSubtitleTotalMs: 0,
    avgAudioTtfaMs: null,
  };

  @Trace public benchmarkRunning: boolean = false;
  @Trace public benchmarkStatusText: string = '';
  @Trace public benchmarkReport: BenchmarkReportData | null = null;
  @Trace public benchmarkError: string = '';

  @Trace public requiredModelsReady: boolean = false;
  @Trace public modelVersionTick: number = 0;
  @Trace public totalRequiredMb: number = 924;
  @Trace public completedRequiredMb: number = 0;
  @Trace public isDownloadingAny: boolean = false;

  private context: common.UIAbilityContext | null = null;
  private routeCtrl: AudioRouteController = new AudioRouteController();
  private bgCtrl: BackgroundSessionController = new BackgroundSessionController();
  private thermalMon: ThermalMonitor = new ThermalMonitor();
  private storage: VoiceprintStorage = new VoiceprintStorage();
  public modelManager: OfflineModelManager = new OfflineModelManager();

  private vadEngine: VadEngineAdapter = new VadEngineAdapter();
  private asrEngine: AsrEngineAdapter = new AsrEngineAdapter();
  private speakerEngine: SpeakerEngineAdapter = new SpeakerEngineAdapter();
  private translatorEngine: TranslatorEngineAdapter = new TranslatorEngineAdapter();
  private ttsEngine: HybridNpuTtsEngine = new HybridNpuTtsEngine();
  private pipeline: InterpretationPipeline | null = null;

  private lastClearSnapshot: SessionClearSnapshot | null = null;
  private undoTimerId: number = -1;
  private elapsedTimerId: number = -1;
  private noticeTimerId: number = -1;
  private wasHeadphoneConnected: boolean = false;

  async init(context: common.UIAbilityContext, mainWin: window.Window | null): Promise<void> {
    if (this.initialized) {
      if (mainWin !== null) {
        this.bgCtrl.setMainWindow(mainWin);
      }
      return;
    }
    this.context = context;
    this.bgCtrl.attach(context, mainWin);
    await this.storage.init(context);
    this.modelManager.init(context);

    const saved: PersistedUiSettings = this.storage.loadSettings();
    this.onboardingDone = true;
    this.largeSubtitleFont = saved.largeSubtitleFont;
    this.showLatencyDebug = saved.showLatencyDebug;
    this.speechSpeed = findSpeechSpeedConfig(saved.speechSpeedId);
    this.multiSpeakerEnabled = saved.multiSpeakerEnabled;
    this.targetLang = findLanguageOption(saved.targetLangCode);
    this.sensitivity = findSensitivityConfig(saved.sensitivityId);
    this.voiceprintEnabled = saved.voiceprintEnabled;
    this.allowSpeakerPlayback = saved.allowSpeakerPlayback;
    this.hasVoiceprint = this.storage.hasVoiceprint();

    this.pipeline = new InterpretationPipeline(
      this.routeCtrl,
      this.vadEngine,
      this.asrEngine,
      this.speakerEngine,
      this.translatorEngine,
      this.ttsEngine,
      this.targetLang,
      this.sensitivity,
      this.speechSpeed,
      {
        onSubtitlesChanged: (items: SubtitleRecord[]): void => {
          this.subtitles = items;
        },
        onSpeakersChanged: (profiles: SessionSpeakerItem[]): void => {
          this.speakerProfiles = profiles;
        },
        onPerfChanged: (summary: PipelinePerfStats): void => {
          this.perfSummary = summary;
        },
        onBackpressureChanged: (warning: boolean): void => {
          this.backpressureWarning = warning;
          if (warning) {
            this.showTransientNotice('发言密集，已自动跳过积压以保持实时', 'warn');
          }
        },
        onAudioLevelChanged: (level: number): void => {
          this.liveAudioLevel = level;
        },
        onPlayingSubtitleChanged: (itemId: number | null): void => {
          this.playingSubtitleId = itemId;
        },
      }
    );
    this.pipeline.setSelfVoiceprint(this.storage.loadVoiceprint());
    this.pipeline.setVoiceprintEnabled(this.voiceprintEnabled);
    this.pipeline.setMultiSpeakerEnabled(this.multiSpeakerEnabled);
    this.pipeline.setAllowSpeakerPlayback(this.allowSpeakerPlayback);

    this.routeCtrl.addListener((info: AudioRouteInfo) => {
      if (this.initialized) {
        if (this.wasHeadphoneConnected && !info.isHeadphoneConnected) {
          this.headphoneDisconnectedNotice = !this.allowSpeakerPlayback;
          this.showTransientNotice(
            this.allowSpeakerPlayback ? '耳机已断开，继续扬声器播报' : '耳机已断开，已切为静默字幕',
            'warn'
          );
        } else if (!this.wasHeadphoneConnected && info.isHeadphoneConnected) {
          this.headphoneDisconnectedNotice = false;
          this.showTransientNotice(`已连接 ${info.headphoneName ?? info.headphoneTypeLabel ?? '耳机'}`, 'ok');
        }
      }
      this.wasHeadphoneConnected = info.isHeadphoneConnected;
      this.routeInfo = info;
    });
    this.routeCtrl.startMonitoring();

    this.modelManager.addListener((_states: Map<string, ModelDownloadStatus>) => {
      this.syncModelProgress();
    });
    this.syncModelProgress();

    this.thermalMon.start((tier: ThermalTier) => {
      const prev: ThermalTier = this.thermalTier;
      this.thermalTier = tier;
      this.pipeline?.setThermalTier(tier);
      if (this.initialized && prev !== tier) {
        if (tier === 'HOT') {
          this.showTransientNotice('机身偏热，已自动切为仅字幕保护', 'warn');
        } else if (tier === 'WARM') {
          this.showTransientNotice('机身温热，已切换节能推理档位', 'info');
        }
      }
    });

    await this.checkMicPermission();
    this.initialized = true;
    await this.reloadEngines();
  }

  attachWindow(mainWin: window.Window): void {
    this.bgCtrl.setMainWindow(mainWin);
  }

  private syncModelProgress(): void {
    this.requiredModelsReady = this.modelManager.areRequiredModelsReady();
    this.totalRequiredMb = this.modelManager.totalRequiredMb();
    this.completedRequiredMb = this.modelManager.completedRequiredMb();
    let downloading: boolean = false;
    for (let i = 0; i < this.modelManager.catalog.length; i++) {
      const st: ModelDownloadStatus = this.modelManager.getStatus(this.modelManager.catalog[i].id);
      if (st.status === 'DOWNLOADING' || st.status === 'VERIFYING') {
        downloading = true;
        break;
      }
    }
    this.isDownloadingAny = downloading;
    this.modelVersionTick += 1;
  }

  async checkMicPermission(): Promise<boolean> {
    try {
      const atManager: abilityAccessCtrl.AtManager = abilityAccessCtrl.createAtManager();
      const info: bundleManager.BundleInfo = await bundleManager.getBundleInfoForSelf(
        bundleManager.BundleFlag.GET_BUNDLE_INFO_WITH_APPLICATION
      );
      const tokenId: number = info.appInfo.accessTokenId;
      const grant: abilityAccessCtrl.GrantStatus = atManager.checkAccessTokenSync(
        tokenId,
        'ohos.permission.MICROPHONE'
      );
      this.hasMicPermission = grant === abilityAccessCtrl.GrantStatus.PERMISSION_GRANTED;
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'checkMicPermission error: %{public}s', JSON.stringify(err));
      this.hasMicPermission = false;
    }
    return this.hasMicPermission;
  }

  async requestMicPermission(): Promise<boolean> {
    if (this.context === null) {
      return false;
    }
    try {
      const atManager: abilityAccessCtrl.AtManager = abilityAccessCtrl.createAtManager();
      const perms: Permissions[] = ['ohos.permission.MICROPHONE'];
      const result = await atManager.requestPermissionsFromUser(this.context, perms);
      const granted: boolean = result.authResults.length > 0 && result.authResults[0] === 0;
      this.hasMicPermission = granted;
      return granted;
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'requestMicPermission failed: %{public}s', JSON.stringify(err));
      return false;
    }
  }

  async reloadEngines(): Promise<void> {
    if (this.loadingEngines) {
      return;
    }
    this.loadingEngines = true;
    try {
      this.modelManager.refreshStates();
      this.vadEngine.init(this.modelManager);
      await this.asrEngine.init(this.modelManager);
      await this.speakerEngine.init(this.modelManager);
      await this.translatorEngine.init(this.modelManager);
      await this.ttsEngine.initialize(this.modelManager);
      this.enginesReady = this.translatorEngine.isRealModelLoaded() || this.asrEngine.isRealModelLoaded();
      this.refreshNpuProbe();
    } finally {
      this.loadingEngines = false;
    }
  }

  refreshNpuProbe(): void {
    this.npuInfo = NpuHardwareInspector.probe(
      this.asrEngine.getBackendLabel(),
      this.speakerEngine.getBackendLabel(),
      this.translatorEngine.getBackendLabel(),
      this.ttsEngine.getBackendLabel()
    );
  }

  async completeOnboarding(): Promise<void> {
    this.onboardingDone = true;
    await this.storage.saveBool('onboardingDone', true);
  }

  async startInterpreting(): Promise<boolean> {
    if (this.isRunning || this.pipeline === null) {
      return true;
    }
    if (!this.hasMicPermission) {
      const granted: boolean = await this.requestMicPermission();
      if (!granted) {
        return false;
      }
    }
    this.routeCtrl.refreshDevices();
    this.bgCtrl.triggerHaptic(25);
    const ok: boolean = await this.pipeline.start();
    if (ok) {
      this.isRunning = true;
      this.isPaused = false;
      this.sessionElapsedSec = 0;
      this.startElapsedTimer();
      const modeText: string = this.routeInfo.isHeadphoneConnected
        ? `目标语：${this.targetLang.displayName} · 耳机播报`
        : (this.allowSpeakerPlayback
          ? `目标语：${this.targetLang.displayName} · 扬声器播报`
          : `目标语：${this.targetLang.displayName} · 字幕模式`);
      await this.bgCtrl.startSession(
        {
          onPlayRequested: (): void => {
            this.togglePause(false);
          },
          onPauseRequested: (): void => {
            this.togglePause(true);
          },
        },
        modeText
      );
    }
    return ok;
  }

  async stopInterpreting(): Promise<void> {
    if (!this.isRunning || this.pipeline === null) {
      return;
    }
    this.bgCtrl.triggerHaptic(45);
    this.stopElapsedTimer();
    await this.pipeline.stop();
    await this.bgCtrl.stopSession();
    this.isRunning = false;
    this.isPaused = false;
    this.liveAudioLevel = 0;
    this.headphoneDisconnectedNotice = false;
  }

  showTransientNotice(text: string, kind: 'info' | 'warn' | 'ok' = 'info', durationMs: number = 2400): void {
    this.transientNotice = text;
    this.transientNoticeKind = kind;
    if (this.noticeTimerId >= 0) {
      clearTimeout(this.noticeTimerId);
    }
    this.noticeTimerId = setTimeout(() => {
      this.transientNotice = '';
      this.noticeTimerId = -1;
    }, durationMs);
  }

  async setAllowSpeakerPlayback(enabled: boolean): Promise<void> {
    this.allowSpeakerPlayback = enabled;
    this.pipeline?.setAllowSpeakerPlayback(enabled);
    await this.storage.saveBool('allowSpeakerPlayback', enabled);
    this.bgCtrl.triggerHaptic(18);
  }

  async toggleSpeakerPlayback(): Promise<void> {
    const next: boolean = !this.allowSpeakerPlayback;
    await this.setAllowSpeakerPlayback(next);
    this.showTransientNotice(next ? '已开启扬声器外放播报' : '已切换为静默字幕模式', 'info');
  }

  private startElapsedTimer(): void {
    this.stopElapsedTimer();
    this.elapsedTimerId = setInterval(() => {
      if (this.isRunning && !this.isPaused) {
        this.sessionElapsedSec += 1;
      }
    }, 1000);
  }

  private stopElapsedTimer(): void {
    if (this.elapsedTimerId >= 0) {
      clearInterval(this.elapsedTimerId);
      this.elapsedTimerId = -1;
    }
  }

  togglePause(forceState?: boolean): void {
    const next: boolean = forceState !== undefined ? forceState : !this.isPaused;
    this.isPaused = next;
    this.pipeline?.setPaused(next);
    this.bgCtrl.updatePlaybackState(!next, next ? '已暂停收音' : `实时听译 · ${this.targetLang.displayName}`);
  }

  toggleMute(): void {
    this.isMuted = !this.isMuted;
    this.pipeline?.setMuted(this.isMuted);
    this.bgCtrl.triggerHaptic(18);
  }

  async selectTargetLang(code: TargetLangCode): Promise<void> {
    this.targetLang = findLanguageOption(code);
    this.pipeline?.setTargetLang(this.targetLang);
    await this.storage.saveString('targetLangCode', code);
  }

  async selectSensitivity(id: 'LOOSE' | 'STANDARD' | 'STRICT'): Promise<void> {
    this.sensitivity = findSensitivityConfig(id);
    this.pipeline?.setSensitivity(this.sensitivity);
    await this.storage.saveString('sensitivityId', id);
  }

  async selectSpeechSpeed(id: 'SLOW' | 'NORMAL' | 'FAST'): Promise<void> {
    this.speechSpeed = findSpeechSpeedConfig(id);
    this.pipeline?.setSpeechSpeed(this.speechSpeed);
    await this.storage.saveString('speechSpeedId', id);
  }

  async setLargeSubtitleFont(enabled: boolean): Promise<void> {
    this.largeSubtitleFont = enabled;
    await this.storage.saveBool('largeSubtitleFont', enabled);
  }

  async setShowLatencyDebug(enabled: boolean): Promise<void> {
    this.showLatencyDebug = enabled;
    await this.storage.saveBool('showLatencyDebug', enabled);
  }

  async setVoiceprintEnabled(enabled: boolean): Promise<void> {
    this.voiceprintEnabled = enabled;
    this.pipeline?.setVoiceprintEnabled(enabled);
    await this.storage.saveBool('voiceprintEnabled', enabled);
  }

  async setMultiSpeakerEnabled(enabled: boolean): Promise<void> {
    this.multiSpeakerEnabled = enabled;
    this.pipeline?.setMultiSpeakerEnabled(enabled);
    await this.storage.saveBool('multiSpeakerEnabled', enabled);
  }

  async enrollSelfVoiceprint(): Promise<boolean> {
    if (this.enrolling) {
      return false;
    }
    if (!this.hasMicPermission) {
      const ok: boolean = await this.requestMicPermission();
      if (!ok) {
        this.enrollError = true;
        this.enrollStatus = '请先授予麦克风权限再录入声纹';
        return false;
      }
    }
    if (this.isRunning) {
      await this.stopInterpreting();
    }
    this.enrolling = true;
    this.enrollError = false;
    this.enrollProgress = 0;
    this.enrollLevel = 0;
    this.enrollStatus = '正在采集 5 秒自然朗读，请保持正常音量...';

    try {
      const clip: Float32Array = await this.routeCtrl.recordClip(5000, (prog: number, rms: number) => {
        this.enrollProgress = prog;
        this.enrollLevel = Math.min(1.0, rms * 10.0);
      });
      if (clip.length < 16000) {
        this.enrollError = true;
        this.enrollStatus = '录音过短或麦克风不可用，请重试';
        return false;
      }
      let sumSq: number = 0;
      for (let i = 0; i < clip.length; i++) {
        sumSq += clip[i] * clip[i];
      }
      const rms: number = Math.sqrt(sumSq / clip.length);
      if (rms < 0.005) {
        this.enrollError = true;
        this.enrollStatus = '环境过安静未检测到人声（模拟测试可点击下方快速注入）';
        return false;
      }

      const emb: Float32Array | null = await this.speakerEngine.extractEmbedding(clip, 16000);
      if (emb === null || emb.length === 0) {
        this.enrollError = true;
        this.enrollStatus = '声纹提取失败，请检查模型文件';
        return false;
      }
      this.storage.saveVoiceprint(emb);
      this.pipeline?.setSelfVoiceprint(emb);
      this.hasVoiceprint = true;
      this.enrollProgress = 1.0;
      this.enrollStatus = '本人声纹已注册（全程仅存本机沙箱，原始录音已销毁）';
      this.bgCtrl.triggerHaptic(35);
      return true;
    } finally {
      this.enrolling = false;
    }
  }

  deleteSelfVoiceprint(): void {
    this.storage.deleteVoiceprint();
    this.pipeline?.setSelfVoiceprint(null);
    this.hasVoiceprint = false;
    this.enrollStatus = '已清除本人声纹，当前自动降级为语种（LID）过滤';
  }

  clearSubtitlesWithUndo(): void {
    if (this.pipeline === null || this.subtitles.length === 0) {
      return;
    }
    this.lastClearSnapshot = this.pipeline.clearSubtitles();
    this.canUndoClear = true;
    if (this.undoTimerId >= 0) {
      clearTimeout(this.undoTimerId);
    }
    this.undoTimerId = setTimeout(() => {
      this.canUndoClear = false;
      this.lastClearSnapshot = null;
      this.undoTimerId = -1;
    }, 3500);
  }

  undoClearSubtitles(): void {
    if (this.pipeline !== null && this.lastClearSnapshot !== null) {
      this.pipeline.restoreClearedSession(this.lastClearSnapshot);
    }
    if (this.undoTimerId >= 0) {
      clearTimeout(this.undoTimerId);
      this.undoTimerId = -1;
    }
    this.canUndoClear = false;
    this.lastClearSnapshot = null;
  }

  renameSpeaker(speakerId: string, newName: string): void {
    this.pipeline?.renameSpeaker(speakerId, newName);
  }

  mergeSpeakers(fromId: string, intoId: string): void {
    this.pipeline?.mergeSpeakers(fromId, intoId);
  }

  async replaySubtitle(record: SubtitleRecord): Promise<boolean> {
    if (this.pipeline === null || record.translatedText === null) {
      return false;
    }
    return this.pipeline.replayText(record.translatedText, this.targetLang, record.id);
  }

  injectPreviewDialogue(): void {
    this.pipeline?.injectPreviewMultiSpeakerDialogue();
  }

  async downloadAllRequired(): Promise<void> {
    await this.modelManager.downloadAllRequired();
    await this.reloadEngines();
  }

  async downloadSingleModel(spec: OfflineModelCatalogItem): Promise<void> {
    const ok: boolean = await this.modelManager.downloadModel(spec);
    if (ok) {
      await this.reloadEngines();
    }
  }

  deleteSingleModel(spec: OfflineModelCatalogItem): void {
    this.modelManager.deleteModel(spec);
    this.reloadEngines();
  }

  async runOfflineBenchmark(): Promise<void> {
    if (this.benchmarkRunning || this.pipeline === null) {
      return;
    }
    this.benchmarkRunning = true;
    this.benchmarkError = '';
    this.benchmarkStatusText = '正在执行全链路离线测速（ASR + CAM++ + Hy-MT3 + TTS）...';
    try {
      const report: BenchmarkReportData = await this.pipeline.runOfflineBenchmark(this.targetLang);
      this.benchmarkReport = report;
      this.benchmarkStatusText = '测速完成';
      this.refreshNpuProbe();
    } catch (err) {
      this.benchmarkError = err instanceof Error ? err.message : JSON.stringify(err);
      this.benchmarkStatusText = '测速异常';
    } finally {
      this.benchmarkRunning = false;
    }
  }

  triggerHaptic(durationMs: number = 30): void {
    this.bgCtrl.triggerHaptic(durationMs);
  }

  dispose(): void {
    this.routeCtrl.stopMonitoring();
    this.thermalMon.stop();
    this.asrEngine.release();
    this.speakerEngine.release();
    this.translatorEngine.release();
    this.ttsEngine.release();
  }
}

export const interpreterStore: InterpreterAppStore = new InterpreterAppStore();
