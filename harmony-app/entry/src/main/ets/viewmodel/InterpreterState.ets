import { abilityAccessCtrl, AbilityConstant, bundleManager, common, Permissions, Want } from '@kit.AbilityKit';
import { util } from '@kit.ArkTS';
import { window } from '@kit.ArkUI';
import { pasteboard } from '@kit.BasicServicesKit';
import { fileIo, picker } from '@kit.CoreFileKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { vibrator } from '@kit.SensorServiceKit';
import { CHECK_VOICE_PACKAGE, SubtitleReplay } from './SubtitleReplay';
import { NativeManualPlaybackRequest, NativeCoreEngineStatus, NativeEnrollResult } from 'offline-interpreter-engine';
import { CoreSessionEventCallbacks, NativeCoreSessionBridge, toEngineStatusSummary } from '../ai/NativeCoreSessionBridge';
import { isReplayFile, ReplayRunner, ReplaySuiteSummary } from '../ai/orchestration/ReplayRunner';
import { OfflineModelManager } from '../download/OfflineModelManager';
import {
  AudioRouteInfo, EngineStatusSummary, supportsOfflineSpeech, findLanguageOption, findSensitivityConfig, findSpeechSpeedConfig,
  findTtsVoice, findVadSegmentationConfig, InterpretationSessionMeta, LanguageOption, ModelDownloadStatus,
  normalizeSourceLangLock, OfflineModelCatalogItem, SensitivityConfig, SessionExportFormat, SessionSpeakerItem,
  SourceLangLockCode, SpeechSpeedConfig, StoredSessionPayload, StoredSubtitleItem, StoredSubtitleSentenceItem,
  SubtitleRecord, SubtitleSentenceItem, TargetLangCode, ThermalTier, TtsVoiceOption, VadSegmentationConfig,
  VadSegmentationPresetId,
} from '../model/InterpreterModels';
import { sessionMatch } from '../model/SessionLibrary';
import { BackgroundSessionController } from '../system/BackgroundSessionController';
import { buildExportFilename, deriveSmartSessionTitle, formatSessionExport, SessionChange, SessionStorage } from '../system/SessionStorage';
import { ThermalMonitor } from '../system/ThermalMonitor';
import BuildProfile from 'BuildProfile';
import { PersistedUiSettings, VoiceprintStorage } from '../system/VoiceprintStorage';

const DOMAIN: number = 0x3220;
const TAG: string = 'InterpreterStore';

@ObservedV2
export class InterpreterAppStore {
  @Trace public initialized: boolean = false;
  @Trace public hasMicPermission: boolean = false;
  @Trace public isRunning: boolean = false;
  @Trace public isPaused: boolean = false;
  @Trace public captureStopPending: boolean = false;
  @Trace public preferHuggingFace: boolean = false;
  @Trace public isMuted: boolean = false;
  @Trace public liveAudioLevel: number = 0;
  @Trace public sessionElapsedSec: number = 0;
  readonly playback: SubtitleReplay = new SubtitleReplay();
  @Trace public transientNotice: string = '';
  @Trace public transientNoticeKind: 'info' | 'warn' | 'ok' = 'info';
  @Trace public playbackModelNoticeVisible: boolean = false;
  @Trace public modelRepairActionVisible: boolean = false;
  @Trace public interpretationModelsInstalled: boolean = false;
  @Trace public vadReady: boolean = false;
  @Trace public activeCoreConfig: string = '';
  @Trace public enginesReady: boolean = false;
  @Trace public enginesSleepingForIdle: boolean = false;
  @Trace public loadingEngines: boolean = false;
  @Trace public backpressureWarning: boolean = false;
  @Trace public thermalTier: ThermalTier = 'NORMAL';
  @Trace public targetLang: LanguageOption = findLanguageOption('zh');
  @Trace public lockedSourceLang: SourceLangLockCode = 'auto';
  @Trace public asrHotwords: string = '';
  @Trace public vadSegmentation: VadSegmentationConfig = findVadSegmentationConfig('BALANCED');
  @Trace public sensitivity: SensitivityConfig = findSensitivityConfig('STANDARD');
  @Trace public speechSpeed: SpeechSpeedConfig = findSpeechSpeedConfig('NORMAL');
  @Trace public ttsVoice: TtsVoiceOption = findTtsVoice('zf_001');
  @Trace public showOriginal: boolean = true;
  @Trace public largeSubtitleFont: boolean = false;
  @Trace public showLatencyDebug: boolean = false;
  @Trace public isReplayingBenchmark: boolean = false;
  @Trace public replayStatusText: string = '';
  @Trace public hasVoiceprint: boolean = false;
  @Trace public voiceprintEnabled: boolean = true;
  @Trace public multiSpeakerEnabled: boolean = true;
  @Trace public enrolling: boolean = false;
  @Trace public enrollProgress: number = 0;
  @Trace public enrollLevel: number = 0;
  @Trace public enrollStatus: string = '点击下方按钮，按提示朗读 7 秒';
  @Trace public enrollError: boolean = false;
  @Trace public subtitles: SubtitleRecord[] = [];
  @Trace public speakerProfiles: SessionSpeakerItem[] = [];
  @Trace public sessions: InterpretationSessionMeta[] = [];
  @Trace public currentSessionId: string = '';
  @Trace public currentSessionTitle: string = '';
  @Trace public canUndoClear: boolean = false;
  @Trace public routeInfo: AudioRouteInfo = { builtInMicName: null, isBuiltInMicAvailable: false, isMicLocked: false };
  @Trace public engineStatus: EngineStatusSummary = {
    segmenterBackend: '未初始化', asrBackend: '未初始化', speakerBackend: '未初始化', translatorBackend: '未初始化', ttsBackend: '未初始化',
  };
  @Trace public requiredModelsReady: boolean = false;
  @Trace public totalRequiredMb: number = 2422;
  @Trace public completedRequiredMb: number = 0;
  @Trace public isDownloadingAny: boolean = false;
  @Trace public modelVersionTick: number = 0;

  public readonly modelManager: OfflineModelManager = new OfflineModelManager();
  private readonly storage: VoiceprintStorage;
  @Trace public voiceprintDeletePending: boolean = false;
  private readonly sessionStorage: SessionStorage;
  private readonly bgCtrl: BackgroundSessionController;
  private readonly thermalMon: ThermalMonitor = new ThermalMonitor();
  private readonly core: NativeCoreSessionBridge;

  private context: common.UIAbilityContext | null = null;
  private appFilesDir: string = '';
  private pendingAutoReplayFilter: string = '';
  private pendingAutoReplayTargetLang: string = '';
  private pendingReplayVad: VadSegmentationPresetId | null = null;
  private activeReplayVad: VadSegmentationPresetId | null = null;
  private pendingAutoReplayEnableTts: boolean = false;
  private pendingAutoPreviewVoiceId: string = '';
  private undoTimerId: number = -1;
  private elapsedTimerId: number = -1;
  private elapsedBaseSec: number = 0;
  private elapsedAnchorMs: number = 0;
  private noticeTimerId: number = -1;
  private persistTimerId: number = -1;
  private currentSessionCreatedAtMs: number = Date.now();
  private hasCustomSessionTitle: boolean = false;
  private suppressPersist: boolean = false;
  private skipSubtitlesPersistCount: number = 0;
  private skipSpeakersPersistCount: number = 0;
  private uiPreviewSuppressed: boolean = false;
  private persistGeneration: number = 0;
  // Opening a saved conversation must not update its timestamp or list order.
  private unmodifiedReviewId: string = '';
  private playbackNoticeTimer: number = -1;
  private playbackNoticeGeneration: number = 0;
  private lastPlaybackFeedback: number = 0;
  private lifecycle: Promise<void> = Promise.resolve();
  private controlEpoch: number = 0;
  private abilityEpoch: number = 0;
  private modelListenerInstalled: boolean = false;
  private startPending: Promise<boolean> | null = null;
  private startPendingEpoch: number = -1;
  private captureStarting: boolean = false;
  private coreFlight: Promise<void> | null = null;
  private ttsFlight: Promise<void> | null = null;
  private unloadFlight: Promise<void> | null = null;
  private bgUnloadTimerId: number = -1;
  private idleUnloadTimerId: number = -1;
  private ttsIdleTimerId: number = -1;
  private coreReloadDeferred: boolean = false;
  private deleting: Set<string> = new Set<string>();

  constructor(sessionStorage: SessionStorage = new SessionStorage(),
    createCore: (events: CoreSessionEventCallbacks) => NativeCoreSessionBridge =
      (events: CoreSessionEventCallbacks): NativeCoreSessionBridge => new NativeCoreSessionBridge(events),
    bgCtrl: BackgroundSessionController = new BackgroundSessionController(),
    storage: VoiceprintStorage = new VoiceprintStorage()) {
    this.storage = storage;
    this.bgCtrl = bgCtrl;
    this.sessionStorage = sessionStorage;
    this.core = createCore({
      onSubtitlesChanged: (items: SubtitleRecord[], skipPersist?: boolean): void => {
        if (this.subtitles !== items) this.subtitles = items;
        if (this.skipSubtitlesPersistCount > 0) { this.skipSubtitlesPersistCount--; return; }
        if (skipPersist !== true) this.scheduleSessionPersist();
      },
      onSpeakersChanged: (profiles: SessionSpeakerItem[]): void => {
        this.speakerProfiles = profiles;
        if (this.skipSpeakersPersistCount > 0) { this.skipSpeakersPersistCount--; return; }
        this.scheduleSessionPersist();
      },
      onEngineStatusChanged: (st: NativeCoreEngineStatus): void => { this.applyEngineStatus(st); },
      onAudioLevelChanged: (level: number): void => { this.liveAudioLevel = level; },
      onPlayingSubtitleChanged: (itemId: number | null): void => { this.playback.automatic(itemId); },
      onBackpressureChanged: (warning: boolean): void => {
        this.backpressureWarning = warning;
        if (warning) this.showTransientNotice('发言密集，已自动跳过积压以保持实时', 'warn');
      },
      onNotice: (message: string): void => { if (this.transientNotice !== message) this.showTransientNotice(message, 'warn'); },
      onOutputMuted: (): void => {
        // Manual failures are reported by their typed result. The global event may arrive later.
        if (!this.playback.manual && Date.now() - this.lastPlaybackFeedback > 1000) {
          this.showTransientNotice('播报中断，请检查耳机和媒体输出', 'warn');
        }
      },
      onPlaybackModelPending: (): void => {
        if (!this.playback.manual && Date.now() - this.lastPlaybackFeedback > 1000) this.showPlaybackModelPending();
      },
    });
  }

  private clearTimer(id: number): number { if (id >= 0) clearTimeout(id); return -1; }

  private sequence<T>(task: () => Promise<T>): Promise<T> {
    const next: Promise<T> = this.lifecycle.then(task);
    this.lifecycle = next.then((): void => {}, (): void => {});
    return next;
  }

  private pushConfigToCore(): void {
    this.core.updateConfig({
      targetLangCode: this.targetLang.code, lockedSourceLang: this.lockedSourceLang, hotwordsCsv: this.asrHotwords,
      vadPresetId: this.activeReplayVad ?? this.vadSegmentation.id, sensitivityId: this.sensitivity.id, speechSpeedRate: this.speechSpeed.rate,
      allowReplayWhilePaused: true, ttsSpeakerKey: this.ttsVoice.speakerKey, muted: this.isMuted, voiceprintEnabled: this.voiceprintEnabled,
      multiSpeakerEnabled: this.multiSpeakerEnabled, thermalTier: this.thermalTier, uiPreviewSuppressed: this.uiPreviewSuppressed,
    });
  }

  private applyEngineStatus(st: NativeCoreEngineStatus): void {
    this.engineStatus = toEngineStatusSummary(st);
    this.vadReady = st.vadReady;
    this.enginesReady = st.asrReady && st.translatorReady;
  }

  private clearPlaybackNotice(): void {
    this.playbackNoticeGeneration++;
    this.playbackNoticeTimer = this.clearTimer(this.playbackNoticeTimer);
    this.playbackModelNoticeVisible = false;
  }

  private showPlaybackModelPending(): void {
    if (this.playbackModelNoticeVisible) return;
    this.playbackModelNoticeVisible = true;
    const gen: number = ++this.playbackNoticeGeneration;
    this.playbackNoticeTimer = setTimeout((): void => {
      if (gen !== this.playbackNoticeGeneration) return;
      this.playbackModelNoticeVisible = false; this.playbackNoticeTimer = -1;
    }, 2400);
  }

  init(context: common.UIAbilityContext, mainWin: window.Window | null): Promise<void> {
    const epoch: number = this.abilityEpoch;
    return this.sequence<void>((): Promise<void> => this.initOwned(context, mainWin, epoch));
  }

  private async initOwned(context: common.UIAbilityContext, mainWin: window.Window | null, epoch: number): Promise<void> {
    if (epoch !== this.abilityEpoch) return;
    if (this.initialized) { if (mainWin !== null) this.bgCtrl.setMainWindow(mainWin); return; }
    if (this.captureStopPending && !(await this.stopOwned(false))) return;
    this.context = context; this.appFilesDir = context.filesDir;
    this.bgCtrl.attach(context, mainWin);
    await this.storage.init(context);
    if (epoch !== this.abilityEpoch) return;
    this.sessionStorage.init(context);
    this.sessions = this.sessionStorage.listSessions();

    const saved: PersistedUiSettings = this.storage.loadSettings();
    this.preferHuggingFace = saved.preferHuggingFace;
    this.isMuted = saved.muted;
    this.showOriginal = saved.showOriginal;
    this.largeSubtitleFont = saved.largeSubtitleFont; this.showLatencyDebug = saved.showLatencyDebug;
    this.speechSpeed = findSpeechSpeedConfig(saved.speechSpeedId); this.ttsVoice = findTtsVoice(saved.ttsVoiceId);
    this.multiSpeakerEnabled = saved.multiSpeakerEnabled; this.targetLang = findLanguageOption(saved.targetLangCode);
    this.lockedSourceLang = normalizeSourceLangLock(saved.lockedSourceLang); this.asrHotwords = saved.asrHotwords;
    this.vadSegmentation = findVadSegmentationConfig(saved.vadSegmentationId); this.sensitivity = findSensitivityConfig(saved.sensitivityId);
    this.voiceprintEnabled = saved.voiceprintEnabled;

    this.core.ensureCreated();
    this.pushConfigToCore();
    const deletion = this.storage.deletionState();
    if (deletion === 'pending') {
      this.deleteSelfVoiceprint();
    } else if (deletion === 'unknown' || this.voiceprintDeletePending) {
      this.hasVoiceprint = false;
      this.core.setSelfVoiceprints([]);
      this.enrollError = true;
      this.voiceprintDeletePending = true;
      this.enrollStatus = '无法确认声纹状态，已暂停使用。请重启应用或确认删除。';
    } else {
      this.hasVoiceprint = this.storage.hasVoiceprint();
      this.core.setSelfVoiceprints(this.storage.loadVoiceprints());
    }
    this.routeInfo = this.core.queryRouteInfo();
    this.startFreshSessionMeta();

    if (!this.modelListenerInstalled) {
      this.modelListenerInstalled = true;
      this.modelManager.addListener((_s: Map<string, ModelDownloadStatus>): void => { this.syncModelProgress(); });
    }
    await this.modelManager.init(context);
    if (epoch !== this.abilityEpoch) return;
    this.syncModelProgress();

    this.thermalMon.start((tier: ThermalTier): void => {
      const prev: ThermalTier = this.thermalTier;
      this.thermalTier = tier;
      this.core.setThermalTier(tier);
      if (this.initialized && prev !== tier && tier === 'HOT') this.showTransientNotice('机身偏热，已自动切为仅字幕保护', 'warn');
    });

    await this.checkMicPermission();
    if (epoch !== this.abilityEpoch) return;
    this.initialized = true;
    void this.reloadEngines().then((): void => {
      if (epoch !== this.abilityEpoch) return;
      if (this.pendingAutoReplayFilter.length > 0) {
        const f: string = this.pendingAutoReplayFilter; const t: string = this.pendingAutoReplayTargetLang; const tts: boolean = this.pendingAutoReplayEnableTts;
        this.pendingAutoReplayFilter = ''; this.pendingAutoReplayTargetLang = ''; this.pendingAutoReplayEnableTts = false;
        const preset = this.pendingReplayVad;
        this.pendingReplayVad = null;
        void this.runOfflineReplayBenchmark(f, t, tts, preset);
      } else if (this.pendingAutoPreviewVoiceId.length > 0) {
        const vid: string = this.pendingAutoPreviewVoiceId; this.pendingAutoPreviewVoiceId = '';
        void this.runLaunchPreviewVoice(vid);
      }
    });
  }

  handleLaunchWant(want: Want): void {
    if (!BuildProfile.DEBUG) return;
    const params: Record<string, Object> | undefined = want.parameters;
    if (params === undefined) return;
    const rawVoice: Object | undefined = params['previewVoice'];
    if (typeof rawVoice === 'string' && rawVoice.trim().length > 0) {
      const vid: string = rawVoice.trim();
      if (this.initialized) void this.runLaunchPreviewVoice(vid); else this.pendingAutoPreviewVoiceId = vid;
      return;
    }
    const rawFilter: Object | undefined = params['replayFile'];
    if (typeof rawFilter !== 'string' || rawFilter.trim().length === 0) return;
    const filter: string = rawFilter.trim();
    const rawPreset: Object | undefined = params['replayVadPreset'];
    let preset: VadSegmentationPresetId | null = null;
    if (rawPreset !== undefined) {
      if (!isReplayFile(filter) || (rawPreset !== 'FAST' && rawPreset !== 'BALANCED' && rawPreset !== 'LONG')) return;
      preset = rawPreset as VadSegmentationPresetId;
    }
    const rawTarget: Object | undefined = params['replayTargetLang'];
    const target: string = typeof rawTarget === 'string' ? rawTarget.trim() : '';
    const rawTts: Object | undefined = params['replayEnableTts'];
    const enableTts: boolean = rawTts === true || (typeof rawTts === 'string' && rawTts.trim().toLowerCase() === 'true');
    if (this.isReplayingBenchmark) return;
    if (this.initialized) {
      void this.runOfflineReplayBenchmark(filter, target, enableTts, preset);
    } else {
      this.pendingReplayVad = preset;
      this.pendingAutoReplayFilter = filter; this.pendingAutoReplayTargetLang = target; this.pendingAutoReplayEnableTts = enableTts;
    }
  }

  attachWindow(mainWin: window.Window): void { this.bgCtrl.setMainWindow(mainWin); }
  refreshRouteInfo(): void { this.routeInfo = this.core.queryRouteInfo(); }

  private syncModelProgress(): void {
    this.interpretationModelsInstalled = this.modelManager.isKindReady('QWEN3_ASR_0_6B') && this.modelManager.isKindReady('HY_MT3_TRANSLATOR');
    this.requiredModelsReady = this.modelManager.areRequiredModelsReady();
    this.totalRequiredMb = this.modelManager.totalRequiredMb();
    this.completedRequiredMb = this.modelManager.completedRequiredMb();
    this.isDownloadingAny = this.modelManager.catalog.some((c: OfflineModelCatalogItem): boolean => {
      const s: string = this.modelManager.getStatus(c.id).status; return s === 'DOWNLOADING' || s === 'VERIFYING';
    });
    this.modelVersionTick += 1;
  }

  async checkMicPermission(): Promise<boolean> {
    try {
      const info: bundleManager.BundleInfo = await bundleManager.getBundleInfoForSelf(bundleManager.BundleFlag.GET_BUNDLE_INFO_WITH_APPLICATION);
      this.hasMicPermission = abilityAccessCtrl.createAtManager().checkAccessTokenSync(info.appInfo.accessTokenId, 'ohos.permission.MICROPHONE') === abilityAccessCtrl.GrantStatus.PERMISSION_GRANTED;
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'checkMicPermission error: %{public}s', JSON.stringify(err));
      this.hasMicPermission = false;
    }
    return this.hasMicPermission;
  }

  async requestMicPermission(): Promise<boolean> {
    if (this.context === null) return false;
    try {
      const perms: Permissions[] = ['ohos.permission.MICROPHONE'];
      const res = await abilityAccessCtrl.createAtManager().requestPermissionsFromUser(this.context, perms);
      this.hasMicPermission = res.authResults.length > 0 && res.authResults[0] === 0;
      return this.hasMicPermission;
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'requestMicPermission failed: %{public}s', JSON.stringify(err));
      return false;
    }
  }

  private logEngineStatus(): void {
    hilog.info(DOMAIN, TAG, 'Engines: seg=%{public}s | asr=%{public}s | spk=%{public}s | mt=%{public}s | tts=%{public}s',
      this.engineStatus.segmenterBackend, this.engineStatus.asrBackend, this.engineStatus.speakerBackend, this.engineStatus.translatorBackend, this.engineStatus.ttsBackend);
  }

  private prepareTts(): void {
    if (this.ttsFlight !== null || this.core.getEngineStatus().ttsReady === this.modelManager.isKindReady('QWEN3_TTS_0_6B')) return;
    this.ttsFlight = this.core.initTts(this.modelManager).then((st: NativeCoreEngineStatus): void => {
      this.applyEngineStatus(st);
      if (st.ttsReady) this.clearPlaybackNotice();
    }).catch((): void => { hilog.warn(DOMAIN, TAG, 'Optional TTS initialization failed'); })
      .finally((): void => { this.logEngineStatus(); this.ttsFlight = null; });
  }

  private cancelIdleUnloadTimers(): void { this.bgUnloadTimerId = this.clearTimer(this.bgUnloadTimerId); this.idleUnloadTimerId = this.clearTimer(this.idleUnloadTimerId); }
  private cancelTtsIdleTimer(): void { this.ttsIdleTimerId = this.clearTimer(this.ttsIdleTimerId); }

  private scheduleTtsIdleRelease(delayMs: number = 45000): void {
    this.cancelTtsIdleTimer();
    this.ttsIdleTimerId = setTimeout((): void => {
      this.ttsIdleTimerId = -1;
      if (this.initialized && !this.isRunning && this.playback.recordId === null && !this.playback.manual) this.core.handleMemoryPressure(false);
    }, delayMs);
  }

  private scheduleForegroundIdleUnload(delayMs: number = 90000): void {
    this.idleUnloadTimerId = this.clearTimer(this.idleUnloadTimerId);
    this.idleUnloadTimerId = setTimeout((): void => { this.idleUnloadTimerId = -1; void this.unloadIdleEngines('foreground_idle'); }, delayMs);
  }

  private scheduleBackgroundIdleUnload(): void {
    this.bgUnloadTimerId = this.clearTimer(this.bgUnloadTimerId);
    this.bgUnloadTimerId = setTimeout((): void => { this.bgUnloadTimerId = -1; void this.unloadIdleEngines('background_grace'); }, 10000);
  }

  private async unloadIdleEngines(reason: string): Promise<void> {
    if (!this.initialized || this.isRunning || this.captureStarting || this.captureStopPending ||
      this.enrolling || this.isReplayingBenchmark || this.playback.recordId !== null || this.playback.manual ||
      this.coreFlight !== null || this.unloadFlight !== null || !this.enginesReady) return;
    const unload: Promise<void> = this.core.unloadModelsIfIdle().then((unloaded: boolean): void => {
      if (unloaded && !this.isRunning && this.coreFlight === null) {
        this.enginesReady = false; this.enginesSleepingForIdle = true;
        hilog.info(DOMAIN, TAG, 'Unloaded idle models (reason=%{public}s) to reclaim RAM', reason);
      }
    }).catch((err: Object): void => { hilog.warn(DOMAIN, TAG, 'unloadIdleEngines warning: %{public}s', JSON.stringify(err)); })
      .finally((): void => { this.unloadFlight = null; });
    this.unloadFlight = unload;
    await unload;
  }

  async reloadEngines(): Promise<void> {
    if (!this.initialized) return;
    this.cancelIdleUnloadTimers();
    if (this.unloadFlight !== null) {
      const pending: Promise<void> = this.unloadFlight;
      await pending;
    }
    this.modelManager.refreshStates();
    this.prepareTts();
    if (this.coreFlight !== null) return this.coreFlight;
    if (this.isRunning || this.captureStopPending || this.captureStarting || this.enrolling) { this.coreReloadDeferred = true; return; }
    this.coreReloadDeferred = false; this.enginesSleepingForIdle = false; this.loadingEngines = true; this.enginesReady = false;
    this.coreFlight = this.prepareCoreEngines().finally((): void => {
      this.loadingEngines = false; this.coreFlight = null;
      if (this.initialized && !this.isRunning && !this.enrolling && !this.isReplayingBenchmark) this.scheduleForegroundIdleUnload(90000);
    });
    return this.coreFlight;
  }

  private async prepareCoreEngines(): Promise<void> {
    try { await this.core.waitIdle(); this.applyEngineStatus(await this.core.initCore(this.modelManager)); this.activeCoreConfig = this.core.getActiveConfig(); }
    catch (err) { this.enginesReady = false; hilog.warn(DOMAIN, TAG, 'Engine init failed: %{public}s', JSON.stringify(err)); }
    finally { this.logEngineStatus(); this.routeInfo = this.core.queryRouteInfo(); }
  }

  showTransientNotice(message: string, kind: 'info' | 'warn' | 'ok' = 'info', durationMs: number = 2600): void {
    this.modelRepairActionVisible = false; this.transientNotice = message; this.transientNoticeKind = kind;
    this.noticeTimerId = this.clearTimer(this.noticeTimerId);
    this.noticeTimerId = setTimeout((): void => { this.transientNotice = ''; this.modelRepairActionVisible = false; this.noticeTimerId = -1; }, durationMs);
  }

  startInterpreting(resumeId: string): Promise<boolean> {
    if (this.isReplayingBenchmark) return Promise.resolve<boolean>(false);
    if (this.enrolling) { this.showTransientNotice('请先完成声纹录入', 'warn'); return Promise.resolve<boolean>(false); }
    const intent: number = this.controlEpoch;
    if (this.startPending !== null && this.startPendingEpoch === intent) return this.startPending;
    const pending: Promise<boolean> = this.sequence<boolean>((): Promise<boolean> => this.startOwned(intent, resumeId));
    this.startPending = pending; this.startPendingEpoch = intent;
    const clear = (): void => { if (this.startPending === pending) this.startPending = null; };
    pending.then(clear, clear);
    return pending;
  }

  private async startOwned(intent: number, resumeId: string): Promise<boolean> {
    if (intent !== this.controlEpoch || !this.initialized || this.deleting.has(this.currentSessionId)) return false;
    if (this.captureStopPending) { this.showTransientNotice('麦克风未确认停止，请点击底部按钮重试', 'warn'); return false; }
    if (this.isRunning) return true;
    if (this.enrolling) { this.showTransientNotice('请先完成声纹录入', 'warn'); return false; }
    // Keep reset and capture in the same lifecycle task. A cleared history
    // still owns its file, even after the undo window has expired.
    if (resumeId.length === 0) {
      if (!(await this.stopOwned(true)) || intent !== this.controlEpoch) return false;
      this.applyEmptySession();
    } else if (resumeId !== this.currentSessionId) {
      return false;
    }
    this.cancelIdleUnloadTimers(); this.cancelTtsIdleTimer();

    if (!this.interpretationModelsInstalled) {
      if (this.coreFlight !== null || !this.enginesReady || this.coreReloadDeferred) await this.reloadEngines();
      if (intent !== this.controlEpoch) return false;
      const st: NativeCoreEngineStatus = this.core.getEngineStatus();
      if (!this.enginesReady || !st.asrReady || !st.translatorReady) {
        const miss: string[] = [];
        if (!st.asrReady) miss.push(`听写：${st.asrBackend}`);
        if (!st.translatorReady) miss.push(`翻译：${st.translatorBackend}`);
        this.showTransientNotice(miss.length > 0 ? miss.join('；') : '听译引擎初始化失败', 'warn', 5000);
        this.modelRepairActionVisible = true;
        return false;
      }
    } else if ((!this.enginesReady || this.coreReloadDeferred) && this.coreFlight === null) {
      void this.reloadEngines();
    }
    if (intent !== this.controlEpoch) return false;

    this.captureStarting = true;
    try {
      const granted = await this.checkMicPermission();
      if (intent !== this.controlEpoch) return false;
      if (!granted && !(await this.requestMicPermission())) {
        if (intent === this.controlEpoch) this.showTransientNotice('请先授予麦克风权限', 'warn');
        return false;
      }
      if (intent !== this.controlEpoch) return false;
      const sessionId: string = this.currentSessionId;
      this.pushConfigToCore();
      const ok: boolean = await this.core.startMic(sessionId);
      if (intent !== this.controlEpoch) { await this.stopOwned(false); return false; }
      if (!ok) { this.showTransientNotice('麦克风启动失败，请检查权限', 'warn'); return false; }
      this.routeInfo = this.core.queryRouteInfo();
      this.unmodifiedReviewId = '';
      this.isRunning = true; this.isPaused = false;
      this.resumeElapsedClock();
      await this.bgCtrl.startSession({
        onPlayRequested: (): void => { if (this.controlEpoch === intent && this.currentSessionId === sessionId) void this.setPaused(false); },
        onPauseRequested: (): void => { if (this.controlEpoch === intent && this.currentSessionId === sessionId) void this.setPaused(true); },
      }, `实时同传 · 目标语 ${this.targetLang.displayName}`);
      return intent === this.controlEpoch;
    } finally { this.captureStarting = false; }
  }

  private revokeControlIntent(): void { this.controlEpoch++; this.core.cancelPendingCapture(); }
  stopInterpreting(): Promise<boolean> { this.revokeControlIntent(); return this.sequence<boolean>((): Promise<boolean> => this.stopOwned(true)); }

  private markCaptureStopPending(): void {
    this.captureStopPending = true; this.pauseElapsedClock(); this.liveAudioLevel = 0;
    this.showTransientNotice('麦克风未确认停止，请点击底部按钮重试', 'warn', 4000);
  }

  private async stopOwned(save: boolean): Promise<boolean> {
    this.stopPlayback();
    const owner: string = this.currentSessionId;
    this.cancelScheduledPersist(); this.pauseElapsedClock();
    const retrying: boolean = this.captureStopPending;
    const hadSession: boolean = this.isRunning || retrying;
    try { if (!(await this.core.stop())) { this.markCaptureStopPending(); return false; } }
    catch (err) { hilog.warn(DOMAIN, TAG, 'Mic stop not confirmed: %{public}s', JSON.stringify(err)); this.markCaptureStopPending(); return false; }
    this.captureStopPending = false; this.isRunning = false; this.isPaused = false; this.liveAudioLevel = 0;
    this.routeInfo = this.core.queryRouteInfo();
    if (hadSession) await this.bgCtrl.stopSession();
    if (retrying) this.showTransientNotice('麦克风已停止', 'info', 1400);
    this.scheduleForegroundIdleUnload(90000);
    return !save || this.persistSessionIfCurrent(owner);
  }

  togglePause(): void { if (this.isRunning) void this.setPaused(!this.isPaused); }

  setPaused(paused: boolean): Promise<void> {
    const intent: number = this.controlEpoch;
    return this.sequence<void>(async (): Promise<void> => {
      if (intent !== this.controlEpoch || !this.isRunning || this.captureStopPending || this.isPaused === paused) return;
      if (!paused && !(await this.checkMicPermission())) {
        this.showTransientNotice('请先授予麦克风权限', 'warn');
        return;
      }
      if (intent !== this.controlEpoch) return;
      let ok: boolean = false;
      try { ok = await this.core.setPaused(paused); }
      catch (err) { hilog.warn(DOMAIN, TAG, 'Capture state unresolved: %{public}s', JSON.stringify(err)); this.markCaptureStopPending(); return; }
      if (intent !== this.controlEpoch) return;
      if (!ok) { this.showTransientNotice(paused ? '麦克风暂停失败' : '无法恢复麦克风，请检查权限后重试', 'warn'); return; }
      this.isPaused = paused;
      this.routeInfo = this.core.queryRouteInfo();
      if (paused) { this.pauseElapsedClock(); this.liveAudioLevel = 0; } else this.resumeElapsedClock();
      await this.bgCtrl.setKeepScreenOn(!paused);
      if (paused) this.persistCurrentSessionNow();
      await this.bgCtrl.updatePlaybackState(!paused, paused ? '同传已暂停' : `实时同传 · 目标语 ${this.targetLang.displayName}`);
    });
  }

  toggleMute(): void {
    this.isMuted = !this.isMuted; this.pushConfigToCore();
    void this.storage.saveBool('muted', this.isMuted);
    this.showTransientNotice(this.isMuted ? '中英译文自动播报已关闭' : '中英译文自动播报已开启', 'info', 1600);
  }

  private syncElapsedSecondsNow(): void {
    if (this.elapsedAnchorMs <= 0) return;
    const next: number = this.elapsedBaseSec + Math.max(0, Math.floor((Date.now() - this.elapsedAnchorMs) / 1000));
    if (this.sessionElapsedSec !== next) this.sessionElapsedSec = next;
  }

  private resumeElapsedClock(): void {
    this.elapsedBaseSec = this.sessionElapsedSec; this.elapsedAnchorMs = Date.now();
    if (!this.uiPreviewSuppressed) this.startElapsedTimer();
  }

  private pauseElapsedClock(): void {
    this.syncElapsedSecondsNow(); this.elapsedBaseSec = this.sessionElapsedSec; this.elapsedAnchorMs = 0; this.stopElapsedTimer();
  }

  private startElapsedTimer(): void {
    this.stopElapsedTimer();
    if (!this.isRunning || this.isPaused || this.uiPreviewSuppressed) return;
    this.elapsedTimerId = setInterval((): void => {
      if (!this.isRunning || this.isPaused || this.uiPreviewSuppressed) { this.stopElapsedTimer(); return; }
      this.syncElapsedSecondsNow();
    }, 1000);
  }

  private stopElapsedTimer(): void { if (this.elapsedTimerId >= 0) { clearInterval(this.elapsedTimerId); this.elapsedTimerId = -1; } }

  async selectTargetLang(code: TargetLangCode): Promise<void> {
    if (this.targetLang.code === code) return;
    this.targetLang = findLanguageOption(code);
    this.pushConfigToCore();
    // Schedule against the owner before the preference write can yield.
    this.scheduleSessionPersist();
    await this.storage.saveString('targetLangCode', code);
  }
  async selectLockedSourceLang(code: SourceLangLockCode): Promise<void> { this.lockedSourceLang = normalizeSourceLangLock(code); this.pushConfigToCore(); await this.storage.saveString('lockedSourceLang', this.lockedSourceLang); }
  async setAsrHotwords(csv: string): Promise<void> { this.asrHotwords = csv.trim(); this.pushConfigToCore(); await this.storage.saveString('asrHotwords', this.asrHotwords); }
  async selectVadSegmentation(presetId: VadSegmentationPresetId): Promise<void> { this.vadSegmentation = findVadSegmentationConfig(presetId); this.pushConfigToCore(); await this.storage.saveString('vadSegmentationId', presetId); }
  async selectSensitivity(id: 'LOOSE' | 'STANDARD' | 'STRICT'): Promise<void> { this.sensitivity = findSensitivityConfig(id); this.pushConfigToCore(); await this.storage.saveString('sensitivityId', id); }
  async selectSpeechSpeed(id: 'SLOW' | 'NORMAL' | 'FAST'): Promise<void> { this.speechSpeed = findSpeechSpeedConfig(id); this.pushConfigToCore(); await this.storage.saveString('speechSpeedId', id); }
  async selectTtsVoice(id: string): Promise<void> { this.ttsVoice = findTtsVoice(id); this.pushConfigToCore(); await this.storage.saveString('ttsVoiceId', this.ttsVoice.id); }
  async setShowOriginal(enabled: boolean): Promise<void> {
    this.showOriginal = enabled;
    await this.storage.saveBool('showOriginal', enabled);
  }
  async setLargeSubtitleFont(enabled: boolean): Promise<void> { this.largeSubtitleFont = enabled; await this.storage.saveBool('largeSubtitleFont', enabled); }
  async setShowLatencyDebug(enabled: boolean): Promise<void> { this.showLatencyDebug = enabled; await this.storage.saveBool('showLatencyDebug', enabled); }
  async setVoiceprintEnabled(enabled: boolean): Promise<void> { this.voiceprintEnabled = enabled; this.pushConfigToCore(); await this.storage.saveBool('voiceprintEnabled', enabled); }
  async setMultiSpeakerEnabled(enabled: boolean): Promise<void> { this.multiSpeakerEnabled = enabled; this.pushConfigToCore(); await this.storage.saveBool('multiSpeakerEnabled', enabled); }

  private async runLaunchPreviewVoice(voiceId: string): Promise<void> {
    if (this.ttsFlight !== null) {
      const pending: Promise<void> = this.ttsFlight;
      await pending;
    }
    const voice: TtsVoiceOption = findTtsVoice(voiceId);
    hilog.info(DOMAIN, TAG, 'RouteInfo: mic=%{public}s avail=%{public}s locked=%{public}s | previewVoice=%{public}s',
      this.routeInfo.builtInMicName ?? 'none', String(this.routeInfo.isBuiltInMicAvailable), String(this.routeInfo.isMicLocked), voice.id);
    await this.previewVoice(voice);
  }

  stopPlayback(): void {
    if (this.playback.recordId === null && !this.playback.manual) return;
    this.playback.reset();
    this.core.cancelPlayback();
    this.clearPlaybackNotice();
  }

  stopPreview(): void {
    if (this.playback.voiceId.length > 0) this.stopPlayback();
  }

  private async manualPlayback(recordId: number | null, key: string, voiceId: string,
    start: () => NativeManualPlaybackRequest): Promise<string> {
    if (this.thermalTier === 'HOT') return '设备偏热，请稍后播放';
    if (!this.modelManager.isKindReady('QWEN3_TTS_0_6B')) return '请先安装播报语音包';
    this.cancelTtsIdleTimer();
    this.clearPlaybackNotice();
    try {
      const notice = await this.playback.run(start(), recordId, key, voiceId);
      if (notice.length > 0) this.lastPlaybackFeedback = Date.now();
      return notice;
    } catch (_err) {
      return '本次播放异常，请重试';
    } finally {
      if (!this.isRunning && !this.playback.manual) this.scheduleTtsIdleRelease(45000);
    }
  }

  async previewVoice(voice: TtsVoiceOption): Promise<string> {
    if (this.playback.voiceId === voice.id) { this.stopPreview(); return ''; }
    return this.manualPlayback(null, '', voice.id, (): NativeManualPlaybackRequest =>
      this.core.previewVoice(voice.speakerKey, voice.sampleLang, voice.sampleText));
  }

  async runOfflineReplayBenchmark(filterName: string = 'all', targetLangOverride: string = '', enableTts: boolean = false,
    preset: VadSegmentationPresetId | null = null): Promise<void> {
    if (this.isReplayingBenchmark || this.appFilesDir.length === 0 || this.enrolling ||
      this.captureStarting || this.captureStopPending || this.startPending !== null) return;
    if (preset !== null && (!BuildProfile.DEBUG || !isReplayFile(filterName) || this.isRunning)) return;
    this.isReplayingBenchmark = true;
    const prevSuppress: boolean = this.suppressPersist;
    let prepared = false;
    try {
      this.cancelIdleUnloadTimers(); this.cancelTtsIdleTimer();
      this.core.handleMemoryPressure(false);
      if (!this.enginesReady) { this.replayStatusText = '引擎尚未就绪，正在等待加载…'; await this.reloadEngines(); }
      if (this.ttsFlight !== null) {
        const pending: Promise<void> = this.ttsFlight;
        await pending;
      }
      if (!this.enginesReady) { this.replayStatusText = '离线模型未就绪，无法运行回放'; this.showTransientNotice(this.replayStatusText, 'warn'); return; }

      this.replayStatusText = '准备离线回放环境…';
      if (this.isRunning && !(await this.stopInterpreting())) return;
      prepared = true;
      const targetOpt: LanguageOption = targetLangOverride.trim().length > 0 ? findLanguageOption(targetLangOverride.trim() as TargetLangCode) : this.targetLang;
      this.suppressPersist = true;
      await this.bgCtrl.setKeepScreenOn(true);
      if (enableTts) await this.bgCtrl.startSession({ onPlayRequested: (): void => {}, onPauseRequested: (): void => {} }, '离线回放基准测试');
      const runner: ReplayRunner = new ReplayRunner(this.appFilesDir);
      if (runner.listAudioFiles(filterName).length === 0) {
        this.replayStatusText = 'files/replay/ 下暂无 .pcm / .wav 文件'; this.showTransientNotice(this.replayStatusText, 'warn'); return;
      }
      if (preset !== null) {
        this.activeReplayVad = preset;
        this.pushConfigToCore();
      }
      const summary: ReplaySuiteSummary = await runner.runSuite(this.core, targetOpt.code, filterName, (st: string): void => { this.replayStatusText = st; }, enableTts);
      let leaks: number = 0; let turns: number = 0; let maxP90: number = 0;
      for (let i = 0; i < summary.files.length; i++) {
        leaks += summary.files[i].promptLeakCount; turns += summary.files[i].turnCount;
        if (summary.files[i].p90LatencyMs > maxP90) maxP90 = summary.files[i].p90LatencyMs;
      }
      this.replayStatusText = `已完成 ${summary.files.length} 项（${turns} 段 · 泄漏 ${leaks} · 最大P90 ${(maxP90 / 1000).toFixed(1)}s）`;
      this.showTransientNotice(this.replayStatusText, leaks === 0 ? 'ok' : 'warn', 3200);
    } catch (err) {
      hilog.error(DOMAIN, TAG, 'Offline replay failed: %{public}s', JSON.stringify(err));
      this.replayStatusText = `回放失败：${err instanceof Error ? err.message : String(err)}`;
      this.showTransientNotice(this.replayStatusText, 'warn', 3000);
    } finally {
      try {
        if (prepared) await this.bgCtrl.stopSession();
      } finally {
        this.activeReplayVad = null;
        this.suppressPersist = prevSuppress;
        this.isReplayingBenchmark = false;
        // Engine reload skips its idle timer while replay owns the engine.
        // Re-evaluate visibility here, including early returns and replay errors.
        if (this.initialized && !this.isRunning && !this.captureStarting && !this.captureStopPending && !this.enrolling) {
          this.cancelIdleUnloadTimers();
          if (this.uiPreviewSuppressed) this.scheduleBackgroundIdleUnload();
          else this.scheduleForegroundIdleUnload(90000);
        }
        if (prepared) this.pushConfigToCore();
      }
    }
  }

  enrollSelfVoiceprint(): Promise<boolean> {
    if (this.isReplayingBenchmark || this.enrolling || this.voiceprintDeletePending || !this.initialized) return Promise.resolve<boolean>(false);
    this.enrolling = true;
    const epoch: number = this.abilityEpoch;
    this.revokeControlIntent();
    return this.sequence<boolean>(async (): Promise<boolean> => {
      try {
        if (epoch !== this.abilityEpoch || ((this.isRunning || this.captureStopPending) && !(await this.stopOwned(true)))) return false;
        const granted = await this.checkMicPermission();
        if (epoch !== this.abilityEpoch) return false;
        if (!granted && !(await this.requestMicPermission())) {
          this.enrollError = true; this.enrollStatus = '请先授予麦克风权限再录入声纹'; return false;
        }
        if (epoch !== this.abilityEpoch) return false;
        this.cancelIdleUnloadTimers();
        if (this.coreFlight !== null || !this.enginesReady) await this.reloadEngines();
        if (epoch !== this.abilityEpoch) return false;
        return await this.recordSelfVoiceprint(epoch);
      } finally {
        this.enrolling = false;
        if (this.initialized && !this.isRunning) this.scheduleForegroundIdleUnload(90000);
      }
    });
  }

  private async recordSelfVoiceprint(epoch: number): Promise<boolean> {
    this.enrollError = false; this.enrollProgress = 0; this.enrollLevel = 0;
    this.enrollStatus = '正在采集 7 秒双语朗读，请保持正常音量...';
    try {
      const res: NativeEnrollResult = await this.core.enrollVoiceprint(7000, (p: number, rms: number): void => {
        this.enrollProgress = p; this.enrollLevel = Math.min(1.0, rms * 10.0);
      });
      if (epoch !== this.abilityEpoch) return false;
      if (!res.ok || res.anchors.length === 0) {
        this.enrollError = true; this.enrollStatus = res.errorMessage.length > 0 ? res.errorMessage : '声纹提取失败，请检查 CAM++ 模型文件'; return false;
      }
      this.storage.saveVoiceprints(res.anchors); this.core.setSelfVoiceprints(res.anchors);
      this.hasVoiceprint = true; this.enrollProgress = 1.0; this.enrollStatus = '已记住你的声音（录音已销毁，不会保存）';
      this.triggerHaptic(35);
      return true;
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'Enrollment failed: %{public}s', JSON.stringify(err));
      this.enrollError = true; this.enrollStatus = '声纹录入失败，请检查麦克风与模型后重试'; return false;
    }
  }

  deleteSelfVoiceprint(): boolean {
    if (this.enrolling) return false;
    let removed = this.storage.deleteVoiceprint();
    try { this.core.setSelfVoiceprints([]); }
    catch (_e) { removed = false; }
    this.voiceprintDeletePending = !removed;
    this.hasVoiceprint = false;
    this.enrollError = !removed;
    this.enrollStatus = removed ? '已删除你的声音记录' : '声纹删除未完成，请重试。完成前请勿重新录入。';
    return removed;
  }

  clearSubtitlesWithUndo(): void {
    if (this.subtitles.length === 0 || !this.core.clearWithUndo()) return;
    this.stopPlayback();
    this.canUndoClear = true;
    this.undoTimerId = this.clearTimer(this.undoTimerId);
    this.undoTimerId = setTimeout((): void => { this.canUndoClear = false; this.core.discardUndo(); this.undoTimerId = -1; }, 3500);
  }

  undoClearSubtitles(): void {
    if (this.canUndoClear) this.core.undoClear();
    this.undoTimerId = this.clearTimer(this.undoTimerId);
    this.canUndoClear = false;
  }

  renameSpeaker(speakerId: string, newName: string): boolean {
    if (!this.core.renameSpeaker(speakerId, newName)) return false;
    this.unmodifiedReviewId = '';
    const trimmed: string = newName.trim();
    this.speakerProfiles = this.speakerProfiles.map((p: SessionSpeakerItem): SessionSpeakerItem =>
      p.id !== speakerId ? p : { id: p.id, defaultLabel: p.defaultLabel, customName: trimmed.length > 0 ? trimmed : null, colorIndex: p.colorIndex, sampleCount: p.sampleCount }
    );
    return this.persistCurrentSessionNow();
  }

  mergeSpeakers(fromId: string, intoId: string): boolean {
    if (!this.core.mergeSpeakers(fromId, intoId)) return false;
    this.scheduleSessionPersist();
    return true;
  }

  async replaySentenceText(recordId: number, text: string, key: string, lang: TargetLangCode = this.targetLang.code): Promise<void> {
    const clean = text.trim();
    if (!clean || !supportsOfflineSpeech(lang)) return;
    const owner = this.currentSessionId;
    const notice = await this.manualPlayback(recordId, key, '', (): NativeManualPlaybackRequest =>
      this.core.replayText(clean, lang, recordId));
    if (notice && owner === this.currentSessionId) {
      this.showTransientNotice(notice, 'warn');
      this.modelRepairActionVisible = !this.modelManager.isKindReady('QWEN3_TTS_0_6B') || notice === CHECK_VOICE_PACKAGE;
    }
  }

  setDownloadSource(preferHuggingFace: boolean): void {
    if (this.isDownloadingAny || this.preferHuggingFace === preferHuggingFace) return;
    this.preferHuggingFace = preferHuggingFace;
    void this.storage.saveBool('preferHuggingFace', preferHuggingFace);
  }

  async downloadAllRequired(): Promise<void> { await this.modelManager.downloadAllRequired(this.preferHuggingFace); await this.reloadEngines(); }
  async downloadSingleModel(spec: OfflineModelCatalogItem): Promise<void> { if (await this.modelManager.downloadModel(spec, this.preferHuggingFace)) await this.reloadEngines(); }
  deleteSingleModel(spec: OfflineModelCatalogItem): void { this.modelManager.deleteModel(spec); void this.reloadEngines(); }

  triggerHaptic(durationMs: number = 30): void {
    try { vibrator.startVibration({ type: 'time', duration: durationMs }, { id: 0, usage: 'touch' }).catch((): void => {}); } catch (_err) { /* ignore */ }
  }

  private clearSessionUndo(): void { this.undoTimerId = this.clearTimer(this.undoTimerId); this.canUndoClear = false; this.core.discardUndo(); }

  private startFreshSessionMeta(): void {
    this.unmodifiedReviewId = '';
    this.cancelScheduledPersist(); this.clearSessionUndo(); this.clearPlaybackNotice();
    this.currentSessionId = `s_${Date.now()}_${Math.floor(Math.random() * 1000)}`;
    this.currentSessionCreatedAtMs = Date.now(); this.currentSessionTitle = ''; this.hasCustomSessionTitle = false;
  }

  private applyRestoredSession(loaded: StoredSessionPayload): void {
    this.cancelScheduledPersist(); this.clearSessionUndo(); this.clearPlaybackNotice();
    this.unmodifiedReviewId = loaded.meta.id;
    this.currentSessionId = loaded.meta.id; this.currentSessionCreatedAtMs = loaded.meta.createdAtMs;
    this.currentSessionTitle = loaded.meta.title; this.hasCustomSessionTitle = true;
    this.sessionElapsedSec = Math.max(0, Math.floor(loaded.meta.durationSec));
    this.elapsedBaseSec = this.sessionElapsedSec; this.elapsedAnchorMs = 0;
    this.targetLang = findLanguageOption(loaded.meta.targetLangCode);
    this.pushConfigToCore();
    void this.storage.saveString('targetLangCode', this.targetLang.code);

    const restored: SubtitleRecord[] = loaded.subtitles.map((it: StoredSubtitleItem): SubtitleRecord => {
      const rec: SubtitleRecord = new SubtitleRecord(it.id, it.role, it.detectedLang, it.originalText, it.translatedText, false, it.speakerId, null, null, it.timestampMs);
      if (it.sentences !== undefined && it.sentences.length > 0) {
        rec.sentences = it.sentences.map((st: StoredSubtitleSentenceItem): SubtitleSentenceItem =>
          new SubtitleSentenceItem(st.idx, st.source, st.translation, 'done', st.speakerId, st.startSec, st.endSec, 0));
      } else if (it.role === 'OTHER' && it.originalText.trim().length > 0) {
        rec.sentences = [new SubtitleSentenceItem(0, it.originalText, it.translatedText ?? '', 'done', it.speakerId, 0, 0, 0)];
      }
      return rec;
    });
    this.subtitles = restored; this.speakerProfiles = loaded.speakers.slice();
    this.skipSubtitlesPersistCount++; this.skipSpeakersPersistCount++;
    this.core.loadRecords(restored, loaded.speakers);
  }

  private deriveSessionTitle(): string {
    return (this.hasCustomSessionTitle && this.currentSessionTitle.trim().length > 0) ? this.currentSessionTitle.trim() : deriveSmartSessionTitle(this.subtitles, this.currentSessionCreatedAtMs);
  }

  private cancelScheduledPersist(): void { this.persistGeneration++; this.persistTimerId = this.clearTimer(this.persistTimerId); }

  private scheduleSessionPersist(): void {
    const owner: string = this.currentSessionId;
    if (this.suppressPersist || owner.length === 0 || this.deleting.has(owner) || this.subtitles.length === 0) return;
    this.unmodifiedReviewId = '';
    this.cancelScheduledPersist();
    const gen: number = this.persistGeneration;
    this.persistTimerId = setTimeout((): void => {
      if (this.persistGeneration === gen && this.currentSessionId === owner) { this.persistTimerId = -1; this.persistSessionIfCurrent(owner); }
    }, 800);
  }

  persistCurrentSessionNow(): boolean { this.cancelScheduledPersist(); return this.persistSessionIfCurrent(this.currentSessionId); }

  private persistSessionIfCurrent(owner: string): boolean {
    if (this.suppressPersist || owner.length === 0 || owner !== this.currentSessionId || this.deleting.has(owner) || this.subtitles.length === 0) return true;
    if (owner === this.unmodifiedReviewId) return true;
    const title: string = this.deriveSessionTitle();
    try {
      this.sessionStorage.saveSession(owner, title, this.currentSessionCreatedAtMs, this.targetLang.code, this.subtitles, this.speakerProfiles, this.sessionElapsedSec);
      this.currentSessionTitle = title; this.sessions = this.sessionStorage.listSessions();
      return true;
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'Save session failed: %{public}s', JSON.stringify(err));
      this.showTransientNotice('保存对话失败，内容仍在当前页面，请重试', 'warn');
      return false;
    }
  }

  private applyEmptySession(): void {
    this.startFreshSessionMeta(); this.sessionElapsedSec = 0; this.elapsedBaseSec = 0; this.elapsedAnchorMs = 0;
    this.subtitles = []; this.speakerProfiles = []; this.skipSubtitlesPersistCount++; this.skipSpeakersPersistCount++;
    this.core.loadRecords([], []);
  }

  createNewSession(): Promise<boolean> {
    this.revokeControlIntent();
    return this.sequence<boolean>(async (): Promise<boolean> => {
      if (!(await this.stopOwned(true))) return false;
      this.applyEmptySession(); return true;
    });
  }

  switchSession(sessionId: string): Promise<boolean> {
    return this.sequence<boolean>(async (): Promise<boolean> => {
      // Clearing the transcript leaves its history file and owner ID intact.
      if (sessionId === this.currentSessionId && this.subtitles.length > 0) return true;
      const loaded: StoredSessionPayload | null = this.sessionStorage.loadSession(sessionId);
      if (loaded === null || loaded.meta.trashed) { this.showTransientNotice('该对话记录已不存在', 'warn', 1600); this.sessions = this.sessionStorage.listSessions(); return false; }
      this.revokeControlIntent();
      if (!(await this.stopOwned(true))) return false;
      this.applyRestoredSession(loaded); return true;
    });
  }

  renameSession(sessionId: string, newTitle: string): boolean {
    const clean: string = newTitle.trim();
    if (clean.length === 0 || this.deleting.has(sessionId)) return false;
    if (sessionId === this.currentSessionId && this.subtitles.length > 0) {
      const prev: string = this.currentSessionTitle; const wasCustom: boolean = this.hasCustomSessionTitle;
      this.unmodifiedReviewId = '';
      this.currentSessionTitle = clean; this.hasCustomSessionTitle = true;
      if (this.persistCurrentSessionNow()) return true;
      this.currentSessionTitle = prev; this.hasCustomSessionTitle = wasCustom; return false;
    }
    try {
      this.sessions = this.sessionStorage.renameSession(sessionId, clean);
      if (sessionId === this.currentSessionId) { this.currentSessionTitle = clean; this.hasCustomSessionTitle = true; }
      return true;
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'Rename session failed: %{public}s', JSON.stringify(err));
      this.showTransientNotice('重命名失败，请重试', 'warn'); return false;
    }
  }

  deleteSession(sessionId: string): Promise<boolean> {
    if (this.deleting.has(sessionId)) return Promise.resolve<boolean>(false);
    this.deleting.add(sessionId);
    if (sessionId === this.currentSessionId) { this.revokeControlIntent(); this.cancelScheduledPersist(); }
    return this.sequence<boolean>(async (): Promise<boolean> => {
      const active: boolean = sessionId === this.currentSessionId;
      try {
        if (active && !(await this.stopOwned(false))) return false;
        this.sessions = this.sessionStorage.deleteSession(sessionId);
        if (active) this.applyEmptySession();
        this.showTransientNotice('已删除对话记录', 'info', 1400);
        return true;
      } catch (err) {
        hilog.warn(DOMAIN, TAG, 'Delete session failed: %{public}s', JSON.stringify(err));
        const removed: boolean = err instanceof Error && SessionStorage.deleteBodyAlreadyRemoved(err);
        if (active && removed) this.applyEmptySession();
        this.sessions = this.sessionStorage.listSessions();
        this.showTransientNotice(removed ? '对话文件已移除，更新列表失败，请刷新后重试' : '删除对话失败，请重试', 'warn');
        return false;
      } finally { this.deleting.delete(sessionId); }
    });
  }

  organizeSessions(ids: string[], change: SessionChange): Promise<boolean> {
    return this.sequence<boolean>(async (): Promise<boolean> => {
      const active: boolean = ids.includes(this.currentSessionId) && change.trashed === true;
      if (active && (this.isRunning || this.captureStopPending)) {
        this.showTransientNotice('请先结束当前听译再移入回收站', 'warn');
        return false;
      }
      if (active && !this.persistCurrentSessionNow()) return false;
      try {
        this.sessions = this.sessionStorage.organize(ids, change);
        return true;
      } catch (_err) {
        this.sessions = this.sessionStorage.listSessions();
        this.showTransientNotice('部分记录未能更新，请检查列表后重试', 'warn');
        return false;
      } finally {
        if (active && this.sessions.some((m: InterpretationSessionMeta): boolean => m.id === this.currentSessionId && m.trashed === true)) {
          this.applyEmptySession();
        }
      }
    });
  }

  currentSessionMatch(query: string): string | undefined {
    const id = this.currentSessionId;
    const meta = this.sessions.find((m: InterpretationSessionMeta): boolean => m.id === id);
    if (!meta) return undefined;
    // Read reactive fields directly without copying the transcript on every partial update.
    if (this.subtitles.length) return sessionMatch(meta.title, this.subtitles, query);
    return sessionMatch(meta.title, this.sessionStorage.loadSession(id)?.subtitles ?? [], query);
  }

  readSessionSnapshot(sessionId: string): StoredSessionPayload | null {
    if (sessionId === this.currentSessionId && this.subtitles.length > 0) {
      const subs: StoredSubtitleItem[] = this.subtitles.map((s: SubtitleRecord): StoredSubtitleItem => ({
        id: s.id, role: s.role, detectedLang: s.detectedLang, originalText: s.originalText,
        translatedText: s.translatedText, speakerId: s.speakerId, timestampMs: s.timestampMs,
      }));
      return {
        meta: { id: this.currentSessionId, title: this.deriveSessionTitle(), createdAtMs: this.currentSessionCreatedAtMs, updatedAtMs: Date.now(), targetLangCode: this.targetLang.code, itemCount: subs.length, previewText: '', durationSec: this.sessionElapsedSec },
        subtitles: subs, speakers: this.speakerProfiles.slice(),
      };
    }
    return this.sessionStorage.loadSession(sessionId);
  }

  async copySessionToClipboard(sessionId: string, format: SessionExportFormat): Promise<boolean> {
    const payload: StoredSessionPayload | null = this.readSessionSnapshot(sessionId);
    const text: string = (payload !== null && payload.subtitles.length > 0) ? formatSessionExport(payload, format) : '';
    if (text.trim().length === 0) { this.showTransientNotice('该对话暂无可复制内容', 'warn', 1600); return false; }
    try {
      await pasteboard.getSystemPasteboard().setData(pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, text));
      this.triggerHaptic(12); this.showTransientNotice('已复制整场对话到剪贴板', 'ok', 1600); return true;
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'copySessionToClipboard failed: %{public}s', JSON.stringify(err));
      this.showTransientNotice('复制失败，请稍后重试', 'warn', 1800); return false;
    }
  }

  async exportSessionToFile(sessionId: string, format: SessionExportFormat, ext: 'txt' | 'md'): Promise<boolean> {
    if (this.context === null) return false;
    const payload: StoredSessionPayload | null = this.readSessionSnapshot(sessionId);
    if (payload === null || payload.subtitles.length === 0) { this.showTransientNotice('该对话暂无可导出内容', 'warn', 1600); return false; }
    const content: string = formatSessionExport(payload, format);
    return this.saveDocument(content, buildExportFilename(payload.meta.title, ext), ext);
  }

  async exportSelection(ids: string[]): Promise<boolean> {
    if (!ids.length) return false;
    const sections: string[] = [];
    for (const id of ids) {
      const item: StoredSessionPayload | null = this.readSessionSnapshot(id);
      if (!item || item.meta.trashed) {
        this.showTransientNotice('有记录无法读取，未导出文件', 'warn');
        return false;
      }
      sections.push(formatSessionExport(item, 'MARKDOWN_FULL'));
      if (sections.length % 6 === 0) await new Promise<void>((resolve): void => { setTimeout(resolve, 1); });
    }
    return this.saveDocument(sections.join('\n\n---\n\n'), '听译记录-' + ids.length + '场.md', 'md');
  }

  private async saveDocument(content: string, filename: string, ext: 'txt' | 'md'): Promise<boolean> {
    if (this.context === null) return false;
    try {
      const saveOpts: picker.DocumentSaveOptions = new picker.DocumentSaveOptions();
      saveOpts.newFileNames = [filename];
      saveOpts.fileSuffixChoices = ext === 'md' ? ['Markdown|.md', '纯文本|.txt'] : ['纯文本|.txt', 'Markdown|.md'];
      const uris: Array<string> = await new picker.DocumentViewPicker(this.context).save(saveOpts);
      if (uris.length === 0) return false;
      const file: fileIo.File = fileIo.openSync(uris[0], fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.TRUNC);
      try {
        const bytes: Uint8Array = new util.TextEncoder().encodeInto(content);
        const data: ArrayBuffer = bytes.buffer.slice(bytes.byteOffset, bytes.byteOffset + bytes.byteLength) as ArrayBuffer;
        if (fileIo.writeSync(file.fd, data) !== bytes.byteLength) throw new Error('Incomplete export');
      } finally { fileIo.closeSync(file); }
      this.triggerHaptic(14); this.showTransientNotice(`已导出 ${filename}`, 'ok', 2000); return true;
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'exportSessionToFile failed: %{public}s', JSON.stringify(err));
      this.showTransientNotice('未保存导出文件', 'info', 1800); return false;
    }
  }

  async recheckCapturePermission(): Promise<void> {
    const intent = this.controlEpoch;
    if (await this.checkMicPermission() || intent !== this.controlEpoch || !this.isRunning) return;
    if (await this.stopInterpreting()) this.showTransientNotice('麦克风权限已关闭，听译已停止', 'warn');
  }

  onAppForeground(): void {
    this.bgUnloadTimerId = this.clearTimer(this.bgUnloadTimerId);
    this.uiPreviewSuppressed = false; this.core.setUiPreviewSuppressed(false);
    if (this.isRunning && !this.isPaused) { this.syncElapsedSecondsNow(); this.startElapsedTimer(); }
    if (this.initialized && this.enginesSleepingForIdle && !this.isRunning && !this.isReplayingBenchmark) void this.reloadEngines();
    else if (this.initialized && !this.isRunning && !this.enrolling && !this.isReplayingBenchmark) this.scheduleForegroundIdleUnload(90000);
  }

  onAppBackground(): void {
    this.stopPreview();
    this.uiPreviewSuppressed = true; this.core.setUiPreviewSuppressed(true);
    this.liveAudioLevel = 0; this.syncElapsedSecondsNow(); this.stopElapsedTimer();
    if (this.initialized && !this.isRunning && !this.captureStarting && !this.enrolling && !this.isReplayingBenchmark) {
      this.scheduleBackgroundIdleUnload();
    }
  }

  handleMemoryLevel(level: AbilityConstant.MemoryLevel): void {
    const severe: boolean = level >= AbilityConstant.MemoryLevel.MEMORY_LEVEL_LOW;
    hilog.warn(DOMAIN, TAG, 'System memory pressure level=%{public}d severe=%{public}s', level, String(severe));
    this.core.handleMemoryPressure(severe);
    if (severe && this.isRunning && !this.isMuted) this.showTransientNotice('系统内存紧张，已暂停当前播报以保障实时识别', 'warn', 3200);
    else if (severe && !this.isRunning && !this.enrolling && !this.isReplayingBenchmark) void this.unloadIdleEngines('system_memory_pressure');
  }

  dispose(): Promise<void> {
    this.cancelIdleUnloadTimers(); this.cancelTtsIdleTimer();
    this.abilityEpoch++; this.revokeControlIntent(); this.initialized = false;
    this.stopElapsedTimer(); this.cancelScheduledPersist(); this.clearSessionUndo(); this.clearPlaybackNotice();
    this.noticeTimerId = this.clearTimer(this.noticeTimerId);
    this.transientNotice = ''; this.modelRepairActionVisible = false;
    this.thermalMon.stop();
    return this.sequence<void>(async (): Promise<void> => {
      await this.stopOwned(true);
      if (this.captureStopPending && !(await this.stopOwned(true))) return;
      if (this.coreFlight !== null) {
        const pending: Promise<void> = this.coreFlight;
        await pending;
      }
      await this.core.waitIdle();
      if (this.ttsFlight !== null) {
        const pending: Promise<void> = this.ttsFlight;
        await pending;
      }
      this.core.release(); this.enginesReady = false; this.context = null;
    });
  }
}

export const interpreterStore: InterpreterAppStore = new InterpreterAppStore();
