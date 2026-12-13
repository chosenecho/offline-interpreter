import { describe, expect, it } from '@ohos/hypium';
import { CoreSessionEventCallbacks, NativeCoreSessionBridge } from '../main/ets/ai/NativeCoreSessionBridge';
import { AudioRouteInfo, InterpretationSessionMeta, SessionSpeakerItem, StoredSessionPayload,
  SubtitleRecord, TargetLangCode } from '../main/ets/model/InterpreterModels';
import { SessionControl } from '../main/ets/model/SessionControl';
import { SessionStorage } from '../main/ets/system/SessionStorage';
import { InterpreterAppStore } from '../main/ets/viewmodel/InterpreterState';

class History extends SessionStorage {
  writes: string[] = [];
  failDelete: boolean = false;
  failSave: boolean = false;

  loadSession(id: string): StoredSessionPayload {
    return {
      meta: { id, title: 'Meeting', createdAtMs: 1, updatedAtMs: 2, durationSec: 180,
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
    return this.loadSession(id).meta;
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
  startMic(id: string): Promise<boolean> { return Promise.resolve(id.length > 0); }
}

function readyStore(history: History): InterpreterAppStore {
  const store = new InterpreterAppStore(history, (events: CoreSessionEventCallbacks): LocalCore => new LocalCore(events));
  store.initialized = true;
  store.interpretationModelsInstalled = true;
  store.enginesReady = true;
  store.hasMicPermission = true;
  return store;
}

export default function sessionLifecycleTest(): void {
  describe('SessionLifecycle', () => {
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
