import {
  LanguageOption,
  SOURCE_LANG_OPTIONS,
  SourceLangOption,
  SUPPORTED_LANGUAGES,
} from '../model/InterpreterModels';
import { interpreterStore } from '../viewmodel/InterpreterState';

/**
 * 语言选择半窗（LanguagePickerSheet）：
 * - 标题由原生 bindSheet title 承载，彻底避免系统关闭钮遮挡卡片；
 * - 目标语 5 格紧凑卡片，极简 4 字能力标（字幕+播报 / 仅字幕），永不截断；
 * - 对方说的语言采用自动换行布局，6 项完整展示不裁切。
 */
@ComponentV2
export struct LanguagePickerSheet {
  @Param onClose: () => void = (): void => {};

  private readonly storeRef = interpreterStore;

  private getTtsBadge(opt: LanguageOption): string {
    if (opt.supportsSystemNpuTts || this.storeRef.modelManager.isKindReady('KOKORO_MULTILINGUAL_TTS')) {
      return '字幕 + 播报';
    }
    return '仅字幕';
  }

  private async handleSelectTarget(opt: LanguageOption): Promise<void> {
    await this.storeRef.selectTargetLang(opt.code);
    this.storeRef.triggerHaptic(12);
    if (!opt.supportsSystemNpuTts && !this.storeRef.modelManager.isKindReady('KOKORO_MULTILINGUAL_TTS')) {
      this.storeRef.showTransientNotice(`${opt.displayName}当前仅显示字幕，可在设置下载语音包`, 'info', 2800);
    } else {
      this.storeRef.showTransientNotice(`已切换为译成${opt.displayName}`, 'ok', 1500);
    }
    this.onClose();
  }

  private async handleSelectSource(opt: SourceLangOption): Promise<void> {
    await this.storeRef.selectLockedSourceLang(opt.code);
    this.storeRef.triggerHaptic(10);
  }

  @Builder
  private buildTargetCard(opt: LanguageOption): void {
    Row({ space: 10 }) {
      Text(opt.shortLabel)
        .fontSize(14)
        .fontWeight(FontWeight.Medium)
        .fontColor(
          this.storeRef.targetLang.code === opt.code
            ? Color.White
            : $r('app.color.fluid_blue')
        )
        .width(32)
        .height(32)
        .textAlign(TextAlign.Center)
        .borderRadius(16)
        .backgroundColor(
          this.storeRef.targetLang.code === opt.code
            ? $r('app.color.fluid_blue')
            : $r('app.color.playing_highlight_bg')
        )

      Column({ space: 2 }) {
        Text(opt.displayName)
          .fontSize(15)
          .fontWeight(FontWeight.Medium)
          .fontColor($r('sys.color.font_primary'))
        Text(this.getTtsBadge(opt))
          .fontSize(11)
          .fontColor($r('sys.color.font_secondary'))
          .maxLines(1)
      }
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Start)

      if (this.storeRef.targetLang.code === opt.code) {
        SymbolGlyph($r('sys.symbol.checkmark_circle_fill'))
          .fontSize(18)
          .fontColor([$r('app.color.fluid_blue')])
      }
    }
    .width('100%')
    .padding({ left: 12, right: 12, top: 12, bottom: 12 })
    .borderRadius(16)
    .backgroundColor(
      this.storeRef.targetLang.code === opt.code
        ? $r('app.color.playing_highlight_bg')
        : $r('app.color.surface_elevated')
    )
    .border({
      width: this.storeRef.targetLang.code === opt.code ? 1.2 : 0.5,
      color: this.storeRef.targetLang.code === opt.code
        ? $r('app.color.fluid_blue')
        : $r('app.color.hairline_divider'),
    })
    .onClick(() => {
      this.handleSelectTarget(opt);
    })
  }

  build() {
    Column({ space: 20 }) {
      // 目标语 2 列网格（5 项自然 3 行）
      Grid() {
        ForEach(
          SUPPORTED_LANGUAGES,
          (opt: LanguageOption) => {
            GridItem() {
              this.buildTargetCard(opt)
            }
          },
          (opt: LanguageOption): string => `${opt.code}_${this.storeRef.modelVersionTick}`
        )
      }
      .columnsTemplate('1fr 1fr')
      .columnsGap(10)
      .rowsGap(10)
      .width('100%')
      .height(214)

      // 对方说的语言（自动换行完整展示 6 项，不裁切）
      Column({ space: 10 }) {
        Row() {
          Text('对方说的语言')
            .fontSize(14)
            .fontWeight(FontWeight.Medium)
            .fontColor($r('sys.color.font_primary'))
          Blank()
          Text('一般保持自动即可')
            .fontSize(12)
            .fontColor($r('sys.color.font_tertiary'))
        }
        .width('100%')

        Flex({ wrap: FlexWrap.Wrap }) {
          ForEach(
            SOURCE_LANG_OPTIONS,
            (opt: SourceLangOption) => {
              Button(opt.label)
                .height(34)
                .padding({ left: 15, right: 15 })
                .type(ButtonType.Capsule)
                .fontSize(13)
                .fontWeight(this.storeRef.lockedSourceLang === opt.code ? FontWeight.Medium : FontWeight.Regular)
                .fontColor(
                  this.storeRef.lockedSourceLang === opt.code
                    ? Color.White
                    : $r('sys.color.font_primary')
                )
                .backgroundColor(
                  this.storeRef.lockedSourceLang === opt.code
                    ? $r('app.color.fluid_blue')
                    : $r('app.color.surface_elevated')
                )
                .margin({ right: 8, bottom: 8 })
                .onClick(() => {
                  this.handleSelectSource(opt);
                })
            },
            (opt: SourceLangOption): string => opt.code
          )
        }
        .width('100%')
      }
      .width('100%')
    }
    .width('100%')
    .padding({ left: 20, right: 20, top: 4, bottom: 28 })
  }
}
