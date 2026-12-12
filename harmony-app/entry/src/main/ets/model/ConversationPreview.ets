import { SubtitleRecord } from './InterpreterModels';

interface SampleLine {
  source: string;
  translation: string | null;
}

const LINES: SampleLine[] = [
  { source: 'Which train goes to the airport?', translation: '请问哪趟列车去机场？' },
  { source: '坐三号线就行。你是几点的航班？', translation: null },
  { source: 'My flight leaves at half past three.', translation: '我的航班下午三点半起飞。' },
  { source: 'How long does it take to get there?', translation: '到那儿需要多久？' },
  { source: '大概四十分钟。下一班车马上就到。', translation: null },
  { source: 'Great, that gives me plenty of time. Thank you!', translation: '太好了，那时间很充裕。谢谢你！' },
];

// Keep sample IDs and the undo buffer outside of the native session.
@ObservedV2
export class ConversationPreview {
  @Trace records: SubtitleRecord[] = [];
  @Trace paused: boolean = false;
  @Trace finished: boolean = false;
  @Trace cleared: boolean = false;
  private saved: SubtitleRecord[] = [];

  constructor() {
    this.advance();
  }

  advance(): void {
    if (this.paused || this.finished || this.cleared) return;
    const count: number = this.records.length;
    if (count > 0 && this.records[count - 1].isTranslating) {
      const last: SubtitleRecord = this.records[count - 1];
      last.translatedText = LINES[count - 1].translation;
      last.latencyMs = 1200;
      last.isTranslating = false;
    } else {
      const line: SampleLine = LINES[count];
      const self: boolean = line.translation === null;
      const next = new SubtitleRecord(-count - 1, self ? 'SELF' : 'OTHER', self ? 'zh' : 'en', line.source, null, !self);
      this.records = this.records.concat([next]);
    }
    this.finished = this.records.length === LINES.length && !this.records[LINES.length - 1].isTranslating;
  }

  clear(): void {
    if (this.cleared) return;
    this.saved = this.records;
    this.records = [];
    this.cleared = true;
  }

  undo(): void {
    if (!this.cleared || this.saved.length === 0) return;
    this.records = this.saved;
    this.saved = [];
    this.cleared = false;
  }

  discardUndo(): void {
    this.saved = [];
  }
}
