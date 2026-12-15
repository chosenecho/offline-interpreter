import { UiTokens } from '../theme/UiTokens';

@ComponentV2
export struct ChoiceRow {
  @Require @Param label: string;
  @Param code: string = '';
  @Param detail: string = '';
  @Require @Param chosen: boolean;
  @Require @Param choose: () => void;
  @Param controlId: string = '';

  build() {
    Button({ type: ButtonType.Normal }) {
      Row({ space: 12 }) {
        if (this.code.length > 0) {
          Text(this.code).fontSize(UiTokens.caption).fontWeight(FontWeight.Medium)
            .fontColor(this.chosen ? $r('app.color.accent') : $r('app.color.ink_muted'))
            .constraintSize({ minWidth: 30 })
        }
        Column({ space: 3 }) {
          Text(this.label).fontSize(UiTokens.body).fontWeight(FontWeight.Medium)
            .fontColor(this.chosen ? $r('app.color.accent') : $r('sys.color.font_primary'))
          if (this.detail.length > 0) {
            Text(this.detail).fontSize(UiTokens.caption).fontColor($r('app.color.ink_muted'))
          }
        }.layoutWeight(1).alignItems(HorizontalAlign.Start)
        if (this.chosen) {
          SymbolGlyph($r('sys.symbol.checkmark_circle_fill')).fontSize(20).fontColor([$r('app.color.accent')])
        }
      }.width('100%').constraintSize({ minHeight: UiTokens.row })
        .padding({ left: UiTokens.gutter, right: UiTokens.gutter, top: 10, bottom: 10 })
    }.id(this.controlId).width('100%').padding(0).borderRadius(UiTokens.radius)
      .backgroundColor(this.chosen ? $r('app.color.playing_highlight_bg') : Color.Transparent)
      .accessibilityText(this.label + (this.detail ? '，' + this.detail : '') + (this.chosen ? '，已选中' : ''))
      .onClick(this.choose)
  }
}
