// Fixed hit area. The smaller visual disc keeps the text column dominant.
@ComponentV2
export struct PlaybackButton {
  @Param active: boolean = false;
  @Param label: string = '';
  @Param controlId: string = '';
  @Param activate: () => void = (): void => {};

  build() {
    Button() {
      Stack() {
        if (this.active) {
          Column().width(11).height(11).borderRadius(2.5).backgroundColor($r('app.color.canvas_bg'))
        } else {
          SymbolGlyph($r('sys.symbol.play_fill')).fontSize(14).fontColor([$r('app.color.action_fill')])
            .translate({ x: 1 })
        }
      }.width(30).height(30).borderRadius(15)
        .backgroundColor(this.active ? $r('app.color.accent') : $r('app.color.surface_elevated'))
    }.id(this.controlId).type(ButtonType.Circle).width(44).height(44).padding(0)
      .backgroundColor(Color.Transparent).accessibilityText(this.active ? '停止播放' : this.label)
      .onClick(this.activate)
  }
}
