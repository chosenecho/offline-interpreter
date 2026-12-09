import {
  LanguageOption,
  SpeakerDecisionResult,
  SpeakerRoleType,
  SubtitleRecord,
} from '../../model/InterpreterModels';
import {
  RunStamp,
  SpeakerRevision,
  Transcript,
  TranslationChunk,
  Utterance,
} from '../contracts/PipelineTypes';

const HOLD_MAX_CHARS: number = 140;
const MERGE_MAX_GAP_MS: number = 1200;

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
}

export interface CommitTurnResult {
  flushedHeld: Utterance | null;
  emitted: Utterance | null;
  contextOnlyText: string | null;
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
    gapMs: number
  ): boolean {
    if (prev === null || prev.role !== role || prev.speakerId !== speakerId) {
      return false;
    }
    if (gapMs < 0 || gapMs >= MERGE_MAX_GAP_MS) {
      return false;
    }
    const text: string = prev.originalText.trim();
    if (text.length === 0) {
      return false;
    }
    return !TranscriptAssembler.isClosedSentence(text);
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
  }

  upsertLivePartial(itemId: number, text: string, defaultLang: string, nowMs: number = Date.now()): boolean {
    const cleanPartial: string = text.trim();
    if (cleanPartial.length === 0) {
      return false;
    }
    const existingIdx: number = this.subtitles.findIndex((it: SubtitleRecord): boolean => it.id === itemId);
    if (existingIdx < 0) {
      const rec: SubtitleRecord = new SubtitleRecord(
        itemId,
        'OTHER',
        defaultLang,
        cleanPartial,
        null,
        true,
        null,
        null,
        null,
        nowMs
      );
      this.subtitles = this.subtitles.concat([rec]);
      this.lastPartialUiMs.set(itemId, nowMs);
      return true;
    }
    const prevUi: number = this.lastPartialUiMs.get(itemId) ?? 0;
    if (nowMs - prevUi >= 45) {
      this.lastPartialUiMs.set(itemId, nowMs);
      this.subtitles[existingIdx].originalText = cleanPartial;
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

  commitTurn(params: CommitTurnParams): CommitTurnResult {
    this.lastPartialUiMs.delete(params.itemId);
    const gapFromPrevMs: number =
      this.lastTurnCapture === params.stamp.capture && this.lastTurnEndMs > 0
        ? Math.max(0, (params.turnCapturedAtMs - params.turnDurMs) - this.lastTurnEndMs)
        : 99999;
    this.lastTurnEndMs = params.turnCapturedAtMs;
    this.lastTurnCapture = params.stamp.capture;

    const prevRecord: SubtitleRecord | null = this.findPreviousCommittedRecord(params.itemId);
    const mergeIntoPrev: boolean = TranscriptAssembler.shouldMergeWithPrevious(
      prevRecord,
      params.decision.role,
      params.speakerId,
      gapFromPrevMs
    );
    const existingIdx: number = this.subtitles.findIndex((it: SubtitleRecord): boolean => it.id === params.itemId);
    const existingLive: SubtitleRecord | null = existingIdx >= 0 ? this.subtitles[existingIdx] : null;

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
          contextOnlyText: null,
          subtitlesChanged: true,
        };
      }
      this.armHeldTimer(this.held);
      return {
        flushedHeld: null,
        emitted: null,
        contextOnlyText: null,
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
        contextOnlyText: params.transcript.text,
        subtitlesChanged: true,
      };
    }

    // 3. 新建且未闭合的短片段进入短暂聚合窗口；已有续接译文或已闭合或 Pause 尾音则立即翻译
    const canHold: boolean =
      basePrevTranslation.length === 0 &&
      !mergeIntoPrev &&
      !params.pauseTail &&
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
        contextOnlyText: null,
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
      contextOnlyText: null,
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
    this.subtitles[idx].isTranslating = false;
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
      if (this.subtitles[i].id !== excludeId) {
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
