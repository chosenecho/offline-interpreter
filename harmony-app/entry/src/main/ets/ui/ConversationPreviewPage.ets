import { PauseConfirmation } from '../model/PauseConfirmation';
import { ListeningActions } from './ListeningActions';
import { ConversationPreview } from '../model/ConversationPreview';
import { CaptionControls } from './AcousticDockBar';
import { TranscriptStreamView } from './TranscriptStreamView';

@ComponentV2
export struct ConversationPreviewPage {
  @Param onClose: () => void = (): void => {};
  @Param largeSubtitleFont: boolean = false;
  @Param showLatencyDebug: boolean = false;
  @Param gate: PauseConfirmation = new PauseConfirmation();
  @Param bilingualDefault: boolean = true;
  @Local large: boolean = false;
  @Local extended: boolean = false;
  @Local sample: ConversationPreview = new ConversationPreview();
  @Local bilingual: boolean = true;
  private timer: number = -1;

  aboutToAppear(): void { this.large = this.largeSubtitleFont; this.bilingual = this.bilingualDefault; this.schedule(); }
  aboutToDisappear(): void { this.cancelTick(); }

  private cancelTick(): void {
    if (this.timer >= 0) clearTimeout(this.timer);
    this.timer = -1;
  }

  private schedule(): void {
    this.cancelTick();
    if (this.sample.paused || this.sample.finished) return;
    this.timer = setTimeout((): void => {
      this.sample.tick();
      this.schedule();
    }, 1000);
  }

  private toggle(): void {
    if (this.sample.finished) this.sample = new ConversationPreview();
    else this.sample.paused = !this.sample.paused;
    this.schedule();
  }

  @Local compact: boolean = false;
  @Local dockHeight: number = 0;

  build() {
    Column() {
      Row() {
        Text(this.extended ? '连续阅读' : '英语 → 中文').fontSize(16).fontWeight(FontWeight.Medium)
          .fontColor($r('app.color.action_fill')).layoutWeight(1).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
        ListeningActions({
          dockHeight: this.dockHeight, gate: this.gate, compact: this.compact, preview: true, reviewing: this.sample.finished, canClear: this.sample.records.length > 0,
          bilingual: this.bilingual, large: this.large, extended: this.extended, onEnd: this.onClose,
          onOriginal: (v: boolean): void => { this.bilingual = v; },
          onSize: (v: boolean): void => { this.large = v; },
          onExtend: (): void => {
            this.gate.cancel(); this.extended = !this.extended;
            this.sample = new ConversationPreview(this.extended); this.schedule();
          },
          onClear: (): boolean => { this.sample.clear(); return true; }, onUndo: (): void => { this.sample.undo(); },
        })
      }.width('100%').constraintSize({ maxWidth: 760 }).padding({ left: 20, right: 14, bottom: 8 })
      TranscriptStreamView({
        records: this.sample.records, streamId: this.extended ? 'extended' : 'preview', preview: true, bilingual: this.bilingual,
        emptyLabel: this.sample.finished ? '示例已结束' : '等待下一句…',
        largeSubtitleFont: this.large, showLatencyDebug: this.showLatencyDebug,
      }).layoutWeight(1).constraintSize({ maxWidth: 760 })
      CaptionControls({
        preview: true, elapsed: this.sample.elapsed, gate: this.gate, pausable: !this.sample.paused && !this.sample.finished,
        label: this.sample.finished ? '重新体验' : (this.sample.paused ? '继续播放' : '暂停播放'),
        icon: this.sample.finished ? $r('sys.symbol.arrow_counterclockwise') :
          (this.sample.paused ? $r('sys.symbol.play_fill') : $r('sys.symbol.pause_fill')),
        statusText: this.sample.finished ? '示例已结束' : (this.sample.paused ? '已暂停' : '示例播放中'),
        onControl: (): void => { this.toggle(); },
        onPause: (): void => { this.sample.paused = true; this.cancelTick(); },
      }).onAreaChange((_prev: Area, area: Area): void => { this.dockHeight = Number(area.height); })
    }.width('100%').height('100%').onAreaChange((_old: Area, area: Area): void => { this.compact = Number(area.width) < 360; }).padding({ top: 8 }).backgroundColor($r('app.color.canvas_bg'))
  }
}
