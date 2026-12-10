import { LanguageOption } from '../../../model/InterpreterModels';

const GENERIC_PREFIX_RE: RegExp =
  /^\s*(?:[\(\[【]\s*(?:说话人\s*[A-F]|我|对方)\s*[\)\]】]|(?:说话人\s*[A-F]|译文|翻译结果|待翻译文本|前文参考(?:[（(][^）)]*[）)])?|仅[作做]语境(?:[^:：\n]{0,16})?))\s*[:：]?\s*/;

const ECHOED_HEADER_RE: RegExp =
  /(?:前文参考|待翻译文本|仅[作做]语境|参考上面的信息|不需要翻译上文|勿译)/;

/**
 * 纯单句直译 Hy-MT3-1.8B Prompt 构造器：
 * - 彻底移除跨句上下文拼接，避免 1.8B 小模型复译上文或泄漏“待翻译文本/仅作语境”等提示标签；
 * - 恒定指令前缀 100% 命中 translator_engine.cpp 的 LCP KV-Cache，降低每次 prefill 耗时。
 */
export class HyMtPromptBuilder {
  buildPrompt(sourceText: string, targetLang: LanguageOption): string {
    return this.buildDirectPrompt(sourceText, targetLang);
  }

  buildDirectPrompt(sourceText: string, targetLang: LanguageOption): string {
    return `将以下文本翻译为${targetLang.displayName}，注意只需要输出翻译后的结果，不要额外解释：\n\n${sourceText.trim()}`;
  }

  hasEchoedPrompt(rawOutput: string): boolean {
    return ECHOED_HEADER_RE.test(rawOutput);
  }

  sanitizeOutput(rawOutput: string): string {
    let cleaned: string = rawOutput.trim();
    const targetMarkerIdx: number = cleaned.lastIndexOf('待翻译文本');
    if (targetMarkerIdx >= 0) {
      cleaned = cleaned.slice(targetMarkerIdx);
    }
    for (let i = 0; i < 3; i++) {
      const next: string = cleaned.replace(GENERIC_PREFIX_RE, '').trim();
      if (next === cleaned) {
        break;
      }
      cleaned = next;
    }
    return cleaned;
  }
}
