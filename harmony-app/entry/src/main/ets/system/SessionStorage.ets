import { sessionSummary } from '../model/SessionUtils';
import { common } from '@kit.AbilityKit';
import { fileIo } from '@kit.CoreFileKit';
import { util } from '@kit.ArkTS';
import { hilog } from '@kit.PerformanceAnalysisKit';
import {
  InterpretationSessionMeta, SessionSpeakerItem, StoredSessionPayload, StoredSubtitleItem,
  StoredSubtitleSentenceItem, SubtitleRecord, SubtitleSentenceItem, TargetLangCode,
} from '../model/InterpreterModels';

export {
  buildExportFilename, deriveSmartSessionTitle, formatSessionDuration, formatSessionExport, groupSessionsByDate,
} from '../model/SessionUtils';

const DOMAIN: number = 0x3206;
const TAG: string = 'SessionStorage';
const DELETE_INDEX_PENDING: string = 'SessionDeleteIndexPending';

function sortByUpdatedDesc(items: InterpretationSessionMeta[]): InterpretationSessionMeta[] {
  items.sort((a: InterpretationSessionMeta, b: InterpretationSessionMeta): number => b.updatedAtMs - a.updatedAtMs);
  return items;
}

export interface SessionChange { favorite?: boolean; folder?: string; trashed?: boolean; }

export class SessionStorage {
  private sessionsDir: string = '';
  private tempSequence: number = 0;

  init(context: common.UIAbilityContext): void {
    this.sessionsDir = `${context.filesDir}/sessions`;
    try { if (!fileIo.accessSync(this.sessionsDir)) fileIo.mkdirSync(this.sessionsDir); }
    catch (err) { hilog.warn(DOMAIN, TAG, 'ensure sessions dir failed: %{public}s', JSON.stringify(err)); }
  }

  private indexPath(): string { return `${this.sessionsDir}/index.json`; }
  private pendingPath(): string { return `${this.sessionsDir}/.index-pending`; }

  private sessionPath(id: string): string {
    if (!/^[A-Za-z0-9_-]+$/.test(id) || id === 'index') throw new Error('Invalid session ID');
    return `${this.sessionsDir}/${id}.json`;
  }

  private normalizeMeta(raw: InterpretationSessionMeta): InterpretationSessionMeta {
    return {
      favorite: raw.favorite === true, folder: raw.folder ?? '', trashed: raw.trashed === true,
      id: raw.id, title: raw.title, createdAtMs: raw.createdAtMs, updatedAtMs: raw.updatedAtMs,
      targetLangCode: raw.targetLangCode, itemCount: raw.itemCount, previewText: raw.previewText ?? '',
      durationSec: typeof raw.durationSec === 'number' && raw.durationSec >= 0 ? raw.durationSec : 0,
    };
  }

  private syncDirectory(): void {
    const dir: fileIo.File = fileIo.openSync(this.sessionsDir, fileIo.OpenMode.READ_ONLY | fileIo.OpenMode.DIR);
    try { fileIo.fsyncSync(dir.fd); } finally { fileIo.closeSync(dir); }
  }

  private prepareMutation(): void {
    if (!fileIo.accessSync(this.pendingPath())) {
      const m: fileIo.File = fileIo.openSync(this.pendingPath(), fileIo.OpenMode.CREATE | fileIo.OpenMode.WRITE_ONLY);
      fileIo.closeSync(m);
    }
    this.syncDirectory();
  }

  private publishIndex(items: InterpretationSessionMeta[]): InterpretationSessionMeta[] {
    sortByUpdatedDesc(items);
    this.writeTextAtomic(this.indexPath(), JSON.stringify(items));
    if (fileIo.accessSync(this.pendingPath())) fileIo.unlinkSync(this.pendingPath());
    return items;
  }

  private rebuildFromBodies(): InterpretationSessionMeta[] {
    const items: InterpretationSessionMeta[] = [];
    const names: string[] = fileIo.listFileSync(this.sessionsDir);
    for (let i = 0; i < names.length; i++) {
      const name: string = names[i];
      if (name === 'index.json' || !/^[A-Za-z0-9_-]+\.json$/.test(name)) continue;
      const id: string = name.slice(0, -5);
      const raw: string = fileIo.readTextSync(this.sessionPath(id));
      try {
        const payload: StoredSessionPayload = JSON.parse(raw) as StoredSessionPayload;
        if (payload.meta.id !== id || !Array.isArray(payload.subtitles)) throw new Error('Invalid session payload');
        items.push(this.normalizeMeta(payload.meta));
      } catch (err) { hilog.warn(DOMAIN, TAG, 'unreadable session payload %{public}s: %{public}s', id, String(err)); }
    }
    return sortByUpdatedDesc(items);
  }

  private readCurrentList(): InterpretationSessionMeta[] {
    if (this.sessionsDir.length === 0) throw new Error('Session storage is not initialized');
    const path: string = this.indexPath();
    if (!fileIo.accessSync(this.pendingPath()) && fileIo.accessSync(path)) {
      const raw: string = fileIo.readTextSync(path);
      try {
        const parsed: InterpretationSessionMeta[] = JSON.parse(raw) as InterpretationSessionMeta[];
        if (Array.isArray(parsed)) {
          return sortByUpdatedDesc(parsed.map((it: InterpretationSessionMeta): InterpretationSessionMeta => this.normalizeMeta(it)));
        }
      } catch (err) { hilog.warn(DOMAIN, TAG, 'rebuilding invalid session index: %{public}s', String(err)); }
    }
    const items: InterpretationSessionMeta[] = this.rebuildFromBodies();
    try { this.publishIndex(items); }
    catch (err) { hilog.warn(DOMAIN, TAG, 'session index repair deferred: %{public}s', String(err)); }
    return items;
  }

  listSessions(): InterpretationSessionMeta[] {
    try { return this.readCurrentList(); }
    catch (err) { hilog.warn(DOMAIN, TAG, 'listSessions failed: %{public}s', String(err)); return []; }
  }

  loadSession(id: string): StoredSessionPayload | null {
    if (this.sessionsDir.length === 0 || id.length === 0) return null;
    try {
      const path: string = this.sessionPath(id);
      if (!fileIo.accessSync(path)) return null;
      const raw: string = fileIo.readTextSync(path);
      if (raw.trim().length === 0) return null;
      const payload: StoredSessionPayload = JSON.parse(raw) as StoredSessionPayload;
      if (payload.meta.id !== id || !Array.isArray(payload.subtitles) || !Array.isArray(payload.speakers)) return null;
      payload.meta = this.normalizeMeta(payload.meta);
      return payload;
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'loadSession %{public}s failed: %{public}s', id, JSON.stringify(err));
      return null;
    }
  }

  saveSession(
    id: string, title: string, createdAtMs: number, targetLangCode: TargetLangCode,
    subtitles: SubtitleRecord[], speakers: SessionSpeakerItem[], durationSec: number = 0
  ): InterpretationSessionMeta {
    const storedSubs: StoredSubtitleItem[] = [];
    for (let i = 0; i < subtitles.length; i++) {
      const s: SubtitleRecord = subtitles[i];
      if ((s.isStreamingAsr && s.sentences.length === 0) || s.originalText.trim().length === 0) continue;
      storedSubs.push({
        id: s.id, role: s.role, detectedLang: s.detectedLang, originalText: s.originalText,
        translatedText: s.translatedText, speakerId: s.speakerId, timestampMs: s.timestampMs,
        sentences: s.sentences.length > 0 ? s.sentences.map((st: SubtitleSentenceItem): StoredSubtitleSentenceItem => ({
          idx: st.idx, source: st.source, translation: st.translation, speakerId: st.speakerId, startSec: st.startSec, endSec: st.endSec,
        })) : undefined,
      });
    }
    const all: InterpretationSessionMeta[] = this.readCurrentList();
    const old: InterpretationSessionMeta | undefined = all.find((it: InterpretationSessionMeta): boolean => it.id === id);
    if (old?.trashed) throw new Error('Cannot append to trash');
    const meta: InterpretationSessionMeta = {
      id: id, title: title, createdAtMs: createdAtMs, updatedAtMs: Date.now(), targetLangCode: targetLangCode,
      favorite: old?.favorite, folder: old?.folder,
      itemCount: storedSubs.length, previewText: sessionSummary(storedSubs, title), durationSec: Math.max(0, Math.floor(durationSec)),
    };
    const index: InterpretationSessionMeta[] = all.filter((it: InterpretationSessionMeta): boolean => it.id !== id);
    this.prepareMutation();
    this.writeTextAtomic(this.sessionPath(id), JSON.stringify({ meta: meta, subtitles: storedSubs, speakers: speakers.slice() }));
    index.unshift(meta);
    this.publishIndex(index);
    return meta;
  }

  organize(ids: string[], change: SessionChange): InterpretationSessionMeta[] {
    const list: InterpretationSessionMeta[] = this.readCurrentList();
    const targets: InterpretationSessionMeta[] = list.filter((m: InterpretationSessionMeta): boolean => ids.includes(m.id));
    if (targets.length !== ids.length) throw new Error('Selection changed');
    this.prepareMutation();
    for (const meta of targets) {
      const payload: StoredSessionPayload | null = this.loadSession(meta.id);
      if (payload === null) throw new Error('Unreadable conversation');
      if (change.favorite !== undefined) meta.favorite = change.favorite;
      if (change.folder !== undefined) meta.folder = change.folder.trim();
      if (change.trashed !== undefined) meta.trashed = change.trashed;
      payload.meta = meta;
      this.writeTextAtomic(this.sessionPath(meta.id), JSON.stringify(payload));
    }
    return this.publishIndex(list);
  }

  renameSession(id: string, newTitle: string): InterpretationSessionMeta[] {
    const clean: string = newTitle.trim();
    const list: InterpretationSessionMeta[] = this.readCurrentList().filter((it: InterpretationSessionMeta): boolean => it.id !== id);
    const payload: StoredSessionPayload | null = this.loadSession(id);
    if (clean.length === 0 || payload === null) throw new Error('Cannot rename unreadable session or use empty title');
    payload.meta.title = clean;
    this.prepareMutation();
    this.writeTextAtomic(this.sessionPath(id), JSON.stringify(payload));
    list.push(payload.meta);
    return this.publishIndex(list);
  }

  static deleteBodyAlreadyRemoved(error: Error): boolean { return error.name === DELETE_INDEX_PENDING; }

  deleteSession(id: string): InterpretationSessionMeta[] {
    const list: InterpretationSessionMeta[] = this.readCurrentList().filter((it: InterpretationSessionMeta): boolean => it.id !== id);
    const path: string = this.sessionPath(id);
    this.prepareMutation();
    if (fileIo.accessSync(path)) fileIo.unlinkSync(path);
    try {
      this.syncDirectory();
      return this.publishIndex(list);
    } catch (err) {
      const failure: Error = new Error(`Could not finish publishing the deleted session: ${String(err)}`);
      failure.name = DELETE_INDEX_PENDING;
      throw failure;
    }
  }

  private writeTextAtomic(path: string, content: string): void {
    const temp: string = `${path}.tmp-${Date.now()}-${++this.tempSequence}-${Math.random()}`;
    let published: boolean = false;
    try {
      const bytes: Uint8Array = new util.TextEncoder().encodeInto(content);
      const file: fileIo.File = fileIo.openSync(temp, fileIo.OpenMode.CREATE | fileIo.OpenMode.WRITE_ONLY);
      try {
        const data: ArrayBuffer = bytes.buffer.slice(bytes.byteOffset, bytes.byteOffset + bytes.byteLength) as ArrayBuffer;
        if (fileIo.writeSync(file.fd, data) !== bytes.byteLength) throw new Error('Incomplete session write');
        fileIo.fsyncSync(file.fd);
      } finally { fileIo.closeSync(file); }
      fileIo.renameSync(temp, path);
      published = true;
      this.syncDirectory();
    } finally {
      if (!published) {
        try { if (fileIo.accessSync(temp)) fileIo.unlinkSync(temp); }
        catch (err) { hilog.warn(DOMAIN, TAG, 'temporary file cleanup failed: %{public}s', String(err)); }
      }
    }
  }
}
