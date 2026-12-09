import { SourceLangLockCode } from '../../../model/InterpreterModels';

/**
 * 零延迟纯文本语种规则判定：
 * 支持 zh / en / ja / ko / yue。
 */
export function detectTextLanguage(text: string, lockedLang: SourceLangLockCode = 'auto'): string {
  if (lockedLang !== 'auto') {
    return lockedLang;
  }
  let cjk: number = 0;
  let kana: number = 0;
  let hangul: number = 0;
  let latin: number = 0;
  let otherScript: boolean = false;
  let yueMarkers: number = 0;
  const yueChars: string = '嘅喺咗佢冇唔啲咩㗎喇嘢嚟瞓';

  for (let i = 0; i < text.length; i++) {
    const code: number = text.charCodeAt(i);
    if ((code >= 0x3041 && code <= 0x3096) || (code >= 0x30A1 && code <= 0x30FA)) {
      kana += 1;
    } else if ((code >= 0xAC00 && code <= 0xD7AF) || (code >= 0x1100 && code <= 0x11FF)) {
      hangul += 1;
    } else if ((code >= 0x4E00 && code <= 0x9FFF) || (code >= 0x3400 && code <= 0x4DBF)) {
      cjk += 1;
      if (yueChars.indexOf(text.charAt(i)) >= 0) {
        yueMarkers += 1;
      }
    } else if ((code >= 65 && code <= 90) || (code >= 97 && code <= 122)) {
      latin += 1;
    } else if (code > 0x7F && code !== 0x00A0 && !(code >= 0x2000 && code <= 0x206F) &&
      !(code >= 0x3000 && code <= 0x303F) && !(code >= 0x30FB && code <= 0x30FE) &&
      !(code >= 0xFF01 && code <= 0xFF20) && !(code >= 0xFF3B && code <= 0xFF40) &&
      !(code >= 0xFF5B && code <= 0xFF65)) {
      // Unrecognised script/symbol: favour translating over guessing that a sentence is SELF.
      otherScript = true;
    }
  }

  const mandarinMarker: boolean = /[这吗们说请谢还]/.test(text);
  if (otherScript || (latin > 0 && cjk + kana + hangul > 0) || (hangul > 0 && kana > 0)) {
    return 'und';
  }
  // A foreign place name inside another sentence must not veto translation.
  if (hangul > 0) {
    return hangul >= 2 && cjk === 0 ? 'ko' : 'und';
  }
  if (kana > 0) {
    return kana >= 2 && kana * 3 >= cjk && !mandarinMarker && yueMarkers === 0 ? 'ja' : 'und';
  }
  if (cjk > 0) {
    if (yueMarkers >= 1) {
      return mandarinMarker ? 'und' : 'yue';
    }
    // Pure Han names/single glyphs remain 'und'; >=2 pure CJK characters classify as 'zh'.
    if (mandarinMarker || cjk >= 2) {
      return 'zh';
    }
    return 'und';
  }
  if (latin > 0) {
    const tokens: string[] = text.toLowerCase().split(/[^a-z]+/);
    const anchors: string[] = [
      'the', 'and', 'is', 'are', 'was', 'were', 'that', 'this', 'with', 'for', 'from',
      'have', 'has', 'had', 'not', 'but', 'you', 'your', 'they', 'we', 'our', 'would',
      'should', 'could', 'what', 'when', 'where', 'why', 'which', 'about', 'into',
      'there', 'here', 'everyone', 'hello', 'please', 'yes', 'no', 'okay', 'sir', 'mr',
      'in', 'of', 'to', 'on', 'it',
    ];
    const hits: string[] = anchors.filter((word: string): boolean => tokens.indexOf(word) >= 0);
    if (hits.length >= 1) {
      return 'en';
    }
  }
  return 'und';
}
