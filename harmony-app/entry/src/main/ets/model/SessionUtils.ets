import {
  findLanguageOption, getSpeakerDisplayName, InterpretationSessionMeta, SessionExportFormat,
  SessionGroupSection, SessionSpeakerItem, StoredSessionPayload, StoredSubtitleItem, SubtitleRecord,
} from './InterpreterModels';

const FILLER_SET: Set<string> = new Set<string>([
  '嗯', '哦', '啊', '好', '好的', '喂', '对', '是', '是的', '行', '你好', '哈喽', '谢谢',
  'uh', 'um', 'ok', 'okay', 'yeah', 'yes', 'no', 'hi', 'hello', 'hey', 'well', 'right',
]);
const EDGE_PUNCT: RegExp = /^[\s,.!?;:，。！？；：、"'“”‘’()（）\[\]【】—\-…]+|[\s,.!?;:，。！？；：、"'“”‘’()（）\[\]【】—\-…]+$/g;

function padTwo(n: number): string { return n < 10 ? `0${n}` : `${n}`; }
function clipTitle(s: string): string { const c: string = s.replace(/\s+/g, ' '); return c.length > 18 ? `${c.slice(0, 18)}…` : c; }
function isFiller(text: string): boolean { const core: string = text.trim().replace(EDGE_PUNCT, '').toLowerCase(); return core.length <= 2 || FILLER_SET.has(core); }

export function deriveSmartSessionTitle(subtitles: SubtitleRecord[], createdAtMs: number): string {
  let fallback: string = '';
  let best: string = '';
  let score: number = -1;
  for (let i = 0; i < subtitles.length; i++) {
    const sub: SubtitleRecord = subtitles[i];
    const cand: string = (sub.translatedText !== null && sub.translatedText.trim().length > 0) ? sub.translatedText.trim() : sub.originalText.trim();
    if (cand.length === 0) continue;
    if (cand.length > fallback.length) fallback = cand;
    if (isFiller(cand)) continue;
    const topic: string = cand.replace(/^(您好|你好|不好意思|打扰一下|请问一下|请问|我想知道|excuse me|hello|hi\b)[，,。！!、\s]*/i, '').trim();
    if (isFiller(topic)) continue;
    const rank: number = Math.min(18, topic.length) + (/\d/.test(topic) ? 5 : 0);
    if (rank > score) { score = rank; best = topic; }
    if (i >= 5) break;
  }
  if (best.length > 0) return clipTitle(best);
  if (fallback.length > 0) return clipTitle(fallback);
  const d: Date = new Date(createdAtMs);
  return `${d.getMonth() + 1}月${d.getDate()}日 ${padTwo(d.getHours())}:${padTwo(d.getMinutes())} 对话`;
}

export function formatSessionDuration(durationSec: number): string {
  const safe: number = Math.max(0, Math.floor(durationSec));
  if (safe === 0) return '';
  if (safe < 60) return `${safe}秒`;
  const h: number = Math.floor(safe / 3600);
  const m: number = Math.floor((safe % 3600) / 60);
  const s: number = safe % 60;
  return h > 0 ? `${h}:${padTwo(m)}:${padTwo(s)}` : `${padTwo(m)}:${padTwo(s)}`;
}

export function groupSessionsByDate(sessions: InterpretationSessionMeta[], nowMs: number = Date.now()): SessionGroupSection[] {
  const nowDate: Date = new Date(nowMs);
  const startToday: number = new Date(nowDate.getFullYear(), nowDate.getMonth(), nowDate.getDate()).getTime();
  const dayMs: number = 86400000;
  const buckets: InterpretationSessionMeta[][] = [[], [], [], []];
  const labels: string[] = ['今天', '昨天', '近 7 天', '更早'];
  for (let i = 0; i < sessions.length; i++) {
    const t: number = sessions[i].updatedAtMs;
    const bi: number = t >= startToday ? 0 : (t >= startToday - dayMs ? 1 : (t >= startToday - 6 * dayMs ? 2 : 3));
    buckets[bi].push(sessions[i]);
  }
  const sections: SessionGroupSection[] = [];
  for (let i = 0; i < 4; i++) if (buckets[i].length > 0) sections.push({ label: labels[i], items: buckets[i] });
  return sections;
}

function spkLabel(item: StoredSubtitleItem, map: Map<string, string>): string {
  return item.role === 'SELF' ? '我' : ((item.speakerId !== null ? map.get(item.speakerId) : undefined) ?? '对方');
}

export function formatSessionExport(payload: StoredSessionPayload, format: SessionExportFormat): string {
  const spkMap: Map<string, string> = new Map<string, string>();
  for (let i = 0; i < payload.speakers.length; i++) spkMap.set(payload.speakers[i].id, getSpeakerDisplayName(payload.speakers[i]));
  const lines: string[] = [];

  if (format === 'TRANSLATION_ONLY') {
    for (let i = 0; i < payload.subtitles.length; i++) {
      const it: StoredSubtitleItem = payload.subtitles[i];
      const txt: string = (it.translatedText !== null && it.translatedText.trim().length > 0) ? it.translatedText.trim() : it.originalText.trim();
      if (txt.length > 0) lines.push(txt);
    }
    return lines.join('\n\n');
  }

  if (format === 'BILINGUAL') {
    for (let i = 0; i < payload.subtitles.length; i++) {
      const it: StoredSubtitleItem = payload.subtitles[i];
      const spk: string = spkLabel(it, spkMap);
      const orig: string = it.originalText.trim();
      const tr: string = it.translatedText !== null ? it.translatedText.trim() : '';
      if (tr.length > 0 && tr !== orig) lines.push(`${spk}：${orig}\n译文：${tr}`);
      else if (orig.length > 0) lines.push(`${spk}：${orig}`);
    }
    return lines.join('\n\n');
  }

  const clockDate: Date = new Date(payload.meta.createdAtMs);
  const dt: string = `${clockDate.getFullYear()}-${padTwo(clockDate.getMonth() + 1)}-${padTwo(clockDate.getDate())} ${padTwo(clockDate.getHours())}:${padTwo(clockDate.getMinutes())}`;
  const durStr: string = formatSessionDuration(payload.meta.durationSec);
  const metaParts: string[] = [`时间：${dt}`, `目标语言：${findLanguageOption(payload.meta.targetLangCode).displayName}`, `记录：${payload.subtitles.length} 条`];
  if (durStr.length > 0) metaParts.push(`时长：${durStr}`);
  lines.push(`# ${payload.meta.title}`, '', `> ${metaParts.join(' · ')}`, '');

  for (let i = 0; i < payload.subtitles.length; i++) {
    const it: StoredSubtitleItem = payload.subtitles[i];
    clockDate.setTime(it.timestampMs);
    const clock: string = `${padTwo(clockDate.getHours())}:${padTwo(clockDate.getMinutes())}:${padTwo(clockDate.getSeconds())}`;
    const orig: string = it.originalText.trim();
    const tr: string = it.translatedText !== null ? it.translatedText.trim() : '';
    lines.push(`**[${clock}] ${spkLabel(it, spkMap)}**`);
    if (orig.length > 0) lines.push(`- 原文：${orig}`);
    if (tr.length > 0 && tr !== orig) lines.push(`- 译文：${tr}`);
    lines.push('');
  }
  return lines.join('\n').trim();
}

export function buildExportFilename(title: string, ext: 'txt' | 'md'): string {
  const safe: string = title.trim().replace(/[\\/:*?"<>|\r\n]+/g, '_').replace(/\s+/g, '_').slice(0, 32);
  return `${safe.length > 0 ? safe : '同传对话记录'}.${ext}`;
}

export function sessionSummary(items: StoredSubtitleItem[], title: string): string {
  const parts: string[] = [];
  for (let i = items.length - 1; i >= 0 && parts.length < 2; i--) {
    const line: string = items[i].translatedText?.trim() || items[i].originalText.trim();
    if (isFiller(line) || clipTitle(line) === title || parts.includes(line)) continue;
    parts.unshift(line);
  }
  const summary: string = parts.join(' · ');
  return summary.length > 72 ? summary.slice(0, 72) + '…' : summary;
}
