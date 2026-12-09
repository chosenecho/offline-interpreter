/**
 * 标点子句流式切分器：
 * - 常规句内逗号（，/,）与顿号（、）保留在同一句内交给 TTS 自然连贯合成，避免逐逗号停顿；
 * - 仅在句末强标点或超长句兜底阈值处切分，缩短首句延迟同时保持自然语流。
 */
export class ClauseSplitter {
  private static readonly CJK_RE: RegExp = /[\u3400-\u9fff]/;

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
      if (commaSet.indexOf(ch) >= 0 && (i + 1 - start) >= minSubChunk && (trimmed.length - (i + 1)) >= minSubChunk) {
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
      if (strongPunctSet.indexOf(ch) >= 0) {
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
      if (strongPunctSet.indexOf(slice.charAt(i)) >= 0) {
        return fromIdx + i + 1;
      }
    }
    const commaThreshold: number = isCjk ? 18 : 48;
    if (slice.length < commaThreshold) {
      return -1;
    }
    const commaSet: string = '，,';
    for (let i = commaThreshold - 1; i < slice.length; i++) {
      if (commaSet.indexOf(slice.charAt(i)) >= 0) {
        return fromIdx + i + 1;
      }
    }
    return -1;
  }
}
