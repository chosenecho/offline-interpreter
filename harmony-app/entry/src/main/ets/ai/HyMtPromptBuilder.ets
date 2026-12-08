import { LanguageOption } from '../model/InterpreterModels';

const GENERIC_PREFIX_RE: RegExp =
  /^\s*(?:[\(\[【]\s*(?:说话人\s*[A-F]|我|对方)\s*[\)\]】]|(?:说话人\s*[A-F]|译文|翻译结果))\s*[:：]?\s*/;

/**
 * 极简确定性 Hy-MT3-1.8B Prompt 构造器：
 * - 使用 Hy-MT3 官方 SFT 直译模板，彻底杜绝 1.8B 模型复述上下文标签引发的递归雪崩；
 * - 每句 100% 命中静态指令前缀 LCP KV-Cache 复用。
 */
export class HyMtPromptBuilder {
  buildPrompt(sourceText: string, targetLang: LanguageOption): string {
    return `将以下文本翻译为${targetLang.displayName}，注意只需要输出翻译后的结果，不要额外解释：\n\n${sourceText.trim()}`;
  }

  sanitizeOutput(rawOutput: string): string {
    return rawOutput.trim().replace(GENERIC_PREFIX_RE, '').trim();
  }
}
