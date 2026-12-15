import { UiTokens } from '../theme/UiTokens';

@ComponentV2
export struct SettingsRow {
  @Require @Param label: string;
  @Param detail: string = '';
  @Param open: (() => void) | undefined = undefined;

  @Builder
  private content(): void {
    Row({ space: 8 }) {
      Text(this.label).fontSize(UiTokens.body).fontColor($r('sys.color.font_primary')).layoutWeight(1)
      if (this.detail) {
        Text(this.detail).fontSize(UiTokens.caption).fontColor($r('app.color.ink_muted'))
          .constraintSize({ maxWidth: '48%' }).textAlign(TextAlign.End)
      }
      if (this.open) {
        SymbolGlyph($r('sys.symbol.chevron_left')).rotate({ angle: 180 })
          .fontSize(14).fontColor([$r('sys.color.icon_secondary')])
      }
    }.width('100%').constraintSize({ minHeight: UiTokens.row })
      .padding({ left: UiTokens.inset, right: UiTokens.inset, top: 10, bottom: 10 })
  }

  build() {
    if (this.open) {
      Button({ type: ButtonType.Normal }) {
        this.content()
      }.width('100%').padding(0).borderRadius(0).backgroundColor(Color.Transparent)
        .accessibilityText(this.label + (this.detail ? '，' + this.detail : ''))
        .onClick((): void => { if (this.open) this.open(); })
    } else {
      this.content()
    }
  }
}
