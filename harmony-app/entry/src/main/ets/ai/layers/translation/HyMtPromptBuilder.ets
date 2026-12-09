import { LanguageOption } from '../../../model/InterpreterModels';

const GENERIC_PREFIX_RE: RegExp =
  /^\s*(?:[\(\[【]\s*(?:说话人\s*[A-F]|我|对方)\s*[\)\]】]|(?:说话人\s*[A-F]|译文|翻译结果|待翻译文本))\s*[:：]?\s*/;

/** 实时翻译只接收本段原文。 */
export class HyMtPromptBuilder {
  buildDirectPrompt(sourceText: string, targetLang: LanguageOption): string {
    return `将以下文本翻译为${targetLang.displayName}，注意只需要输出翻译后的结果，不要额外解释：\n\n${sourceText.trim()}`;
  }

  sanitizeOutput(rawOutput: string): string {
    let cleaned: string = rawOutput.trim();
    for (let i = 0; i < 2; i++) {
      const next: string = cleaned.replace(GENERIC_PREFIX_RE, '').trim();
      if (next === cleaned) {
        break;
      }
      cleaned = next;
    }
    return cleaned;
  }
}
