import { LanguageOption, SOURCE_LANG_OPTIONS, SourceLangOption, SUPPORTED_LANGUAGES } from '../model/InterpreterModels';
import { interpreterStore } from '../viewmodel/InterpreterState';

@ComponentV2
export struct LanguagePopover {
  @Param onClose: () => void = (): void => {};
  @Local showSourcePicker: boolean = false;
  private readonly storeRef = interpreterStore;

  private currentSourceSummary(): string {
    if (this.storeRef.lockedSourceLang === 'auto') return '自动';
    const found: SourceLangOption | undefined = SOURCE_LANG_OPTIONS.find((x: SourceLangOption): boolean => x.code === this.storeRef.lockedSourceLang);
    return found !== undefined ? found.shortLabel : '自动';
  }

  private async handleSelectTarget(opt: LanguageOption): Promise<void> {
    await this.storeRef.selectTargetLang(opt.code);
    this.storeRef.triggerHaptic(12);
    this.storeRef.showTransientNotice(opt.supportsTts ? `已切为译成${opt.displayName}` : `已切为${opt.displayName}（仅显示字幕）`, opt.supportsTts ? 'ok' : 'info', opt.supportsTts ? 1300 : 2000);
    this.onClose();
  }

  private async handleSelectSource(opt: SourceLangOption): Promise<void> {
    await this.storeRef.selectLockedSourceLang(opt.code);
    this.storeRef.triggerHaptic(10);
    this.showSourcePicker = false;
  }

  @Builder
  private buildOptionRow(flag: string, label: string, selected: boolean, compact: boolean, onTap: () => void): void {
    Row({ space: compact ? 6 : 8 }) {
      Text(flag).fontSize(compact ? 14 : 18)
      Text(label).fontSize(compact ? 13 : 15)
        .fontWeight(selected ? (compact ? FontWeight.Medium : FontWeight.Bold) : (compact ? FontWeight.Regular : FontWeight.Medium))
        .fontColor(selected ? $r('app.color.fluid_blue') : $r('sys.color.font_primary'))
      Blank()
      if (selected) SymbolGlyph($r('sys.symbol.checkmark_circle_fill')).fontSize(compact ? 13 : 15).fontColor([$r('app.color.fluid_blue')])
    }.width('100%').height(compact ? 34 : 38).padding({ left: compact ? 8 : 10, right: compact ? 8 : 9 })
      .borderRadius(compact ? 9 : 10).backgroundColor(selected ? $r('app.color.playing_highlight_bg') : Color.Transparent)
      .alignItems(VerticalAlign.Center).onClick(onTap)
  }

  build() {
    Stack({ alignContent: Alignment.TopEnd }) {
      Column().width('100%').height('100%').backgroundColor('#12000000').onClick((): void => { this.onClose(); })

      Column({ space: 4 }) {
        List({ space: 2 }) {
          ForEach(SUPPORTED_LANGUAGES, (opt: LanguageOption) => {
            ListItem() { this.buildOptionRow(opt.flag, opt.shortLabel, this.storeRef.targetLang.code === opt.code, false, (): void => { void this.handleSelectTarget(opt); }) }
          }, (opt: LanguageOption): string => opt.code)
        }.width('100%').constraintSize({ maxHeight: 296 }).scrollBar(BarState.Off).edgeEffect(EdgeEffect.Spring)

        Divider().color($r('app.color.hairline_divider')).strokeWidth(0.5).margin({ top: 2, bottom: 2 })

        Row({ space: 4 }) {
          Text('对方').fontSize(12).fontColor($r('sys.color.font_secondary'))
          Blank()
          Text(this.currentSourceSummary()).fontSize(12).fontWeight(FontWeight.Medium)
            .fontColor(this.storeRef.lockedSourceLang === 'auto' ? $r('sys.color.font_primary') : $r('app.color.fluid_blue'))
          SymbolGlyph(this.showSourcePicker ? $r('sys.symbol.chevron_up') : $r('sys.symbol.chevron_down')).fontSize(11).fontColor([$r('sys.color.icon_secondary')])
        }.width('100%').height(32).padding({ left: 8, right: 8 }).borderRadius(9).alignItems(VerticalAlign.Center)
          .onClick((): void => { this.showSourcePicker = !this.showSourcePicker; })

        if (this.showSourcePicker) {
          List({ space: 2 }) {
            ForEach(SOURCE_LANG_OPTIONS, (opt: SourceLangOption) => {
              ListItem() { this.buildOptionRow(opt.flag, opt.shortLabel, this.storeRef.lockedSourceLang === opt.code, true, (): void => { void this.handleSelectSource(opt); }) }
            }, (opt: SourceLangOption): string => opt.code)
          }.width('100%').constraintSize({ maxHeight: 170 }).scrollBar(BarState.Off).edgeEffect(EdgeEffect.Spring)
        }
      }.width(104).padding(6).borderRadius(18).backgroundColor($r('app.color.surface_card'))
        .border({ width: 0.6, color: $r('app.color.glass_dock_border') }).shadow({ radius: 24, color: '#28000000', offsetY: 8 })
        .margin({ right: 16, top: 102 }).onClick((): void => {})
    }.width('100%').height('100%')
  }
}
