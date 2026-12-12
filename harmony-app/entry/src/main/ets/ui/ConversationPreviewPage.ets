import { ConversationPreview } from '../model/ConversationPreview';
import { TranscriptStreamView } from './TranscriptStreamView';

@Preview
@ComponentV2
export struct ConversationPreviewPage {
  @Param largeSubtitleFont: boolean = false;
  @Param showLatencyDebug: boolean = false;
  @Local sample: ConversationPreview = new ConversationPreview();
  @Local runId: number = 0;
  @Local canUndo: boolean = false;
  private timer: number = -1;
  private undoTimer: number = -1;

  aboutToAppear(): void { this.schedule(); }
  aboutToDisappear(): void { this.cancelTimers(); }

  private cancelTimers(): void {
    if (this.timer >= 0) clearTimeout(this.timer);
    if (this.undoTimer >= 0) clearTimeout(this.undoTimer);
    this.timer = -1;
    this.undoTimer = -1;
  }

  private schedule(): void {
    this.cancelTimers();
    if (this.sample.paused || this.sample.finished || this.sample.cleared) return;
    const translating: boolean = this.sample.records[this.sample.records.length - 1].isTranslating;
    this.timer = setTimeout((): void => {
      this.sample.advance();
      this.schedule();
    }, translating ? 1200 : 2100);
  }

  private toggle(): void {
    if (this.sample.finished || this.sample.cleared) {
      this.canUndo = false;
      this.runId++;
      this.sample = new ConversationPreview();
    } else {
      this.sample.paused = !this.sample.paused;
    }
    this.schedule();
  }

  private clear(): void {
    this.cancelTimers();
    this.sample.clear();
    this.canUndo = true;
    this.undoTimer = setTimeout((): void => {
      this.sample.discardUndo();
      this.canUndo = false;
    }, 3000);
  }

  build() {
    Column({ space: 10 }) {
      Text('英语 → 中文  ·  模拟字幕，不录音、不保存').fontSize(13).fontColor($r('sys.color.font_secondary'))
      TranscriptStreamView({
        records: this.sample.records,
        streamId: this.runId.toString(),
        preview: true,
        largeSubtitleFont: this.largeSubtitleFont,
        showLatencyDebug: this.showLatencyDebug,
      }).layoutWeight(1).constraintSize({ maxWidth: 760 })
      Text(this.sample.cleared ? (this.canUndo ? '已清空，可撤销' : '示例已清空') :
        (this.sample.paused ? '示例已暂停' : '长按字幕可复制原文或译文')).fontSize(13).fontColor($r('sys.color.font_secondary'))
      Row({ space: 12 }) {
        Button(this.canUndo ? '撤销' : '清空').height(50).fontSize(15)
          .fontColor($r('app.color.fluid_blue')).backgroundColor($r('app.color.surface_card'))
          .enabled(this.canUndo || !this.sample.cleared)
          .onClick((): void => {
            if (this.canUndo) {
              this.sample.undo();
              this.canUndo = false;
              this.schedule();
            } else this.clear();
          })
        Button(this.sample.cleared || this.sample.finished ? '重新体验' : (this.sample.paused ? '继续示例' : '暂停示例'))
          .layoutWeight(1).height(50).fontSize(16).fontColor(Color.White).backgroundColor($r('app.color.action_fill'))
          .onClick((): void => { this.toggle(); })
      }.width('100%').constraintSize({ maxWidth: 520 }).padding({ left: 18, right: 18 })
    }.width('100%').height('100%').padding({ top: 68, bottom: 18 }).backgroundColor($r('app.color.canvas_bg'))
  }
}
