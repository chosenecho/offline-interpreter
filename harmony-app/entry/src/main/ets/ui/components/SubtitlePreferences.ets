import { LengthMetrics, SegmentButtonV2Items, TabSegmentButtonV2 } from '@kit.ArkUI';
import { UiTokens } from '../theme/UiTokens';

@ComponentV2
export struct SubtitlePreferences {
  @Require @Param large: boolean;
  @Require @Param bilingual: boolean;
  @Require @Param onSize: (large: boolean) => void;
  @Require @Param onOriginal: (enabled: boolean) => void;
  private readonly sizes = new SegmentButtonV2Items([{ text: '标准' }, { text: '大号' }]);

  build() {
    Column({ space: 6 }) {
      Column({ space: 4 }) {
        Text('我们下周五再见。').fontSize(this.large ? 27 : 21).fontWeight(FontWeight.Medium)
          .fontColor($r('app.color.action_fill'))
        if (this.bilingual) {
          Text('See you next Friday.').fontSize(this.large ? 18 : 15).fontColor($r('app.color.ink_muted'))
        }
      }.width('100%').constraintSize({ minHeight: 108 }).padding({ left: UiTokens.inset, right: UiTokens.inset, top: 16, bottom: 16 }).justifyContent(FlexAlign.Center)
        .alignItems(HorizontalAlign.Start).backgroundColor($r('app.color.surface_elevated'))
      Row() {
        Text('显示原文').fontSize(UiTokens.body).fontColor($r('app.color.action_fill')).layoutWeight(1)
        Toggle({ type: ToggleType.Switch, isOn: this.bilingual }).id('show_original').accessibilityText('显示原文')
          .selectedColor($r('app.color.accent')).onChange(this.onOriginal)
      }.width('100%').constraintSize({ minHeight: UiTokens.row }).padding({ left: UiTokens.inset, right: UiTokens.inset })
      Divider().color($r('app.color.hairline_divider'))
      Row({ space: 12 }) {
        Text('字幕大小').fontSize(UiTokens.body).fontColor($r('app.color.action_fill')).layoutWeight(1)
        TabSegmentButtonV2({
          itemMaxFontScale: UiTokens.segmentMaxScale, itemMinHeight: LengthMetrics.vp(UiTokens.touch),
          items: this.sizes, selectedIndex: this.large ? 1 : 0,
          $selectedIndex: (index: number): void => { this.onSize(index === 1); },
        }).width('58%')
      }.width('100%').constraintSize({ minHeight: UiTokens.row }).padding({ left: UiTokens.inset, right: UiTokens.inset })
    }.width('100%').padding({ bottom: 8 })
  }
}
