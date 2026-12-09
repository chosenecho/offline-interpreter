import { interpreterStore } from '../viewmodel/InterpreterState';

const HOLD_GRACE_MS: number = 140;
const HOLD_DURATION_MS: number = 510; // 140 + 510 = 650ms
const TAP_MAX_MS: number = 320;

/**
 * 底部悬浮毛玻璃主控坞（AcousticDockBar）：
 * - 防误触交互逻辑：
 *   1. 待机态：轻点开始听译；
 *   2. 听译中：轻点忽略防误触（轻提示“长按暂停”），长按 0.65s 进度环满后暂停；
 *   3. 已暂停：轻点恢复听译，长按 0.65s 赤红进度环满后结束并保存会话。
 */
@ComponentV2
export struct AcousticDockBar {
  @Param onOpenVoiceprint: () => void = (): void => {};

  @Local holdProgress: number = 0;
  @Local holdingAction: 'NONE' | 'PAUSE' | 'STOP' = 'NONE';
  @Local idleBreath: number = 0;

  private readonly storeRef = interpreterStore;
  private holdTimerId: number = -1;
  private breathTimerId: number = -1;
  private pressStartMs: number = 0;
  private holdCompleted: boolean = false;

  aboutToAppear(): void {
    this.breathTimerId = setInterval(() => {
      if (!this.storeRef.isRunning || this.storeRef.isPaused) {
        this.idleBreath = (this.idleBreath + 1) % 40;
      }
    }, 95);
  }

  aboutToDisappear(): void {
    this.cancelHoldTimer();
    if (this.breathTimerId >= 0) {
      clearInterval(this.breathTimerId);
      this.breathTimerId = -1;
    }
  }

  private cancelHoldTimer(): void {
    if (this.holdTimerId >= 0) {
      clearInterval(this.holdTimerId);
      this.holdTimerId = -1;
    }
  }

  private breathWave(): number {
    return (Math.sin((this.idleBreath * Math.PI) / 20) + 1) * 0.5;
  }

  private isHolding(): boolean {
    return this.holdingAction !== 'NONE';
  }

  private outerRingScale(): number {
    if (this.isHolding()) {
      return 1.12;
    }
    if (this.storeRef.isRunning && !this.storeRef.isPaused) {
      return 0.96 + this.storeRef.liveAudioLevel * 0.34;
    }
    return 0.92 + this.breathWave() * 0.08;
  }

  private innerRingScale(): number {
    if (this.isHolding()) {
      return 1.06;
    }
    if (this.storeRef.isRunning && !this.storeRef.isPaused) {
      return 0.98 + this.storeRef.liveAudioLevel * 0.22;
    }
    return 0.95 + (1 - this.breathWave()) * 0.06;
  }

  private getCenterHintText(): string {
    if (this.storeRef.captureStopPending) {
      return '点击重试停止';
    }
    if (this.holdingAction === 'PAUSE') {
      return '继续按住暂停';
    }
    if (this.holdingAction === 'STOP') {
      return '继续按住结束';
    }
    if (this.storeRef.loadingEngines) {
      return '准备中…';
    }
    if (!this.storeRef.interpretationModelsInstalled) {
      return this.storeRef.isDownloadingAny ? '下载中…' : '下载必需包';
    }
    if (!this.storeRef.isRunning) {
      return '点击开始';
    }
    return this.storeRef.isPaused ? '点击继续 · 长按结束' : '长按暂停';
  }

  private handleCoreTouch(event: TouchEvent): void {
    if (event.type === TouchType.Down) {
      this.pressStartMs = Date.now();
      this.holdCompleted = false;
      this.holdProgress = 0;
      this.holdingAction = 'NONE';

      if (this.storeRef.isRunning && !this.storeRef.captureStopPending) {
        const targetAction: 'PAUSE' | 'STOP' = this.storeRef.isPaused ? 'STOP' : 'PAUSE';
        this.cancelHoldTimer();
        this.holdTimerId = setInterval(() => {
          const elapsed: number = Date.now() - this.pressStartMs;
          if (elapsed >= HOLD_GRACE_MS) {
            this.holdingAction = targetAction;
            const prog: number = Math.min(1.0, (elapsed - HOLD_GRACE_MS) / HOLD_DURATION_MS);
            this.holdProgress = prog;
            if (prog >= 1.0 && !this.holdCompleted) {
              this.holdCompleted = true;
              this.cancelHoldTimer();
              this.holdingAction = 'NONE';
              this.holdProgress = 0;
              this.storeRef.triggerHaptic(35);
              if (targetAction === 'PAUSE') {
                this.storeRef.setPaused(true);
              } else {
                this.storeRef.stopInterpreting();
              }
            }
          }
        }, 25);
      }
    } else if (event.type === TouchType.Up || event.type === TouchType.Cancel) {
      this.cancelHoldTimer();
      const elapsed: number = Date.now() - this.pressStartMs;
      const wasTap: boolean = event.type === TouchType.Up && !this.holdCompleted && elapsed < TAP_MAX_MS;
      this.holdingAction = 'NONE';
      this.holdProgress = 0;

      if (wasTap) {
        this.handleQuickTap();
      }
    }
  }

  private handleQuickTap(): void {
    if (this.storeRef.captureStopPending) {
      this.storeRef.stopInterpreting();
      return;
    }
    if (!this.storeRef.interpretationModelsInstalled) {
      if (!this.storeRef.isDownloadingAny) {
        this.storeRef.downloadAllRequired();
      }
      return;
    }
    if (!this.storeRef.isRunning) {
      this.storeRef.triggerHaptic(14);
      this.storeRef.startInterpreting();
      return;
    }
    if (this.storeRef.isPaused) {
      this.storeRef.triggerHaptic(14);
      this.storeRef.setPaused(false);
      return;
    }
    // 听译运行中轻点不暂停（防误触），仅轻提醒用户长按即可暂停
    this.storeRef.showTransientNotice('长按按钮即可暂停', 'info', 1300);
  }

  build() {
    Column({ space: 7 }) {
      Row() {
        // 左键：静音/播报
        Button() {
          SymbolGlyph(this.storeRef.isMuted
            ? $r('sys.symbol.speaker_slash')
            : $r('sys.symbol.speaker_wave_2'))
            .fontSize(20)
            .fontColor([
              this.storeRef.isMuted
                ? $r('sys.color.icon_secondary')
                : $r('app.color.fluid_blue'),
            ])
        }
        .width(44)
        .height(44)
        .type(ButtonType.Circle)
        .backgroundColor(
          this.storeRef.isMuted
            ? $r('app.color.surface_elevated')
            : $r('app.color.playing_highlight_bg')
        )
        .onClick(() => {
          this.storeRef.triggerHaptic(10);
          this.storeRef.toggleMute();
        })

        Blank()

        // 中键：主控声球 + 0.65s 长按暂停/结束环
        Stack({ alignContent: Alignment.Center }) {
          Column()
            .width(70)
            .height(70)
            .borderRadius(35)
            .backgroundColor(
              this.holdingAction === 'STOP'
                ? $r('app.color.danger_soft')
                : (this.holdingAction === 'PAUSE'
                  ? $r('app.color.warn_soft')
                  : $r('app.color.fluid_aura_soft'))
            )
            .opacity(this.storeRef.isRunning && !this.storeRef.isPaused
              ? (0.45 + this.storeRef.liveAudioLevel * 0.45)
              : (this.isHolding() ? 0.9 : 0.28 + this.breathWave() * 0.16))
            .scale({ x: this.outerRingScale(), y: this.outerRingScale() })
            .animation({ duration: 120, curve: Curve.Friction })

          Column()
            .width(62)
            .height(62)
            .borderRadius(31)
            .backgroundColor(
              this.holdingAction === 'STOP'
                ? $r('app.color.danger_soft')
                : $r('app.color.fluid_cyan_soft')
            )
            .opacity(this.storeRef.isRunning && !this.storeRef.isPaused ? 0.65 : 0.35)
            .scale({ x: this.innerRingScale(), y: this.innerRingScale() })
            .animation({ duration: 120, curve: Curve.Friction })

          if (this.isHolding() || this.holdProgress > 0) {
            Progress({
              value: Math.round(this.holdProgress * 100),
              total: 100,
              type: ProgressType.Ring,
            })
              .width(66)
              .height(66)
              .color(this.holdingAction === 'STOP' ? $r('app.color.danger_solid') : $r('app.color.fluid_blue'))
              .backgroundColor(Color.Transparent)
              .style({ strokeWidth: 3.5, shadow: false })
          }

          Stack({ alignContent: Alignment.Center }) {
            Column()
              .width(56)
              .height(56)
              .borderRadius(28)
              .linearGradient({
                angle: 135,
                colors: this.holdingAction === 'STOP'
                  ? [
                      [$r('app.color.danger_solid'), 0.0],
                      [$r('app.color.danger_solid'), 1.0],
                    ]
                  : [
                      [$r('app.color.fluid_blue'), 0.0],
                      [$r('app.color.fluid_cyan'), 0.65],
                      [$r('app.color.fluid_violet'), 1.0],
                    ],
              })
              .shadow({
                radius: 16,
                color: this.holdingAction === 'STOP' ? $r('app.color.danger_soft') : $r('app.color.fluid_aura_soft'),
                offsetY: 5,
              })

            if (this.storeRef.loadingEngines) {
              LoadingProgress()
                .width(24)
                .height(24)
                .color(Color.White)
            } else if (!this.storeRef.interpretationModelsInstalled) {
              SymbolGlyph($r('sys.symbol.arrow_down_circle'))
                .fontSize(24)
                .fontColor([Color.White])
            } else if (!this.storeRef.isRunning) {
              SymbolGlyph($r('sys.symbol.mic_fill'))
                .fontSize(24)
                .fontColor([Color.White])
            } else {
              SymbolGlyph(this.storeRef.isPaused ? $r('sys.symbol.play_fill') : $r('sys.symbol.pause_fill'))
                .fontSize(23)
                .fontColor([Color.White])
            }
          }
          .width(56)
          .height(56)
          .borderRadius(28)
          .clip(true)
          .scale({ x: this.isHolding() ? 0.94 : 1.0, y: this.isHolding() ? 0.94 : 1.0 })
          .animation({ duration: 140, curve: Curve.EaseOut })
        }
        .width(72)
        .height(72)
        .onTouch((event: TouchEvent) => {
          this.handleCoreTouch(event);
        })

        Blank()

        // 右键：我的声音
        Stack({ alignContent: Alignment.TopEnd }) {
          Button() {
            SymbolGlyph($r('sys.symbol.waveform'))
              .fontSize(20)
              .fontColor([
                this.storeRef.hasVoiceprint && this.storeRef.voiceprintEnabled
                  ? $r('app.color.fluid_blue')
                  : $r('sys.color.icon_primary'),
              ])
          }
          .width(44)
          .height(44)
          .type(ButtonType.Circle)
          .backgroundColor(
            this.storeRef.hasVoiceprint && this.storeRef.voiceprintEnabled
              ? $r('app.color.playing_highlight_bg')
              : $r('app.color.surface_elevated')
          )
          .onClick(() => {
            this.onOpenVoiceprint();
          })

          if (!this.storeRef.hasVoiceprint) {
            Column()
              .width(8)
              .height(8)
              .borderRadius(4)
              .backgroundColor($r('app.color.fluid_blue'))
              .margin({ top: 3, right: 3 })
          }
        }
        .width(44)
        .height(44)
      }
      .width(232)
      .height(74)
      .padding({ left: 14, right: 14 })
      .borderRadius(37)
      .backgroundColor($r('app.color.glass_dock_bg'))
      .backgroundBlurStyle(BlurStyle.COMPONENT_ULTRA_THICK)
      .border({ width: 0.6, color: $r('app.color.glass_dock_border') })
      .shadow({ radius: 24, color: '#1A000000', offsetY: 8 })
      .alignItems(VerticalAlign.Center)

      // 胶囊下方三列对齐的不言自明说明文字
      Row() {
        Text(this.storeRef.isMuted ? '已静音' : '播报')
          .fontSize(11)
          .fontColor($r('sys.color.font_tertiary'))
          .width(52)
          .textAlign(TextAlign.Center)

        Text(this.getCenterHintText())
          .fontSize(11)
          .fontColor(
            this.holdingAction === 'STOP'
              ? $r('app.color.danger_solid')
              : (this.holdingAction === 'PAUSE'
                ? $r('app.color.fluid_blue')
                : $r('sys.color.font_tertiary'))
          )
          .layoutWeight(1)
          .textAlign(TextAlign.Center)
          .maxLines(1)

        Text('我的声音')
          .fontSize(11)
          .fontColor($r('sys.color.font_tertiary'))
          .width(52)
          .textAlign(TextAlign.Center)
      }
      .width(232)
      .padding({ left: 10, right: 10 })
    }
    .width('100%')
    .padding({ bottom: 18 })
    .alignItems(HorizontalAlign.Center)
  }
}
