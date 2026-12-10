/**
 * 标点子句流式切分器：
 * - 常规句内逗号（，/,）与顿号（、）保留在同一句内交给 TTS 自然连贯合成，避免逐逗号停顿；
 * - 仅在句末强标点或超长句兜底阈值处切分，缩短首句延迟同时保持自然语流。
 */
export class ClauseSplitter {
  private static readonly CJK_RE: RegExp = /[\u3400-\u9fff]/;

  private static isDigit(ch: string): boolean {
    return ch.length === 1 && ch >= '0' && ch <= '9';
  }

  /**
   * 半角句点不是句末的情形：小数点（1.6）、缩写/域名（U.S. / e.g / a.b）。
   * 千分位逗号（1,600）同理不能当作逗号切分点。
   */
  private static isNonTerminalMark(text: string, i: number): boolean {
    const ch: string = text.charAt(i);
    if (ch !== '.' && ch !== ',') {
      return false;
    }
    const prev: string = i > 0 ? text.charAt(i - 1) : '';
    const next: string = i + 1 < text.length ? text.charAt(i + 1) : '';
    if (ClauseSplitter.isDigit(prev) && ClauseSplitter.isDigit(next)) {
      return true;
    }
    return ch === '.' && next.length > 0 && /[A-Za-z]/.test(next) && /[A-Za-z]/.test(prev);
  }

  private static splitLongSentenceByComma(sentence: string): string[] {
    const trimmed: string = sentence.trim();
    if (trimmed.length === 0) {
      return [];
    }
    const isCjk: boolean = ClauseSplitter.CJK_RE.test(trimmed);
    const maxSentenceLen: number = isCjk ? 48 : 120;
    const minSubChunk: number = isCjk ? 16 : 40;
    if (trimmed.length <= maxSentenceLen) {
      return [trimmed];
    }
    const commaSet: string = '，,';
    const pieces: string[] = [];
    let start: number = 0;
    for (let i = 0; i < trimmed.length; i++) {
      const ch: string = trimmed.charAt(i);
      if (commaSet.indexOf(ch) >= 0 && !ClauseSplitter.isNonTerminalMark(trimmed, i) && (i + 1 - start) >= minSubChunk && (trimmed.length - (i + 1)) >= minSubChunk) {
        const part: string = trimmed.slice(start, i + 1).trim();
        if (part.length > 0) {
          pieces.push(part);
          start = i + 1;
        }
      }
    }
    const tail: string = trimmed.slice(start).trim();
    if (tail.length > 0) {
      pieces.push(tail);
    }
    return pieces;
  }

  static splitForStreaming(text: string, minChars: number = 6): string[] {
    const trimmed: string = text.trim();
    if (trimmed.length === 0) {
      return [];
    }
    const raw: string[] = [];
    let current: string = '';
    const strongPunctSet: string = '。！？；.!?;\n';
    for (let i = 0; i < trimmed.length; i++) {
      const ch: string = trimmed.charAt(i);
      current += ch;
      if (strongPunctSet.indexOf(ch) >= 0 && !ClauseSplitter.isNonTerminalMark(trimmed, i)) {
        const piece: string = current.trim();
        if (piece.length > 0) {
          const subPieces: string[] = ClauseSplitter.splitLongSentenceByComma(piece);
          for (let j = 0; j < subPieces.length; j++) {
            raw.push(subPieces[j]);
          }
        }
        current = '';
      }
    }
    const rem: string = current.trim();
    if (rem.length > 0) {
      const subPieces: string[] = ClauseSplitter.splitLongSentenceByComma(rem);
      for (let j = 0; j < subPieces.length; j++) {
        raw.push(subPieces[j]);
      }
    }
    if (raw.length === 0) {
      return [];
    }

    const merged: string[] = [];
    for (let i = 0; i < raw.length; i++) {
      const seg: string = raw[i];
      if (merged.length > 0 && merged[merged.length - 1].length < minChars) {
        merged[merged.length - 1] = merged[merged.length - 1] + seg;
      } else {
        merged.push(seg);
      }
    }
    if (merged.length > 1 && merged[merged.length - 1].length < 4) {
      const tail: string = merged.pop() ?? '';
      merged[merged.length - 1] = merged[merged.length - 1] + tail;
    }
    return merged;
  }

  static findReadyClauseEnd(fullText: string, fromIdx: number, langCode: string): number {
    const slice: string = fullText.slice(fromIdx);
    const isCjk: boolean = langCode === 'zh' || langCode === 'ja' || langCode === 'yue';
    const minStrongLen: number = isCjk ? 6 : 16;
    if (slice.length < minStrongLen) {
      return -1;
    }
    const strongPunctSet: string = '。！？；.!?;,\n'.replace(',', '');
    for (let i = minStrongLen - 1; i < slice.length; i++) {
      const ch: string = slice.charAt(i);
      if (strongPunctSet.indexOf(ch) < 0) {
        continue;
      }
      // 流式译文停在 "1." 时下一个 token 可能是小数位，等更多文本再判定
      if (ch === '.' && i === slice.length - 1 && i > 0 && ClauseSplitter.isDigit(slice.charAt(i - 1))) {
        return -1;
      }
      if (ClauseSplitter.isNonTerminalMark(slice, i)) {
        continue;
      }
      return fromIdx + i + 1;
    }
    const commaThreshold: number = isCjk ? 18 : 48;
    if (slice.length < commaThreshold) {
      return -1;
    }
    const commaSet: string = '，,';
    for (let i = commaThreshold - 1; i < slice.length; i++) {
      if (commaSet.indexOf(slice.charAt(i)) >= 0 && !ClauseSplitter.isNonTerminalMark(slice, i) &&
        !(i === slice.length - 1 && i > 0 && ClauseSplitter.isDigit(slice.charAt(i - 1)))) {
        return fromIdx + i + 1;
      }
    }
    return -1;
  }
}
