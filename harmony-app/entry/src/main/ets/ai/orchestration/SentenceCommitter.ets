export interface CommittedSentence {
  turnId: number;
  sentenceIdx: number;
  text: string;
  startSec: number;
  endSec: number;
}

export interface SentenceCommitUpdate {
  committed: CommittedSentence[];
  committedFullText: string;
  uncommittedText: string;
}

export interface SoftResetHint {
  estBoundarySec: number;
  minSearchSec: number;
  maxSearchSec: number;
}

interface PendingBatchItem {
  text: string;
  absEnd: number;
  rawEndSec: number;
}

interface PunctObservation {
  firstSeenSec: number;
  prevStepSec: number;
  estBoundarySec: number;
}

interface EchoStripResult {
  strippedPrefix: string;
  cleanedText: string;
}

const MIN_ENGLISH_WORDS: number = 3;
const MIN_CJK_CHARS: number = 4;

const ABBREVIATIONS: Set<string> = new Set<string>([
  'mr', 'mrs', 'ms', 'mister', 'dr', 'prof', 'sr', 'jr', 'st',
  'vs', 'etc', 'inc', 'ltd', 'co', 'corp', 'no', 'fig',
  'vol', 'approx', 'dept', 'est', 'gov', 'gen', 'sen', 'rep',
  'jan', 'feb', 'mar', 'apr', 'jun', 'jul', 'aug', 'sep', 'sept', 'oct', 'nov', 'dec',
  'u.s', 'u.s.a', 'u.k', 'e.g', 'i.e', 'ph.d', 'a.m', 'p.m', 'm.d', 'b.c', 'a.d',
]);

// 句中（非 flushFinal）绝不应作为整句结尾的悬空词，防止 Qwen3-ASR 临时句点切碎半句话
const DANGLING_CLAUSE_END_WORDS: Set<string> = new Set<string>([
  'mister', 'the', 'a', 'an', 'of', 'to', 'for', 'with',
  'and', 'or', 'but', 'whether', 'because', 'which', 'who',
  'it\'s', 'he\'s', 'she\'s', 'we\'re', 'they\'re', 'there\'s',
  'million', 'billion', 'thousand', 'hundred',
  'my', 'your', 'our', 'their', 'his', 'her', 'this', 'these', 'those',
]);

function isAsciiDigit(ch: string): boolean {
  return ch >= '0' && ch <= '9';
}

function isLatinWordChar(ch: string): boolean {
  return (
    (ch >= 'a' && ch <= 'z') ||
    (ch >= 'A' && ch <= 'Z') ||
    (ch >= '0' && ch <= '9') ||
    ch === '\'' ||
    ch === '-'
  );
}

function isCjkChar(code: number): boolean {
  return (
    (code >= 0x4E00 && code <= 0x9FFF) ||
    (code >= 0x3400 && code <= 0x4DBF) ||
    (code >= 0x3040 && code <= 0x30FF) ||
    (code >= 0xAC00 && code <= 0xD7AF)
  );
}

function isTerminalPunct(ch: string): boolean {
  return ch === '.' || ch === '?' || ch === '!' || ch === '。' || ch === '？' || ch === '！';
}

function isClosingWrapper(ch: string): boolean {
  return (
    ch === '"' || ch === '\'' || ch === ')' || ch === ']' ||
    ch === '”' || ch === '’' || ch === '）' || ch === '」' || ch === '』' || ch === '》'
  );
}

function isWhitespace(ch: string): boolean {
  return ch === ' ' || ch === '\t' || ch === '\n' || ch === '\r';
}

function countSentenceUnits(text: string): [number, number] {
  let cjkCount: number = 0;
  let latinWords: number = 0;
  let inLatinWord: boolean = false;
  for (let i = 0; i < text.length; i++) {
    const ch: string = text.charAt(i);
    const code: number = text.charCodeAt(i);
    if (isCjkChar(code)) {
      cjkCount++;
      inLatinWord = false;
    } else if (isLatinWordChar(ch)) {
      if (!inLatinWord) {
        latinWords++;
        inLatinWord = true;
      }
    } else {
      inLatinWord = false;
    }
  }
  return [latinWords, cjkCount];
}

function meetsMinSentenceLength(text: string): boolean {
  const counts: [number, number] = countSentenceUnits(text);
  const latinWords: number = counts[0];
  const cjkChars: number = counts[1];
  return latinWords >= MIN_ENGLISH_WORDS || cjkChars >= MIN_CJK_CHARS || (latinWords * 2 + cjkChars) >= 6;
}

/**
 * 判断 text[dotIdx] 处的英文句点 '.' 是否属于小数、省略号或常见缩写（不应断句）。
 */
function isNonBoundaryDot(text: string, dotIdx: number, fullTextForLookahead: string, absDotIdx: number): boolean {
  const prevCh: string = dotIdx > 0 ? text.charAt(dotIdx - 1) : '';
  const nextCh: string = absDotIdx + 1 < fullTextForLookahead.length
    ? fullTextForLookahead.charAt(absDotIdx + 1)
    : '';

  // 1. 小数或版本号：3.5 / 2.0 / 0.6B
  if (isAsciiDigit(prevCh) && isAsciiDigit(nextCh)) {
    return true;
  }

  // 2. 省略号内部点号：...
  if (nextCh === '.') {
    return true;
  }

  // 3. 域名或紧接字母的多段缩写：e.g. / U.S. / example.com
  if ((nextCh >= 'a' && nextCh <= 'z') || (nextCh >= 'A' && nextCh <= 'Z')) {
    return true;
  }

  // 4. 提取点号前完整词（含内部点号如 U.S / e.g / Ph.D）
  let start: number = dotIdx - 1;
  while (start >= 0) {
    const c: string = text.charAt(start);
    if ((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c === '.') {
      start--;
    } else {
      break;
    }
  }
  const token: string = text.slice(start + 1, dotIdx).toLowerCase();
  if (token.length === 0) {
    return false;
  }
  if (ABBREVIATIONS.has(token)) {
    return true;
  }
  // 单字母首字母缩写：J. Smith / A. Lincoln（排除独立句末如 "... plan A."）
  if (token.length === 1 && token >= 'a' && token <= 'z') {
    const charBeforeSingle: string = start >= 0 ? text.charAt(start) : '';
    if (nextCh === ' ' && absDotIdx + 2 < fullTextForLookahead.length) {
      const afterSpace: string = fullTextForLookahead.charAt(absDotIdx + 2);
      if (afterSpace >= 'A' && afterSpace <= 'Z' && (charBeforeSingle === '' || charBeforeSingle === ' ')) {
        return true;
      }
    }
  }
  return false;
}

/**
 * 计算两次流式 partial 的词边界安全最长公共前缀长度（LocalAgreement-2 核心）。
 */
function wordSafeLcpLength(a: string, b: string): number {
  const minLen: number = Math.min(a.length, b.length);
  let i: number = 0;
  while (i < minLen && a.charAt(i) === b.charAt(i)) {
    i++;
  }
  if (i === 0 || (i === a.length && i === b.length)) {
    return i;
  }
  const divergedMidWord: boolean =
    isLatinWordChar(a.charAt(i - 1)) &&
    ((i < a.length && isLatinWordChar(a.charAt(i))) || (i < b.length && isLatinWordChar(b.charAt(i))));
  if (divergedMidWord) {
    while (i > 0 && isLatinWordChar(a.charAt(i - 1))) {
      i--;
    }
  }
  return i;
}

function endsWithDanglingWord(candidate: string): boolean {
  const m: RegExpMatchArray | null = candidate.match(/([A-Za-z']+)[.!?。！？"'”’）\]」』》\s]*$/);
  if (m === null) {
    return false;
  }
  return DANGLING_CLAUSE_END_WORDS.has(m[1].toLowerCase());
}

/**
 * 句子边界扫描器：严格只认句末标点（. ? ! 。 ？ ！），绝不在逗号/分号处切分。
 * - midStreamStrict=true 时，要求标点后已有至少 1 个非空白字符（真正开始说下一句，避开 ASR 块尾临时句点）且不以悬空虚词结尾。
 */
function findSentenceEndOffsets(
  slice: string,
  fullText: string,
  sliceStartOffset: number,
  enforceMinLength: boolean,
  midStreamStrict: boolean
): number[] {
  const ends: number[] = [];
  let segStart: number = 0;
  let i: number = 0;
  while (i < slice.length) {
    const ch: string = slice.charAt(i);
    if (!isTerminalPunct(ch)) {
      i++;
      continue;
    }
    const absIdx: number = sliceStartOffset + i;
    if (ch === '.' && isNonBoundaryDot(slice, i, fullText, absIdx)) {
      i++;
      continue;
    }
    let endIdx: number = i + 1;
    // 吸收连续感叹/问号及紧随的后引号/右括号
    while (endIdx < slice.length && (slice.charAt(endIdx) === '!' || slice.charAt(endIdx) === '?' || slice.charAt(endIdx) === '！' || slice.charAt(endIdx) === '？')) {
      endIdx++;
    }
    while (endIdx < slice.length && isClosingWrapper(slice.charAt(endIdx))) {
      endIdx++;
    }

    if (midStreamStrict) {
      // 句中提交必须已看到下一句至少 1 个实词/汉字，避免把停顿时的块尾假句点永久冻结
      let afterWs: number = endIdx;
      while (afterWs < slice.length && isWhitespace(slice.charAt(afterWs))) {
        afterWs++;
      }
      if (afterWs >= slice.length) {
        i = endIdx;
        continue;
      }
    }

    const candidate: string = slice.slice(segStart, endIdx).trim();
    if (
      candidate.length > 0 &&
      (!enforceMinLength || meetsMinSentenceLength(candidate)) &&
      (!midStreamStrict || !endsWithDanglingWord(candidate))
    ) {
      ends.push(endIdx);
      segStart = endIdx;
      while (segStart < slice.length && isWhitespace(slice.charAt(segStart))) {
        segStart++;
      }
    }
    i = endIdx;
  }
  return ends;
}

function normalizeTokenList(text: string): string[] {
  const out: string[] = [];
  let buf: string = '';
  for (let i = 0; i < text.length; i++) {
    const ch: string = text.charAt(i);
    const code: number = text.charCodeAt(i);
    if (isCjkChar(code)) {
      if (buf.length > 0) {
        out.push(buf.toLowerCase());
        buf = '';
      }
      out.push(ch);
    } else if (isLatinWordChar(ch)) {
      buf += ch;
    } else if (buf.length > 0) {
      out.push(buf.toLowerCase());
      buf = '';
    }
  }
  if (buf.length > 0) {
    out.push(buf.toLowerCase());
  }
  return out;
}

/**
 * 当最终文本与已冻结前缀因标点/空格略有出入时的容错尾部提取：跳过已冻结词数，绝不重复翻译已锁定句。
 */
function extractTailAfterCommitted(committedText: string, finalText: string): string {
  if (committedText.length === 0) {
    return finalText.trim();
  }
  if (finalText.startsWith(committedText)) {
    return finalText.slice(committedText.length).trim();
  }
  const trimmedCommitted: string = committedText.trim();
  const trimmedFinal: string = finalText.trim();
  if (trimmedFinal.startsWith(trimmedCommitted)) {
    return trimmedFinal.slice(trimmedCommitted.length).trim();
  }
  const committedTokens: string[] = normalizeTokenList(trimmedCommitted);
  if (committedTokens.length === 0) {
    return trimmedFinal;
  }
  // 扫描 finalText 跳过与 committedTokens 数量对应的词
  let skipped: number = 0;
  let inLatin: boolean = false;
  let cutPos: number = 0;
  for (let i = 0; i < trimmedFinal.length; i++) {
    const ch: string = trimmedFinal.charAt(i);
    const code: number = trimmedFinal.charCodeAt(i);
    if (isCjkChar(code)) {
      if (inLatin) {
        inLatin = false;
      }
      skipped++;
      cutPos = i + 1;
      if (skipped >= committedTokens.length) {
        break;
      }
    } else if (isLatinWordChar(ch)) {
      if (!inLatin) {
        inLatin = true;
        skipped++;
      }
      cutPos = i + 1;
    } else {
      if (inLatin) {
        inLatin = false;
        if (skipped >= committedTokens.length) {
          // 跳过紧随最后一个已提交词的句末标点
          cutPos = i;
          while (cutPos < trimmedFinal.length && (isTerminalPunct(trimmedFinal.charAt(cutPos)) || isClosingWrapper(trimmedFinal.charAt(cutPos)))) {
            cutPos++;
          }
          break;
        }
      }
    }
  }
  if (skipped < committedTokens.length) {
    return '';
  }
  // 若刚好在词尾结束，顺手吸收紧随的句末标点
  while (cutPos < trimmedFinal.length && (isTerminalPunct(trimmedFinal.charAt(cutPos)) || isClosingWrapper(trimmedFinal.charAt(cutPos)))) {
    cutPos++;
  }
  return trimmedFinal.slice(cutPos).trim();
}

/**
 * 句级实时提交器（LocalAgreement-2 + 严格整句冻结 + 支持长轮次软重置基线迁移）：
 * - 连续两次流式 partial 确认同一句末标点（. ? ! 。 ？ ！）且其后已出现新实词后立即提交翻译，绝不在逗号处强切；
 * - 过滤小数（3.5）、省略号与常见英文缩写（Dr. / Mr. / Mister / U.S. / e.g.）及悬空虚词；
 * - 精准记录每个句界首次稳定出现的绝对 utterance audioSec，为按句 CAM++ 切出干净音频区间；
 * - 长轮次软重置后调用 rebaseAfterSoftReset，保持 sentenceIdx 与时间轴单调递增并过滤切点边界重复尾词。
 */
export class SentenceCommitter {
  private readonly turnId: number;
  private baseTimeSec: number = 0;
  private committedText: string = '';
  private strippedEchoPrefix: string = '';
  private lastCommittedEndSec: number = 0;
  private lastCommittedBoundaryEstSec: number = 0;
  private lastCommittedBoundaryMinSec: number = 0;
  private nextSentenceIdx: number = 0;
  private prevLiveText: string = '';
  private prevLiveAudioSec: number = 0;
  private softResetTailWords: string[] = [];
  private softResetCount: number = 0;
  private readonly firstSeenPunctMap: Map<number, PunctObservation> = new Map<number, PunctObservation>();

  constructor(turnId: number) {
    this.turnId = turnId;
  }

  getTurnId(): number {
    return this.turnId;
  }

  getCommittedText(): string {
    return this.committedText;
  }

  /**
   * 返回与当前 native 流 raw_accum 字节对齐的已冻结前缀（含被静默剥离的软重置边界回声），
   * 供 commitStreamPrefix 传入底层强制前缀保持声学对齐。
   */
  getNativeCommittedPrefix(): string {
    return `${this.strippedEchoPrefix}${this.committedText}`;
  }

  getCommittedCount(): number {
    return this.nextSentenceIdx;
  }

  getLastCommittedEndSec(): number {
    return this.lastCommittedEndSec;
  }

  getBaseTimeSec(): number {
    return this.baseTimeSec;
  }

  getSoftResetCount(): number {
    return this.softResetCount;
  }

  /**
   * 为长轮次软重置估算上一已提交句的真实声学结束位置及能量谷搜索区间，
   * 尽量避免把下一句已说出的开头词误切掉。
   */
  getSoftResetHint(): SoftResetHint {
    const est: number = this.lastCommittedBoundaryEstSec > this.baseTimeSec
      ? this.lastCommittedBoundaryEstSec
      : this.lastCommittedEndSec;
    const minSearch: number = Math.max(
      this.baseTimeSec + 0.5,
      Math.min(this.lastCommittedBoundaryMinSec > this.baseTimeSec ? this.lastCommittedBoundaryMinSec : est - 0.45, est - 0.45)
    );
    const maxSearch: number = Math.min(this.lastCommittedEndSec + 0.10, est + 0.20);
    return {
      estBoundarySec: est,
      minSearchSec: minSearch,
      maxSearchSec: Math.max(minSearch, maxSearch),
    };
  }

  /**
   * 长轮次软重置：清空当前流的已提交文本与局部缓存，把时间轴原点迁移至 newBaseSec，
   * 并记录上一已提交句的末尾至多 5 词用于剥离切点边界的偶发回声碎片（中英文均支持）。
   */
  rebaseAfterSoftReset(newBaseSec: number, lastCommittedSentence: string = ''): void {
    this.baseTimeSec = Math.max(this.baseTimeSec, newBaseSec);
    this.lastCommittedEndSec = this.baseTimeSec;
    this.lastCommittedBoundaryEstSec = this.baseTimeSec;
    this.lastCommittedBoundaryMinSec = this.baseTimeSec;
    this.committedText = '';
    this.strippedEchoPrefix = '';
    this.prevLiveText = '';
    this.prevLiveAudioSec = this.baseTimeSec;
    this.firstSeenPunctMap.clear();
    this.softResetCount++;
    const tailTokens: string[] = normalizeTokenList(lastCommittedSentence);
    this.softResetTailWords = tailTokens.length > 0
      ? tailTokens.slice(Math.max(0, tailTokens.length - 5))
      : [];
  }

  private stripSoftResetBoundaryEcho(text: string): EchoStripResult {
    if (this.softResetTailWords.length === 0 || text.length === 0) {
      return { strippedPrefix: '', cleanedText: text };
    }
    const scanLimit: number = Math.min(text.length, 48);
    let punctPos: number = -1;
    let isCommaPunct: boolean = false;
    for (let i = 0; i < scanLimit; i++) {
      const ch: string = text.charAt(i);
      if (isTerminalPunct(ch)) {
        punctPos = i;
        isCommaPunct = false;
        break;
      }
      if (ch === ',' || ch === '，') {
        punctPos = i;
        isCommaPunct = true;
        break;
      }
    }
    if (punctPos < 0) {
      return { strippedPrefix: '', cleanedText: text };
    }
    let afterEnd: number = punctPos + 1;
    while (afterEnd < text.length && (isTerminalPunct(text.charAt(afterEnd)) || isClosingWrapper(text.charAt(afterEnd)))) {
      afterEnd++;
    }
    const prefixTokens: string[] = normalizeTokenList(text.slice(0, punctPos));
    const minTokens: number = isCommaPunct ? 2 : 1;
    if (prefixTokens.length < minTokens || prefixTokens.length > 4 || prefixTokens.length > this.softResetTailWords.length) {
      return { strippedPrefix: '', cleanedText: text };
    }
    const offset: number = this.softResetTailWords.length - prefixTokens.length;
    for (let k = 0; k < prefixTokens.length; k++) {
      if (prefixTokens[k] !== this.softResetTailWords[offset + k]) {
        return { strippedPrefix: '', cleanedText: text };
      }
    }
    while (afterEnd < text.length && isWhitespace(text.charAt(afterEnd))) {
      afterEnd++;
    }
    return {
      strippedPrefix: text.slice(0, afterEnd),
      cleanedText: text.slice(afterEnd),
    };
  }

  private removeBoundaryEchoPrefix(trimmedStart: string, updateStored: boolean): string {
    if (this.committedText.length > 0) {
      if (this.strippedEchoPrefix.length > 0 && trimmedStart.startsWith(this.strippedEchoPrefix)) {
        return trimmedStart.slice(this.strippedEchoPrefix.length).trimStart();
      }
      return trimmedStart;
    }
    if (this.softResetTailWords.length > 0) {
      const stripped: EchoStripResult = this.stripSoftResetBoundaryEcho(trimmedStart);
      if (updateStored) {
        this.strippedEchoPrefix = stripped.strippedPrefix;
      }
      return stripped.cleanedText;
    }
    if (this.strippedEchoPrefix.length > 0 && trimmedStart.startsWith(this.strippedEchoPrefix)) {
      return trimmedStart.slice(this.strippedEchoPrefix.length).trimStart();
    }
    return trimmedStart;
  }

  /**
   * 供 native 流式 token 回调实时提取未冻结灰字尾巴，自动隐藏软重置边界回声与已冻结前缀。
   */
  extractLivePreviewTail(rawLiveText: string): string {
    const cleanFull: string = this.removeBoundaryEchoPrefix(rawLiveText.trimStart(), false);
    if (this.committedText.length === 0) {
      return cleanFull;
    }
    if (cleanFull.startsWith(this.committedText)) {
      return cleanFull.slice(this.committedText.length).trimStart();
    }
    const trimCommitted: string = this.committedText.trim();
    if (cleanFull.startsWith(trimCommitted)) {
      return cleanFull.slice(trimCommitted.length).trimStart();
    }
    return '';
  }

  onPartial(rawLiveText: string, streamAudioSec: number): SentenceCommitUpdate {
    const absAudioSec: number = this.baseTimeSec + Math.max(0, streamAudioSec);
    const liveText: string = this.removeBoundaryEchoPrefix(rawLiveText.trimStart(), true);
    if (liveText.length === 0) {
      return {
        committed: [],
        committedFullText: this.committedText,
        uncommittedText: '',
      };
    }

    const baseOffset: number = liveText.startsWith(this.committedText) ? this.committedText.length : 0;

    // 1. 记录当前 partial 首次出现各句界标点的绝对音频时刻及声学边界估算
    const previewEnds: number[] = findSentenceEndOffsets(
      liveText.slice(baseOffset),
      liveText,
      baseOffset,
      false,
      false
    );
    const prevRefSec: number = this.prevLiveAudioSec > this.baseTimeSec ? this.prevLiveAudioSec : this.baseTimeSec;
    const hopSpanSec: number = Math.max(0.2, absAudioSec - prevRefSec);
    for (let i = 0; i < previewEnds.length; i++) {
      const absEnd: number = baseOffset + previewEnds[i];
      if (!this.firstSeenPunctMap.has(absEnd)) {
        const trailingAfterPunct: string = liveText.slice(absEnd).trim();
        const counts: [number, number] = countSentenceUnits(trailingAfterPunct);
        const estTailSec: number = counts[0] * 0.28 + counts[1] * 0.20;
        const clampedTailSec: number = Math.min(Math.max(0, hopSpanSec - 0.10), estTailSec);
        const estBoundarySec: number = Math.max(this.lastCommittedEndSec, absAudioSec - clampedTailSec);
        this.firstSeenPunctMap.set(absEnd, {
          firstSeenSec: absAudioSec,
          prevStepSec: prevRefSec,
          estBoundarySec: estBoundarySec,
        });
      }
    }

    // 2. LocalAgreement-2：首次 partial 只建立基线，二次起取词边界安全 LCP
    const newlyCommitted: CommittedSentence[] = [];
    if (this.prevLiveText.length > 0 && liveText.startsWith(this.committedText)) {
      const lcpLen: number = wordSafeLcpLength(this.prevLiveText, liveText);
      const agreedLen: number = Math.max(this.committedText.length, lcpLen);
      const agreedTail: string = liveText.slice(this.committedText.length, agreedLen);

      const confirmedEnds: number[] = findSentenceEndOffsets(
        agreedTail,
        liveText,
        this.committedText.length,
        true,
        true
      );

      const batch: PendingBatchItem[] = [];
      let localStart: number = 0;
      const baseCommittedLen: number = this.committedText.length;
      for (let i = 0; i < confirmedEnds.length; i++) {
        const endInTail: number = confirmedEnds[i];
        const sentText: string = agreedTail.slice(localStart, endInTail).trim();
        localStart = endInTail;
        if (sentText.length === 0) {
          continue;
        }
        const absEnd: number = baseCommittedLen + endInTail;
        const obs: PunctObservation | undefined = this.firstSeenPunctMap.get(absEnd);
        const fallbackSec: number = this.prevLiveAudioSec > this.baseTimeSec ? this.prevLiveAudioSec : absAudioSec;
        const rawEndSec: number = Math.min(absAudioSec, obs !== undefined ? obs.firstSeenSec : fallbackSec);
        batch.push({ text: sentText, absEnd: absEnd, rawEndSec: rawEndSec });
      }

      // 防追赶期同批多句时间戳坍缩为 0.10s：若同批多句共用同一 rawEndSec，按字符比例分摊区间
      if (batch.length === 1) {
        const item: PendingBatchItem = batch[0];
        const startSec: number = this.lastCommittedEndSec;
        const endSec: number = Math.max(startSec + 0.1, item.rawEndSec);
        newlyCommitted.push({
          turnId: this.turnId,
          sentenceIdx: this.nextSentenceIdx++,
          text: item.text,
          startSec: startSec,
          endSec: endSec,
        });
        this.committedText = liveText.slice(0, item.absEnd);
        this.lastCommittedEndSec = endSec;
        const lastObs: PunctObservation | undefined = this.firstSeenPunctMap.get(item.absEnd);
        this.lastCommittedBoundaryEstSec = lastObs !== undefined ? lastObs.estBoundarySec : endSec;
        this.lastCommittedBoundaryMinSec = lastObs !== undefined ? lastObs.prevStepSec : Math.max(this.baseTimeSec, endSec - 0.5);
        this.softResetTailWords = [];
      } else if (batch.length > 1) {
        let idx: number = 0;
        while (idx < batch.length) {
          let runEnd: number = idx;
          while (
            runEnd + 1 < batch.length &&
            Math.abs(batch[runEnd + 1].rawEndSec - batch[idx].rawEndSec) < 0.35
          ) {
            runEnd++;
          }
          const spanStart: number = this.lastCommittedEndSec;
          const spanEnd: number = Math.max(spanStart + 0.2 * (runEnd - idx + 1), batch[runEnd].rawEndSec);
          const spanDur: number = spanEnd - spanStart;
          let runChars: number = 0;
          for (let j = idx; j <= runEnd; j++) {
            runChars += Math.max(1, batch[j].text.length);
          }
          let curSec: number = spanStart;
          for (let j = idx; j <= runEnd; j++) {
            const isLastInRun: boolean = j === runEnd;
            const frac: number = Math.max(1, batch[j].text.length) / runChars;
            const endSec: number = isLastInRun ? spanEnd : Math.min(spanEnd, curSec + spanDur * frac);
            newlyCommitted.push({
              turnId: this.turnId,
              sentenceIdx: this.nextSentenceIdx++,
              text: batch[j].text,
              startSec: curSec,
              endSec: Math.max(curSec + 0.1, endSec),
            });
            curSec = endSec;
            this.committedText = liveText.slice(0, batch[j].absEnd);
            this.lastCommittedEndSec = endSec;
          }
          idx = runEnd + 1;
        }
        const lastBatchItem: PendingBatchItem = batch[batch.length - 1];
        const lastObs: PunctObservation | undefined = this.firstSeenPunctMap.get(lastBatchItem.absEnd);
        this.lastCommittedBoundaryEstSec = lastObs !== undefined ? lastObs.estBoundarySec : this.lastCommittedEndSec;
        this.lastCommittedBoundaryMinSec = lastObs !== undefined ? lastObs.prevStepSec : Math.max(this.baseTimeSec, this.lastCommittedEndSec - 0.5);
        this.softResetTailWords = [];
      }
    }

    this.prevLiveText = liveText;
    this.prevLiveAudioSec = absAudioSec;

    const uncommitted: string = liveText.startsWith(this.committedText)
      ? liveText.slice(this.committedText.length).trimStart()
      : extractTailAfterCommitted(this.committedText, liveText);

    return {
      committed: newlyCommitted,
      committedFullText: this.committedText,
      uncommittedText: uncommitted,
    };
  }

  /**
   * 轮次结束（VAD 停顿或 28s 上限）：扣除当前流内已冻结前缀后，将剩余未提交文本按句末标点拆分为最终句子提交。
   */
  flushFinal(rawFinalText: string, finalAudioSec: number): SentenceCommitUpdate {
    const cleanFinal: string = this.removeBoundaryEchoPrefix(rawFinalText.trim(), true).trim();
    const tail: string = extractTailAfterCommitted(this.committedText, cleanFinal);
    if (tail.length === 0) {
      return {
        committed: [],
        committedFullText: this.committedText,
        uncommittedText: '',
      };
    }

    // 在剩余尾部按句末标点拆分（允许短句如 "Thank you."，若尾部无标点则整体作为 1 句）
    const endOffsets: number[] = findSentenceEndOffsets(tail, tail, 0, true, false);
    const parts: string[] = [];
    let cursor: number = 0;
    for (let i = 0; i < endOffsets.length; i++) {
      const seg: string = tail.slice(cursor, endOffsets[i]).trim();
      if (seg.length > 0) {
        parts.push(seg);
      }
      cursor = endOffsets[i];
    }
    const leftover: string = tail.slice(cursor).trim();
    if (leftover.length > 0) {
      // 如果末尾剩一个极短句且前面已有句，单独成句或仅当太短时并入
      if (parts.length > 0 && !meetsMinSentenceLength(leftover)) {
        parts[parts.length - 1] = `${parts[parts.length - 1]} ${leftover}`.trim();
      } else {
        parts.push(leftover);
      }
    }
    if (parts.length === 0) {
      parts.push(tail);
    }

    const committed: CommittedSentence[] = [];
    const spanStart: number = this.lastCommittedEndSec;
    const spanEnd: number = Math.max(spanStart + 0.1, finalAudioSec);
    const totalDur: number = spanEnd - spanStart;
    let totalChars: number = 0;
    for (let i = 0; i < parts.length; i++) {
      totalChars += Math.max(1, parts[i].length);
    }

    let cursorSec: number = spanStart;
    for (let i = 0; i < parts.length; i++) {
      const isLast: boolean = i === parts.length - 1;
      const frac: number = Math.max(1, parts[i].length) / totalChars;
      const endSec: number = isLast ? spanEnd : Math.min(spanEnd, cursorSec + totalDur * frac);
      committed.push({
        turnId: this.turnId,
        sentenceIdx: this.nextSentenceIdx++,
        text: parts[i],
        startSec: cursorSec,
        endSec: Math.max(cursorSec + 0.05, endSec),
      });
      cursorSec = endSec;
    }

    this.committedText = this.committedText.length > 0
      ? `${this.committedText} ${tail}`.trim()
      : tail;
    this.lastCommittedEndSec = spanEnd;

    return {
      committed: committed,
      committedFullText: this.committedText,
      uncommittedText: '',
    };
  }
}
