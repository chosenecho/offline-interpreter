import { InterpretationSessionMeta, StoredSubtitleItem, SubtitleRecord } from './InterpreterModels';

export interface SessionHit {
  index: number;
  text: string;
}

export function matchLines(lines: StoredSubtitleItem[] | SubtitleRecord[], query: string, firstOnly: boolean = false): SessionHit[] {
  const term: string = query.trim().toLowerCase();
  const hits: SessionHit[] = [];
  if (!term) return hits;
  for (let i = 0; i < lines.length; i++) {
    const sub: StoredSubtitleItem | SubtitleRecord = lines[i];
    const text: string = sub.originalText.toLowerCase().includes(term) ? sub.originalText : sub.translatedText ?? '';
    const pos: number = text.toLowerCase().indexOf(term);
    if (pos >= 0) hits.push({ index: i, text: (pos > 10 ? '…' : '') + text.slice(Math.max(0, pos - 10), pos + term.length + 36) });
    if (firstOnly && hits.length) break;
  }
  return hits;
}

export function sessionMatch(title: string, lines: StoredSubtitleItem[] | SubtitleRecord[], query: string): string | undefined {
  const term: string = query.trim().toLowerCase();
  if (!term) return undefined;
  const hits: SessionHit[] = matchLines(lines, term, true);
  return hits.length ? hits[0].text : (title.toLowerCase().includes(term) ? '' : undefined);
}

export class LibraryFilter {
  tab: string = '全部';
  language: string = '';
  folder: string = '';
  days: number = 0;
  duration: number = 0;

  accepts(m: InterpretationSessionMeta, now: number = Date.now()): boolean {
    if ((m.trashed === true) !== (this.tab === '回收站')) return false;
    if (this.tab === '收藏' && !m.favorite) return false;
    if (this.language && m.targetLangCode !== this.language) return false;
    if (this.folder && m.folder !== this.folder) return false;
    if (this.days > 0) {
      const today: Date = new Date(now);
      today.setHours(0, 0, 0, 0);
      today.setDate(today.getDate() - this.days + 1);
      if (m.updatedAtMs < today.getTime()) return false;
    }
    if (this.duration === 1) return m.durationSec < 300;
    if (this.duration === 2) return m.durationSec >= 300 && m.durationSec < 1800;
    if (this.duration === 3) return m.durationSec >= 1800;
    return true;
  }
}

// Hide duplicate previews from older files without rewriting the originals.
export function libraryPreview(m: InterpretationSessionMeta, match: string = ''): string {
  if (match) return match;
  const title: string = m.title.replace(/[.…，。！？、\s]/g, '');
  const preview: string = m.previewText.replace(/[.…，。！？、\s]/g, '');
  if (!preview || (title && (preview.startsWith(title) || title.startsWith(preview)))) return '';
  return m.previewText;
}

export function libraryDuration(seconds: number): string {
  if (seconds <= 0) return '';
  if (seconds < 60) return seconds + ' 秒';
  const mins: number = Math.floor(seconds / 60);
  if (mins < 60) return mins + ' 分钟';
  return Math.floor(mins / 60) + ' 小时' + (mins % 60 ? ' ' + mins % 60 + ' 分钟' : '');
}

// Rebuild from the pre-gesture selection so reversing a drag preserves earlier picks.
export class SessionRange {
  private order: string[];
  private before: string[];
  private start: number;

  constructor(order: string[], before: string[], anchor: string) {
    this.order = order;
    this.before = before.slice();
    this.start = order.indexOf(anchor);
  }

  through(id: string): string[] {
    const end: number = this.order.indexOf(id);
    if (this.start < 0 || end < 0) return this.before.slice();
    const span: string[] = this.order.slice(Math.min(this.start, end), Math.max(this.start, end) + 1);
    return Array.from(new Set<string>(this.before.concat(span)));
  }
}
