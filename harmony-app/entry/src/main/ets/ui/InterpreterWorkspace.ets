import { findLanguageOption } from '../model/InterpreterModels';
import { interpreterStore } from '../viewmodel/InterpreterState';
import { AcousticDockBar } from './AcousticDockBar';
import { LanguagePopover } from './LanguagePopover';
import { SessionSidebarDrawer } from './SessionSidebarDrawer';
import { SpeakerManageSheet } from './SpeakerManageSheet';
import { TranscriptStreamView } from './TranscriptStreamView';
import { VoiceprintEnrollSheet } from './VoiceprintEnrollSheet';

/**
 * 实时同传主工作台（InterpreterWorkspace）：
 * - 顶栏：左上角 44×44vp 侧边栏按钮（多会话管理）+ 正中运行计时脉冲 + 右上角 44×44vp 设置按钮；
 * - 设置按钮正下方：右对齐浮动语言按钮（[🇨🇳 中 ▾]），点击在其正下方展开窄版垂直单列语言浮卡。
 */
@ComponentV2
export struct InterpreterWorkspace {
  @Param onOpenSettings: () => void = (): void => {};
  @Param onOpenModels: () => void = (): void => {};

  @Local showSidebar: boolean = false;
  @Local sidebarDragActive: boolean = false;
  @Local sidebarDragProgress: number = 0;
  @Local showLangPopover: boolean = false;
  @Local showVoiceprintSheet: boolean = false;
  @Local showSpeakerSheet: boolean = false;
  @Local selectedSpeakerId: string = '';

  private readonly storeRef = interpreterStore;
  private sidebarPanEligible: boolean = false;
  private sidebarPanLocked: boolean = false;

  private canStartSidebarSwipe(): boolean {
    return !this.showSidebar &&
      !this.sidebarDragActive &&
      !this.showLangPopover &&
      !this.showVoiceprintSheet &&
      !this.showSpeakerSheet;
  }

  private finishSidebarDrag(velocityX: number): void {
    const wasLocked: boolean = this.sidebarPanLocked;
    this.sidebarPanEligible = false;
    this.sidebarPanLocked = false;
    if (!wasLocked) {
      return;
    }
    if (this.sidebarDragProgress >= 0.24 || velocityX > 480) {
      this.storeRef.triggerHaptic(10);
      this.showSidebar = true;
      this.sidebarDragActive = false;
    } else {
      this.getUIContext().animateTo(
        {
          duration: 160,
          curve: Curve.EaseOut,
          onFinish: (): void => {
            if (!this.showSidebar) {
              this.sidebarDragActive = false;
            }
          },
        },
        (): void => {
          this.sidebarDragProgress = 0;
        }
      );
    }
  }

  private lockedSourceFlag(): string {
    if (this.storeRef.lockedSourceLang === 'auto') {
      return '';
    }
    return findLanguageOption(this.storeRef.lockedSourceLang).flag;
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
        Row({ space: 10 }) {
          // 左上角：44×44vp 侧边栏按钮（多会话管理）
          Button() {
            SymbolGlyph($r('sys.symbol.line_3_horizontal'))
              .fontSize(22)
              .fontColor([$r('sys.color.icon_primary')])
          }
          .id('btn_open_sidebar')
          .width(44)
          .height(44)
          .type(ButtonType.Circle)
          .backgroundColor($r('app.color.glass_dock_bg'))
          .backgroundBlurStyle(BlurStyle.COMPONENT_ULTRA_THICK)
          .border({ width: 0.6, color: $r('app.color.hairline_divider') })
          .hitTestBehavior(HitTestMode.Block)
          .onClick(() => {
            this.storeRef.persistCurrentSessionNow();
            this.showLangPopover = false;
            this.sidebarDragActive = false;
            this.sidebarDragProgress = 0;
            this.showSidebar = true;
          })

          Blank()

          // 右上角：44×44vp 设置按钮
          Button() {
            SymbolGlyph($r('sys.symbol.gearshape'))
              .fontSize(22)
              .fontColor([$r('sys.color.icon_primary')])
          }
          .width(44)
          .height(44)
          .type(ButtonType.Circle)
          .backgroundColor($r('app.color.glass_dock_bg'))
          .backgroundBlurStyle(BlurStyle.COMPONENT_ULTRA_THICK)
          .border({ width: 0.6, color: $r('app.color.hairline_divider') })
          .onClick(() => {
            this.showLangPopover = false;
            this.showSidebar = false;
            this.onOpenSettings();
          })
        }
        .width('100%')
        .height(44)
        .alignItems(VerticalAlign.Center)

        // A replay in a stopped history also anchors its notice to that session's timer.
        if (this.storeRef.isRunning || this.storeRef.playbackModelNoticeVisible) {
          Row({ space: 6 }) {
            Column()
              .width(7)
              .height(7)
              .borderRadius(4)
              .backgroundColor(!this.storeRef.isRunning || this.storeRef.isPaused ? $r('sys.color.font_tertiary') : $r('app.color.fluid_cyan'))
            Text(this.formatElapsed(this.storeRef.sessionElapsedSec))
              .fontSize(14)
              .fontWeight(FontWeight.Medium)
              .fontColor(this.storeRef.isPaused ? $r('sys.color.font_secondary') : $r('sys.color.font_primary'))
          }
          .height(34)
          .padding({ left: 11, right: 12 })
          .borderRadius(17)
          .backgroundColor($r('app.color.glass_dock_bg'))
          .backgroundBlurStyle(BlurStyle.COMPONENT_ULTRA_THICK)
          .border({ width: 0.5, color: $r('app.color.hairline_divider') })
          .alignItems(VerticalAlign.Center)
        }
      }
      .width('100%')
      .height(50)
      .padding({ left: 16, right: 16, top: 6 })

      Stack({ alignContent: Alignment.Center }) {
        // 设置按钮正下方：右对齐浮动语言按钮
        Row() {
          Blank()
          Button() {
            Row({ space: 4 }) {
              if (this.lockedSourceFlag().length > 0) {
                Text(`${this.lockedSourceFlag()}→`)
                  .fontSize(13)
                  .fontColor($r('sys.color.font_secondary'))
              }
              Text(this.storeRef.targetLang.flag)
                .fontSize(17)
              Text(this.storeRef.targetLang.shortLabel)
                .fontSize(14)
                .fontWeight(FontWeight.Medium)
                .fontColor($r('sys.color.font_primary'))
              SymbolGlyph(this.showLangPopover ? $r('sys.symbol.chevron_up') : $r('sys.symbol.chevron_down'))
                .fontSize(12)
                .fontColor([$r('sys.color.icon_secondary')])
            }
            .padding({ left: 11, right: 9 })
          }
          .height(38)
          .type(ButtonType.Capsule)
          .backgroundColor($r('app.color.glass_dock_bg'))
          .backgroundBlurStyle(BlurStyle.COMPONENT_ULTRA_THICK)
          .border({
            width: this.showLangPopover ? 1.0 : 0.6,
            color: this.showLangPopover ? $r('app.color.fluid_blue') : $r('app.color.hairline_divider'),
          })
          .onClick(() => {
            this.showSidebar = false;
            this.showLangPopover = !this.showLangPopover;
          })
        }
        .width('100%')
        .padding({ left: 16, right: 16 })

        if (this.storeRef.playbackModelNoticeVisible) {
          Text('播报模型正在准备')
            .id('tts_preparing_notice')
            .fontSize(12)
            .fontWeight(FontWeight.Medium)
            .fontColor($r('sys.color.font_primary'))
            .maxLines(1)
            .padding({ left: 8, right: 8, top: 5, bottom: 5 })
            .borderRadius(14)
            .backgroundColor($r('app.color.glass_dock_bg'))
            .hitTestBehavior(HitTestMode.None)
        }
      }
      .width('100%')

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
            .flexShrink(1)
          if (this.storeRef.modelRepairActionVisible) {
            Button('检查模型')
              .fontSize(12)
              .height(30)
              .onClick(() => this.onOpenModels())
          }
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
          } else if (this.storeRef.isPaused) {
            this.storeRef.setPaused(false);
          } else {
            this.storeRef.showTransientNotice('长按底部按钮即可暂停', 'info', 1300);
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
            this.showLangPopover = false;
            this.showSidebar = false;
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

      // 右上角设置按钮正下方的垂直单列语言浮卡
      if (this.showLangPopover) {
        LanguagePopover({
          onClose: (): void => {
            this.showLangPopover = false;
          },
        })
          .zIndex(20)
      }

      // 左侧多会话管理侧边栏抽屉（支持点击或主页右滑跟手拉出）
      if (this.showSidebar || this.sidebarDragActive) {
        SessionSidebarDrawer({
          externalDragging: this.sidebarDragActive,
          externalDragProgress: this.sidebarDragProgress,
          onClose: (): void => {
            this.showSidebar = false;
            this.sidebarDragActive = false;
            this.sidebarDragProgress = 0;
          },
        })
          .zIndex(30)
      }
    }
    .width('100%')
    .height('100%')
    .backgroundColor($r('app.color.canvas_bg'))
    .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.BOTTOM])
    .parallelGesture(
      PanGesture({ direction: PanDirection.Right, distance: 12 })
        .onActionStart((_event: GestureEvent): void => {
          this.sidebarPanEligible = this.canStartSidebarSwipe();
          this.sidebarPanLocked = false;
        })
        .onActionUpdate((event: GestureEvent): void => {
          if (!this.sidebarPanEligible) {
            return;
          }
          if (!this.sidebarPanLocked) {
            const absX: number = Math.abs(event.offsetX);
            const absY: number = Math.abs(event.offsetY);
            if (absY > 10 && absY > absX * 0.85) {
              this.sidebarPanEligible = false;
              return;
            }
            if (event.offsetX > 14 && event.offsetX > absY * 1.25) {
              this.sidebarPanLocked = true;
              this.storeRef.persistCurrentSessionNow();
              this.showLangPopover = false;
              this.sidebarDragActive = true;
            } else {
              return;
            }
          }
          this.sidebarDragProgress = Math.max(0, Math.min(1, event.offsetX / 300));
        })
        .onActionEnd((event: GestureEvent): void => {
          this.finishSidebarDrag(event.velocityX);
        })
        .onActionCancel((): void => {
          this.finishSidebarDrag(0);
        })
    )
  }
}
