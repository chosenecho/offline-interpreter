import { VoiceprintFiles, VoiceprintStorage } from '../main/ets/system/VoiceprintStorage';
import { describe, expect, it } from '@ohos/hypium';
import { CoreSessionEventCallbacks, NativeCoreSessionBridge } from '../main/ets/ai/NativeCoreSessionBridge';
import { AudioRouteInfo, InterpretationSessionMeta, SessionSpeakerItem, StoredSessionPayload, StoredSubtitleItem,
  SubtitleRecord, TargetLangCode, VadSegmentationPresetId } from '../main/ets/model/InterpreterModels';
import { SessionControl } from '../main/ets/model/SessionControl';
import { SessionRange, libraryPreview, libraryDuration, LibraryFilter, matchLines, sessionMatch } from '../main/ets/model/SessionLibrary';
import { deriveSmartSessionTitle, sessionSummary } from '../main/ets/model/SessionUtils';
import { BackgroundSessionController, MediaControlHooks } from '../main/ets/system/BackgroundSessionController';
import { SessionChange, SessionStorage } from '../main/ets/system/SessionStorage';
import { InterpreterAppStore } from '../main/ets/viewmodel/InterpreterState';

class History extends SessionStorage {
  writes: string[] = [];
  saved: Map<string, StoredSessionPayload> = new Map<string, StoredSessionPayload>();
  failDelete: boolean = false;
  failSave: boolean = false;
  trash: string[] = [];
  organize(ids: string[], change: SessionChange): InterpretationSessionMeta[] {
    if (change.trashed === true) this.trash = this.trash.concat(ids);
    if (change.trashed === false) this.trash = this.trash.filter((id: string): boolean => !ids.includes(id));
    return ids.map((id: string): InterpretationSessionMeta => this.fixture(id).meta);
  }

  loadSession(id: string): StoredSessionPayload | null {
    if (id === 'missing') return null;
    const data = this.saved.get(id) ?? this.fixture(id);
    data.meta.trashed = this.trash.includes(id);
    return data;
  }

  fixture(id: string): StoredSessionPayload {
    return {
      meta: { id, trashed: this.trash.includes(id), title: 'Meeting', createdAtMs: 1, updatedAtMs: 2, durationSec: 180,
        targetLangCode: 'zh', previewText: 'Hello', itemCount: 1 },
      subtitles: [{ id: 1, role: 'OTHER', detectedLang: 'en', originalText: 'Hello',
        translatedText: '你好', speakerId: null, timestampMs: 1 }],
      speakers: [],
    };
  }

  saveSession(id: string, title: string, created: number, lang: TargetLangCode,
    records: SubtitleRecord[], speakers: SessionSpeakerItem[], duration: number = 0): InterpretationSessionMeta {
    if (this.failSave) throw new Error('save failed');
    this.writes.push(id);
    const data = this.fixture(id);
    data.subtitles = records.map((r: SubtitleRecord): StoredSubtitleItem => ({
      id: r.id, role: r.role, detectedLang: r.detectedLang, originalText: r.originalText,
      translatedText: r.translatedText, speakerId: r.speakerId, timestampMs: r.timestampMs,
    }));
    this.saved.set(id, data);
    return data.meta;
  }

  listSessions(): InterpretationSessionMeta[] { return []; }

  deleteSession(id: string): InterpretationSessionMeta[] {
    if (this.failDelete) throw new Error('delete failed');
    return [];
  }
}

class LocalCore extends NativeCoreSessionBridge {
  private events: CoreSessionEventCallbacks;
  private previous: SubtitleRecord[] = [];

  constructor(events: CoreSessionEventCallbacks) {
    super(events);
    this.events = events;
  }

  queryRouteInfo(): AudioRouteInfo {
    return { builtInMicName: null, isBuiltInMicAvailable: false, isMicLocked: false };
  }

  loadRecords(records: SubtitleRecord[], speakers: SessionSpeakerItem[]): void {
    this.previous = records;
    this.events.onSubtitlesChanged(records);
    this.events.onSpeakersChanged(speakers);
  }

  clearWithUndo(): boolean { this.events.onSubtitlesChanged([]); return true; }
  undoClear(): boolean { this.events.onSubtitlesChanged(this.previous, true); return true; }
  setPaused(paused: boolean): Promise<boolean> { return Promise.resolve(true); }
  startMic(id: string): Promise<boolean> { return Promise.resolve(id.length > 0); }
}

class LocalBackground extends BackgroundSessionController {
  hooks: MediaControlHooks | null = null;
  async startSession(hooks: MediaControlHooks, statusSubtitle: string): Promise<void> {
    this.hooks = hooks;
  }
}

class LocalStore extends InterpreterAppStore {
  granted: boolean = true;
  checkMicPermission(): Promise<boolean> { return Promise.resolve(this.granted); }
  requestMicPermission(): Promise<boolean> { return Promise.resolve(false); }
}

class ReplayLaunchStore extends LocalStore {
  launches: string[] = [];
  async runOfflineReplayBenchmark(filter: string = 'all', lang: string = '', tts: boolean = false,
    preset: VadSegmentationPresetId | null = null): Promise<void> {
    this.launches.push([filter, lang, String(tts), preset ?? 'default'].join('|'));
  }
}

class MemoryFiles extends VoiceprintFiles {
  paths: Set<string> = new Set<string>(['dir/self_voiceprint.bin', 'dir/self_voiceprint_alt.bin']);
  blocked: string = '';
  ignoreRemove: boolean = false;
  unreadable: boolean = false;
  exists(path: string): boolean {
    if (this.unreadable) throw new Error('read failed');
    return this.paths.has(path);
  }
  mark(path: string): void { this.paths.add(path); }
  remove(path: string): void {
    if (path === this.blocked) throw new Error('busy');
    if (!this.ignoreRemove) this.paths.delete(path);
  }
}

function readyStore(history: History, background: LocalBackground = new LocalBackground()): LocalStore {
  const store = new LocalStore(history, (events: CoreSessionEventCallbacks): LocalCore => new LocalCore(events), background);
  store.initialized = true;
  store.interpretationModelsInstalled = true;
  store.enginesReady = true;
  store.hasMicPermission = true;
  return store;
}

export default function sessionLifecycleTest(): void {
  describe('SessionLifecycle', () => {
    it('remembersPartialDeletionAndRetriesBothAnchors', 0, () => {
      const files = new MemoryFiles();
      files.blocked = 'dir/self_voiceprint_alt.bin';
      const storage = new VoiceprintStorage(files, 'dir');
      const store = new InterpreterAppStore(new History(), (events: CoreSessionEventCallbacks): LocalCore =>
        new LocalCore(events), new LocalBackground(), storage);
      store.hasVoiceprint = true;
      expect(store.deleteSelfVoiceprint()).assertFalse();
      expect(store.voiceprintDeletePending && store.enrollError).assertTrue();
      expect(store.hasVoiceprint).assertFalse();
      expect(files.paths.has('dir/self_voiceprint.bin')).assertFalse();
      const reopened = new VoiceprintStorage(files, 'dir');
      expect(reopened.deletionState()).assertEqual('pending');
      expect(reopened.hasVoiceprint()).assertTrue();
      expect(reopened.loadVoiceprints().length).assertEqual(0);
      files.blocked = '';
      expect(store.deleteSelfVoiceprint()).assertTrue();
      expect(store.voiceprintDeletePending || store.enrollError).assertFalse();
      expect(files.paths.size).assertEqual(0);
      expect(reopened.deleteVoiceprint()).assertTrue();
    });

    it('checksPostconditionsAndAttemptsAlternateAfterPrimaryFailure', 0, () => {
      const files = new MemoryFiles();
      const storage = new VoiceprintStorage(files, 'dir');
      files.ignoreRemove = true;
      expect(storage.deleteVoiceprint()).assertFalse();
      files.ignoreRemove = false;
      files.blocked = 'dir/self_voiceprint.bin';
      expect(storage.deleteVoiceprint()).assertFalse();
      expect(files.paths.has('dir/self_voiceprint_alt.bin')).assertFalse();
      expect(new VoiceprintStorage().deleteVoiceprint()).assertFalse();
    });

    it('doesNotTreatAnUnreadableMarkerAsConsentToDelete', 0, () => {
      const files = new MemoryFiles();
      files.unreadable = true;
      const storage = new VoiceprintStorage(files, 'dir');
      expect(storage.deletionState()).assertEqual('unknown');
      expect(storage.loadVoiceprints().length).assertEqual(0);
      expect(files.paths.size).assertEqual(2);
    });

    it('rejectsInvalidReplayRequestsBeforeDispatch', 0, () => {
      const store = new ReplayLaunchStore();
      store.initialized = true;
      store.handleLaunchWant({});
      store.handleLaunchWant({ parameters: { replayFile: ' ' } });
      store.handleLaunchWant({ parameters: { replayFile: 'all', replayVadPreset: 'LONG' } });
      store.handleLaunchWant({ parameters: { replayFile: 'clip', replayVadPreset: 'FAST' } });
      store.handleLaunchWant({ parameters: { replayFile: '../clip.pcm', replayVadPreset: 'FAST' } });
      store.handleLaunchWant({ parameters: { replayFile: 'clip.pcm', replayVadPreset: 'UNKNOWN' } });
      store.isReplayingBenchmark = true;
      store.handleLaunchWant({ parameters: { replayFile: 'clip.wav', replayVadPreset: 'LONG' } });
      expect(store.launches.length).assertEqual(0);
    });

    it('dispatchesOneFileWithExplicitPresetAndNoStickyOverride', 0, () => {
      const store = new ReplayLaunchStore();
      store.initialized = true;
      store.handleLaunchWant({ parameters: { replayFile: ' a.pcm ', replayTargetLang: ' zh ', replayVadPreset: 'FAST' } });
      store.handleLaunchWant({ parameters: { replayFile: 'a.wav', replayVadPreset: 'BALANCED', replayEnableTts: true } });
      store.handleLaunchWant({ parameters: { replayFile: 'b.WAV', replayVadPreset: 'LONG', replayEnableTts: ' TRUE ' } });
      store.handleLaunchWant({ parameters: { replayFile: 'all' } });
      expect(store.launches.join(',')).assertEqual('a.pcm|zh|false|FAST,a.wav||true|BALANCED,b.WAV||true|LONG,all||false|default');
    });

    it('rejectsCaptureAndVoiceEnrollmentDuringFileReplay', 0, async () => {
      const store = readyStore(new History());
      store.isReplayingBenchmark = true;
      expect(await store.startInterpreting('')).assertFalse();
      expect(await store.enrollSelfVoiceprint()).assertFalse();
      expect(store.isRunning).assertFalse();
      expect(store.enrolling).assertFalse();
      store.isReplayingBenchmark = false;
      store.granted = false;
      expect(await store.enrollSelfVoiceprint()).assertFalse();
      expect(store.enrollError).assertTrue();
      expect(store.enrolling).assertFalse();
    });

    it('restoresTitleAndRefusesTrashAfterFailedSave', 0, async () => {
      const history = new History();
      const store = readyStore(history);
      expect(await store.switchSession('one')).assertTrue();
      expect(store.renameSession('one', '  ')).assertFalse();
      expect(store.renameSession('one', '  合成记录  ')).assertTrue();
      expect(store.currentSessionTitle).assertEqual('合成记录');
      history.failSave = true;
      expect(store.renameSession('one', '未保存')).assertFalse();
      expect(store.currentSessionTitle).assertEqual('合成记录');
      expect(await store.organizeSessions(['one'], { trashed: true })).assertFalse();
      expect(history.trash.length).assertEqual(0);
    });

    it('rejectsConcurrentDeleteAndRetriesTheFailedOperation', 0, async () => {
      const history = new History();
      const store = readyStore(history);
      history.failDelete = true;
      const first = store.deleteSession('other');
      expect(store.renameSession('other', '无效')).assertFalse();
      expect(await store.deleteSession('other')).assertFalse();
      expect(await first).assertFalse();
      history.failDelete = false;
      expect(await store.deleteSession('other')).assertTrue();
    });

    it('checksCurrentPermissionBeforeStartingOrResuming', 0, async () => {
      const store = readyStore(new History());
      store.granted = false;
      expect(await store.startInterpreting('')).assertFalse();
      store.granted = true;
      expect(await store.startInterpreting('')).assertTrue();
      await store.setPaused(true);
      store.granted = false;
      await store.setPaused(false);
      expect(store.isPaused).assertTrue();
      await store.recheckCapturePermission();
      expect(store.isRunning).assertFalse();
    });

    it('reloadsClearedHistoryBeforeAppendingToTheSameOwner', 0, async () => {
      const history = new History();
      const store = readyStore(history);
      await store.switchSession('A');
      store.clearSubtitlesWithUndo();
      store.canUndoClear = false;
      expect(store.subtitles.length).assertEqual(0);
      expect(store.readSessionSnapshot('A')?.subtitles[0].originalText).assertEqual('Hello');
      expect(await store.switchSession('A')).assertTrue();
      expect(await store.startInterpreting('A')).assertTrue();
      store.subtitles = store.subtitles.concat([new SubtitleRecord(2, 'OTHER', 'en', 'New')]);
      await store.stopInterpreting();
      const restored = readyStore(history);
      expect(await restored.switchSession('A')).assertTrue();
      expect(restored.subtitles.length).assertEqual(2);
      expect(restored.subtitles[0].originalText).assertEqual('Hello');
      expect(restored.subtitles[1].originalText).assertEqual('New');
    });

    it('keepsMediaControlsAfterRejectedSwitches', 0, async () => {
      const history = new History();
      const background = new LocalBackground();
      const store = readyStore(history, background);
      await store.switchSession('A');
      expect(await store.startInterpreting('A')).assertTrue();
      history.trash.push('B');
      for (const id of ['B', 'missing']) {
        expect(await store.switchSession(id)).assertFalse();
        background.hooks?.onPauseRequested();
        // The same-owner operation waits for the queued media command.
        await store.switchSession('A');
        expect(store.isPaused).assertTrue();
        background.hooks?.onPlayRequested();
        await store.switchSession('A');
        expect(store.isPaused).assertFalse();
      }
      await store.stopInterpreting();
    });

    it('refreshesLiveMatchesWithoutChangingTheQuery', 0, () => {
      const store = readyStore(new History());
      store.currentSessionId = 'A';
      store.subtitles = [new SubtitleRecord(1, 'OTHER', 'en', 'Hello')];
      const match = (): string | undefined => store.currentSessionMatch('train');
      store.subtitles.push(new SubtitleRecord(2, 'OTHER', 'zh', '列车', 'Train station'));
      expect(match() === undefined).assertTrue();
      store.sessions = [new History().fixture('A').meta];
      expect(match()).assertEqual('Train station');
      store.subtitles[1].translatedText = 'Station';
      expect(match() === undefined).assertTrue();
      store.subtitles.push(new SubtitleRecord(3, 'OTHER', 'en', 'Next train'));
      expect(match()).assertEqual('Next train');
      expect(sessionMatch('Train', store.subtitles.slice(0, 1), 'train')).assertEqual('');
    });

    it('readsOtherHistoryWithoutChangingCaptureOrLanguage', 0, async () => {
      const history = new History();
      const store = readyStore(history);
      await store.switchSession('A');
      await store.selectTargetLang('en');
      expect(await store.startInterpreting('A')).assertTrue();
      const preview = store.readSessionSnapshot('B');
      expect(preview?.meta.id).assertEqual('B');
      expect(store.currentSessionId).assertEqual('A');
      expect(store.targetLang.code).assertEqual('en');
      expect(store.isRunning).assertTrue();
      expect(await store.organizeSessions(['B', 'A'], { trashed: true })).assertFalse();
      expect(history.trash.length).assertEqual(0);
      expect(await store.organizeSessions(['B'], { trashed: true })).assertTrue();
      expect(await store.switchSession('B')).assertFalse();
      expect(store.isRunning).assertTrue();
      await store.stopInterpreting();
    });

    it('restoresBatchWithoutAppendingToDeletedOwner', 0, async () => {
      const history = new History();
      const store = readyStore(history);
      await store.switchSession('A');
      expect(await store.organizeSessions(['A', 'B'], { trashed: true })).assertTrue();
      expect(store.currentSessionId === 'A').assertFalse();
      expect(store.subtitles.length).assertEqual(0);
      expect(await store.switchSession('A')).assertFalse();
      expect(await store.organizeSessions(['A', 'B'], { trashed: false })).assertTrue();
      expect(await store.switchSession('A')).assertTrue();
      expect(store.subtitles[0].originalText).assertEqual('Hello');
    });

    it('filtersLegacyFavoritesFoldersAndTrashWithTimeBoundaries', 0, () => {
      const m = new History().fixture('A').meta;
      const f = new LibraryFilter();
      expect(f.accepts(m)).assertTrue();
      f.tab = '收藏';
      expect(f.accepts(m)).assertFalse();
      m.favorite = true;
      m.folder = '出差';
      f.folder = '出差';
      f.language = 'zh';
      f.days = 1;
      f.duration = 2;
      const today = new Date(2026, 11, 13).getTime();
      m.updatedAtMs = today;
      expect(f.accepts(m, today)).assertFalse();
      m.durationSec = 300;
      expect(f.accepts(m, today)).assertTrue();
      expect(f.accepts(m, today + 86400000)).assertFalse();
      m.trashed = true;
      expect(f.accepts(m, today)).assertFalse();
      f.tab = '回收站';
      expect(f.accepts(m, today)).assertTrue();
      f.language = 'ja';
      expect(f.accepts(m, today)).assertFalse();
    });

    it('dragSelectsBothWaysAndPreservesEarlierPicksOnReverse', 0, () => {
      const drag = new SessionRange(['a', 'b', 'c', 'd', 'e'], ['hidden', 'c', 'e'], 'c');
      expect(drag.through('c').join()).assertEqual('hidden,c,e');
      expect(drag.through('a').join()).assertEqual('hidden,c,e,a,b');
      expect(drag.through('b').join()).assertEqual('hidden,c,e,b');
      expect(drag.through('e').join()).assertEqual('hidden,c,e,d');
      expect(drag.through('c').join()).assertEqual('hidden,c,e');
    });

    it('keepsSearchSnippetsButHidesLegacyDuplicatePreviews', 0, () => {
      const m = new History().fixture('A').meta;
      m.title = '计划安排…';
      m.previewText = '计划安排，明天上午见';
      expect(libraryPreview(m)).assertEqual('');
      expect(libraryPreview(m, '明天上午见')).assertEqual('明天上午见');
      m.previewText = '确认交付时间';
      expect(libraryPreview(m)).assertEqual('确认交付时间');
      expect(libraryDuration(59)).assertEqual('59 秒');
      expect(libraryDuration(60)).assertEqual('1 分钟');
      expect(libraryDuration(3660)).assertEqual('1 小时 1 分钟');
    });

    it('matchesBothLanguagesAndSkipsFillerInSummary', 0, () => {
      const lines = new History().fixture('A').subtitles;
      lines.push({ id: 2, originalText: 'Book a room', translatedText: '预订双人房', speakerId: null,
        timestampMs: 2, detectedLang: 'en', role: 'OTHER' });
      expect(matchLines(lines, ' ROOM ')[0].index).assertEqual(1);
      expect(matchLines(lines, '双人')[0].index).assertEqual(1);
      expect(matchLines(lines, '  ').length).assertEqual(0);
      expect(sessionSummary(lines, '酒店')).assertEqual('预订双人房');
      expect(deriveSmartSessionTitle([new SubtitleRecord(1, 'OTHER', 'en', 'Hello', '你好'),
        new SubtitleRecord(2, 'OTHER', 'en', 'Where?', '请问一下，3号航站楼怎么走？')], 1)).assertEqual('3号航站楼怎么走？');
    });

    it('startsIndependentlyAfterClearAndDone', 0, async () => {
      const history = new History();
      const store = readyStore(history);
      await store.switchSession('A');
      store.clearSubtitlesWithUndo();
      expect(store.persistCurrentSessionNow()).assertTrue();
      expect(await store.startInterpreting('')).assertTrue();
      expect(store.currentSessionId === 'A').assertFalse();
      expect(store.currentSessionTitle).assertEqual('');
      expect(store.sessionElapsedSec).assertEqual(0);
      expect(store.canUndoClear).assertFalse();
      store.subtitles = [new SubtitleRecord(2, 'OTHER', 'en', 'New')];
      await store.stopInterpreting();
      expect(history.writes.length).assertEqual(1);
      expect(history.writes[0]).assertEqual(store.currentSessionId);
    });

    it('resetsAnEmptyHistoryEvenAfterUndoExpired', 0, async () => {
      const store = readyStore(new History());
      await store.switchSession('A');
      store.subtitles = [];
      expect(await store.createNewSession()).assertTrue();
      expect(store.currentSessionId === 'A').assertFalse();
      expect(store.sessionElapsedSec).assertEqual(0);
    });

    it('keepsRestoredHistoryUntouchedAfterUndoAndNewStart', 0, async () => {
      const history = new History();
      const store = readyStore(history);
      await store.switchSession('A');
      store.clearSubtitlesWithUndo();
      store.undoClearSubtitles();
      expect(store.subtitles.length).assertEqual(1);
      const first = store.startInterpreting('');
      const second = store.startInterpreting('');
      expect(first === second).assertTrue();
      expect(await first).assertTrue();
      expect(store.subtitles.length).assertEqual(0);
      await store.stopInterpreting();
      expect(history.writes.length).assertEqual(0);
    });

    it('onlyContinuesTheExplicitlyOpenedConversation', 0, async () => {
      const history = new History();
      const store = readyStore(history);
      const control = new SessionControl();
      await store.switchSession('A');
      expect(control.resumeId('A')).assertEqual('');
      control.reviewId = 'A';
      expect(await store.startInterpreting('B')).assertFalse();
      expect(await store.startInterpreting(control.resumeId(store.currentSessionId))).assertTrue();
      expect(store.sessionElapsedSec >= 180).assertTrue();
      expect(store.subtitles[0].originalText).assertEqual('Hello');
      await store.stopInterpreting();
      expect(history.writes[0]).assertEqual('A');
    });

    it('doesNotTouchHistoryForSameLanguage', 0, async () => {
      const history = new History();
      const store = readyStore(history);
      await store.switchSession('A');
      await store.selectTargetLang('zh');
      await store.selectTargetLang('zh');
      store.persistCurrentSessionNow();
      expect(history.writes.length).assertEqual(0);
      await store.selectTargetLang('en');
      await store.selectTargetLang('en');
      await store.switchSession('B');
      store.persistCurrentSessionNow();
      expect(history.writes.length).assertEqual(1);
      expect(history.writes[0]).assertEqual('A');
    });

    it('keepsUnsavedChangesWhenSaveFails', 0, async () => {
      const history = new History();
      const store = readyStore(history);
      await store.switchSession('A');
      await store.selectTargetLang('en');
      history.failSave = true;
      expect(await store.startInterpreting('')).assertFalse();
      expect(store.currentSessionId).assertEqual('A');
      expect(store.isRunning).assertFalse();
      expect(store.subtitles.length).assertEqual(1);
    });

    it('leavesReviewOnlyWhenItsOwnerIsRemoved', 0, async () => {
      const history = new History();
      const store = readyStore(history);
      const control = new SessionControl();
      await store.switchSession('A');
      control.reviewId = 'A';
      await store.deleteSession('B');
      expect(control.resumeId(store.currentSessionId)).assertEqual('A');
      history.failDelete = true;
      expect(await store.deleteSession('A')).assertFalse();
      expect(control.resumeId(store.currentSessionId)).assertEqual('A');
      history.failDelete = false;
      await store.selectTargetLang('en');
      expect(await store.deleteSession('A')).assertTrue();
      expect(control.resumeId(store.currentSessionId)).assertEqual('');
      expect(store.subtitles.length).assertEqual(0);
      store.persistCurrentSessionNow();
      expect(history.writes.length).assertEqual(0);
    });
  });
}
