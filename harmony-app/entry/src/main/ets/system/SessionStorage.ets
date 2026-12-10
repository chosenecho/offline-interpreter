import { common } from '@kit.AbilityKit';
import { fileIo } from '@kit.CoreFileKit';
import { util } from '@kit.ArkTS';
import { hilog } from '@kit.PerformanceAnalysisKit';
import {
  InterpretationSessionMeta,
  SessionSpeakerItem,
  StoredSessionPayload,
  StoredSubtitleItem,
  StoredSubtitleSentenceItem,
  SubtitleRecord,
  SubtitleSentenceItem,
  TargetLangCode,
} from '../model/InterpreterModels';

export {
  buildExportFilename,
  deriveSmartSessionTitle,
  formatSessionDuration,
  formatSessionExport,
  groupSessionsByDate,
} from '../model/SessionUtils';

const DOMAIN: number = 0x3206;
const TAG: string = 'SessionStorage';
const DELETE_INDEX_PENDING: string = 'SessionDeleteIndexPending';

/**
 * 本地多会话 JSON 持久化存储（仅保存在应用沙箱 filesDir/sessions/，零网络上传）：
 * - index.json 存轻量会话摘要列表（侧边栏秒开）；
 * - <sessionId>.json 存单次会话的完整字幕与说话人元数据。
 */
export class SessionStorage {
  private sessionsDir: string = '';
  private tempSequence: number = 0;

  init(context: common.UIAbilityContext): void {
    this.sessionsDir = `${context.filesDir}/sessions`;
    try {
      if (!fileIo.accessSync(this.sessionsDir)) {
        fileIo.mkdirSync(this.sessionsDir);
      }
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'ensure sessions dir failed: %{public}s', JSON.stringify(err));
    }
  }

  private indexPath(): string {
    return `${this.sessionsDir}/index.json`;
  }

  private sessionPath(id: string): string {
    if (!/^[A-Za-z0-9_-]+$/.test(id) || id === 'index') {
      throw new Error('Invalid session ID');
    }
    return `${this.sessionsDir}/${id}.json`;
  }

  private normalizeMeta(raw: InterpretationSessionMeta): InterpretationSessionMeta {
    return {
      id: raw.id,
      title: raw.title,
      createdAtMs: raw.createdAtMs,
      updatedAtMs: raw.updatedAtMs,
      targetLangCode: raw.targetLangCode,
      itemCount: raw.itemCount,
      previewText: raw.previewText ?? '',
      durationSec: typeof raw.durationSec === 'number' && raw.durationSec >= 0 ? raw.durationSec : 0,
    };
  }

  // Body files are authoritative. This durable marker covers the gap between two
  // independent replacements. It also detects an interrupted deletion/rename.
  private pendingPath(): string {
    return `${this.sessionsDir}/.index-pending`;
  }

  private syncDirectory(): void {
    const dir: fileIo.File = fileIo.openSync(this.sessionsDir, fileIo.OpenMode.READ_ONLY | fileIo.OpenMode.DIR);
    try {
      fileIo.fsyncSync(dir.fd);
    } finally {
      fileIo.closeSync(dir);
    }
  }

  private prepareMutation(): void {
    if (!fileIo.accessSync(this.pendingPath())) {
      const marker: fileIo.File = fileIo.openSync(this.pendingPath(), fileIo.OpenMode.CREATE | fileIo.OpenMode.WRITE_ONLY);
      fileIo.closeSync(marker);
    }
    this.syncDirectory();
  }

  private publishIndex(items: InterpretationSessionMeta[]): InterpretationSessionMeta[] {
    items.sort((a: InterpretationSessionMeta, b: InterpretationSessionMeta): number => b.updatedAtMs - a.updatedAtMs);
    this.writeTextAtomic(this.indexPath(), JSON.stringify(items));
    // It is safe for this marker to survive a crash after the index is committed:
    // the next read then rebuilds the exact same index instead of trusting it.
    if (fileIo.accessSync(this.pendingPath())) {
      fileIo.unlinkSync(this.pendingPath());
    }
    return items;
  }

  private rebuildFromBodies(): InterpretationSessionMeta[] {
    const items: InterpretationSessionMeta[] = [];
    const names: string[] = fileIo.listFileSync(this.sessionsDir);
    for (let i = 0; i < names.length; i++) {
      const name: string = names[i];
      if (name === 'index.json' || !/^[A-Za-z0-9_-]+\.json$/.test(name)) {
        continue; // excludes temp files and unrelated directory entries
      }
      const id: string = name.slice(0, -5);
      // I/O errors abort the rebuild. Do not replace the index with a partial directory walk.
      const raw: string = fileIo.readTextSync(this.sessionPath(id));
      try {
        const payload: StoredSessionPayload = JSON.parse(raw) as StoredSessionPayload;
        if (payload.meta.id !== id || !Array.isArray(payload.subtitles)) {
          throw new Error('Invalid session payload');
        }
        items.push(this.normalizeMeta(payload.meta));
      } catch (err) {
        // Preserve an already corrupt legacy body untouched. It cannot describe a
        // readable session, but must not hide unrelated valid histories.
        hilog.warn(DOMAIN, TAG, 'unreadable session payload %{public}s: %{public}s', id, String(err));
      }
    }
    items.sort((a: InterpretationSessionMeta, b: InterpretationSessionMeta): number => b.updatedAtMs - a.updatedAtMs);
    return items;
  }

  private readCurrentList(): InterpretationSessionMeta[] {
    if (this.sessionsDir.length === 0) {
      throw new Error('Session storage is not initialized');
    }
    const path: string = this.indexPath();
    if (!fileIo.accessSync(this.pendingPath()) && fileIo.accessSync(path)) {
      const raw: string = fileIo.readTextSync(path);
      try {
        const parsed: InterpretationSessionMeta[] = JSON.parse(raw) as InterpretationSessionMeta[];
        if (Array.isArray(parsed)) {
          const items: InterpretationSessionMeta[] = parsed.map(
            (item: InterpretationSessionMeta): InterpretationSessionMeta => this.normalizeMeta(item)
          );
          items.sort((a: InterpretationSessionMeta, b: InterpretationSessionMeta): number => b.updatedAtMs - a.updatedAtMs);
          return items;
        }
      } catch (err) {
        hilog.warn(DOMAIN, TAG, 'rebuilding invalid session index: %{public}s', String(err));
      }
    }
    const items: InterpretationSessionMeta[] = this.rebuildFromBodies();
    try {
      this.publishIndex(items);
    } catch (err) {
      // Recovery may be read-only (e.g. disk still full). Valid bodies remain visible.
      // An actual requested save/delete still reports failure from its own publishIndex.
      hilog.warn(DOMAIN, TAG, 'session index repair deferred: %{public}s', String(err));
    }
    return items;
  }

  listSessions(): InterpretationSessionMeta[] {
    try {
      return this.readCurrentList();
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'listSessions failed: %{public}s', String(err));
      return [];
    }
  }

  loadSession(id: string): StoredSessionPayload | null {
    if (this.sessionsDir.length === 0 || id.length === 0) {
      return null;
    }
    try {
      const path: string = this.sessionPath(id);
      if (!fileIo.accessSync(path)) {
        return null;
      }
      const raw: string = fileIo.readTextSync(path);
      if (raw.trim().length === 0) {
        return null;
      }
      const payload: StoredSessionPayload = JSON.parse(raw) as StoredSessionPayload;
      payload.meta = this.normalizeMeta(payload.meta);
      return payload;
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'loadSession %{public}s failed: %{public}s', id, JSON.stringify(err));
      return null;
    }
  }

  /**
   * 关键词检索历史会话：优先匹配标题/预览，未命中时深入全文检索本地原文与译文。
   */
  searchSessions(query: string, allSessions: InterpretationSessionMeta[]): InterpretationSessionMeta[] {
    const keyword: string = query.trim().toLowerCase();
    if (keyword.length === 0) {
      return allSessions;
    }
    const matched: InterpretationSessionMeta[] = [];
    for (let i = 0; i < allSessions.length; i++) {
      const meta: InterpretationSessionMeta = allSessions[i];
      if (
        meta.title.toLowerCase().includes(keyword) ||
        meta.previewText.toLowerCase().includes(keyword)
      ) {
        matched.push(meta);
        continue;
      }
      const payload: StoredSessionPayload | null = this.loadSession(meta.id);
      if (payload === null) {
        continue;
      }
      let hitBody: boolean = false;
      for (let j = 0; j < payload.subtitles.length; j++) {
        const sub: StoredSubtitleItem = payload.subtitles[j];
        if (
          sub.originalText.toLowerCase().includes(keyword) ||
          (sub.translatedText !== null && sub.translatedText.toLowerCase().includes(keyword))
        ) {
          hitBody = true;
          break;
        }
      }
      if (hitBody) {
        matched.push(meta);
      }
    }
    return matched;
  }

  saveSession(
    id: string,
    title: string,
    createdAtMs: number,
    targetLangCode: TargetLangCode,
    subtitles: SubtitleRecord[],
    speakers: SessionSpeakerItem[],
    durationSec: number = 0
  ): InterpretationSessionMeta {
    const nowMs: number = Date.now();
    const storedSubs: StoredSubtitleItem[] = [];
    for (let i = 0; i < subtitles.length; i++) {
      const s: SubtitleRecord = subtitles[i];
      if ((s.isStreamingAsr && s.sentences.length === 0) || s.originalText.trim().length === 0) {
        continue;
      }
      const storedSentences: StoredSubtitleSentenceItem[] | undefined = s.sentences.length > 0
        ? s.sentences.map((sent: SubtitleSentenceItem): StoredSubtitleSentenceItem => ({
            idx: sent.idx,
            source: sent.source,
            translation: sent.translation,
            speakerId: sent.speakerId,
            startSec: sent.startSec,
            endSec: sent.endSec,
          }))
        : undefined;
      storedSubs.push({
        id: s.id,
        role: s.role,
        detectedLang: s.detectedLang,
        originalText: s.originalText,
        translatedText: s.translatedText,
        speakerId: s.speakerId,
        timestampMs: s.timestampMs,
        sentences: storedSentences,
      });
    }

    let preview: string = '';
    if (storedSubs.length > 0) {
      const last: StoredSubtitleItem = storedSubs[storedSubs.length - 1];
      preview = (last.translatedText !== null && last.translatedText.trim().length > 0)
        ? last.translatedText.trim()
        : last.originalText.trim();
      if (preview.length > 42) {
        preview = `${preview.slice(0, 42)}…`;
      }
    }

    const meta: InterpretationSessionMeta = {
      id: id,
      title: title,
      createdAtMs: createdAtMs,
      updatedAtMs: nowMs,
      targetLangCode: targetLangCode,
      itemCount: storedSubs.length,
      previewText: preview,
      durationSec: Math.max(0, Math.floor(durationSec)),
    };

    const index: InterpretationSessionMeta[] = this.readCurrentList().filter(
      (item: InterpretationSessionMeta): boolean => item.id !== id
    );
    const payload: StoredSessionPayload = {
      meta: meta,
      subtitles: storedSubs,
      speakers: speakers.slice(),
    };
    this.prepareMutation();
    this.writeTextAtomic(this.sessionPath(id), JSON.stringify(payload));
    index.unshift(meta);
    this.publishIndex(index);
    return meta;
  }

  renameSession(id: string, newTitle: string): InterpretationSessionMeta[] {
    const clean: string = newTitle.trim();
    const list: InterpretationSessionMeta[] = this.readCurrentList().filter(
      (item: InterpretationSessionMeta): boolean => item.id !== id
    );
    const payload: StoredSessionPayload | null = this.loadSession(id);
    if (clean.length === 0 || payload === null) {
      throw new Error('Cannot rename unreadable session or use empty title');
    }
    payload.meta.title = clean;
    this.prepareMutation();
    this.writeTextAtomic(this.sessionPath(id), JSON.stringify(payload));
    list.push(payload.meta);
    return this.publishIndex(list);
  }

  static deleteBodyAlreadyRemoved(error: Error): boolean {
    return error.name === DELETE_INDEX_PENDING;
  }

  deleteSession(id: string): InterpretationSessionMeta[] {
    const list: InterpretationSessionMeta[] = this.readCurrentList().filter(
      (item: InterpretationSessionMeta): boolean => item.id !== id
    );
    const path: string = this.sessionPath(id);
    this.prepareMutation();
    if (fileIo.accessSync(path)) {
      fileIo.unlinkSync(path); // A failed unlink must leave the currently open conversation intact.
    }
    try {
      this.syncDirectory();
      return this.publishIndex(list);
    } catch (err) {
      // From here the payload is gone. Do not infer this from loadSession(null), which can also mean a read error.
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
        if (fileIo.writeSync(file.fd, data) !== bytes.byteLength) {
          throw new Error('Incomplete session write');
        }
        fileIo.fsyncSync(file.fd);
      } finally {
        fileIo.closeSync(file);
      }
      // A same-directory rename replaces the old inode; never unlink it first.
      fileIo.renameSync(temp, path);
      published = true;
      this.syncDirectory();
    } finally {
      if (!published) {
        try {
          if (fileIo.accessSync(temp)) {
            fileIo.unlinkSync(temp);
          }
        } catch (err) {
          hilog.warn(DOMAIN, TAG, 'temporary file cleanup failed: %{public}s', String(err));
        }
      }
    }
  }
}
