import {
  LanguageOption,
  SpeakerDecisionResult,
  SpeakerRoleType,
  SubtitleRecord,
  SubtitleSentenceItem,
} from '../../model/InterpreterModels';
import {
  RunStamp,
  SegmentCause,
  SpeakerRevision,
  Transcript,
  TranslationChunk,
  Utterance,
} from '../contracts/PipelineTypes';

const HOLD_MAX_CHARS: number = 140;
const MERGE_MAX_GAP_MS: number = 1200;
const MAX_MERGE_PREV_CHARS: number = 150;
const CONTINUATION_START_RE: RegExp =
  /^(?:[a-z]|(?:Of|And|Or|But|That|Which|Who|Where|When|Because|So|To|For|With|In|On|At|As|Than|From|Into|By|About)\b)/;

interface HeldFragment {
  record: SubtitleRecord;
  stamp: RunStamp;
  sourceLang: string;
  targetLang: LanguageOption;
  capturedAtMs: number;
  asrMs: number;
  speakerMs: number;
  timerId: number;
}

interface UtteranceMeta {
  basePrevTranslation: string;
  capturedAtMs: number;
  asrMs: number;
  speakerMs: number;
}

export interface CommitTurnParams {
  itemId: number;
  transcript: Transcript;
  decision: SpeakerDecisionResult;
  speakerId: string | null;
  stamp: RunStamp;
  targetLang: LanguageOption;
  turnDurMs: number;
  turnCapturedAtMs: number;
  speakerMs: number;
  pauseTail: boolean;
  cause?: SegmentCause;
}

export interface CommitTurnResult {
  flushedHeld: Utterance | null;
  emitted: Utterance | null;
  subtitlesChanged: boolean;
}

export interface CommitSentenceParams {
  cardId: number;
  isNewCard: boolean;
  prevCardId: number;
  role: SpeakerRoleType;
  speakerId: string | null;
  lang: string;
  sentenceText: string;
  sentenceIdx: number;
  startSec: number;
  endSec: number;
  shouldTranslate: boolean;
  stamp: RunStamp;
  targetLang: LanguageOption;
  capturedAtMs: number;
  asrMs: number;
  speakerMs: number;
  remainingTail: string;
  isFinalTurnEnd: boolean;
}

export interface CommitSentenceResult {
  recordId: number;
  utterance: Utterance | null;
  subtitlesChanged: boolean;
}

/**
 * 字幕状态、碎片续接与未完结短停顿聚合器：
 * - 统一处理同说话人未闭合碎片续接与字符边界空格拼接；
 * - 未以句末标点结尾的短片段（<140字）最多等待 holdDelayMs (默认 800ms)，若下一片段仍为同一说话人则合为整句再翻，
 *   一旦换人、超时、句末闭合或暂停/停止，立即发出翻译请求。
 */
export class TranscriptAssembler {
  private readonly holdDelayMs: number;
  private readonly onFlushHeld?: (utterance: Utterance) => void;

  private subtitles: SubtitleRecord[] = [];
  private idCounter: number = 1;
  private utteranceCounter: number = 1;
  private lastTurnEndMs: number = 0;
  private lastTurnCapture: number = -1;
  private lastTurnCause: SegmentCause = 'silence';
  private held: HeldFragment | null = null;
  private lastPartialUiMs: Map<number, number> = new Map<number, number>();
  private utteranceMeta: Map<number, UtteranceMeta> = new Map<number, UtteranceMeta>();

  constructor(holdDelayMs: number = 800, onFlushHeld?: (utterance: Utterance) => void) {
    this.holdDelayMs = holdDelayMs;
    this.onFlushHeld = onFlushHeld;
  }

  static shouldMergeWithPrevious(
    prev: SubtitleRecord | null,
    role: SpeakerRoleType,
    speakerId: string | null,
    gapMs: number,
    prevCause: SegmentCause = 'silence',
    nextText: string = ''
  ): boolean {
    if (prev === null || prev.role !== role || prev.speakerId !== speakerId) {
      return false;
    }
    if (gapMs < 0 || gapMs >= MERGE_MAX_GAP_MS) {
      return false;
    }
    const text: string = prev.originalText.trim();
    if (text.length === 0 || text.length >= MAX_MERGE_PREV_CHARS) {
      return false;
    }
    if (!TranscriptAssembler.isClosedSentence(text)) {
      return true;
    }
    // When a forced maxLength split caused ASR to emit a synthetic trailing period mid-sentence,
    // still merge if the back-to-back continuation starts with a lowercase or linking word.
    const nextTrim: string = nextText.trim();
    if (prevCause === 'maxLength' && gapMs <= 350 && nextTrim.length > 0 && CONTINUATION_START_RE.test(nextTrim)) {
      return true;
    }
    return false;
  }

  static joinOriginalText(prevText: string, nextText: string): string {
    const prev: string = prevText.trim();
    const next: string = nextText.trim();
    if (prev.length === 0) {
      return next;
    }
    if (next.length === 0) {
      return prev;
    }
    const needsSpace: boolean = /[A-Za-z0-9,;:.!?]$/.test(prev) || /^[A-Za-z0-9]/.test(next);
    return needsSpace ? `${prev} ${next}` : `${prev}${next}`;
  }

  static isClosedSentence(text: string): boolean {
    const trimmed: string = text.trim();
    if (trimmed.length === 0) {
      return false;
    }
    const lastCh: string = trimmed.charAt(trimmed.length - 1);
    return '。！？.!?'.indexOf(lastCh) >= 0;
  }

  allocateRecordId(): number {
    return this.idCounter++;
  }

  getSubtitles(): SubtitleRecord[] {
    return this.subtitles;
  }

  resetTiming(): void {
    this.lastTurnEndMs = 0;
    this.lastTurnCapture = -1;
    this.lastTurnCause = 'silence';
  }

  upsertLivePartial(
    itemId: number,
    text: string,
    defaultLang: string,
    nowMs: number = Date.now(),
    unstableTail: string = '',
    isStreamingAsr: boolean = false,
    force: boolean = false
  ): boolean {
    const cleanStable: string = text;
    const cleanUnstable: string = unstableTail;
    if (cleanStable.trim().length === 0 && cleanUnstable.trim().length === 0) {
      return false;
    }
    const existingIdx: number = this.subtitles.findIndex((it: SubtitleRecord): boolean => it.id === itemId);
    if (existingIdx < 0) {
      const rec: SubtitleRecord = new SubtitleRecord(
        itemId,
        'OTHER',
        defaultLang,
        cleanStable,
        null,
        !isStreamingAsr,
        null,
        null,
        null,
        nowMs
      );
      rec.unstableTail = cleanUnstable;
      rec.isStreamingAsr = isStreamingAsr;
      this.subtitles = this.subtitles.concat([rec]);
      this.lastPartialUiMs.set(itemId, nowMs);
      return true;
    }
    const prevUi: number = this.lastPartialUiMs.get(itemId) ?? 0;
    if (force || nowMs - prevUi >= 45 || this.subtitles[existingIdx].isStreamingAsr !== isStreamingAsr) {
      this.lastPartialUiMs.set(itemId, nowMs);
      this.subtitles[existingIdx].originalText = cleanStable;
      this.subtitles[existingIdx].unstableTail = cleanUnstable;
      this.subtitles[existingIdx].isStreamingAsr = isStreamingAsr;
      this.subtitles[existingIdx].isTranslating = !isStreamingAsr;
    }
    return false;
  }

  upsertLiveTranslationPreview(itemId: number, translatedPreview: string, nowMs: number = Date.now(), force: boolean = false): boolean {
    const clean: string = translatedPreview.trim();
    if (clean.length === 0) {
      return false;
    }
    const idx: number = this.subtitles.findIndex((it: SubtitleRecord): boolean => it.id === itemId);
    if (idx < 0 || !this.subtitles[idx].isStreamingAsr) {
      return false;
    }
    const prevUi: number = this.lastPartialUiMs.get(itemId) ?? 0;
    if (force || nowMs - prevUi >= 45 || this.subtitles[idx].translatedText === null) {
      this.lastPartialUiMs.set(itemId, nowMs);
      this.subtitles[idx].translatedText = clean;
      return true;
    }
    return false;
  }

  discardLivePartial(itemId: number): boolean {
    this.lastPartialUiMs.delete(itemId);
    const prevLen: number = this.subtitles.length;
    if (prevLen === 0) {
      return false;
    }
    this.subtitles = this.subtitles.filter((it: SubtitleRecord): boolean => it.id !== itemId);
    return this.subtitles.length !== prevLen;
  }

  /**
   * 句级流式模式下更新卡片底部的灰字实时听写尾部（绝不覆写已冻结的 sentences）。
   */
  upsertLiveTail(
    cardId: number,
    uncommittedText: string,
    defaultLang: string,
    nowMs: number = Date.now(),
    force: boolean = false
  ): boolean {
    const cleanTail: string = uncommittedText.trimStart();
    const existingIdx: number = this.subtitles.findIndex((it: SubtitleRecord): boolean => it.id === cardId);
    if (existingIdx < 0) {
      if (cleanTail.length === 0) {
        return false;
      }
      const rec: SubtitleRecord = new SubtitleRecord(
        cardId,
        'OTHER',
        defaultLang,
        '',
        null,
        false,
        null,
        null,
        null,
        nowMs
      );
      rec.unstableTail = cleanTail;
      rec.isStreamingAsr = true;
      this.subtitles = this.subtitles.concat([rec]);
      this.lastPartialUiMs.set(cardId, nowMs);
      return true;
    }
    const prevUi: number = this.lastPartialUiMs.get(cardId) ?? 0;
    const rec: SubtitleRecord = this.subtitles[existingIdx];
    if (force || nowMs - prevUi >= 45 || !rec.isStreamingAsr) {
      this.lastPartialUiMs.set(cardId, nowMs);
      rec.unstableTail = cleanTail;
      rec.isStreamingAsr = true;
      if (defaultLang.length > 0 && defaultLang !== 'und') {
        rec.detectedLang = defaultLang;
      }
      return true;
    }
    return false;
  }

  /**
   * 将已冻结的单句提交到目标说话人卡片（支持本人不翻译与换人句界开新卡）。
   */
  commitSentenceToCard(params: CommitSentenceParams): CommitSentenceResult {
    const cleanSentence: string = params.sentenceText.trim();
    if (cleanSentence.length === 0) {
      return { recordId: params.cardId, utterance: null, subtitlesChanged: false };
    }

    // 若发生说话人切换，先收口上一张卡的流式灰字尾部
    if (params.isNewCard && params.prevCardId > 0 && params.prevCardId !== params.cardId) {
      this.finishLiveCard(params.prevCardId);
    }

    // 1. 本人发言（SELF）：独立写入“我（不翻译）”，不翻译、不播报、不混入对方卡
    if (params.role === 'SELF') {
      const idx: number = this.subtitles.findIndex((it: SubtitleRecord): boolean => it.id === params.cardId);
      let selfCard: SubtitleRecord;
      if (idx >= 0 && this.subtitles[idx].sentences.length === 0 && this.subtitles[idx].role !== 'SELF') {
        selfCard = this.subtitles[idx];
        selfCard.role = 'SELF';
        selfCard.detectedLang = params.lang;
        selfCard.originalText = cleanSentence;
        selfCard.unstableTail = '';
        selfCard.isStreamingAsr = false;
        selfCard.isTranslating = false;
        selfCard.speakerId = null;
      } else {
        const selfId: number = idx >= 0 ? this.allocateRecordId() : params.cardId;
        selfCard = new SubtitleRecord(
          selfId,
          'SELF',
          params.lang,
          cleanSentence,
          null,
          false,
          null,
          null,
          null,
          Date.now()
        );
        this.subtitles = this.subtitles.concat([selfCard]);
      }
      return { recordId: selfCard.id, utterance: null, subtitlesChanged: true };
    }

    // 2. 对方发言（OTHER）：追加到 cardId 对应卡片的 sentences 数组
    let idx: number = this.subtitles.findIndex((it: SubtitleRecord): boolean => it.id === params.cardId);
    let card: SubtitleRecord;
    if (idx < 0) {
      card = new SubtitleRecord(
        params.cardId,
        'OTHER',
        params.lang,
        '',
        null,
        params.shouldTranslate,
        params.speakerId,
        null,
        null,
        Date.now()
      );
      this.subtitles = this.subtitles.concat([card]);
    } else {
      card = this.subtitles[idx];
      card.role = 'OTHER';
      if (params.lang.length > 0 && params.lang !== 'und') {
        card.detectedLang = params.lang;
      }
      if (params.speakerId !== null) {
        card.speakerId = params.speakerId;
      }
    }

    let utterance: Utterance | null = null;
    let utteranceId: number = 0;
    if (params.shouldTranslate) {
      utteranceId = this.utteranceCounter++;
      this.utteranceMeta.set(utteranceId, {
        basePrevTranslation: '',
        capturedAtMs: params.capturedAtMs,
        asrMs: params.asrMs,
        speakerMs: params.speakerMs,
      });
      utterance = {
        utteranceId: utteranceId,
        recordId: card.id,
        sentenceIdx: params.sentenceIdx,
        stamp: params.stamp,
        text: cleanSentence,
        sourceLang: params.lang,
        targetLang: params.targetLang,
        capturedAtMs: params.capturedAtMs,
        asrMs: params.asrMs,
        speakerMs: params.speakerMs,
        basePrevTranslation: '',
      };
    }

    const sentItem: SubtitleSentenceItem = new SubtitleSentenceItem(
      params.sentenceIdx,
      cleanSentence,
      '',
      params.shouldTranslate ? 'translating' : 'done',
      card.speakerId,
      params.startSec,
      params.endSec,
      utteranceId
    );
    card.sentences = card.sentences.concat([sentItem]);
    card.originalText = this.joinSentenceSources(card.sentences);
    card.unstableTail = params.isFinalTurnEnd ? '' : params.remainingTail.trimStart();
    card.isStreamingAsr = !params.isFinalTurnEnd;
    card.isTranslating = this.hasTranslatingSentence(card);

    return {
      recordId: card.id,
      utterance: utterance,
      subtitlesChanged: true,
    };
  }

  /**
   * 轮次结束或切卡时收口实时听写状态；若卡片为空占位则清理，若已有已冻结句子则原地定稿。
   */
  finishLiveCard(cardId: number): boolean {
    this.lastPartialUiMs.delete(cardId);
    const idx: number = this.subtitles.findIndex((it: SubtitleRecord): boolean => it.id === cardId);
    if (idx < 0) {
      return false;
    }
    const card: SubtitleRecord = this.subtitles[idx];
    if (card.sentences.length === 0 && card.originalText.trim().length === 0) {
      this.subtitles = this.subtitles.filter((it: SubtitleRecord): boolean => it.id !== cardId);
      return true;
    }
    card.unstableTail = '';
    card.isStreamingAsr = false;
    card.isTranslating = card.sentences.length > 0 ? this.hasTranslatingSentence(card) : card.isTranslating;
    return true;
  }

  backfillCardSpeaker(cardId: number, speakerId: string): boolean {
    const idx: number = this.subtitles.findIndex((it: SubtitleRecord): boolean => it.id === cardId);
    if (idx < 0) {
      return false;
    }
    const card: SubtitleRecord = this.subtitles[idx];
    let changed: boolean = false;
    if (card.speakerId === null) {
      card.speakerId = speakerId;
      changed = true;
    }
    for (let i = 0; i < card.sentences.length; i++) {
      if (card.sentences[i].speakerId === null) {
        card.sentences[i].speakerId = speakerId;
        changed = true;
      }
    }
    return changed;
  }

  private joinSentenceSources(sentences: SubtitleSentenceItem[]): string {
    let acc: string = '';
    for (let i = 0; i < sentences.length; i++) {
      acc = TranscriptAssembler.joinOriginalText(acc, sentences[i].source);
    }
    return acc;
  }

  private joinSentenceTranslations(sentences: SubtitleSentenceItem[]): string {
    const parts: string[] = [];
    for (let i = 0; i < sentences.length; i++) {
      const t: string = sentences[i].translation.trim();
      if (t.length > 0) {
        parts.push(t);
      }
    }
    if (parts.length === 0) {
      return '';
    }
    let acc: string = parts[0];
    for (let i = 1; i < parts.length; i++) {
      acc = TranscriptAssembler.joinOriginalText(acc, parts[i]);
    }
    return acc;
  }

  private hasTranslatingSentence(card: SubtitleRecord): boolean {
    for (let i = 0; i < card.sentences.length; i++) {
      if (card.sentences[i].state === 'translating') {
        return true;
      }
    }
    return false;
  }

  commitTurn(params: CommitTurnParams): CommitTurnResult {
    this.lastPartialUiMs.delete(params.itemId);
    const gapFromPrevMs: number =
      this.lastTurnCapture === params.stamp.capture && this.lastTurnEndMs > 0
        ? Math.max(0, (params.turnCapturedAtMs - params.turnDurMs) - this.lastTurnEndMs)
        : 99999;
    const prevCause: SegmentCause = this.lastTurnCause;
    this.lastTurnEndMs = params.turnCapturedAtMs;
    this.lastTurnCapture = params.stamp.capture;
    this.lastTurnCause = params.cause !== undefined ? params.cause : 'silence';

    const prevRecord: SubtitleRecord | null = this.findPreviousCommittedRecord(params.itemId);
    const existingIdx: number = this.subtitles.findIndex((it: SubtitleRecord): boolean => it.id === params.itemId);
    const existingLive: SubtitleRecord | null = existingIdx >= 0 ? this.subtitles[existingIdx] : null;
    // Never delete an already-rendered live streaming card and yank its text up into the previous card!
    const mergeIntoPrev: boolean = existingLive === null && TranscriptAssembler.shouldMergeWithPrevious(
      prevRecord,
      params.decision.role,
      params.speakerId,
      gapFromPrevMs,
      prevCause,
      params.transcript.text
    );

    // 1. 若当前正在暂存同一说话人的未完结片段且可续接（且仍需翻译），则吸收到暂存句里
    if (
      this.held !== null &&
      mergeIntoPrev &&
      prevRecord !== null &&
      this.held.record.id === prevRecord.id &&
      params.decision.shouldTranslate
    ) {
      if (existingLive !== null) {
        this.subtitles = this.subtitles.filter((it: SubtitleRecord): boolean => it.id !== params.itemId);
      }
      this.clearHeldTimer(this.held);
      prevRecord.originalText = TranscriptAssembler.joinOriginalText(prevRecord.originalText, params.transcript.text);
      prevRecord.isTranslating = true;
      if (prevRecord.detectedLang === 'und' && params.transcript.lang !== 'und') {
        prevRecord.detectedLang = params.transcript.lang;
      }
      this.held.stamp = params.stamp;
      this.held.targetLang = params.targetLang;
      this.held.capturedAtMs = params.turnCapturedAtMs;
      this.held.asrMs += params.transcript.asrMs;
      this.held.speakerMs += params.speakerMs;
      if (this.held.sourceLang === 'und' && params.transcript.lang !== 'und') {
        this.held.sourceLang = params.transcript.lang;
      }

      if (
        TranscriptAssembler.isClosedSentence(prevRecord.originalText) ||
        prevRecord.originalText.length >= HOLD_MAX_CHARS ||
        params.pauseTail ||
        this.holdDelayMs <= 0
      ) {
        const flushedNow: Utterance = this.consumeHeldToUtterance(this.held);
        this.held = null;
        return {
          flushedHeld: null,
          emitted: flushedNow,
          subtitlesChanged: true,
        };
      }
      this.armHeldTimer(this.held);
      return {
        flushedHeld: null,
        emitted: null,
        subtitlesChanged: true,
      };
    }

    // 2. 否则若有已暂存句（换人/停顿超阈/SELF），先立刻冲刷旧暂存句
    const flushedHeld: Utterance | null = this.flushHeld();

    let activeRecord: SubtitleRecord;
    let basePrevTranslation: string = '';
    if (mergeIntoPrev && prevRecord !== null) {
      if (existingLive !== null) {
        this.subtitles = this.subtitles.filter((it: SubtitleRecord): boolean => it.id !== params.itemId);
      }
      prevRecord.originalText = TranscriptAssembler.joinOriginalText(prevRecord.originalText, params.transcript.text);
      prevRecord.isTranslating = params.decision.shouldTranslate;
      basePrevTranslation = prevRecord.translatedText !== null ? prevRecord.translatedText : '';
      activeRecord = prevRecord;
    } else if (existingLive !== null) {
      existingLive.role = params.decision.role;
      existingLive.detectedLang = params.transcript.lang;
      existingLive.originalText = params.transcript.text;
      existingLive.unstableTail = '';
      existingLive.isStreamingAsr = false;
      existingLive.isTranslating = params.decision.shouldTranslate;
      existingLive.speakerId = params.speakerId;
      activeRecord = existingLive;
    } else {
      activeRecord = new SubtitleRecord(
        params.itemId,
        params.decision.role,
        params.transcript.lang,
        params.transcript.text,
        null,
        params.decision.shouldTranslate,
        params.speakerId,
        null,
        null,
        Date.now()
      );
      this.subtitles = this.subtitles.concat([activeRecord]);
    }

    if (params.decision.role === 'SELF' || !params.decision.shouldTranslate) {
      return {
        flushedHeld: flushedHeld,
        emitted: null,
        subtitlesChanged: true,
      };
    }

    // 3. 新建且未闭合的短片段进入短暂聚合窗口；已有续接译文、已闭合、maxLength 或 Pause 尾音则立即翻译
    const canHold: boolean =
      basePrevTranslation.length === 0 &&
      !mergeIntoPrev &&
      !params.pauseTail &&
      params.cause !== 'maxLength' &&
      this.holdDelayMs > 0 &&
      !TranscriptAssembler.isClosedSentence(activeRecord.originalText) &&
      activeRecord.originalText.length < HOLD_MAX_CHARS;

    if (canHold) {
      const heldFrag: HeldFragment = {
        record: activeRecord,
        stamp: params.stamp,
        sourceLang: params.transcript.lang,
        targetLang: params.targetLang,
        capturedAtMs: params.turnCapturedAtMs,
        asrMs: params.transcript.asrMs,
        speakerMs: params.speakerMs,
        timerId: -1,
      };
      this.held = heldFrag;
      this.armHeldTimer(heldFrag);
      return {
        flushedHeld: flushedHeld,
        emitted: null,
        subtitlesChanged: true,
      };
    }

    const utterance: Utterance = this.buildUtterance(
      activeRecord.id,
      params.stamp,
      mergeIntoPrev && prevRecord !== null ? params.transcript.text : activeRecord.originalText,
      params.transcript.lang,
      params.targetLang,
      params.turnCapturedAtMs,
      params.transcript.asrMs,
      params.speakerMs,
      basePrevTranslation
    );
    return {
      flushedHeld: flushedHeld,
      emitted: utterance,
      subtitlesChanged: true,
    };
  }

  flushHeld(): Utterance | null {
    if (this.held === null) {
      return null;
    }
    const h: HeldFragment = this.held;
    this.held = null;
    this.clearHeldTimer(h);
    return this.consumeHeldToUtterance(h);
  }

  cancelHeld(): void {
    if (this.held !== null) {
      this.clearHeldTimer(this.held);
      this.held = null;
    }
  }

  applyTranslationChunk(chunk: TranslationChunk, nowMs: number = Date.now()): boolean {
    const idx: number = this.subtitles.findIndex((it: SubtitleRecord): boolean => it.id === chunk.recordId);
    if (idx < 0) {
      if (chunk.final) {
        this.utteranceMeta.delete(chunk.utteranceId);
      }
      return false;
    }
    const record: SubtitleRecord = this.subtitles[idx];
    const meta = this.utteranceMeta.get(chunk.utteranceId);

    // 句级翻译流：定向更新对应 SubtitleSentenceItem 并同步整卡拼接译文
    if (chunk.sentenceIdx !== undefined && record.sentences.length > 0) {
      const targetSent: SubtitleSentenceItem | undefined = record.sentences.find(
        (s: SubtitleSentenceItem): boolean => s.utteranceId === chunk.utteranceId || s.idx === chunk.sentenceIdx
      );
      if (targetSent !== undefined) {
        if (!chunk.final) {
          const prevUi: number = this.lastPartialUiMs.get(chunk.utteranceId) ?? 0;
          if (nowMs - prevUi >= 40) {
            this.lastPartialUiMs.set(chunk.utteranceId, nowMs);
            targetSent.translation = chunk.text;
            record.translatedText = this.joinSentenceTranslations(record.sentences);
          }
          return false;
        }
        this.lastPartialUiMs.delete(chunk.utteranceId);
        this.utteranceMeta.delete(chunk.utteranceId);
        targetSent.translation = chunk.text;
        targetSent.state = 'done';
        const mergedTrans: string = this.joinSentenceTranslations(record.sentences);
        record.translatedText = mergedTrans.length > 0 ? mergedTrans : null;
        record.isTranslating = this.hasTranslatingSentence(record);
        const capturedAtMs: number = meta !== undefined ? meta.capturedAtMs : record.timestampMs;
        const asrMs: number = meta !== undefined ? meta.asrMs : 0;
        const speakerMs: number = meta !== undefined ? meta.speakerMs : 0;
        const totalSubtitleMs: number = Math.max(0, nowMs - capturedAtMs);
        record.latencyMs = totalSubtitleMs;
        record.stageLatency = {
          asrMs: asrMs,
          speakerMs: speakerMs,
          translateMs: chunk.translateMs !== undefined ? chunk.translateMs : 0,
          translateTokensPerSec: chunk.stats !== undefined && chunk.stats !== null ? chunk.stats.tokensPerSec : null,
          totalSubtitleMs: totalSubtitleMs,
          totalAudioTtfaMs: null,
        };
        return true;
      }
    }

    const basePrev: string = meta !== undefined ? meta.basePrevTranslation : '';
    const fullTranslation: string = basePrev.length > 0 ? `${basePrev} ${chunk.text}` : chunk.text;

    if (!chunk.final) {
      const prevUi: number = this.lastPartialUiMs.get(chunk.recordId) ?? 0;
      if (nowMs - prevUi >= 40) {
        this.lastPartialUiMs.set(chunk.recordId, nowMs);
        record.translatedText = fullTranslation;
      }
      return false;
    }

    this.lastPartialUiMs.delete(chunk.recordId);
    this.utteranceMeta.delete(chunk.utteranceId);
    const capturedAtMs: number = meta !== undefined ? meta.capturedAtMs : record.timestampMs;
    const asrMs: number = meta !== undefined ? meta.asrMs : 0;
    const speakerMs: number = meta !== undefined ? meta.speakerMs : 0;
    const totalSubtitleMs: number = Math.max(0, nowMs - capturedAtMs);
    record.translatedText = fullTranslation;
    record.isTranslating = false;
    record.latencyMs = totalSubtitleMs;
    record.stageLatency = {
      asrMs: asrMs,
      speakerMs: speakerMs,
      translateMs: chunk.translateMs !== undefined ? chunk.translateMs : 0,
      translateTokensPerSec: chunk.stats !== undefined && chunk.stats !== null ? chunk.stats.tokensPerSec : null,
      totalSubtitleMs: totalSubtitleMs,
      totalAudioTtfaMs: null,
    };
    return true;
  }

  markTranslationFailed(utterance: Utterance): boolean {
    this.utteranceMeta.delete(utterance.utteranceId);
    const idx: number = this.subtitles.findIndex((it: SubtitleRecord): boolean => it.id === utterance.recordId);
    if (idx < 0) {
      return false;
    }
    const record: SubtitleRecord = this.subtitles[idx];
    if (utterance.sentenceIdx !== undefined && record.sentences.length > 0) {
      const targetSent: SubtitleSentenceItem | undefined = record.sentences.find(
        (s: SubtitleSentenceItem): boolean => s.utteranceId === utterance.utteranceId || s.idx === utterance.sentenceIdx
      );
      if (targetSent !== undefined) {
        targetSent.state = 'failed';
      }
      record.isTranslating = this.hasTranslatingSentence(record);
      return true;
    }
    record.isTranslating = false;
    return true;
  }

  applySpeakerRevisions(revisions: SpeakerRevision[]): boolean {
    if (revisions.length === 0) {
      return false;
    }
    let changed: boolean = false;
    for (let m = 0; m < revisions.length; m++) {
      const ev: SpeakerRevision = revisions[m];
      for (let i = 0; i < this.subtitles.length; i++) {
        if (this.subtitles[i].speakerId === ev.fromId) {
          this.subtitles[i].speakerId = ev.intoId;
          for (let j = 0; j < this.subtitles[i].sentences.length; j++) {
            if (this.subtitles[i].sentences[j].speakerId === ev.fromId) {
              this.subtitles[i].sentences[j].speakerId = ev.intoId;
            }
          }
          changed = true;
        }
      }
    }
    return changed;
  }

  clear(): SubtitleRecord[] {
    this.cancelHeld();
    this.lastPartialUiMs.clear();
    this.utteranceMeta.clear();
    this.resetTiming();
    const prev: SubtitleRecord[] = this.subtitles.slice();
    this.subtitles = [];
    return prev;
  }

  restore(records: SubtitleRecord[]): void {
    this.cancelHeld();
    this.lastPartialUiMs.clear();
    this.utteranceMeta.clear();
    this.resetTiming();
    this.subtitles = records.slice();
  }

  load(records: SubtitleRecord[]): void {
    this.cancelHeld();
    this.lastPartialUiMs.clear();
    this.utteranceMeta.clear();
    this.resetTiming();
    this.subtitles = records.slice();
    let maxId: number = 0;
    for (let i = 0; i < records.length; i++) {
      if (records[i].id > maxId) {
        maxId = records[i].id;
      }
    }
    this.idCounter = maxId + 1;
  }

  private findPreviousCommittedRecord(excludeId: number): SubtitleRecord | null {
    for (let i = this.subtitles.length - 1; i >= 0; i--) {
      if (this.subtitles[i].id !== excludeId && !this.subtitles[i].isStreamingAsr) {
        return this.subtitles[i];
      }
    }
    return null;
  }

  private armHeldTimer(heldFrag: HeldFragment): void {
    heldFrag.timerId = setTimeout((): void => {
      if (this.held === heldFrag) {
        heldFrag.timerId = -1;
        this.held = null;
        const utt: Utterance = this.consumeHeldToUtterance(heldFrag);
        if (this.onFlushHeld !== undefined) {
          this.onFlushHeld(utt);
        }
      }
    }, this.holdDelayMs);
  }

  private clearHeldTimer(heldFrag: HeldFragment): void {
    if (heldFrag.timerId !== -1) {
      clearTimeout(heldFrag.timerId);
      heldFrag.timerId = -1;
    }
  }

  private consumeHeldToUtterance(h: HeldFragment): Utterance {
    return this.buildUtterance(
      h.record.id,
      h.stamp,
      h.record.originalText,
      h.sourceLang,
      h.targetLang,
      h.capturedAtMs,
      h.asrMs,
      h.speakerMs,
      ''
    );
  }

  private buildUtterance(
    recordId: number,
    stamp: RunStamp,
    text: string,
    sourceLang: string,
    targetLang: LanguageOption,
    capturedAtMs: number,
    asrMs: number,
    speakerMs: number,
    basePrevTranslation: string
  ): Utterance {
    const utteranceId: number = this.utteranceCounter++;
    this.utteranceMeta.set(utteranceId, {
      basePrevTranslation: basePrevTranslation,
      capturedAtMs: capturedAtMs,
      asrMs: asrMs,
      speakerMs: speakerMs,
    });
    return {
      utteranceId: utteranceId,
      recordId: recordId,
      stamp: stamp,
      text: text,
      sourceLang: sourceLang,
      targetLang: targetLang,
      capturedAtMs: capturedAtMs,
      asrMs: asrMs,
      speakerMs: speakerMs,
      basePrevTranslation: basePrevTranslation,
    };
  }
}
