/**
 * TTS 前端文本规整（Text Normalization）：
 * - 中文：把小数 / 百分数 / 千分位数字展开为汉字读法（"1.6亿" → "一点六亿"，"3.5%" → "百分之三点五"），
 *   避免系统 TTS 或子句切分把小数点当句号，读成"1亿"；
 * - 其它语言暂只去掉千分位逗号，不改写数字（Supertonic 自带读数逻辑）。
 */
const ZH_DIGITS: string[] = ['零', '一', '二', '三', '四', '五', '六', '七', '八', '九'];
const ZH_UNITS: string[] = ['', '十', '百', '千'];
const ZH_GROUPS: string[] = ['', '万', '亿', '万亿'];

export class TtsTextNormalizer {
  static normalize(text: string, langCode: string): string {
    // 千分位逗号：1,600,000 → 1600000（仅匹配 数字,三位数字 的形态）
    let out: string = text.replace(/(\d),(?=\d{3}(?!\d))/g, '$1');
    if (langCode !== 'zh' && langCode !== 'yue') {
      return out;
    }
    out = out.replace(/(\d+(?:\.\d+)?)\s*[%％]/g, (_m: string, num: string): string =>
      '百分之' + TtsTextNormalizer.readNumberZh(num));
    out = out.replace(/(\d+)\.(\d+)/g, (_m: string, intPart: string, frac: string): string =>
      TtsTextNormalizer.readNumberZh(`${intPart}.${frac}`));
    return out;
  }

  static readNumberZh(num: string): string {
    const dot: number = num.indexOf('.');
    const intPart: string = dot >= 0 ? num.slice(0, dot) : num;
    const frac: string = dot >= 0 ? num.slice(dot + 1) : '';
    let result: string = TtsTextNormalizer.readIntegerZh(intPart);
    if (frac.length > 0) {
      result += '点';
      for (let i = 0; i < frac.length; i++) {
        result += ZH_DIGITS[frac.charCodeAt(i) - 48];
      }
    }
    return result;
  }

  static readIntegerZh(digits: string): string {
    const trimmed: string = digits.replace(/^0+(?=\d)/, '');
    if (trimmed.length === 0) {
      return '零';
    }
    if (trimmed.length > 16) {
      let spelled: string = '';
      for (let i = 0; i < trimmed.length; i++) {
        spelled += ZH_DIGITS[trimmed.charCodeAt(i) - 48];
      }
      return spelled;
    }
    if (trimmed === '0') {
      return '零';
    }
    const groups: string[] = [];
    for (let end = trimmed.length; end > 0; end -= 4) {
      groups.unshift(trimmed.slice(Math.max(0, end - 4), end));
    }
    let result: string = '';
    let pendingZero: boolean = false;
    for (let g = 0; g < groups.length; g++) {
      const grp: string = groups[g].padStart(4, '0');
      const groupIdx: number = groups.length - 1 - g;
      if (grp === '0000') {
        pendingZero = result.length > 0;
        continue;
      }
      if (result.length > 0 && (pendingZero || grp.charAt(0) === '0')) {
        result += '零';
      }
      pendingZero = false;
      result += TtsTextNormalizer.readGroupZh(grp) + ZH_GROUPS[groupIdx];
    }
    if (result.startsWith('一十')) {
      result = result.slice(1);
    }
    return result;
  }

  private static readGroupZh(grp: string): string {
    let s: string = '';
    let zero: boolean = false;
    for (let i = 0; i < 4; i++) {
      const d: number = grp.charCodeAt(i) - 48;
      if (d === 0) {
        zero = s.length > 0;
        continue;
      }
      if (zero) {
        s += '零';
        zero = false;
      }
      s += ZH_DIGITS[d] + ZH_UNITS[3 - i];
    }
    return s;
  }
}
