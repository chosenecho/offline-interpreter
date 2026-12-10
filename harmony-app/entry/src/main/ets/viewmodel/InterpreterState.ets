import { abilityAccessCtrl, AbilityConstant, bundleManager, common, Permissions, Want } from '@kit.AbilityKit';
import { window } from '@kit.ArkUI';
import { pasteboard } from '@kit.BasicServicesKit';
import { fileIo, picker } from '@kit.CoreFileKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { vibrator } from '@kit.SensorServiceKit';
import { NativeCoreEngineStatus, NativeEnrollResult } from 'liboffline_ai_napi.so';
import { NativeCoreSessionBridge, toEngineStatusSummary } from '../ai/NativeCoreSessionBridge';
import { runQwen3TtsBenchSuite } from '../ai/orchestration/Qwen3TtsBenchRunner';
import { ReplayRunner, ReplaySuiteSummary } from '../ai/orchestration/ReplayRunner';
import { OfflineModelManager } from '../download/OfflineModelManager';
import {
  AudioRouteInfo,
  EngineStatusSummary,
  findLanguageOption,
  findSensitivityConfig,
  findSpeechSpeedConfig,
  findTtsVoice,
  findVadSegmentationConfig,
  InterpretationSessionMeta,
  LanguageOption,
  ModelDownloadStatus,
  normalizeSourceLangLock,
  OfflineModelCatalogItem,
  SensitivityConfig,
  SessionExportFormat,
  SessionSpeakerItem,
  SourceLangLockCode,
  SpeechSpeedConfig,
  StoredSessionPayload,
  StoredSubtitleItem,
  StoredSubtitleSentenceItem,
  SubtitleRecord,
  SubtitleSentenceItem,
  TargetLangCode,
  ThermalTier,
  TtsVoiceOption,
  VadSegmentationConfig,
  VadSegmentationPresetId,
} from '../model/InterpreterModels';
import { BackgroundSessionController } from '../system/BackgroundSessionController';
import {
  buildExportFilename,
  deriveSmartSessionTitle,
  formatSessionExport,
  SessionStorage,
} from '../system/SessionStorage';
import { ThermalMonitor } from '../system/ThermalMonitor';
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
  @Trace public isMuted: boolean = false;
  @Trace public liveAudioLevel: number = 0;
  @Trace public sessionElapsedSec: number = 0;
  @Trace public playingSubtitleId: number | null = null;
  @Trace public transientNotice: string = '';
  @Trace public transientNoticeKind: 'info' | 'warn' | 'ok' = 'info';
  // This appears only on an attempted, supported playback, never during model setup.
  @Trace public playbackModelNoticeVisible: boolean = false;
  @Trace public modelRepairActionVisible: boolean = false;
  @Trace public interpretationModelsInstalled: boolean = false;
  @Trace public enginesReady: boolean = false;
  @Trace public loadingEngines: boolean = false;
  @Trace public backpressureWarning: boolean = false;
  @Trace public thermalTier: ThermalTier = 'NORMAL';

  @Trace public targetLang: LanguageOption = findLanguageOption('zh');
  @Trace public lockedSourceLang: SourceLangLockCode = 'auto';
  @Trace public asrHotwords: string = '';
  @Trace public vadSegmentation: VadSegmentationConfig = findVadSegmentationConfig('BALANCED');
  @Trace public sensitivity: SensitivityConfig = findSensitivityConfig('STANDARD');
  @Trace public speechSpeed: SpeechSpeedConfig = findSpeechSpeedConfig('NORMAL');
  @Trace public ttsVoice: TtsVoiceOption = findTtsVoice('vivian');
  @Trace public previewingVoiceId: string = '';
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

  @Trace public routeInfo: AudioRouteInfo = {
    builtInMicName: null,
    isBuiltInMicAvailable: false,
    isMicLocked: false,
  };

  @Trace public engineStatus: EngineStatusSummary = {
    segmenterBackend: '未初始化',
    asrBackend: '未初始化',
    speakerBackend: '未初始化',
    translatorBackend: '未初始化',
    ttsBackend: '未初始化',
  };

  @Trace public requiredModelsReady: boolean = false;
  @Trace public totalRequiredMb: number = 2455;
  @Trace public completedRequiredMb: number = 0;
  @Trace public isDownloadingAny: boolean = false;
  @Trace public modelVersionTick: number = 0;

  public readonly modelManager: OfflineModelManager = new OfflineModelManager();
  private readonly storage: VoiceprintStorage = new VoiceprintStorage();
  private readonly sessionStorage: SessionStorage = new SessionStorage();
  private readonly bgCtrl: BackgroundSessionController = new BackgroundSessionController();
  private readonly thermalMon: ThermalMonitor = new ThermalMonitor();
  private readonly core: NativeCoreSessionBridge;

  private context: common.UIAbilityContext | null = null;
  private appFilesDir: string = '';
  private pendingAutoReplayFilter: string = '';
  private pendingAutoReplayTargetLang: string = '';
  private pendingAutoTtsBenchMode: string = '';
  private pendingAutoPreviewVoiceId: string = '';
  private undoTimerId: number = -1;
  private elapsedTimerId: number = -1;
  private noticeTimerId: number = -1;
  private persistTimerId: number = -1;
  private currentSessionCreatedAtMs: number = Date.now();
  private hasCustomSessionTitle: boolean = false;
  private suppressPersist: boolean = false;
  private skipSubtitlesPersistCount: number = 0;
  private skipSpeakersPersistCount: number = 0;
  private uiPreviewSuppressed: boolean = false;
  private persistGeneration: number = 0;
  private playbackNoticeTimer: number = -1;
  private playbackNoticeGeneration: number = 0;
  private previewGeneration: number = 0;
  private lifecycle: Promise<void> = Promise.resolve();
  private controlEpoch: number = 0;
  private abilityEpoch: number = 0;
  private modelListenerInstalled: boolean = false;
  private startPending: Promise<boolean> | null = null;
  private startPendingEpoch: number = -1;
  private captureStarting: boolean = false;
  private coreFlight: Promise<void> | null = null;
  private ttsFlight: Promise<void> | null = null;
  private coreReloadDeferred: boolean = false;
  // Fence autosave (including manual flush) immediately when deletion is requested.
  private deleting: Set<string> = new Set<string>();

  constructor() {
    this.core = new NativeCoreSessionBridge({
      onSubtitlesChanged: (items: SubtitleRecord[]): void => {
        this.subtitles = items;
        if (this.skipSubtitlesPersistCount > 0) {
          this.skipSubtitlesPersistCount--;
          return;
        }
        this.scheduleSessionPersist();
      },
      onSpeakersChanged: (profiles: SessionSpeakerItem[]): void => {
        this.speakerProfiles = profiles;
        if (this.skipSpeakersPersistCount > 0) {
          this.skipSpeakersPersistCount--;
          return;
        }
        this.scheduleSessionPersist();
      },
      onEngineStatusChanged: (st: NativeCoreEngineStatus): void => {
        this.applyEngineStatus(st);
      },
      onAudioLevelChanged: (level: number): void => {
        this.liveAudioLevel = level;
      },
      onPlayingSubtitleChanged: (itemId: number | null): void => {
        this.playingSubtitleId = itemId;
      },
      onBackpressureChanged: (warning: boolean): void => {
        this.backpressureWarning = warning;
        if (warning) {
          this.showTransientNotice('发言密集，已自动跳过积压以保持实时', 'warn');
        }
      },
      onNotice: (message: string): void => {
        if (this.transientNotice !== message) {
          this.showTransientNotice(message, 'warn');
        }
      },
      onPlaybackModelPending: (): void => {
        this.showPlaybackModelPending();
      },
    });
  }

  private sequence<T>(task: () => Promise<T>): Promise<T> {
    const next = this.lifecycle.then(task);
    // A failed operation cannot poison subsequent stop/delete/retry commands.
    this.lifecycle = next.then((): void => {}, (): void => {});
    return next;
  }

  private pushConfigToCore(): void {
    this.core.updateConfig({
      targetLangCode: this.targetLang.code,
      lockedSourceLang: this.lockedSourceLang,
      hotwordsCsv: this.asrHotwords,
      vadPresetId: this.vadSegmentation.id,
      sensitivityId: this.sensitivity.id,
      speechSpeedRate: this.speechSpeed.rate,
      ttsSpeakerKey: this.ttsVoice.speakerKey,
      muted: this.isMuted,
      voiceprintEnabled: this.voiceprintEnabled,
      multiSpeakerEnabled: this.multiSpeakerEnabled,
      thermalTier: this.thermalTier,
      uiPreviewSuppressed: this.uiPreviewSuppressed,
    });
  }

  private applyEngineStatus(st: NativeCoreEngineStatus): void {
    this.engineStatus = toEngineStatusSummary(st);
    this.enginesReady = st.asrReady && st.translatorReady;
  }

  private clearPlaybackNotice(): void {
    this.playbackNoticeGeneration++;
    if (this.playbackNoticeTimer >= 0) {
      clearTimeout(this.playbackNoticeTimer);
      this.playbackNoticeTimer = -1;
    }
    this.playbackModelNoticeVisible = false;
  }

  private showPlaybackModelPending(): void {
    if (this.playbackModelNoticeVisible) {
      return;
    }
    this.playbackModelNoticeVisible = true;
    const generation: number = ++this.playbackNoticeGeneration;
    this.playbackNoticeTimer = setTimeout(() => {
      if (generation !== this.playbackNoticeGeneration) {
        return;
      }
      this.playbackModelNoticeVisible = false;
      this.playbackNoticeTimer = -1;
    }, 2400);
  }

  init(context: common.UIAbilityContext, mainWin: window.Window | null): Promise<void> {
    const epoch: number = this.abilityEpoch;
    return this.sequence(() => this.initOwned(context, mainWin, epoch));
  }

  private async initOwned(context: common.UIAbilityContext, mainWin: window.Window | null, epoch: number): Promise<void> {
    if (epoch !== this.abilityEpoch) {
      return;
    }
    if (this.initialized) {
      if (mainWin !== null) {
        this.bgCtrl.setMainWindow(mainWin);
      }
      return;
    }
    if (this.captureStopPending && !(await this.stopOwned(false))) {
      return;
    }
    this.context = context;
    this.appFilesDir = context.filesDir;
    this.bgCtrl.attach(context, mainWin);
    await this.storage.init(context);
    if (epoch !== this.abilityEpoch) {
      return;
    }
    this.sessionStorage.init(context);
    this.modelManager.init(context);
    this.sessions = this.sessionStorage.listSessions();

    const saved: PersistedUiSettings = this.storage.loadSettings();
    this.largeSubtitleFont = saved.largeSubtitleFont;
    this.showLatencyDebug = saved.showLatencyDebug;
    this.speechSpeed = findSpeechSpeedConfig(saved.speechSpeedId);
    this.ttsVoice = findTtsVoice(saved.ttsVoiceId);
    this.multiSpeakerEnabled = saved.multiSpeakerEnabled;
    this.targetLang = findLanguageOption(saved.targetLangCode);
    this.lockedSourceLang = normalizeSourceLangLock(saved.lockedSourceLang);
    this.asrHotwords = saved.asrHotwords;
    this.vadSegmentation = findVadSegmentationConfig(saved.vadSegmentationId);
    this.sensitivity = findSensitivityConfig(saved.sensitivityId);
    this.voiceprintEnabled = saved.voiceprintEnabled;
    this.hasVoiceprint = this.storage.hasVoiceprint();

    this.core.ensureCreated();
    this.pushConfigToCore();
    this.core.setSelfVoiceprints(this.storage.loadVoiceprints());
    this.routeInfo = this.core.queryRouteInfo();

    // 冷启动自动恢复上次打开的历史会话（本地无记录时保持空白新会话）
    this.restoreLastSessionOnColdStart(saved.lastSessionId);

    if (!this.modelListenerInstalled) {
      this.modelListenerInstalled = true;
      this.modelManager.addListener((_states: Map<string, ModelDownloadStatus>) => {
        this.syncModelProgress();
      });
    }
    this.syncModelProgress();

    this.thermalMon.start((tier: ThermalTier) => {
      const prev: ThermalTier = this.thermalTier;
      this.thermalTier = tier;
      this.core.setThermalTier(tier);
      if (this.initialized && prev !== tier && tier === 'HOT') {
        this.showTransientNotice('机身偏热，已自动切为仅字幕保护', 'warn');
      }
    });

    await this.checkMicPermission();
    if (epoch !== this.abilityEpoch) {
      return;
    }
    this.initialized = true;
    await this.reloadEngines();
    if (this.pendingAutoReplayFilter.length > 0 && epoch === this.abilityEpoch) {
      const filter: string = this.pendingAutoReplayFilter;
      const targetOverride: string = this.pendingAutoReplayTargetLang;
      this.pendingAutoReplayFilter = '';
      this.pendingAutoReplayTargetLang = '';
      void this.runOfflineReplayBenchmark(filter, targetOverride);
    } else if (this.pendingAutoTtsBenchMode.length > 0 && epoch === this.abilityEpoch) {
      const benchMode: string = this.pendingAutoTtsBenchMode;
      this.pendingAutoTtsBenchMode = '';
      void this.runQwen3TtsBenchmark(benchMode);
    } else if (this.pendingAutoPreviewVoiceId.length > 0 && epoch === this.abilityEpoch) {
      const voiceId: string = this.pendingAutoPreviewVoiceId;
      this.pendingAutoPreviewVoiceId = '';
      void this.runLaunchPreviewVoice(voiceId);
    }
  }

  handleLaunchWant(want: Want): void {
    const params: Record<string, Object> | undefined = want.parameters;
    if (params === undefined) {
      return;
    }
    const rawPreviewVoice: Object | undefined = params['previewVoice'];
    if (typeof rawPreviewVoice === 'string' && rawPreviewVoice.trim().length > 0) {
      const voiceId: string = rawPreviewVoice.trim();
      hilog.info(DOMAIN, TAG, 'Received launch previewVoice=%{public}s (init=%{public}s)', voiceId, String(this.initialized));
      if (this.initialized) {
        void this.runLaunchPreviewVoice(voiceId);
      } else {
        this.pendingAutoPreviewVoiceId = voiceId;
      }
      return;
    }
    const rawTtsBench: Object | undefined = params['ttsBench'];
    if (typeof rawTtsBench === 'string' && rawTtsBench.trim().length > 0) {
      const benchMode: string = rawTtsBench.trim();
      hilog.info(DOMAIN, TAG, 'Received launch ttsBench=%{public}s (ready=%{public}s)', benchMode, String(this.enginesReady));
      if (this.initialized && this.enginesReady && !this.isReplayingBenchmark) {
        void this.runQwen3TtsBenchmark(benchMode);
      } else {
        this.pendingAutoTtsBenchMode = benchMode;
      }
      return;
    }
    const rawFilter: Object | undefined = params['replayFile'];
    if (typeof rawFilter !== 'string' || rawFilter.trim().length === 0) {
      return;
    }
    const filter: string = rawFilter.trim();
    const rawTarget: Object | undefined = params['replayTargetLang'];
    const targetOverride: string = typeof rawTarget === 'string' ? rawTarget.trim() : '';
    hilog.info(
      DOMAIN,
      TAG,
      'Received launch replayFile=%{public}s targetLang=%{public}s (ready=%{public}s)',
      filter,
      targetOverride.length > 0 ? targetOverride : this.targetLang.code,
      String(this.enginesReady)
    );
    if (this.initialized && this.enginesReady && !this.isReplayingBenchmark) {
      void this.runOfflineReplayBenchmark(filter, targetOverride);
    } else {
      this.pendingAutoReplayFilter = filter;
      this.pendingAutoReplayTargetLang = targetOverride;
    }
  }

  attachWindow(mainWin: window.Window): void {
    this.bgCtrl.setMainWindow(mainWin);
  }

  refreshRouteInfo(): void {
    this.routeInfo = this.core.queryRouteInfo();
  }

  private syncModelProgress(): void {
    // File presence guides download UI; start still checks actual native handles.
    this.interpretationModelsInstalled = this.modelManager.isKindReady('QWEN3_ASR_0_6B') &&
      this.modelManager.isKindReady('HY_MT3_TRANSLATOR');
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
      const grant: abilityAccessCtrl.GrantStatus = atManager.checkAccessTokenSync(
        info.appInfo.accessTokenId,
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

  private logEngineStatus(): void {
    hilog.info(
      DOMAIN,
      TAG,
      'Engines: seg=%{public}s | asr=%{public}s | spk=%{public}s | mt=%{public}s | tts=%{public}s',
      this.engineStatus.segmenterBackend,
      this.engineStatus.asrBackend,
      this.engineStatus.speakerBackend,
      this.engineStatus.translatorBackend,
      this.engineStatus.ttsBackend
    );
  }

  private prepareTts(): void {
    if (this.ttsFlight !== null) {
      return;
    }
    const ttsModelReady: boolean = this.modelManager.isKindReady('QWEN3_TTS_0_6B');
    if (this.core.getEngineStatus().ttsReady && ttsModelReady) {
      return;
    }
    if (!ttsModelReady) {
      return;
    }
    // Do not put heavy native TTS init on the microphone startup path.
    this.ttsFlight = this.core.initTts(this.modelManager).then((st: NativeCoreEngineStatus): void => {
      this.applyEngineStatus(st);
      if (st.ttsReady) {
        this.clearPlaybackNotice();
      }
    }).catch((): void => {
      hilog.warn(DOMAIN, TAG, 'Optional TTS initialization failed');
    }).finally((): void => {
      this.logEngineStatus();
      this.ttsFlight = null;
    });
  }

  async reloadEngines(): Promise<void> {
    if (!this.initialized) {
      return;
    }
    this.modelManager.refreshStates();
    this.prepareTts();
    if (this.coreFlight !== null) {
      return this.coreFlight;
    }
    // A model download can finish during a recording. Never release its live native handles.
    if (this.isRunning || this.captureStopPending || this.captureStarting || this.enrolling) {
      this.coreReloadDeferred = true;
      return;
    }
    this.coreReloadDeferred = false;
    this.loadingEngines = true;
    this.enginesReady = false;
    this.coreFlight = this.prepareCoreEngines().finally((): void => {
      this.loadingEngines = false;
      this.coreFlight = null;
    });
    return this.coreFlight;
  }

  private async prepareCoreEngines(): Promise<void> {
    try {
      await this.core.waitIdle();
      const st: NativeCoreEngineStatus = await this.core.initCore(this.modelManager);
      this.applyEngineStatus(st);
    } catch (err) {
      this.enginesReady = false;
      hilog.warn(DOMAIN, TAG, 'Interpretation engine initialization failed: %{public}s', JSON.stringify(err));
    } finally {
      this.logEngineStatus();
      this.routeInfo = this.core.queryRouteInfo();
    }
  }

  showTransientNotice(message: string, kind: 'info' | 'warn' | 'ok' = 'info', durationMs: number = 2600): void {
    this.modelRepairActionVisible = false;
    this.transientNotice = message;
    this.transientNoticeKind = kind;
    if (this.noticeTimerId >= 0) {
      clearTimeout(this.noticeTimerId);
    }
    this.noticeTimerId = setTimeout(() => {
      this.transientNotice = '';
      this.modelRepairActionVisible = false;
      this.noticeTimerId = -1;
    }, durationMs);
  }

  startInterpreting(): Promise<boolean> {
    if (this.enrolling) {
      this.showTransientNotice('请先完成声纹录入', 'warn');
      return Promise.resolve(false);
    }
    const intent: number = this.controlEpoch;
    if (this.startPending !== null && this.startPendingEpoch === intent) {
      return this.startPending;
    }
    const pending: Promise<boolean> = this.sequence(() => this.startOwned(intent));
    this.startPending = pending;
    this.startPendingEpoch = intent;
    const clear = (): void => {
      if (this.startPending === pending) {
        this.startPending = null;
      }
    };
    pending.then(clear, clear);
    return pending;
  }

  private async startOwned(intent: number): Promise<boolean> {
    if (intent !== this.controlEpoch || !this.initialized || this.deleting.has(this.currentSessionId)) {
      return false;
    }
    if (this.captureStopPending) {
      this.showTransientNotice('麦克风未确认停止，请点击底部按钮重试', 'warn');
      return false;
    }
    if (this.isRunning) {
      return true;
    }
    if (this.enrolling) {
      this.showTransientNotice('请先完成声纹录入', 'warn');
      return false;
    }
    if (this.coreFlight !== null || !this.enginesReady || this.coreReloadDeferred) {
      await this.reloadEngines();
    }
    if (intent !== this.controlEpoch) {
      return false;
    }
    const st: NativeCoreEngineStatus = this.core.getEngineStatus();
    if (!this.enginesReady || !st.asrReady || !st.translatorReady) {
      const missing: string[] = [];
      if (!st.asrReady) {
        missing.push(`听写：${st.asrBackend}`);
      }
      if (!st.translatorReady) {
        missing.push(`翻译：${st.translatorBackend}`);
      }
      const reason: string = missing.length > 0 ? missing.join('；') : '听译引擎初始化失败';
      this.showTransientNotice(reason, 'warn', 5000);
      this.modelRepairActionVisible = true;
      return false;
    }
    // An explicit reload is not allowed to invalidate the preflight while permission or capture is pending.
    this.captureStarting = true;
    try {
      if (!this.hasMicPermission && !(await this.requestMicPermission())) {
        if (intent === this.controlEpoch) {
          this.showTransientNotice('请先授予麦克风权限', 'warn');
        }
        return false;
      }
      if (intent !== this.controlEpoch) {
        return false;
      }
      const sessionId: string = this.currentSessionId;
      this.pushConfigToCore();
      const ok: boolean = await this.core.startMic(sessionId);
      if (intent !== this.controlEpoch) {
        await this.stopOwned(false);
        return false;
      }
      if (!ok) {
        this.showTransientNotice('麦克风启动失败，请检查权限', 'warn');
        return false;
      }
      this.routeInfo = this.core.queryRouteInfo();
      this.isRunning = true;
      this.isPaused = false;
      this.startElapsedTimer();
      await this.bgCtrl.startSession(
        {
          onPlayRequested: (): void => {
            if (this.controlEpoch === intent && this.currentSessionId === sessionId) {
              void this.setPaused(false);
            }
          },
          onPauseRequested: (): void => {
            if (this.controlEpoch === intent && this.currentSessionId === sessionId) {
              void this.setPaused(true);
            }
          },
        },
        `实时同传 · 目标语 ${this.targetLang.displayName}`
      );
      return intent === this.controlEpoch;
    } finally {
      this.captureStarting = false;
    }
  }

  private revokeControlIntent(): void {
    this.controlEpoch++;
    // Revoke unfinished capture startup lease; active capture teardown stays serialized.
    this.core.cancelPendingCapture();
  }

  stopInterpreting(): Promise<boolean> {
    this.revokeControlIntent();
    return this.sequence(() => this.stopOwned(true));
  }

  private markCaptureStopPending(): void {
    this.captureStopPending = true;
    this.stopElapsedTimer();
    this.liveAudioLevel = 0;
    this.showTransientNotice('麦克风未确认停止，请点击底部按钮重试', 'warn', 4000);
  }

  private async stopOwned(save: boolean): Promise<boolean> {
    const owner: string = this.currentSessionId;
    this.cancelScheduledPersist();
    this.stopElapsedTimer();
    const retrying: boolean = this.captureStopPending;
    const hadSession: boolean = this.isRunning || retrying;
    try {
      const ok: boolean = await this.core.stop();
      if (!ok) {
        this.markCaptureStopPending();
        return false;
      }
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'Microphone stop not confirmed: %{public}s', JSON.stringify(err));
      this.markCaptureStopPending();
      return false;
    }
    this.captureStopPending = false;
    this.isRunning = false;
    this.isPaused = false;
    this.liveAudioLevel = 0;
    this.routeInfo = this.core.queryRouteInfo();
    if (hadSession) {
      await this.bgCtrl.stopSession();
    }
    if (retrying) {
      this.showTransientNotice('麦克风已停止', 'info', 1400);
    }
    return !save || this.persistSessionIfCurrent(owner);
  }

  togglePause(): void {
    if (this.isRunning) {
      void this.setPaused(!this.isPaused);
    }
  }

  setPaused(paused: boolean): Promise<void> {
    const intent: number = this.controlEpoch;
    return this.sequence(async (): Promise<void> => {
      if (intent !== this.controlEpoch || !this.isRunning || this.captureStopPending || this.isPaused === paused) {
        return;
      }
      let ok: boolean = false;
      try {
        ok = await this.core.setPaused(paused);
      } catch (err) {
        hilog.warn(DOMAIN, TAG, 'Capture state unresolved: %{public}s', JSON.stringify(err));
        this.markCaptureStopPending();
        return;
      }
      if (intent !== this.controlEpoch) {
        return;
      }
      if (!ok) {
        this.showTransientNotice(paused ? '麦克风暂停失败' : '无法恢复麦克风，请检查权限后重试', 'warn');
        return;
      }
      this.isPaused = paused;
      this.routeInfo = this.core.queryRouteInfo();
      await this.bgCtrl.setKeepScreenOn(!paused);
      if (paused) {
        this.persistCurrentSessionNow();
      }
      await this.bgCtrl.updatePlaybackState(!paused, paused ? '同传已暂停' : `实时同传 · 目标语 ${this.targetLang.displayName}`);
    });
  }

  toggleMute(): void {
    this.isMuted = !this.isMuted;
    this.pushConfigToCore();
    this.showTransientNotice(this.isMuted ? '已静音（仅展示字幕）' : '已恢复语音播报', 'info', 1600);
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

  async selectTargetLang(code: TargetLangCode): Promise<void> {
    this.targetLang = findLanguageOption(code);
    this.pushConfigToCore();
    await this.storage.saveString('targetLangCode', code);
    if (this.subtitles.length > 0) {
      this.scheduleSessionPersist();
    }
  }

  async selectLockedSourceLang(code: SourceLangLockCode): Promise<void> {
    this.lockedSourceLang = normalizeSourceLangLock(code);
    this.pushConfigToCore();
    await this.storage.saveString('lockedSourceLang', this.lockedSourceLang);
  }

  async setAsrHotwords(csv: string): Promise<void> {
    this.asrHotwords = csv.trim();
    this.pushConfigToCore();
    await this.storage.saveString('asrHotwords', this.asrHotwords);
  }

  async selectVadSegmentation(presetId: VadSegmentationPresetId): Promise<void> {
    this.vadSegmentation = findVadSegmentationConfig(presetId);
    this.pushConfigToCore();
    await this.storage.saveString('vadSegmentationId', presetId);
  }

  async selectSensitivity(id: 'LOOSE' | 'STANDARD' | 'STRICT'): Promise<void> {
    this.sensitivity = findSensitivityConfig(id);
    this.pushConfigToCore();
    await this.storage.saveString('sensitivityId', id);
  }

  async selectSpeechSpeed(id: 'SLOW' | 'NORMAL' | 'FAST'): Promise<void> {
    this.speechSpeed = findSpeechSpeedConfig(id);
    this.pushConfigToCore();
    await this.storage.saveString('speechSpeedId', id);
  }

  async selectTtsVoice(id: string): Promise<void> {
    this.ttsVoice = findTtsVoice(id);
    this.pushConfigToCore();
    await this.storage.saveString('ttsVoiceId', this.ttsVoice.id);
  }

  private async runLaunchPreviewVoice(voiceId: string): Promise<void> {
    if (this.ttsFlight !== null) {
      await this.ttsFlight;
    }
    const voice: TtsVoiceOption = findTtsVoice(voiceId);
    hilog.info(
      DOMAIN,
      TAG,
      'RouteInfo: mic=%{public}s avail=%{public}s locked=%{public}s | previewVoice=%{public}s',
      this.routeInfo.builtInMicName ?? 'none',
      String(this.routeInfo.isBuiltInMicAvailable),
      String(this.routeInfo.isMicLocked),
      voice.id
    );
    await this.previewVoice(voice);
  }

  async previewVoice(voice: TtsVoiceOption): Promise<void> {
    const generation: number = ++this.previewGeneration;
    const ready: boolean = this.core.getEngineStatus().ttsReady;
    this.previewingVoiceId = voice.id;
    try {
      const ok: boolean = await this.core.previewVoice(voice.speakerKey, voice.sampleLang, voice.sampleText);
      if (!ok && ready && this.previewGeneration === generation && this.core.getEngineStatus().ttsReady) {
        hilog.info(DOMAIN, TAG, 'Voice preview cancelled or failed');
      }
    } finally {
      // Restore selected speaker key if user only previewed another voice.
      this.pushConfigToCore();
      if (this.previewGeneration === generation) {
        this.previewingVoiceId = '';
      }
    }
  }

  async setLargeSubtitleFont(enabled: boolean): Promise<void> {
    this.largeSubtitleFont = enabled;
    await this.storage.saveBool('largeSubtitleFont', enabled);
  }

  async setShowLatencyDebug(enabled: boolean): Promise<void> {
    this.showLatencyDebug = enabled;
    await this.storage.saveBool('showLatencyDebug', enabled);
  }

  async runOfflineReplayBenchmark(filterName: string = 'all', targetLangOverride: string = ''): Promise<void> {
    if (this.isReplayingBenchmark || this.appFilesDir.length === 0) {
      return;
    }
    if (!this.enginesReady) {
      this.replayStatusText = '引擎尚未就绪，正在等待加载…';
      await this.reloadEngines();
    }
    if (this.ttsFlight !== null) {
      await this.ttsFlight;
    }
    if (!this.enginesReady) {
      this.replayStatusText = '离线模型未就绪，无法运行回放';
      this.showTransientNotice(this.replayStatusText, 'warn');
      return;
    }

    this.isReplayingBenchmark = true;
    this.replayStatusText = '准备离线回放环境…';
    const prevSuppress: boolean = this.suppressPersist;
    const effectiveTargetOpt: LanguageOption = targetLangOverride.trim().length > 0
      ? findLanguageOption(targetLangOverride.trim() as TargetLangCode)
      : this.targetLang;
    try {
      if (this.isRunning) {
        await this.stopInterpreting();
      }
      this.suppressPersist = true;

      const runner: ReplayRunner = new ReplayRunner(this.appFilesDir);
      const files: string[] = runner.listAudioFiles(filterName);
      if (files.length === 0) {
        this.replayStatusText = 'files/replay/ 下暂无 .pcm / .wav 文件';
        this.showTransientNotice(this.replayStatusText, 'warn');
        return;
      }
      const summary: ReplaySuiteSummary = await runner.runSuite(
        this.core,
        effectiveTargetOpt.code,
        filterName,
        (status: string): void => {
          this.replayStatusText = status;
        }
      );
      let totalLeaks: number = 0;
      let totalTurns: number = 0;
      let maxP90: number = 0;
      for (let i = 0; i < summary.files.length; i++) {
        totalLeaks += summary.files[i].promptLeakCount;
        totalTurns += summary.files[i].turnCount;
        if (summary.files[i].p90LatencyMs > maxP90) {
          maxP90 = summary.files[i].p90LatencyMs;
        }
      }
      this.replayStatusText = `已完成 ${summary.files.length} 项（${totalTurns} 段 · 泄漏 ${totalLeaks} · 最大P90 ${(maxP90 / 1000).toFixed(1)}s）`;
      this.showTransientNotice(this.replayStatusText, totalLeaks === 0 ? 'ok' : 'warn', 3200);
    } catch (err) {
      hilog.error(DOMAIN, TAG, 'Offline replay failed: %{public}s', JSON.stringify(err));
      this.replayStatusText = `回放失败：${err instanceof Error ? err.message : String(err)}`;
      this.showTransientNotice(this.replayStatusText, 'warn', 3000);
    } finally {
      this.pushConfigToCore();
      this.suppressPersist = prevSuppress;
      this.isReplayingBenchmark = false;
    }
  }

  async runQwen3TtsBenchmark(mode: string = 'all'): Promise<void> {
    if (this.isReplayingBenchmark || this.appFilesDir.length === 0) {
      return;
    }
    this.isReplayingBenchmark = true;
    try {
      await runQwen3TtsBenchSuite(this.appFilesDir, mode);
    } catch (err) {
      hilog.error(DOMAIN, TAG, 'Qwen3-TTS bench failed: %{public}s', JSON.stringify(err));
    } finally {
      this.isReplayingBenchmark = false;
    }
  }

  async setVoiceprintEnabled(enabled: boolean): Promise<void> {
    this.voiceprintEnabled = enabled;
    this.pushConfigToCore();
    await this.storage.saveBool('voiceprintEnabled', enabled);
  }

  async setMultiSpeakerEnabled(enabled: boolean): Promise<void> {
    this.multiSpeakerEnabled = enabled;
    this.pushConfigToCore();
    await this.storage.saveBool('multiSpeakerEnabled', enabled);
  }

  /**
   * 7 秒双语本人声纹录入：C++ OHAudio 采集 + CAM++ 双锚点提取，录音不落盘。
   */
  enrollSelfVoiceprint(): Promise<boolean> {
    if (this.enrolling || !this.initialized) {
      return Promise.resolve(false);
    }
    this.enrolling = true;
    const epoch: number = this.abilityEpoch;
    this.revokeControlIntent();
    return this.sequence(async (): Promise<boolean> => {
      try {
        if (epoch !== this.abilityEpoch) {
          return false;
        }
        if ((this.isRunning || this.captureStopPending) && !(await this.stopOwned(true))) {
          return false;
        }
        if (!this.hasMicPermission && !(await this.requestMicPermission())) {
          this.enrollError = true;
          this.enrollStatus = '请先授予麦克风权限再录入声纹';
          return false;
        }
        if (this.coreFlight !== null) {
          await this.coreFlight;
        }
        if (epoch !== this.abilityEpoch) {
          return false;
        }
        return await this.recordSelfVoiceprint(epoch);
      } finally {
        this.enrolling = false;
      }
    });
  }

  private async recordSelfVoiceprint(epoch: number): Promise<boolean> {
    this.enrollError = false;
    this.enrollProgress = 0;
    this.enrollLevel = 0;
    this.enrollStatus = '正在采集 7 秒双语朗读，请保持正常音量...';

    try {
      const res: NativeEnrollResult = await this.core.enrollVoiceprint(
        7000,
        (prog: number, rms: number): void => {
          this.enrollProgress = prog;
          this.enrollLevel = Math.min(1.0, rms * 10.0);
        }
      );
      if (epoch !== this.abilityEpoch) {
        return false;
      }
      if (!res.ok || res.anchors.length === 0) {
        this.enrollError = true;
        this.enrollStatus = res.errorMessage.length > 0 ? res.errorMessage : '声纹提取失败，请检查 CAM++ 模型文件';
        return false;
      }
      this.storage.saveVoiceprints(res.anchors);
      this.core.setSelfVoiceprints(res.anchors);
      this.hasVoiceprint = true;
      this.enrollProgress = 1.0;
      this.enrollStatus = '已记住你的声音（录音已销毁，不会保存）';
      this.triggerHaptic(35);
      return true;
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'Enrollment failed: %{public}s', JSON.stringify(err));
      this.enrollError = true;
      this.enrollStatus = '声纹录入失败，请检查麦克风与模型后重试';
      return false;
    }
  }

  deleteSelfVoiceprint(): void {
    this.storage.deleteVoiceprint();
    this.core.setSelfVoiceprints([]);
    this.hasVoiceprint = false;
    this.enrollStatus = '已删除你的声音记录';
  }

  clearSubtitlesWithUndo(): void {
    if (this.subtitles.length === 0) {
      return;
    }
    if (!this.core.clearWithUndo()) {
      return;
    }
    this.canUndoClear = true;
    if (this.undoTimerId >= 0) {
      clearTimeout(this.undoTimerId);
    }
    this.undoTimerId = setTimeout(() => {
      this.canUndoClear = false;
      this.core.discardUndo();
      this.undoTimerId = -1;
    }, 3500);
  }

  undoClearSubtitles(): void {
    if (this.canUndoClear) {
      this.core.undoClear();
    }
    if (this.undoTimerId >= 0) {
      clearTimeout(this.undoTimerId);
      this.undoTimerId = -1;
    }
    this.canUndoClear = false;
  }

  renameSpeaker(speakerId: string, newName: string): void {
    if (this.core.renameSpeaker(speakerId, newName)) {
      const trimmed: string = newName.trim();
      const updated: SessionSpeakerItem[] = this.speakerProfiles.map((p: SessionSpeakerItem): SessionSpeakerItem => {
        if (p.id !== speakerId) {
          return p;
        }
        return {
          id: p.id,
          defaultLabel: p.defaultLabel,
          customName: trimmed.length > 0 ? trimmed : null,
          colorIndex: p.colorIndex,
          sampleCount: p.sampleCount,
        };
      });
      this.speakerProfiles = updated;
      this.persistCurrentSessionNow();
    }
  }

  mergeSpeakers(fromId: string, intoId: string): void {
    if (this.core.mergeSpeakers(fromId, intoId)) {
      this.scheduleSessionPersist();
    }
  }

  async replaySubtitle(record: SubtitleRecord): Promise<boolean> {
    if (record.translatedText === null || record.translatedText.trim().length === 0) {
      return false;
    }
    return this.core.replayText(record.translatedText, this.targetLang.code, record.id);
  }

  async replaySentenceText(recordId: number, text: string): Promise<boolean> {
    if (text.trim().length === 0) {
      return false;
    }
    return this.core.replayText(text.trim(), this.targetLang.code, recordId);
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
    void this.reloadEngines();
  }

  triggerHaptic(durationMs: number = 30): void {
    try {
      vibrator.startVibration(
        { type: 'time', duration: durationMs },
        { id: 0, usage: 'touch' }
      ).catch(() => {});
    } catch (_err) {
      // ignore on devices without vibrator
    }
  }

  private clearSessionUndo(): void {
    if (this.undoTimerId >= 0) {
      clearTimeout(this.undoTimerId);
      this.undoTimerId = -1;
    }
    this.canUndoClear = false;
    this.core.discardUndo();
  }

  private startFreshSessionMeta(): void {
    this.cancelScheduledPersist();
    this.clearSessionUndo();
    this.clearPlaybackNotice();
    this.currentSessionId = `s_${Date.now()}_${Math.floor(Math.random() * 1000)}`;
    this.currentSessionCreatedAtMs = Date.now();
    this.currentSessionTitle = '';
    this.hasCustomSessionTitle = false;
  }

  private restoreLastSessionOnColdStart(savedLastId: string): void {
    let targetId: string = savedLastId.trim();
    let loaded: StoredSessionPayload | null = targetId.length > 0
      ? this.sessionStorage.loadSession(targetId)
      : null;
    if (loaded === null && this.sessions.length > 0) {
      targetId = this.sessions[0].id;
      loaded = this.sessionStorage.loadSession(targetId);
    }
    if (loaded !== null) {
      this.applyRestoredSession(loaded, false);
    } else {
      this.startFreshSessionMeta();
    }
  }

  private applyRestoredSession(loaded: StoredSessionPayload, persistLangPref: boolean): void {
    this.cancelScheduledPersist();
    this.clearSessionUndo();
    this.clearPlaybackNotice();
    this.currentSessionId = loaded.meta.id;
    this.currentSessionCreatedAtMs = loaded.meta.createdAtMs;
    this.currentSessionTitle = loaded.meta.title;
    this.hasCustomSessionTitle = true;
    this.sessionElapsedSec = Math.max(0, Math.floor(loaded.meta.durationSec));

    this.targetLang = findLanguageOption(loaded.meta.targetLangCode);
    this.pushConfigToCore();
    if (persistLangPref) {
      void this.storage.saveString('targetLangCode', this.targetLang.code);
    }
    void this.storage.saveString('lastSessionId', loaded.meta.id);

    const restored: SubtitleRecord[] = [];
    for (let i = 0; i < loaded.subtitles.length; i++) {
      const it: StoredSubtitleItem = loaded.subtitles[i];
      const rec: SubtitleRecord = new SubtitleRecord(
        it.id,
        it.role,
        it.detectedLang,
        it.originalText,
        it.translatedText,
        false,
        it.speakerId,
        null,
        null,
        it.timestampMs
      );
      if (it.sentences !== undefined && it.sentences.length > 0) {
        rec.sentences = it.sentences.map((st: StoredSubtitleSentenceItem): SubtitleSentenceItem =>
          new SubtitleSentenceItem(
            st.idx,
            st.source,
            st.translation,
            'done',
            st.speakerId,
            st.startSec,
            st.endSec,
            0
          )
        );
      } else if (it.role === 'OTHER' && it.originalText.trim().length > 0) {
        // 旧会话 JSON 兼容：无 sentences 字段时自动封装为单句项
        rec.sentences = [
          new SubtitleSentenceItem(
            0,
            it.originalText,
            it.translatedText !== null ? it.translatedText : '',
            'done',
            it.speakerId,
            0,
            0,
            0
          ),
        ];
      }
      restored.push(rec);
    }
    this.subtitles = restored;
    this.speakerProfiles = loaded.speakers.slice();
    this.skipSubtitlesPersistCount++;
    this.skipSpeakersPersistCount++;
    this.core.loadRecords(restored, loaded.speakers);
  }

  private deriveSessionTitle(): string {
    if (this.hasCustomSessionTitle && this.currentSessionTitle.trim().length > 0) {
      return this.currentSessionTitle.trim();
    }
    return deriveSmartSessionTitle(this.subtitles, this.currentSessionCreatedAtMs);
  }

  private cancelScheduledPersist(): void {
    this.persistGeneration++;
    if (this.persistTimerId >= 0) {
      clearTimeout(this.persistTimerId);
      this.persistTimerId = -1;
    }
  }

  private scheduleSessionPersist(): void {
    const owner: string = this.currentSessionId;
    if (this.suppressPersist || owner.length === 0 || this.deleting.has(owner) || this.subtitles.length === 0) {
      return;
    }
    this.cancelScheduledPersist();
    const generation: number = this.persistGeneration;
    this.persistTimerId = setTimeout(() => {
      if (this.persistGeneration === generation && this.currentSessionId === owner) {
        this.persistTimerId = -1;
        this.persistSessionIfCurrent(owner);
      }
    }, 800);
  }

  persistCurrentSessionNow(): boolean {
    this.cancelScheduledPersist();
    return this.persistSessionIfCurrent(this.currentSessionId);
  }

  private persistSessionIfCurrent(owner: string): boolean {
    if (this.suppressPersist || owner.length === 0 || owner !== this.currentSessionId ||
      this.deleting.has(owner) || this.subtitles.length === 0) {
      return true;
    }
    const title: string = this.deriveSessionTitle();
    try {
      this.sessionStorage.saveSession(
        owner, title, this.currentSessionCreatedAtMs, this.targetLang.code,
        this.subtitles, this.speakerProfiles, this.sessionElapsedSec
      );
      this.currentSessionTitle = title;
      this.sessions = this.sessionStorage.listSessions();
      void this.storage.saveString('lastSessionId', owner);
      return true;
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'Save session failed: %{public}s', JSON.stringify(err));
      this.showTransientNotice('保存对话失败，内容仍在当前页面，请重试', 'warn');
      return false;
    }
  }

  private applyEmptySession(): void {
    this.startFreshSessionMeta();
    this.sessionElapsedSec = 0;
    this.subtitles = [];
    this.speakerProfiles = [];
    this.skipSubtitlesPersistCount++;
    this.skipSpeakersPersistCount++;
    this.core.loadRecords([], []);
    void this.storage.saveString('lastSessionId', '');
  }

  createNewSession(): Promise<boolean> {
    this.revokeControlIntent();
    return this.sequence(async (): Promise<boolean> => {
      if (!this.isRunning && !this.captureStopPending && this.subtitles.length === 0) {
        this.showTransientNotice('当前已是空白对话', 'info', 1400);
        return true;
      }
      if (!(await this.stopOwned(true))) {
        return false;
      }
      this.applyEmptySession();
      return true;
    });
  }

  switchSession(sessionId: string): Promise<boolean> {
    if (sessionId === this.currentSessionId) {
      return Promise.resolve(true);
    }
    this.revokeControlIntent();
    return this.sequence(async (): Promise<boolean> => {
      if (sessionId === this.currentSessionId) {
        return true;
      }
      if (!(await this.stopOwned(true))) {
        return false;
      }
      const loaded: StoredSessionPayload | null = this.sessionStorage.loadSession(sessionId);
      if (loaded === null) {
        this.showTransientNotice('该对话记录已不存在', 'warn', 1600);
        this.sessions = this.sessionStorage.listSessions();
        return false;
      }
      this.applyRestoredSession(loaded, true);
      return true;
    });
  }

  renameSession(sessionId: string, newTitle: string): boolean {
    const clean: string = newTitle.trim();
    if (clean.length === 0 || this.deleting.has(sessionId)) {
      return false;
    }
    if (sessionId === this.currentSessionId && this.subtitles.length > 0) {
      const previous: string = this.currentSessionTitle;
      const wasCustom: boolean = this.hasCustomSessionTitle;
      this.currentSessionTitle = clean;
      this.hasCustomSessionTitle = true;
      if (this.persistCurrentSessionNow()) {
        return true;
      }
      this.currentSessionTitle = previous;
      this.hasCustomSessionTitle = wasCustom;
      return false;
    }
    try {
      this.sessions = this.sessionStorage.renameSession(sessionId, clean);
      if (sessionId === this.currentSessionId) {
        this.currentSessionTitle = clean;
        this.hasCustomSessionTitle = true;
      }
      return true;
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'Rename session failed: %{public}s', JSON.stringify(err));
      this.showTransientNotice('重命名失败，请重试', 'warn');
      return false;
    }
  }

  deleteSession(sessionId: string): Promise<boolean> {
    if (this.deleting.has(sessionId)) {
      return Promise.resolve(false);
    }
    this.deleting.add(sessionId);
    if (sessionId === this.currentSessionId) {
      this.revokeControlIntent();
      this.cancelScheduledPersist();
    }
    return this.sequence(async (): Promise<boolean> => {
      const active: boolean = sessionId === this.currentSessionId;
      try {
        if (active) {
          // Quiesce before unlink. In particular, never run the normal save-on-stop path.
          if (!(await this.stopOwned(false))) {
            return false;
          }
        }
        this.sessions = this.sessionStorage.deleteSession(sessionId);
        if (active) {
          this.applyEmptySession();
        }
        this.showTransientNotice('已删除对话记录', 'info', 1400);
        return true;
      } catch (err) {
        hilog.warn(DOMAIN, TAG, 'Delete session failed: %{public}s', JSON.stringify(err));
        const removed: boolean = err instanceof Error && SessionStorage.deleteBodyAlreadyRemoved(err);
        if (active && removed) {
          this.applyEmptySession();
        }
        this.sessions = this.sessionStorage.listSessions();
        this.showTransientNotice(removed ? '对话文件已移除，更新列表失败，请刷新后重试' : '删除对话失败，请重试', 'warn');
        return false;
      } finally {
        this.deleting.delete(sessionId);
      }
    });
  }

  searchSessions(query: string): InterpretationSessionMeta[] {
    return this.sessionStorage.searchSessions(query, this.sessions);
  }

  getSessionPayloadForExport(sessionId: string): StoredSessionPayload | null {
    if (sessionId === this.currentSessionId && this.subtitles.length > 0) {
      const storedSubs: StoredSubtitleItem[] = [];
      for (let i = 0; i < this.subtitles.length; i++) {
        const s: SubtitleRecord = this.subtitles[i];
        storedSubs.push({
          id: s.id,
          role: s.role,
          detectedLang: s.detectedLang,
          originalText: s.originalText,
          translatedText: s.translatedText,
          speakerId: s.speakerId,
          timestampMs: s.timestampMs,
        });
      }
      return {
        meta: {
          id: this.currentSessionId,
          title: this.deriveSessionTitle(),
          createdAtMs: this.currentSessionCreatedAtMs,
          updatedAtMs: Date.now(),
          targetLangCode: this.targetLang.code,
          itemCount: storedSubs.length,
          previewText: '',
          durationSec: this.sessionElapsedSec,
        },
        subtitles: storedSubs,
        speakers: this.speakerProfiles.slice(),
      };
    }
    return this.sessionStorage.loadSession(sessionId);
  }

  async copySessionToClipboard(sessionId: string, format: SessionExportFormat): Promise<boolean> {
    const payload: StoredSessionPayload | null = this.getSessionPayloadForExport(sessionId);
    if (payload === null || payload.subtitles.length === 0) {
      this.showTransientNotice('该对话暂无可复制内容', 'warn', 1600);
      return false;
    }
    const text: string = formatSessionExport(payload, format);
    if (text.trim().length === 0) {
      this.showTransientNotice('该对话暂无可复制内容', 'warn', 1600);
      return false;
    }
    try {
      const data: pasteboard.PasteData = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, text);
      await pasteboard.getSystemPasteboard().setData(data);
      this.triggerHaptic(12);
      this.showTransientNotice('已复制整场对话到剪贴板', 'ok', 1600);
      return true;
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'copySessionToClipboard failed: %{public}s', JSON.stringify(err));
      this.showTransientNotice('复制失败，请稍后重试', 'warn', 1800);
      return false;
    }
  }

  async exportSessionToFile(
    sessionId: string,
    format: SessionExportFormat,
    ext: 'txt' | 'md'
  ): Promise<boolean> {
    if (this.context === null) {
      return false;
    }
    const payload: StoredSessionPayload | null = this.getSessionPayloadForExport(sessionId);
    if (payload === null || payload.subtitles.length === 0) {
      this.showTransientNotice('该对话暂无可导出内容', 'warn', 1600);
      return false;
    }
    const content: string = formatSessionExport(payload, format);
    const filename: string = buildExportFilename(payload.meta.title, ext);
    try {
      const docPicker: picker.DocumentViewPicker = new picker.DocumentViewPicker(this.context);
      const saveOpts: picker.DocumentSaveOptions = new picker.DocumentSaveOptions();
      saveOpts.newFileNames = [filename];
      saveOpts.fileSuffixChoices = ext === 'md' ? ['Markdown|.md', '纯文本|.txt'] : ['纯文本|.txt', 'Markdown|.md'];
      const uris: Array<string> = await docPicker.save(saveOpts);
      if (uris.length === 0) {
        return false;
      }
      const file: fileIo.File = fileIo.openSync(
        uris[0],
        fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.TRUNC
      );
      try {
        fileIo.writeSync(file.fd, content);
      } finally {
        fileIo.closeSync(file);
      }
      this.triggerHaptic(14);
      this.showTransientNotice(`已导出 ${filename}`, 'ok', 2000);
      return true;
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'exportSessionToFile failed: %{public}s', JSON.stringify(err));
      this.showTransientNotice('导出取消或写入失败', 'warn', 1800);
      return false;
    }
  }

  onAppForeground(): void {
    this.uiPreviewSuppressed = false;
    this.core.setUiPreviewSuppressed(false);
  }

  onAppBackground(): void {
    this.uiPreviewSuppressed = true;
    this.core.setUiPreviewSuppressed(true);
  }

  handleMemoryLevel(level: AbilityConstant.MemoryLevel): void {
    const severe: boolean = level >= AbilityConstant.MemoryLevel.MEMORY_LEVEL_LOW;
    hilog.warn(DOMAIN, TAG, 'System memory pressure level=%{public}d severe=%{public}s', level, String(severe));
    this.core.handleMemoryPressure(severe);
    if (severe && this.isRunning && !this.isMuted) {
      this.showTransientNotice('系统内存紧张，已暂停当前播报以保障实时识别', 'warn', 3200);
    }
  }

  dispose(): Promise<void> {
    this.abilityEpoch++;
    this.revokeControlIntent();
    this.initialized = false;
    this.stopElapsedTimer();
    this.cancelScheduledPersist();
    this.clearSessionUndo();
    this.clearPlaybackNotice();
    if (this.noticeTimerId >= 0) {
      clearTimeout(this.noticeTimerId);
      this.noticeTimerId = -1;
    }
    this.transientNotice = '';
    this.modelRepairActionVisible = false;
    this.thermalMon.stop();
    return this.sequence(async (): Promise<void> => {
      await this.stopOwned(true);
      if (this.captureStopPending && !(await this.stopOwned(true))) {
        // Keep the actual native handle for a later explicit stop, disposal or re-initialization.
        return;
      }
      if (this.coreFlight !== null) {
        await this.coreFlight;
      }
      await this.core.waitIdle();
      if (this.ttsFlight !== null) {
        await this.ttsFlight;
      }
      this.core.release();
      this.enginesReady = false;
      this.context = null;
    });
  }
}

export const interpreterStore: InterpreterAppStore = new InterpreterAppStore();
