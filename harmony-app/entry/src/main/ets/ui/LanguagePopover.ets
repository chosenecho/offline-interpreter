import {
  LanguageOption,
  SOURCE_LANG_OPTIONS,
  SourceLangOption,
  SUPPORTED_LANGUAGES,
} from '../model/InterpreterModels';
import { interpreterStore } from '../viewmodel/InterpreterState';

/**
 * 纤细垂直单列语言浮卡（LanguagePopover）：
 * - 宽 108vp，紧贴右上角设置按钮正下方展开；
 * - 每行一个（国旗 + 单字 + 选中勾），底部次一级默认折叠「对方」。
 */
@ComponentV2
export struct LanguagePopover {
  @Param onClose: () => void = (): void => {};

  @Local showSourcePicker: boolean = false;

  private readonly storeRef = interpreterStore;

  private currentSourceSummary(): string {
    if (this.storeRef.lockedSourceLang === 'auto') {
      return '自动';
    }
    for (let i = 0; i < SOURCE_LANG_OPTIONS.length; i++) {
      if (SOURCE_LANG_OPTIONS[i].code === this.storeRef.lockedSourceLang) {
        return SOURCE_LANG_OPTIONS[i].shortLabel;
      }
    }
    return '自动';
  }

  private async handleSelectTarget(opt: LanguageOption): Promise<void> {
    await this.storeRef.selectTargetLang(opt.code);
    this.storeRef.triggerHaptic(12);
    if (!opt.supportsSystemNpuTts && !opt.supportsKokoroTts) {
      this.storeRef.showTransientNotice(`已切为${opt.displayName}（仅显示字幕）`, 'info', 2000);
    } else {
      this.storeRef.showTransientNotice(`已切为译成${opt.displayName}`, 'ok', 1300);
    }
    this.onClose();
  }

  private async handleSelectSource(opt: SourceLangOption): Promise<void> {
    await this.storeRef.selectLockedSourceLang(opt.code);
    this.storeRef.triggerHaptic(10);
    this.showSourcePicker = false;
  }

  @Builder
  private buildLangRow(opt: LanguageOption): void {
    Row({ space: 8 }) {
      Text(opt.flag)
        .fontSize(18)
      Text(opt.shortLabel)
        .fontSize(15)
        .fontWeight(this.storeRef.targetLang.code === opt.code ? FontWeight.Bold : FontWeight.Medium)
        .fontColor(
          this.storeRef.targetLang.code === opt.code
            ? $r('app.color.fluid_blue')
            : $r('sys.color.font_primary')
        )
      Blank()
      if (this.storeRef.targetLang.code === opt.code) {
        SymbolGlyph($r('sys.symbol.checkmark_circle_fill'))
          .fontSize(15)
          .fontColor([$r('app.color.fluid_blue')])
      }
    }
    .width('100%')
    .height(38)
    .padding({ left: 10, right: 9 })
    .borderRadius(10)
    .backgroundColor(
      this.storeRef.targetLang.code === opt.code
        ? $r('app.color.playing_highlight_bg')
        : Color.Transparent
    )
    .alignItems(VerticalAlign.Center)
    .onClick(() => {
      this.handleSelectTarget(opt);
    })
  }

  build() {
    Stack({ alignContent: Alignment.TopEnd }) {
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor('#12000000')
        .onClick(() => {
          this.onClose();
        })

      // 纤细 104vp 垂直单列浮卡，紧贴设置按钮下方的语言入口展开
      Column({ space: 4 }) {
        List({ space: 2 }) {
          ForEach(
            SUPPORTED_LANGUAGES,
            (opt: LanguageOption) => {
              ListItem() {
                this.buildLangRow(opt)
              }
            },
            (opt: LanguageOption): string => opt.code
          )
        }
        .width('100%')
        .constraintSize({ maxHeight: 296 })
        .scrollBar(BarState.Off)
        .edgeEffect(EdgeEffect.Spring)

        Divider()
          .color($r('app.color.hairline_divider'))
          .strokeWidth(0.5)
          .margin({ top: 2, bottom: 2 })

        // 次一级：对方语言（默认折叠）
        Row({ space: 4 }) {
          Text('对方')
            .fontSize(12)
            .fontColor($r('sys.color.font_secondary'))
          Blank()
          Text(this.currentSourceSummary())
            .fontSize(12)
            .fontWeight(FontWeight.Medium)
            .fontColor(
              this.storeRef.lockedSourceLang === 'auto'
                ? $r('sys.color.font_primary')
                : $r('app.color.fluid_blue')
            )
          SymbolGlyph(this.showSourcePicker ? $r('sys.symbol.chevron_up') : $r('sys.symbol.chevron_down'))
            .fontSize(11)
            .fontColor([$r('sys.color.icon_secondary')])
        }
        .width('100%')
        .height(32)
        .padding({ left: 8, right: 8 })
        .borderRadius(9)
        .alignItems(VerticalAlign.Center)
        .onClick(() => {
          this.showSourcePicker = !this.showSourcePicker;
        })

        if (this.showSourcePicker) {
          List({ space: 2 }) {
            ForEach(
              SOURCE_LANG_OPTIONS,
              (opt: SourceLangOption) => {
                ListItem() {
                  Row({ space: 6 }) {
                    Text(opt.flag)
                      .fontSize(14)
                    Text(opt.shortLabel)
                      .fontSize(13)
                      .fontWeight(this.storeRef.lockedSourceLang === opt.code ? FontWeight.Medium : FontWeight.Regular)
                      .fontColor(
                        this.storeRef.lockedSourceLang === opt.code
                          ? $r('app.color.fluid_blue')
                          : $r('sys.color.font_primary')
                      )
                    Blank()
                    if (this.storeRef.lockedSourceLang === opt.code) {
                      SymbolGlyph($r('sys.symbol.checkmark_circle_fill'))
                        .fontSize(13)
                        .fontColor([$r('app.color.fluid_blue')])
                    }
                  }
                  .width('100%')
                  .height(34)
                  .padding({ left: 8, right: 8 })
                  .borderRadius(9)
                  .backgroundColor(
                    this.storeRef.lockedSourceLang === opt.code
                      ? $r('app.color.playing_highlight_bg')
                      : Color.Transparent
                  )
                  .alignItems(VerticalAlign.Center)
                  .onClick(() => {
                    this.handleSelectSource(opt);
                  })
                }
              },
              (opt: SourceLangOption): string => opt.code
            )
          }
          .width('100%')
          .constraintSize({ maxHeight: 170 })
          .scrollBar(BarState.Off)
          .edgeEffect(EdgeEffect.Spring)
        }
      }
      .width(104)
      .padding({ left: 6, right: 6, top: 6, bottom: 6 })
      .borderRadius(18)
      .backgroundColor($r('app.color.surface_card'))
      .backgroundBlurStyle(BlurStyle.COMPONENT_ULTRA_THICK)
      .border({ width: 0.6, color: $r('app.color.glass_dock_border') })
      .shadow({ radius: 24, color: '#28000000', offsetY: 8 })
      .margin({ right: 16, top: 102 })
      .onClick(() => {
        // 拦截浮卡内点击，避免冒泡关闭
      })
    }
    .width('100%')
    .height('100%')
  }
}
