import { SubtitleRecord } from './InterpreterModels';

// This timeline never enters the interpreter, session storage, or audio path.
@ObservedV2
export class ConversationPreview {
  @Trace elapsed: number = 0;
  @Trace paused: boolean = false;
  @Trace clearedThrough: number = -1;
  private previousCut: number = -1;
  @Trace private lines: SubtitleRecord[] = [
    new SubtitleRecord(-1, 'OTHER', 'en', 'Excuse me, which train goes to the airport?', '请问，哪趟列车去机场？', false, null, null, null, 0),
    new SubtitleRecord(-2, 'SELF', 'zh', '坐三号线就行。你是几点的航班？', null, false, null, null, null, 4000),
    new SubtitleRecord(-3, 'OTHER', 'en', 'My flight leaves at half past three.', '我的航班下午三点半起飞。', false, null, null, null, 8000),
    new SubtitleRecord(-4, 'OTHER', 'en', 'How long does it take to get there?', '到那儿需要多长时间？', false, null, null, null, 13000),
    new SubtitleRecord(-5, 'SELF', 'zh', '大概四十分钟，下一班车马上就到。', null, false, null, null, null, 18000),
    new SubtitleRecord(-6, 'OTHER', 'en', 'Great, that gives me plenty of time. Thanks!', '太好了，时间很充裕。谢谢！', false, null, null, null, 22000),
  ];

  private readonly extended: boolean;

  constructor(extended: boolean = false) { this.extended = extended; }

  @Computed
  get finished(): boolean { return !this.extended && this.elapsed >= 25; }

  @Computed
  get records(): SubtitleRecord[] {
    return this.lines.filter((line: SubtitleRecord): boolean =>
      line.timestampMs > this.clearedThrough * 1000 && line.timestampMs <= this.elapsed * 1000);
  }

  tick(): void {
    if (this.finished || this.paused) return;
    this.elapsed++;
    if (!this.extended) return;
    const next = this.lines.length;
    const line = this.lines[next % 6];
    const time = Math.floor(next / 6) * 25000 + line.timestampMs;
    if (this.elapsed * 1000 >= time) {
      this.lines.push(new SubtitleRecord(-next - 1, line.role, line.role === 'SELF' ? 'zh' : 'en',
        line.originalText, line.translatedText, false, null, null, null, time));
    }
  }

  clear(): void {
    this.previousCut = this.clearedThrough;
    this.clearedThrough = this.elapsed;
  }

  undo(): void { this.clearedThrough = this.previousCut; }
}
