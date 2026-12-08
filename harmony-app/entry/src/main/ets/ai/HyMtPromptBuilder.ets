import { LanguageOption } from '../model/InterpreterModels';

interface PromptTurnEntry {
  source: string;
  target: string | null;
  speakerLabel: string | null;
  tsMs: number;
}

const GENERIC_SPEAKER_PREFIX_RE: RegExp =
  /^\s*(?:[\(\[【]\s*(?:说话人\s*[A-F]|我|对方)\s*[\)\]】]|(?:说话人\s*[A-F]|译文|翻译结果))\s*[:：]?\s*/;

function escapeRegExp(raw: string): string {
  return raw.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
}

/**
 * 固定前缀优先的 Hy-MT3-1.8B Prompt 构造器：
 * - 将静态翻译指令置顶，配合 C++ 侧 LCP KV Cache 前缀复用实现后续句 0ms 指令重算；
 * - 实时同传默认保留 1 轮 / 110 字符紧凑上下文（60 秒过期），兼顾代词指代与极速 Prefill。
 */
export class HyMtPromptBuilder {
  private readonly maxTurns: number;
  private readonly maxChars: number;
  private readonly expireMs: number;
  private history: PromptTurnEntry[] = [];

  constructor(maxTurns: number = 1, maxChars: number = 110, expireMs: number = 60000) {
    this.maxTurns = maxTurns;
    this.maxChars = maxChars;
    this.expireMs = expireMs;
  }

  buildPrompt(
    sourceText: string,
    targetLang: LanguageOption,
    nowMs: number = Date.now(),
    currentSpeakerLabel: string | null = null
  ): string {
    const src: string = sourceText.trim();
    const staticHeader: string =
      `请将以下文本翻译为${targetLang.displayName}，注意只需要输出翻译后的结果，不要输出说话人标签或额外解释。`;
    const hasSpeaker: boolean = currentSpeakerLabel !== null && currentSpeakerLabel.trim().length > 0;
    if (hasSpeaker) {
      const bg: string = this.buildBackground(nowMs);
      if (bg.length > 0) {
        return `${staticHeader}\n\n` +
          `【背景信息】\n${bg}\n（当前发言：${currentSpeakerLabel!.trim()}）\n\n` +
          `【待翻译文本】\n${src}`;
      }
    }
    return `${staticHeader}\n\n【待翻译文本】\n${src}`;
  }

  buildDirectPrompt(sourceText: string, targetLang: LanguageOption): string {
    return `请将以下文本翻译为${targetLang.displayName}，注意只需要输出翻译后的结果，不要输出说话人标签或额外解释。\n\n` +
      `【待翻译文本】\n${sourceText.trim()}`;
  }

  recordTurn(
    source: string,
    target: string | null,
    nowMs: number = Date.now(),
    speakerLabel: string | null = null
  ): void {
    const cleanSrc: string = source.trim();
    if (cleanSrc.length === 0) {
      return;
    }
    const cleanTarget: string | null = target !== null && target.trim().length > 0 ? target.trim() : null;
    const cleanSpeaker: string | null =
      speakerLabel !== null && speakerLabel.trim().length > 0 ? speakerLabel.trim() : null;
    this.history.push({
      source: cleanSrc,
      target: cleanTarget,
      speakerLabel: cleanSpeaker,
      tsMs: nowMs,
    });
    while (this.history.length > this.maxTurns) {
      this.history.shift();
    }
  }

  sanitizeOutput(rawOutput: string, currentSpeakerLabel: string | null = null): string {
    let cleaned: string = rawOutput.trim().replace(GENERIC_SPEAKER_PREFIX_RE, '').trim();
    if (currentSpeakerLabel !== null && currentSpeakerLabel.trim().length > 0) {
      const escaped: string = escapeRegExp(currentSpeakerLabel.trim());
      const customRe: RegExp = new RegExp(`^\\s*(?:[\\(\\[【]\\s*${escaped}\\s*[\\)\\]】]|${escaped})\\s*[:：]\\s*`);
      cleaned = cleaned.replace(customRe, '').trim();
    }
    return cleaned;
  }

  clear(): void {
    this.history = [];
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
    let out: string = '';
    for (let i = 0; i < this.history.length; i++) {
      const turn: PromptTurnEntry = this.history[i];
      const prefix: string = turn.speakerLabel !== null ? `[${turn.speakerLabel}] ` : '';
      const block: string =
        turn.target !== null
          ? `${prefix}原文：${turn.source}\n译文：${turn.target}`
          : `${prefix}发言：${turn.source}`;
      if (out.length + block.length > this.maxChars && out.length > 0) {
        break;
      }
      if (out.length > 0) {
        out += '\n';
      }
      out += block;
    }
    return out;
  }
}
