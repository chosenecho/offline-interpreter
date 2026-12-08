/**
 * 标点子句流式切分器（1:1 对齐 Android / PC）：
 * 将译文按标点切分为短子句，首子句合成后立刻推入 A2DP AudioRenderer 播放，压缩 TTFA。
 */
export class ClauseSplitter {
  static splitForStreaming(text: string, minChars: number = 6): string[] {
    const trimmed: string = text.trim();
    if (trimmed.length === 0) {
      return [];
    }
    const raw: string[] = [];
    let current: string = '';
    const punctSet: string = '，。！？；,;!?、\n';
    for (let i = 0; i < trimmed.length; i++) {
      const ch: string = trimmed.charAt(i);
      current += ch;
      if (punctSet.indexOf(ch) >= 0) {
        const piece: string = current.trim();
        if (piece.length > 0) {
          raw.push(piece);
        }
        current = '';
      }
    }
    const rem: string = current.trim();
    if (rem.length > 0) {
      raw.push(rem);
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
    const minLen: number = (langCode === 'zh' || langCode === 'ja' || langCode === 'yue') ? 6 : 16;
    if (slice.length < minLen) {
      return -1;
    }
    const punctSet: string = '。！？；，.!?;,\n';
    for (let i = minLen - 1; i < slice.length; i++) {
      if (punctSet.indexOf(slice.charAt(i)) >= 0) {
        return fromIdx + i + 1;
      }
    }
    return -1;
  }
}
