import {
  findLanguageOption,
  getSpeakerDisplayName,
  InterpretationSessionMeta,
  SessionExportFormat,
  SessionGroupSection,
  SessionSpeakerItem,
  StoredSessionPayload,
  StoredSubtitleItem,
  SubtitleRecord,
} from './InterpreterModels';

const FILLER_UTTERANCES: string[] = [
  '嗯', '哦', '啊', '好', '好的', '喂', '对', '是', '是的', '行', '你好', '哈喽', '谢谢',
  'uh', 'um', 'ok', 'okay', 'yeah', 'yes', 'no', 'hi', 'hello', 'hey', 'well', 'right',
];

function stripEdgePunctuation(raw: string): string {
  return raw
    .trim()
    .replace(/^[\s,.!?;:，。！？；：、"'“”‘’()（）\[\]【】—\-…]+/, '')
    .replace(/[\s,.!?;:，。！？；：、"'“”‘’()（）\[\]【】—\-…]+$/, '');
}

function isFillerUtterance(text: string): boolean {
  const core: string = stripEdgePunctuation(text).toLowerCase();
  if (core.length <= 2) {
    return true;
  }
  for (let i = 0; i < FILLER_UTTERANCES.length; i++) {
    if (core === FILLER_UTTERANCES[i]) {
      return true;
    }
  }
  return false;
}

function padTwo(n: number): string {
  return n < 10 ? `0${n}` : `${n}`;
}

/**
 * 智能生成会话标题：
 * - 跳过「喂」「嗯」「OK」等极短语气词，选取首条有实质内容的译文（或原文）；
 * - 若全为短句则取最长一句；若为空则返回创建时间标题。
 */
export function deriveSmartSessionTitle(subtitles: SubtitleRecord[], createdAtMs: number): string {
  let fallbackLongest: string = '';
  for (let i = 0; i < subtitles.length; i++) {
    const sub: SubtitleRecord = subtitles[i];
    const candidate: string = (sub.translatedText !== null && sub.translatedText.trim().length > 0)
      ? sub.translatedText.trim()
      : sub.originalText.trim();
    if (candidate.length === 0) {
      continue;
    }
    if (candidate.length > fallbackLongest.length) {
      fallbackLongest = candidate;
    }
    if (!isFillerUtterance(candidate)) {
      const cleaned: string = candidate.replace(/\s+/g, ' ');
      return cleaned.length > 18 ? `${cleaned.slice(0, 18)}…` : cleaned;
    }
  }
  if (fallbackLongest.length > 0) {
    const cleaned: string = fallbackLongest.replace(/\s+/g, ' ');
    return cleaned.length > 18 ? `${cleaned.slice(0, 18)}…` : cleaned;
  }
  const d: Date = new Date(createdAtMs);
  return `${d.getMonth() + 1}月${d.getDate()}日 ${padTwo(d.getHours())}:${padTwo(d.getMinutes())} 对话`;
}

/**
 * 将会话时长格式化为简洁文本（0 秒返回空串，由调用方隐藏）。
 */
export function formatSessionDuration(durationSec: number): string {
  const safe: number = Math.max(0, Math.floor(durationSec));
  if (safe === 0) {
    return '';
  }
  if (safe < 60) {
    return `${safe}秒`;
  }
  const hours: number = Math.floor(safe / 3600);
  const mins: number = Math.floor((safe % 3600) / 60);
  const secs: number = safe % 60;
  if (hours > 0) {
    return `${hours}:${padTwo(mins)}:${padTwo(secs)}`;
  }
  return `${padTwo(mins)}:${padTwo(secs)}`;
}

/**
 * 按「今天 / 昨天 / 近 7 天 / 更早」对会话列表分组，自动省略空分组。
 */
export function groupSessionsByDate(
  sessions: InterpretationSessionMeta[],
  nowMs: number = Date.now()
): SessionGroupSection[] {
  const nowDate: Date = new Date(nowMs);
  const startOfToday: number = new Date(
    nowDate.getFullYear(),
    nowDate.getMonth(),
    nowDate.getDate()
  ).getTime();
  const dayMs: number = 24 * 60 * 60 * 1000;
  const startOfYesterday: number = startOfToday - dayMs;
  const startOfLast7Days: number = startOfToday - 6 * dayMs;

  const todayItems: InterpretationSessionMeta[] = [];
  const yesterdayItems: InterpretationSessionMeta[] = [];
  const weekItems: InterpretationSessionMeta[] = [];
  const earlierItems: InterpretationSessionMeta[] = [];

  for (let i = 0; i < sessions.length; i++) {
    const item: InterpretationSessionMeta = sessions[i];
    if (item.updatedAtMs >= startOfToday) {
      todayItems.push(item);
    } else if (item.updatedAtMs >= startOfYesterday) {
      yesterdayItems.push(item);
    } else if (item.updatedAtMs >= startOfLast7Days) {
      weekItems.push(item);
    } else {
      earlierItems.push(item);
    }
  }

  const sections: SessionGroupSection[] = [];
  if (todayItems.length > 0) {
    sections.push({ label: '今天', items: todayItems });
  }
  if (yesterdayItems.length > 0) {
    sections.push({ label: '昨天', items: yesterdayItems });
  }
  if (weekItems.length > 0) {
    sections.push({ label: '近 7 天', items: weekItems });
  }
  if (earlierItems.length > 0) {
    sections.push({ label: '更早', items: earlierItems });
  }
  return sections;
}

function resolveExportSpeakerLabel(
  item: StoredSubtitleItem,
  speakerMap: Map<string, string>
): string {
  if (item.role === 'SELF') {
    return '我';
  }
  if (item.speakerId !== null && speakerMap.has(item.speakerId)) {
    return speakerMap.get(item.speakerId) ?? '对方';
  }
  return '对方';
}

function formatClockTime(tsMs: number): string {
  const d: Date = new Date(tsMs);
  return `${padTwo(d.getHours())}:${padTwo(d.getMinutes())}:${padTwo(d.getSeconds())}`;
}

function formatDateTimeFull(tsMs: number): string {
  const d: Date = new Date(tsMs);
  return `${d.getFullYear()}-${padTwo(d.getMonth() + 1)}-${padTwo(d.getDate())} ${padTwo(d.getHours())}:${padTwo(d.getMinutes())}`;
}

/**
 * 将单次会话格式化为可复制或导出的文本（纯译文 / 双语对照 / 完整 Markdown）。
 */
export function formatSessionExport(
  payload: StoredSessionPayload,
  format: SessionExportFormat
): string {
  const speakerMap: Map<string, string> = new Map<string, string>();
  for (let i = 0; i < payload.speakers.length; i++) {
    const sp: SessionSpeakerItem = payload.speakers[i];
    speakerMap.set(sp.id, getSpeakerDisplayName(sp));
  }

  const lines: string[] = [];

  if (format === 'TRANSLATION_ONLY') {
    for (let i = 0; i < payload.subtitles.length; i++) {
      const it: StoredSubtitleItem = payload.subtitles[i];
      const text: string = (it.translatedText !== null && it.translatedText.trim().length > 0)
        ? it.translatedText.trim()
        : it.originalText.trim();
      if (text.length > 0) {
        lines.push(text);
      }
    }
    return lines.join('\n\n');
  }

  if (format === 'BILINGUAL') {
    for (let i = 0; i < payload.subtitles.length; i++) {
      const it: StoredSubtitleItem = payload.subtitles[i];
      const speaker: string = resolveExportSpeakerLabel(it, speakerMap);
      const orig: string = it.originalText.trim();
      const trans: string = it.translatedText !== null ? it.translatedText.trim() : '';
      if (trans.length > 0 && trans !== orig) {
        lines.push(`${speaker}：${orig}\n译文：${trans}`);
      } else if (orig.length > 0) {
        lines.push(`${speaker}：${orig}`);
      }
    }
    return lines.join('\n\n');
  }

  // MARKDOWN_FULL
  const langName: string = findLanguageOption(payload.meta.targetLangCode).displayName;
  const durStr: string = formatSessionDuration(payload.meta.durationSec);
  lines.push(`# ${payload.meta.title}`);
  lines.push('');
  const metaParts: string[] = [
    `时间：${formatDateTimeFull(payload.meta.createdAtMs)}`,
    `目标语言：${langName}`,
    `记录：${payload.subtitles.length} 条`,
  ];
  if (durStr.length > 0) {
    metaParts.push(`时长：${durStr}`);
  }
  lines.push(`> ${metaParts.join(' · ')}`);
  lines.push('');

  for (let i = 0; i < payload.subtitles.length; i++) {
    const it: StoredSubtitleItem = payload.subtitles[i];
    const speaker: string = resolveExportSpeakerLabel(it, speakerMap);
    const clock: string = formatClockTime(it.timestampMs);
    const orig: string = it.originalText.trim();
    const trans: string = it.translatedText !== null ? it.translatedText.trim() : '';
    lines.push(`**[${clock}] ${speaker}**`);
    if (orig.length > 0) {
      lines.push(`- 原文：${orig}`);
    }
    if (trans.length > 0 && trans !== orig) {
      lines.push(`- 译文：${trans}`);
    }
    lines.push('');
  }
  return lines.join('\n').trim();
}

export function buildExportFilename(title: string, ext: 'txt' | 'md'): string {
  const safe: string = title
    .trim()
    .replace(/[\\/:*?"<>|\r\n]+/g, '_')
    .replace(/\s+/g, '_')
    .slice(0, 32);
  const base: string = safe.length > 0 ? safe : '同传对话记录';
  return `${base}.${ext}`;
}
