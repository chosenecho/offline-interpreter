import { findLanguageOption } from '../model/InterpreterModels';
import { interpreterStore } from '../viewmodel/InterpreterState';
import { AcousticDockBar } from './AcousticDockBar';
import { LanguagePickerSheet } from './LanguagePickerSheet';
import { SpeakerManageSheet } from './SpeakerManageSheet';
import { TranscriptStreamView } from './TranscriptStreamView';
import { VoiceprintEnrollSheet } from './VoiceprintEnrollSheet';

/**
 * 实时同传主工作台（InterpreterWorkspace）：
 * - 全屏 Stack 布局：底层声轨字幕流 + 顶/底悬浮毛玻璃栏；
 * - 3 个半窗统一使用系统原生 bindSheet title 栏，彻底避免右上角关闭按钮与内容重叠。
 */
@ComponentV2
export struct InterpreterWorkspace {
  @Param onOpenSettings: () => void = (): void => {};
  @Param onOpenModels: () => void = (): void => {};

  @Local showLangSheet: boolean = false;
  @Local showVoiceprintSheet: boolean = false;
  @Local showSpeakerSheet: boolean = false;
  @Local selectedSpeakerId: string = '';

  private readonly storeRef = interpreterStore;

  private getSourceLabel(): string {
    if (this.storeRef.lockedSourceLang === 'auto') {
      return '自动';
    }
    return findLanguageOption(this.storeRef.lockedSourceLang).displayName;
  }

  private formatElapsed(sec: number): string {
    const mins: number = Math.floor(sec / 60);
    const rem: number = sec % 60;
    const mStr: string = mins < 10 ? `0${mins}` : `${mins}`;
    const sStr: string = rem < 10 ? `0${rem}` : `${rem}`;
    return `${mStr}:${sStr}`;
  }

  private activeBannerText(): string {
    if (this.storeRef.transientNotice.length > 0) {
      return this.storeRef.transientNotice;
    }
    if (this.storeRef.thermalTier === 'HOT') {
      return '手机偏热，暂时只显示字幕，降温后恢复播报';
    }
    if (this.storeRef.backpressureWarning) {
      return '语速较快，已跳过部分积压以保持同步';
    }
    return '';
  }

  private activeBannerKind(): 'info' | 'warn' | 'ok' {
    if (this.storeRef.transientNotice.length > 0) {
      return this.storeRef.transientNoticeKind;
    }
    if (this.storeRef.thermalTier === 'HOT' || this.storeRef.backpressureWarning) {
      return 'warn';
    }
    return 'info';
  }

  @Builder
  private buildLangSheet(): void {
    LanguagePickerSheet({
      onClose: (): void => {
        this.showLangSheet = false;
      },
    })
  }

  @Builder
  private buildVoiceprintSheet(): void {
    VoiceprintEnrollSheet()
  }

  @Builder
  private buildSpeakerSheet(): void {
    SpeakerManageSheet({
      speakerId: this.selectedSpeakerId,
      onClose: (): void => {
        this.showSpeakerSheet = false;
      },
    })
  }

  @Builder
  private buildTopGlassBar(): void {
    Column({ space: 8 }) {
      Stack({ alignContent: Alignment.Center }) {
        Row({ space: 8 }) {
          Button() {
            Row({ space: 5 }) {
              Text(this.getSourceLabel())
                .fontSize(13)
                .fontWeight(FontWeight.Medium)
                .fontColor($r('sys.color.font_secondary'))
              SymbolGlyph($r('sys.symbol.arrow_left_arrow_right'))
                .fontSize(12)
                .fontColor([$r('app.color.fluid_blue')])
              Text(this.storeRef.targetLang.displayName)
                .fontSize(13)
                .fontWeight(FontWeight.Medium)
                .fontColor($r('sys.color.font_primary'))
              SymbolGlyph($r('sys.symbol.chevron_down'))
                .fontSize(11)
                .fontColor([$r('sys.color.icon_secondary')])
            }
            .padding({ left: 11, right: 10 })
          }
          .height(36)
          .type(ButtonType.Capsule)
          .backgroundColor($r('app.color.glass_dock_bg'))
          .backgroundBlurStyle(BlurStyle.COMPONENT_ULTRA_THICK)
          .border({ width: 0.6, color: $r('app.color.hairline_divider') })
          .onClick(() => {
            this.showLangSheet = true;
          })
          .bindSheet(this.showLangSheet, this.buildLangSheet(), {
            detents: [SheetSize.FIT_CONTENT, SheetSize.MEDIUM],
            dragBar: true,
            title: { title: '译成什么语言' },
            backgroundColor: $r('app.color.surface_card'),
            onDisappear: () => {
              this.showLangSheet = false;
            },
          })

          Blank()

          if (this.storeRef.subtitles.length > 0) {
            Button() {
              SymbolGlyph($r('sys.symbol.trash'))
                .fontSize(17)
                .fontColor([$r('sys.color.icon_secondary')])
            }
            .width(36)
            .height(36)
            .type(ButtonType.Circle)
            .backgroundColor($r('app.color.glass_dock_bg'))
            .backgroundBlurStyle(BlurStyle.COMPONENT_ULTRA_THICK)
            .border({ width: 0.6, color: $r('app.color.hairline_divider') })
            .onClick(() => {
              this.storeRef.triggerHaptic(12);
              this.storeRef.clearSubtitlesWithUndo();
            })
          }

          Button() {
            SymbolGlyph($r('sys.symbol.gearshape'))
              .fontSize(18)
              .fontColor([$r('sys.color.icon_primary')])
          }
          .width(36)
          .height(36)
          .type(ButtonType.Circle)
          .backgroundColor($r('app.color.glass_dock_bg'))
          .backgroundBlurStyle(BlurStyle.COMPONENT_ULTRA_THICK)
          .border({ width: 0.6, color: $r('app.color.hairline_divider') })
          .onClick(() => {
            this.onOpenSettings();
          })
        }
        .width('100%')
        .height(40)
        .alignItems(VerticalAlign.Center)

        if (this.storeRef.isRunning) {
          Row({ space: 6 }) {
            Column()
              .width(7)
              .height(7)
              .borderRadius(4)
              .backgroundColor(this.storeRef.isPaused ? $r('sys.color.font_tertiary') : $r('app.color.fluid_cyan'))
            Text(this.formatElapsed(this.storeRef.sessionElapsedSec))
              .fontSize(13)
              .fontWeight(FontWeight.Medium)
              .fontColor(this.storeRef.isPaused ? $r('sys.color.font_secondary') : $r('sys.color.font_primary'))
          }
          .height(32)
          .padding({ left: 10, right: 11 })
          .borderRadius(16)
          .backgroundColor($r('app.color.glass_dock_bg'))
          .backgroundBlurStyle(BlurStyle.COMPONENT_ULTRA_THICK)
          .border({ width: 0.5, color: $r('app.color.hairline_divider') })
          .alignItems(VerticalAlign.Center)
        }
      }
      .width('100%')
      .height(44)
      .padding({ left: 16, right: 16, top: 4 })

      if (this.activeBannerText().length > 0) {
        Row({ space: 6 }) {
          if (this.activeBannerKind() === 'warn') {
            SymbolGlyph($r('sys.symbol.exclamationmark_triangle'))
              .fontSize(13)
              .fontColor([$r('sys.color.warning')])
          } else if (this.activeBannerKind() === 'ok') {
            SymbolGlyph($r('sys.symbol.checkmark_circle_fill'))
              .fontSize(13)
              .fontColor([$r('sys.color.confirm')])
          }
          Text(this.activeBannerText())
            .fontSize(12)
            .fontWeight(FontWeight.Medium)
            .fontColor(
              this.activeBannerKind() === 'warn'
                ? $r('sys.color.warning')
                : (this.activeBannerKind() === 'ok'
                  ? $r('sys.color.confirm')
                  : $r('sys.color.font_primary'))
            )
            .maxLines(2)
        }
        .padding({ left: 14, right: 14, top: 7, bottom: 7 })
        .borderRadius(16)
        .backgroundColor(
          this.activeBannerKind() === 'warn'
            ? $r('app.color.warn_soft')
            : (this.activeBannerKind() === 'ok'
              ? $r('app.color.ok_soft')
              : $r('app.color.glass_dock_bg'))
        )
        .backgroundBlurStyle(BlurStyle.COMPONENT_ULTRA_THICK)
        .border({ width: 0.5, color: $r('app.color.hairline_divider') })
        .margin({ left: 16, right: 16 })
      }
    }
    .width('100%')
    .alignItems(HorizontalAlign.Center)
  }

  build() {
    Stack({ alignContent: Alignment.Top }) {
      TranscriptStreamView({
        onSelectSpeaker: (speakerId: string): void => {
          this.selectedSpeakerId = speakerId;
          this.showSpeakerSheet = true;
        },
        onOpenModels: (): void => {
          this.onOpenModels();
        },
        onStartPrimary: (): void => {
          if (!this.storeRef.isRunning) {
            this.storeRef.startInterpreting();
          } else {
            this.storeRef.togglePause();
          }
        },
      })
        .bindSheet(this.showSpeakerSheet, this.buildSpeakerSheet(), {
          detents: [SheetSize.FIT_CONTENT, SheetSize.MEDIUM],
          dragBar: true,
          title: { title: '编辑说话人' },
          backgroundColor: $r('app.color.surface_card'),
          onDisappear: () => {
            this.showSpeakerSheet = false;
          },
        })

      this.buildTopGlassBar()

      Column({ space: 10 }) {
        if (this.storeRef.canUndoClear) {
          Row({ space: 16 }) {
            Text('已清空对话')
              .fontSize(13)
              .fontColor($r('sys.color.font_primary'))
            Text('撤销')
              .fontSize(13)
              .fontWeight(FontWeight.Medium)
              .fontColor($r('app.color.fluid_blue'))
              .onClick(() => {
                this.storeRef.undoClearSubtitles();
              })
          }
          .padding({ left: 18, right: 18, top: 9, bottom: 9 })
          .borderRadius(20)
          .backgroundColor($r('app.color.glass_dock_bg'))
          .backgroundBlurStyle(BlurStyle.COMPONENT_ULTRA_THICK)
          .border({ width: 0.6, color: $r('app.color.glass_dock_border') })
          .shadow({ radius: 14, color: '#18000000', offsetY: 4 })
        }

        AcousticDockBar({
          onOpenVoiceprint: (): void => {
            this.showVoiceprintSheet = true;
          },
        })
          .bindSheet(this.showVoiceprintSheet, this.buildVoiceprintSheet(), {
            detents: [SheetSize.LARGE],
            dragBar: true,
            title: { title: '我的声音与多人区分' },
            backgroundColor: $r('app.color.surface_card'),
            onDisappear: () => {
              this.showVoiceprintSheet = false;
            },
          })
      }
      .width('100%')
      .alignItems(HorizontalAlign.Center)
      .position({ x: 0, y: '100%' })
      .markAnchor({ x: 0, y: '100%' })
    }
    .width('100%')
    .height('100%')
    .backgroundColor($r('app.color.canvas_bg'))
    .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.BOTTOM])
  }
}
