import { LanguageOption, SOURCE_LANG_OPTIONS, SourceLangOption, SUPPORTED_LANGUAGES } from '../model/InterpreterModels';
import { interpreterStore } from '../viewmodel/InterpreterState';

@ComponentV2
export struct LanguagePopover {
  @Param onClose: () => void = (): void => {};
  @Local pickingSource: boolean = false;
  private readonly storeRef = interpreterStore;
  private readonly scroller: Scroller = new Scroller();

  private switchSide(source: boolean): void {
    this.pickingSource = source;
    this.scroller.scrollEdge(Edge.Top);
  }

  @Builder
  private sideButton(label: string, source: boolean): void {
    Button(label).height(40).layoutWeight(1).fontSize(15).fontWeight(FontWeight.Medium)
      .backgroundColor(this.pickingSource === source ? $r('app.color.surface_card') : Color.Transparent)
      .fontColor(this.pickingSource === source ? $r('app.color.fluid_blue') : $r('sys.color.font_secondary'))
      .onClick((): void => { this.switchSide(source); })
  }

  @Builder
  private option(label: string, code: string, selected: boolean, onTap: () => void): void {
    Row({ space: 14 }) {
      Text(code === 'auto' ? 'A' : code.toUpperCase()).fontSize(12).fontWeight(FontWeight.Bold)
        .fontColor(selected ? $r('app.color.fluid_blue') : $r('sys.color.font_secondary'))
        .textAlign(TextAlign.Center).width(38).height(32).borderRadius(10).backgroundColor($r('app.color.surface_elevated'))
      Text(label).fontSize(16).fontWeight(selected ? FontWeight.Bold : FontWeight.Regular)
        .fontColor(selected ? $r('app.color.fluid_blue') : $r('sys.color.font_primary'))
      Blank()
      if (selected) {
        SymbolGlyph($r('sys.symbol.checkmark_circle_fill')).fontSize(20).fontColor([$r('app.color.fluid_blue')])
      }
    }.width('100%').height(56).padding({ left: 14, right: 16 }).borderRadius(16)
      .backgroundColor(selected ? $r('app.color.playing_highlight_bg') : Color.Transparent)
      .accessibilityGroup(true).accessibilityText(label + (selected ? '，已选中' : '')).onClick(onTap)
  }

  build() {
    Column({ space: 12 }) {
      Row() {
        this.sideButton('对方说', true)
        this.sideButton('翻译为', false)
      }.width('100%').padding(4).borderRadius(24).backgroundColor($r('app.color.surface_elevated'))

      List({ scroller: this.scroller, space: 2 }) {
        if (this.pickingSource) {
          ForEach(SOURCE_LANG_OPTIONS, (opt: SourceLangOption) => {
            ListItem() {
              this.option(opt.label, opt.code, this.storeRef.lockedSourceLang === opt.code, (): void => {
                void this.storeRef.selectLockedSourceLang(opt.code);
                this.storeRef.triggerHaptic(10);
                this.switchSide(false);
              })
            }
          }, (opt: SourceLangOption): string => opt.code)
        } else {
          ForEach(SUPPORTED_LANGUAGES, (opt: LanguageOption) => {
            ListItem() {
              this.option(opt.displayName, opt.code, this.storeRef.targetLang.code === opt.code, (): void => {
                void this.storeRef.selectTargetLang(opt.code);
                this.storeRef.triggerHaptic(10);
                this.onClose();
              })
            }
          }, (opt: LanguageOption): string => opt.code)
        }
      }.width('100%').layoutWeight(1)
    }.width('100%').height('100%').padding({ left: 20, right: 20, bottom: 20 })
  }
}
