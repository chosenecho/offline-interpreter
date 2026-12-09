import { abilityAccessCtrl, bundleManager, common, Permissions } from '@kit.AbilityKit';
import { window } from '@kit.ArkUI';
import { pasteboard } from '@kit.BasicServicesKit';
import { fileIo, picker } from '@kit.CoreFileKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { vibrator } from '@kit.SensorServiceKit';
import {
  AsrEngineAdapter,
  SegmenterEngineAdapter,
  SpeakerEngineAdapter,
  TranslatorEngineAdapter,
  VadWatchdogAdapter,
} from '../ai/AiEngines';
import { InterpretationPipeline, SessionClearSnapshot } from '../ai/InterpretationPipeline';
import { TtsEngine } from '../ai/TtsEngine';
import { OfflineModelManager } from '../download/OfflineModelManager';
import {
  AudioRouteInfo,
  EngineStatusSummary,
  findKokoroEnVoice,
  findKokoroZhVoice,
  findLanguageOption,
  findSensitivityConfig,
  findSpeechSpeedConfig,
  findVadSegmentationConfig,
  InterpretationSessionMeta,
  KokoroVoiceOption,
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
  SubtitleRecord,
  TargetLangCode,
  ThermalTier,
  VadSegmentationConfig,
  VadSegmentationPresetId,
} from '../model/InterpreterModels';
import { AudioRouteController } from '../system/AudioRouteController';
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
  @Trace public isMuted: boolean = false;
  @Trace public liveAudioLevel: number = 0;
  @Trace public sessionElapsedSec: number = 0;
  @Trace public playingSubtitleId: number | null = null;
  @Trace public transientNotice: string = '';
  @Trace public transientNoticeKind: 'info' | 'warn' | 'ok' = 'info';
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
  @Trace public zhVoice: KokoroVoiceOption = findKokoroZhVoice('zf_001');
  @Trace public enVoice: KokoroVoiceOption = findKokoroEnVoice('af_maple');
  @Trace public previewingVoiceId: string = '';
  @Trace public largeSubtitleFont: boolean = false;
  @Trace public showLatencyDebug: boolean = false;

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
  @Trace public totalRequiredMb: number = 2492;
  @Trace public completedRequiredMb: number = 0;
  @Trace public isDownloadingAny: boolean = false;
  @Trace public modelVersionTick: number = 0;

  public readonly modelManager: OfflineModelManager = new OfflineModelManager();
  private readonly storage: VoiceprintStorage = new VoiceprintStorage();
  private readonly sessionStorage: SessionStorage = new SessionStorage();
  private readonly routeCtrl: AudioRouteController = new AudioRouteController();
  private readonly bgCtrl: BackgroundSessionController = new BackgroundSessionController();
  private readonly thermalMon: ThermalMonitor = new ThermalMonitor();

  private readonly vadWatchdog: VadWatchdogAdapter = new VadWatchdogAdapter();
  private readonly segmenterEngine: SegmenterEngineAdapter = new SegmenterEngineAdapter();
  private readonly asrEngine: AsrEngineAdapter = new AsrEngineAdapter();
  private readonly speakerEngine: SpeakerEngineAdapter = new SpeakerEngineAdapter();
  private readonly translatorEngine: TranslatorEngineAdapter = new TranslatorEngineAdapter();
  private readonly ttsEngine: TtsEngine = new TtsEngine();

  private context: common.UIAbilityContext | null = null;
  private pipeline: InterpretationPipeline | null = null;
  private lastClearSnapshot: SessionClearSnapshot | null = null;
  private undoTimerId: number = -1;
  private elapsedTimerId: number = -1;
  private noticeTimerId: number = -1;
  private persistTimerId: number = -1;
  private currentSessionCreatedAtMs: number = Date.now();
  private hasCustomSessionTitle: boolean = false;
  private suppressPersist: boolean = false;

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
    this.sessionStorage.init(context);
    this.modelManager.init(context);
    this.sessions = this.sessionStorage.listSessions();

    const saved: PersistedUiSettings = this.storage.loadSettings();
    this.largeSubtitleFont = saved.largeSubtitleFont;
    this.showLatencyDebug = saved.showLatencyDebug;
    this.speechSpeed = findSpeechSpeedConfig(saved.speechSpeedId);
    this.zhVoice = findKokoroZhVoice(saved.zhVoiceId);
    this.enVoice = findKokoroEnVoice(saved.enVoiceId);
    this.ttsEngine.setVoices(this.zhVoice.sid, this.enVoice.sid);
    this.multiSpeakerEnabled = saved.multiSpeakerEnabled;
    this.targetLang = findLanguageOption(saved.targetLangCode);
    this.lockedSourceLang = normalizeSourceLangLock(saved.lockedSourceLang);
    this.asrHotwords = saved.asrHotwords;
    this.vadSegmentation = findVadSegmentationConfig(saved.vadSegmentationId);
    this.vadWatchdog.setPreset(this.vadSegmentation);
    this.sensitivity = findSensitivityConfig(saved.sensitivityId);
    this.voiceprintEnabled = saved.voiceprintEnabled;
    this.hasVoiceprint = this.storage.hasVoiceprint();
    this.routeInfo = this.routeCtrl.getRouteInfo();

    this.pipeline = new InterpretationPipeline(
      this.routeCtrl,
      this.vadWatchdog,
      this.segmenterEngine,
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
          this.scheduleSessionPersist();
        },
        onSpeakersChanged: (profiles: SessionSpeakerItem[]): void => {
          this.speakerProfiles = profiles;
          this.scheduleSessionPersist();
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
    this.pipeline.setSelfVoiceprints(this.storage.loadVoiceprints());
    this.pipeline.setVoiceprintEnabled(this.voiceprintEnabled);
    this.pipeline.setMultiSpeakerEnabled(this.multiSpeakerEnabled);
    this.pipeline.setLockedSourceLang(this.lockedSourceLang);
    this.pipeline.setHotwordsCsv(this.asrHotwords);

    // 冷启动自动恢复上次打开的历史会话（本地无记录时保持空白新会话）
    this.restoreLastSessionOnColdStart(saved.lastSessionId);

    this.modelManager.addListener((_states: Map<string, ModelDownloadStatus>) => {
      this.syncModelProgress();
    });
    this.syncModelProgress();

    this.thermalMon.start((tier: ThermalTier) => {
      const prev: ThermalTier = this.thermalTier;
      this.thermalTier = tier;
      this.pipeline?.setThermalTier(tier);
      if (this.initialized && prev !== tier && tier === 'HOT') {
        this.showTransientNotice('机身偏热，已自动切为仅字幕保护', 'warn');
      }
    });

    await this.checkMicPermission();
    this.initialized = true;
    await this.reloadEngines();
  }

  attachWindow(mainWin: window.Window): void {
    this.bgCtrl.setMainWindow(mainWin);
  }

  refreshRouteInfo(): void {
    this.routeInfo = this.routeCtrl.getRouteInfo();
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

  async reloadEngines(): Promise<void> {
    if (this.loadingEngines) {
      return;
    }
    this.loadingEngines = true;
    try {
      this.modelManager.refreshStates();
      this.vadWatchdog.init(this.modelManager);
      await this.segmenterEngine.init(this.modelManager);
      await this.asrEngine.init(this.modelManager);
      await this.speakerEngine.init(this.modelManager);
      await this.translatorEngine.init(this.modelManager);
      await this.ttsEngine.initialize(this.modelManager);
      this.ttsEngine.setVoices(this.zhVoice.sid, this.enVoice.sid);
      this.enginesReady = this.translatorEngine.isReady() || this.asrEngine.isReady();
      this.engineStatus = {
        segmenterBackend: this.segmenterEngine.getBackendLabel(),
        asrBackend: this.asrEngine.getBackendLabel(),
        speakerBackend: this.speakerEngine.getBackendLabel(),
        translatorBackend: this.translatorEngine.getBackendLabel(),
        ttsBackend: this.ttsEngine.getBackendLabel(),
      };
      this.routeInfo = this.routeCtrl.getRouteInfo();
    } finally {
      this.loadingEngines = false;
    }
  }

  showTransientNotice(message: string, kind: 'info' | 'warn' | 'ok' = 'info', durationMs: number = 2600): void {
    this.transientNotice = message;
    this.transientNoticeKind = kind;
    if (this.noticeTimerId >= 0) {
      clearTimeout(this.noticeTimerId);
    }
    this.noticeTimerId = setTimeout(() => {
      this.transientNotice = '';
      this.noticeTimerId = -1;
    }, durationMs);
  }

  async startInterpreting(): Promise<boolean> {
    if (this.isRunning) {
      return true;
    }
    if (!this.hasMicPermission) {
      const granted: boolean = await this.requestMicPermission();
      if (!granted) {
        this.showTransientNotice('请先授予麦克风权限', 'warn');
        return false;
      }
    }
    if (!this.enginesReady) {
      await this.reloadEngines();
    }
    if (this.pipeline === null) {
      return false;
    }

    const ok: boolean = await this.pipeline.start();
    if (!ok) {
      this.showTransientNotice('麦克风启动失败，请检查权限', 'warn');
      return false;
    }
    this.isRunning = true;
    this.isPaused = false;
    this.startElapsedTimer();
    await this.bgCtrl.startSession(
      {
        onPlayRequested: (): void => {
          this.setPaused(false);
        },
        onPauseRequested: (): void => {
          this.setPaused(true);
        },
      },
      `实时同传 · 目标语 ${this.targetLang.displayName}`
    );
    return true;
  }

  async stopInterpreting(): Promise<void> {
    if (!this.isRunning) {
      return;
    }
    this.stopElapsedTimer();
    this.isRunning = false;
    this.isPaused = false;
    this.liveAudioLevel = 0;
    if (this.pipeline !== null) {
      await this.pipeline.stop();
    }
    await this.bgCtrl.stopSession();
    this.persistCurrentSessionNow();
  }

  togglePause(): void {
    if (!this.isRunning) {
      return;
    }
    this.setPaused(!this.isPaused);
  }

  setPaused(paused: boolean): void {
    this.isPaused = paused;
    this.pipeline?.setPaused(paused);
    if (paused) {
      this.persistCurrentSessionNow();
    }
    this.bgCtrl.updatePlaybackState(!paused, paused ? '同传已暂停' : `实时同传 · ${this.targetLang.displayName}`);
  }

  toggleMute(): void {
    this.isMuted = !this.isMuted;
    this.pipeline?.setMuted(this.isMuted);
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
    this.pipeline?.setTargetLang(this.targetLang);
    await this.storage.saveString('targetLangCode', code);
    if (this.subtitles.length > 0) {
      this.scheduleSessionPersist();
    }
  }

  async selectLockedSourceLang(code: SourceLangLockCode): Promise<void> {
    this.lockedSourceLang = normalizeSourceLangLock(code);
    this.pipeline?.setLockedSourceLang(this.lockedSourceLang);
    await this.storage.saveString('lockedSourceLang', this.lockedSourceLang);
  }

  async setAsrHotwords(csv: string): Promise<void> {
    this.asrHotwords = csv.trim();
    this.pipeline?.setHotwordsCsv(this.asrHotwords);
    await this.storage.saveString('asrHotwords', this.asrHotwords);
  }

  async selectVadSegmentation(presetId: VadSegmentationPresetId): Promise<void> {
    this.vadSegmentation = findVadSegmentationConfig(presetId);
    this.vadWatchdog.setPreset(this.vadSegmentation);
    await this.storage.saveString('vadSegmentationId', presetId);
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

  async selectZhVoice(id: string): Promise<void> {
    this.zhVoice = findKokoroZhVoice(id);
    this.ttsEngine.setVoices(this.zhVoice.sid, this.enVoice.sid);
    await this.storage.saveString('zhVoiceId', this.zhVoice.id);
  }

  async selectEnVoice(id: string): Promise<void> {
    this.enVoice = findKokoroEnVoice(id);
    this.ttsEngine.setVoices(this.zhVoice.sid, this.enVoice.sid);
    await this.storage.saveString('enVoiceId', this.enVoice.id);
  }

  async previewVoice(voice: KokoroVoiceOption): Promise<void> {
    if (!this.ttsEngine.isReady()) {
      this.showTransientNotice('请先在离线语音包中下载语音播报包', 'warn', 2000);
      return;
    }
    this.previewingVoiceId = voice.id;
    try {
      const ok: boolean = await this.ttsEngine.previewVoice(voice, this.speechSpeed.rate, this.routeCtrl);
      if (!ok) {
        this.showTransientNotice('音色试听失败，请检查语音包完整性', 'warn', 1800);
      }
    } finally {
      if (this.previewingVoiceId === voice.id) {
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

  /**
   * 7 秒双语本人声纹录入：前后两段分别提取 L2 声纹锚点，防止单 3s 窗丢弃另一语种。
   */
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
    this.enrollStatus = '正在采集 7 秒双语朗读，请保持正常音量...';

    try {
      const clip: Float32Array = await this.routeCtrl.recordClip(7000, (prog: number, rms: number) => {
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
        this.enrollStatus = '环境过安静未检测到人声，请重试';
        return false;
      }

      const anchors: Float32Array[] = await this.speakerEngine.extractBilingualAnchors(clip);
      if (anchors.length === 0) {
        this.enrollError = true;
        this.enrollStatus = '声纹提取失败，请检查 CAM++ 模型文件';
        return false;
      }
      this.storage.saveVoiceprints(anchors);
      this.pipeline?.setSelfVoiceprints(anchors);
      this.hasVoiceprint = true;
      this.enrollProgress = 1.0;
      this.enrollStatus = '已记住你的声音（录音已销毁，不会保存）';
      this.triggerHaptic(35);
      return true;
    } finally {
      this.enrolling = false;
    }
  }

  deleteSelfVoiceprint(): void {
    this.storage.deleteVoiceprint();
    this.pipeline?.setSelfVoiceprints([]);
    this.hasVoiceprint = false;
    this.enrollStatus = '已删除你的声音记录';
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
    this.persistCurrentSessionNow();
  }

  mergeSpeakers(fromId: string, intoId: string): void {
    this.pipeline?.mergeSpeakers(fromId, intoId);
    this.persistCurrentSessionNow();
  }

  async replaySubtitle(record: SubtitleRecord): Promise<boolean> {
    if (this.pipeline === null || record.translatedText === null) {
      return false;
    }
    return this.pipeline.replayText(record.translatedText, this.targetLang, record.id);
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

  private startFreshSessionMeta(): void {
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
    this.currentSessionId = loaded.meta.id;
    this.currentSessionCreatedAtMs = loaded.meta.createdAtMs;
    this.currentSessionTitle = loaded.meta.title;
    this.hasCustomSessionTitle = true;
    this.sessionElapsedSec = Math.max(0, Math.floor(loaded.meta.durationSec));

    this.targetLang = findLanguageOption(loaded.meta.targetLangCode);
    this.pipeline?.setTargetLang(this.targetLang);
    if (persistLangPref) {
      void this.storage.saveString('targetLangCode', this.targetLang.code);
    }
    void this.storage.saveString('lastSessionId', loaded.meta.id);

    const restored: SubtitleRecord[] = [];
    for (let i = 0; i < loaded.subtitles.length; i++) {
      const it: StoredSubtitleItem = loaded.subtitles[i];
      restored.push(new SubtitleRecord(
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
      ));
    }
    this.suppressPersist = true;
    try {
      this.pipeline?.loadSessionRecords(restored, loaded.speakers);
    } finally {
      this.suppressPersist = false;
    }
  }

  private deriveSessionTitle(): string {
    if (this.hasCustomSessionTitle && this.currentSessionTitle.trim().length > 0) {
      return this.currentSessionTitle.trim();
    }
    return deriveSmartSessionTitle(this.subtitles, this.currentSessionCreatedAtMs);
  }

  private scheduleSessionPersist(): void {
    if (this.suppressPersist || this.subtitles.length === 0) {
      return;
    }
    if (this.persistTimerId >= 0) {
      clearTimeout(this.persistTimerId);
    }
    this.persistTimerId = setTimeout(() => {
      this.persistTimerId = -1;
      this.persistCurrentSessionNow();
    }, 800);
  }

  persistCurrentSessionNow(): void {
    if (this.persistTimerId >= 0) {
      clearTimeout(this.persistTimerId);
      this.persistTimerId = -1;
    }
    if (this.suppressPersist || this.currentSessionId.length === 0 || this.subtitles.length === 0) {
      return;
    }
    const title: string = this.deriveSessionTitle();
    this.currentSessionTitle = title;
    this.sessionStorage.saveSession(
      this.currentSessionId,
      title,
      this.currentSessionCreatedAtMs,
      this.targetLang.code,
      this.subtitles,
      this.speakerProfiles,
      this.sessionElapsedSec
    );
    this.sessions = this.sessionStorage.listSessions();
    void this.storage.saveString('lastSessionId', this.currentSessionId);
  }

  async createNewSession(): Promise<void> {
    if (!this.isRunning && this.subtitles.length === 0) {
      this.showTransientNotice('当前已是空白对话', 'info', 1400);
      return;
    }
    this.persistCurrentSessionNow();
    if (this.isRunning) {
      await this.stopInterpreting();
    }
    this.startFreshSessionMeta();
    this.sessionElapsedSec = 0;
    this.suppressPersist = true;
    try {
      this.pipeline?.loadSessionRecords([], []);
    } finally {
      this.suppressPersist = false;
    }
    void this.storage.saveString('lastSessionId', '');
  }

  async switchSession(sessionId: string): Promise<void> {
    if (sessionId === this.currentSessionId) {
      return;
    }
    this.persistCurrentSessionNow();
    if (this.isRunning) {
      await this.stopInterpreting();
    }
    const loaded: StoredSessionPayload | null = this.sessionStorage.loadSession(sessionId);
    if (loaded === null) {
      this.showTransientNotice('该对话记录已不存在', 'warn', 1600);
      this.sessions = this.sessionStorage.listSessions();
      return;
    }
    this.applyRestoredSession(loaded, true);
  }

  renameSession(sessionId: string, newTitle: string): void {
    const clean: string = newTitle.trim();
    if (clean.length === 0) {
      return;
    }
    if (sessionId === this.currentSessionId) {
      this.currentSessionTitle = clean;
      this.hasCustomSessionTitle = true;
      if (this.subtitles.length > 0) {
        this.persistCurrentSessionNow();
        return;
      }
    }
    this.sessions = this.sessionStorage.renameSession(sessionId, clean);
  }

  async deleteSession(sessionId: string): Promise<void> {
    this.sessions = this.sessionStorage.deleteSession(sessionId);
    if (sessionId === this.currentSessionId) {
      if (this.isRunning) {
        await this.stopInterpreting();
      }
      this.startFreshSessionMeta();
      this.sessionElapsedSec = 0;
      this.suppressPersist = true;
      try {
        this.pipeline?.loadSessionRecords([], []);
      } finally {
        this.suppressPersist = false;
      }
      void this.storage.saveString('lastSessionId', '');
    }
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

  dispose(): void {
    this.persistCurrentSessionNow();
    this.stopElapsedTimer();
    this.thermalMon.stop();
    this.segmenterEngine.release();
    this.asrEngine.release();
    this.speakerEngine.release();
    this.translatorEngine.release();
    this.ttsEngine.release();
  }
}

export const interpreterStore: InterpreterAppStore = new InterpreterAppStore();
