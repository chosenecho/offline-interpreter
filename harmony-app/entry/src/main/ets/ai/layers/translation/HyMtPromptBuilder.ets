import { LanguageOption } from '../../../model/InterpreterModels';

interface PromptTurnEntry {
  source: string;
  tsMs: number;
}

const GENERIC_PREFIX_RE: RegExp =
  /^\s*(?:[\(\[【]\s*(?:说话人\s*[A-F]|我|对方)\s*[\)\]】]|(?:说话人\s*[A-F]|译文|翻译结果|待翻译文本|前文参考(?:（仅作语境，勿译）)?))\s*[:：]?\s*/;

/**
 * 安全上下文 Hy-MT3-1.8B Prompt 构造器：
 * - 保持静态指令前缀置顶以 100% 命中 translator_engine.cpp LCP KV-Cache 复用；
 * - 滑动窗口仅保存干净的 ASR 原文（最多 2 轮 / 160 字符 / 60 秒），绝不回灌模型译文或说话人标签，
 *   从根源杜绝 1.8B 模型复述上下文导致的长度雪崩。
 */
export class HyMtPromptBuilder {
  private readonly maxTurns: number;
  private readonly maxChars: number;
  private readonly expireMs: number;
  private history: PromptTurnEntry[] = [];

  constructor(maxTurns: number = 2, maxChars: number = 160, expireMs: number = 60000) {
    this.maxTurns = maxTurns;
    this.maxChars = maxChars;
    this.expireMs = expireMs;
  }

  buildPrompt(sourceText: string, targetLang: LanguageOption, nowMs: number = Date.now()): string {
    const src: string = sourceText.trim();
    const bg: string = this.buildBackground(nowMs);
    if (bg.length > 0) {
      return `将以下文本翻译为${targetLang.displayName}，注意只需要输出翻译后的结果，不要额外解释。\n\n前文参考（仅作语境，勿译）：\n${bg}\n\n待翻译文本：\n${src}`;
    }
    return this.buildDirectPrompt(src, targetLang);
  }

  buildDirectPrompt(sourceText: string, targetLang: LanguageOption): string {
    return `将以下文本翻译为${targetLang.displayName}，注意只需要输出翻译后的结果，不要额外解释：\n\n${sourceText.trim()}`;
  }

  recordSourceOnly(sourceText: string, nowMs: number = Date.now()): void {
    const cleanSrc: string = sourceText.trim();
    if (cleanSrc.length === 0) {
      return;
    }
    if (this.history.length > 0 && nowMs - this.history[this.history.length - 1].tsMs > this.expireMs) {
      this.history = [];
    }
    this.history.push({ source: cleanSrc, tsMs: nowMs });
    while (this.history.length > this.maxTurns) {
      this.history.shift();
    }
  }

  hasContext(nowMs: number = Date.now()): boolean {
    return this.buildBackground(nowMs).length > 0;
  }

  clear(): void {
    this.history = [];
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

  private buildBackground(nowMs: number): string {
    if (this.history.length === 0) {
      return '';
    }
    const last: PromptTurnEntry = this.history[this.history.length - 1];
    if (nowMs - last.tsMs > this.expireMs) {
      this.history = [];
      return '';
    }
    const lines: string[] = [];
    let totalLen: number = 0;
    for (let i = 0; i < this.history.length; i++) {
      const line: string = this.history[i].source;
      if (totalLen + line.length > this.maxChars && lines.length > 0) {
        break;
      }
      lines.push(line);
      totalLen += line.length + 1;
    }
    return lines.join('\n');
  }
}
