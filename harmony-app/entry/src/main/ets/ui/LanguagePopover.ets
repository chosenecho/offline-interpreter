import { SegmentButtonV2Items, TabSegmentButtonV2 } from '@kit.ArkUI';
import { supportsOfflineSpeech, LanguageOption, SOURCE_LANG_OPTIONS, SourceLangOption, SUPPORTED_LANGUAGES } from '../model/InterpreterModels';
import { interpreterStore } from '../viewmodel/InterpreterState';

@ComponentV2
export struct LanguagePopover {
  @Param home: boolean = false;
  @Param onClose: () => void = (): void => {};
  @Local pickingSource: boolean = false;
  private readonly storeRef = interpreterStore;
  private readonly scroller: Scroller = new Scroller();

  private readonly sides: SegmentButtonV2Items = new SegmentButtonV2Items([{ text: '对方说' }, { text: '翻译为' }]);

  private async selectTarget(opt: LanguageOption): Promise<void> {
    if (this.storeRef.targetLang.code === opt.code) {
      this.onClose();
      return;
    }
    // Do not save a new home-page language over a restored conversation.
    if (this.home && this.storeRef.subtitles.length > 0) {
      if (!(await this.storeRef.createNewSession())) {
        this.onClose();
        return;
      }
    }
    await this.storeRef.selectTargetLang(opt.code);
    this.storeRef.triggerHaptic(10);
    this.onClose();
  }

  private switchSide(source: boolean): void {
    this.pickingSource = source;
    this.scroller.scrollEdge(Edge.Top);
  }

  @Builder
  private option(label: string, code: string, selected: boolean, onTap: () => void): void {
    Row({ space: 14 }) {
      Text(code === 'auto' ? 'A' : code.toUpperCase()).fontFamily('HarmonyOS Sans,HarmonyOS Sans SC').fontSize(12).fontWeight(FontWeight.Bold)
        .fontColor(selected ? $r('app.color.accent') : $r('sys.color.font_secondary'))
        .textAlign(TextAlign.Center).width(38).height(32).borderRadius(10).backgroundColor($r('app.color.surface_elevated'))
      Text(label).layoutWeight(1).fontFamily('HarmonyOS Sans,HarmonyOS Sans SC').fontSize(16).fontWeight(selected ? FontWeight.Bold : FontWeight.Regular)
        .fontColor(selected ? $r('app.color.accent') : $r('sys.color.font_primary'))
      if (!this.pickingSource && supportsOfflineSpeech(code)) {
        Text('可播报').fontFamily('HarmonyOS Sans,HarmonyOS Sans SC').fontSize(12).fontColor($r('app.color.ink_muted'))
      }
      if (selected) {
        SymbolGlyph($r('sys.symbol.checkmark_circle_fill')).fontSize(20).fontColor([$r('app.color.accent')])
      }
    }.width('100%').constraintSize({ minHeight: 56 }).padding({ left: 14, right: 16, top: 8, bottom: 8 }).borderRadius(16)
      .backgroundColor(selected ? $r('app.color.playing_highlight_bg') : Color.Transparent)
      .accessibilityGroup(true).accessibilityText(label + (!this.pickingSource && supportsOfflineSpeech(code) ? '，可播报' : '') + (selected ? '，已选中' : '')).onClick(onTap)
  }

  build() {
    Column({ space: 12 }) {
      TabSegmentButtonV2({
        items: this.sides, selectedIndex: this.pickingSource ? 0 : 1,
        $selectedIndex: (index: number): void => { this.switchSide(index === 0); },
      }).width('100%')

      if (!this.pickingSource) {
        Text('未标注「可播报」的语言仅显示字幕。')
          .fontFamily('HarmonyOS Sans,HarmonyOS Sans SC').fontSize(13).fontColor($r('app.color.ink_muted')).width('100%')
      }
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
                void this.selectTarget(opt);
              })
            }
          }, (opt: LanguageOption): string => opt.code)
        }
      }.width('100%').layoutWeight(1)
    }.width('100%').height('100%').padding({ left: 20, right: 20, bottom: 20 })
  }
}
