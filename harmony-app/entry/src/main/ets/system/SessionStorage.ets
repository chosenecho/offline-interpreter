import { common } from '@kit.AbilityKit';
import { fileIo } from '@kit.CoreFileKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import {
  InterpretationSessionMeta,
  SessionSpeakerItem,
  StoredSessionPayload,
  StoredSubtitleItem,
  SubtitleRecord,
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

/**
 * 本地多会话 JSON 持久化存储（仅保存在应用沙箱 filesDir/sessions/，零网络上传）：
 * - index.json 存轻量会话摘要列表（侧边栏秒开）；
 * - <sessionId>.json 存单次会话的完整字幕与说话人元数据。
 */
export class SessionStorage {
  private sessionsDir: string = '';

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

  listSessions(): InterpretationSessionMeta[] {
    if (this.sessionsDir.length === 0) {
      return [];
    }
    try {
      const path: string = this.indexPath();
      if (!fileIo.accessSync(path)) {
        return [];
      }
      const raw: string = fileIo.readTextSync(path);
      if (raw.trim().length === 0) {
        return [];
      }
      const parsed: InterpretationSessionMeta[] = JSON.parse(raw) as InterpretationSessionMeta[];
      if (!Array.isArray(parsed)) {
        return [];
      }
      const normalized: InterpretationSessionMeta[] = parsed.map(
        (item: InterpretationSessionMeta): InterpretationSessionMeta => this.normalizeMeta(item)
      );
      normalized.sort(
        (a: InterpretationSessionMeta, b: InterpretationSessionMeta): number => b.updatedAtMs - a.updatedAtMs
      );
      return normalized;
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'listSessions failed: %{public}s', JSON.stringify(err));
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

    if (this.sessionsDir.length === 0) {
      return meta;
    }

    const payload: StoredSessionPayload = {
      meta: meta,
      subtitles: storedSubs,
      speakers: speakers.slice(),
    };
    this.writeTextAtomic(this.sessionPath(id), JSON.stringify(payload));

    const index: InterpretationSessionMeta[] = this.listSessions().filter(
      (item: InterpretationSessionMeta): boolean => item.id !== id
    );
    index.unshift(meta);
    this.writeTextAtomic(this.indexPath(), JSON.stringify(index));
    return meta;
  }

  renameSession(id: string, newTitle: string): InterpretationSessionMeta[] {
    const clean: string = newTitle.trim();
    if (clean.length === 0 || this.sessionsDir.length === 0) {
      return this.listSessions();
    }
    const payload: StoredSessionPayload | null = this.loadSession(id);
    if (payload !== null) {
      payload.meta.title = clean;
      this.writeTextAtomic(this.sessionPath(id), JSON.stringify(payload));
    }
    const list: InterpretationSessionMeta[] = this.listSessions();
    for (let i = 0; i < list.length; i++) {
      if (list[i].id === id) {
        list[i].title = clean;
      }
    }
    this.writeTextAtomic(this.indexPath(), JSON.stringify(list));
    return list;
  }

  deleteSession(id: string): InterpretationSessionMeta[] {
    if (this.sessionsDir.length === 0) {
      return [];
    }
    try {
      const path: string = this.sessionPath(id);
      if (fileIo.accessSync(path)) {
        fileIo.unlinkSync(path);
      }
    } catch (_e) {
      // ignore
    }
    const list: InterpretationSessionMeta[] = this.listSessions().filter(
      (item: InterpretationSessionMeta): boolean => item.id !== id
    );
    this.writeTextAtomic(this.indexPath(), JSON.stringify(list));
    return list;
  }

  private writeTextAtomic(path: string, content: string): void {
    try {
      const file: fileIo.File = fileIo.openSync(
        path,
        fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC | fileIo.OpenMode.WRITE_ONLY
      );
      fileIo.writeSync(file.fd, content);
      fileIo.closeSync(file);
    } catch (err) {
      hilog.error(DOMAIN, TAG, 'writeTextAtomic %{public}s failed: %{public}s', path, JSON.stringify(err));
    }
  }
}
