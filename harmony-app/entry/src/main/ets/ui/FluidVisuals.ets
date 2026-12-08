import { interpreterStore } from '../viewmodel/InterpreterState';

/**
 * 空态居中流体声球（HarmonyOS 7.0 流体光效）：
 * - 待机时呈现克制的鸿蒙青蓝慢速呼吸光晕，轻点直接开始听译；
 * - 听译收音中随真实麦克风 RMS 能量柔和扩张/收束，中央显示动态声纹条。
 */
@ComponentV2
export struct FluidVoiceOrb {
  @Param isRunning: boolean = false;
  @Param isPaused: boolean = false;
  @Param audioLevel: number = 0;
  @Param onTapOrb: () => void = () => {};

  @Local breathTick: number = 0;
  private timerId: number = -1;

  aboutToAppear(): void {
    this.timerId = setInterval(() => {
      this.breathTick = (this.breathTick + 1) % 360;
    }, 90);
  }

  aboutToDisappear(): void {
    if (this.timerId >= 0) {
      clearInterval(this.timerId);
      this.timerId = -1;
    }
  }

  private breathFactor(): number {
    return (Math.sin((this.breathTick * Math.PI) / 30) + 1) * 0.5;
  }

  private outerAuraScale(): number {
    const base: number = 0.94 + this.breathFactor() * 0.10;
    if (this.isRunning && !this.isPaused) {
      return base + this.audioLevel * 0.34;
    }
    return base;
  }

  private midAuraScale(): number {
    const base: number = 0.96 + (1 - this.breathFactor()) * 0.08;
    if (this.isRunning && !this.isPaused) {
      return base + this.audioLevel * 0.22;
    }
    return base;
  }

  build() {
    Stack({ alignContent: Alignment.Center }) {
      // 最外层柔紫青蓝光晕
      Circle()
        .width(216)
        .height(216)
        .fill($r('app.color.fluid_aura_soft'))
        .opacity(this.isRunning && !this.isPaused ? (0.48 + this.audioLevel * 0.42) : (0.26 + this.breathFactor() * 0.16))
        .scale({ x: this.outerAuraScale(), y: this.outerAuraScale() })
        .animation({ duration: 180, curve: Curve.EaseOut })

      // 中层青碧呼吸光环
      Circle()
        .width(164)
        .height(164)
        .fill($r('app.color.fluid_cyan_soft'))
        .opacity(this.isRunning && !this.isPaused ? (0.55 + this.audioLevel * 0.38) : (0.34 + (1 - this.breathFactor()) * 0.16))
        .scale({ x: this.midAuraScale(), y: this.midAuraScale() })
        .animation({ duration: 140, curve: Curve.EaseOut })

      // 核心琉璃渐变声球
      Stack({ alignContent: Alignment.Center }) {
        Column()
          .width(114)
          .height(114)
          .borderRadius(57)
          .linearGradient({
            angle: 135,
            colors: [
              [$r('app.color.fluid_blue'), 0.0],
              [$r('app.color.fluid_cyan'), 0.58],
              [$r('app.color.fluid_violet'), 1.0],
            ],
          })
          .shadow({
            radius: this.isRunning && !this.isPaused ? 30 : 20,
            color: $r('app.color.fluid_aura_soft'),
            offsetY: 8,
          })

        // 顶部细微高光弧面，增加通透琉璃感
        Circle()
          .width(88)
          .height(88)
          .fill('#22FFFFFF')
          .offset({ x: -12, y: -14 })

        if (this.isRunning && !this.isPaused) {
          LiveWaveformStrip({
            audioLevel: this.audioLevel,
            isActive: true,
            barColor: Color.White,
            maxBarHeight: 36,
          })
        } else {
          SymbolGlyph(this.isPaused ? $r('sys.symbol.play_fill') : $r('sys.symbol.mic_fill'))
            .fontSize(34)
            .fontColor([Color.White])
        }
      }
      .width(114)
      .height(114)
      .borderRadius(57)
      .clip(true)
      .scale({
        x: this.isRunning && !this.isPaused ? (1.0 + this.audioLevel * 0.07) : 1.0,
        y: this.isRunning && !this.isPaused ? (1.0 + this.audioLevel * 0.07) : 1.0,
      })
      .animation({ duration: 110, curve: Curve.EaseOut })
      .onClick(() => {
        this.onTapOrb();
      })
    }
    .width(232)
    .height(232)
  }
}

/**
 * 7 柱实时动态声纹条（驱动自麦克风真实 RMS + 平滑相位涟漪）
 */
@ComponentV2
export struct LiveWaveformStrip {
  @Param audioLevel: number = 0;
  @Param isActive: boolean = false;
  @Param barColor: ResourceColor = $r('app.color.fluid_blue');
  @Param maxBarHeight: number = 24;

  @Local phase: number = 0;
  private timerId: number = -1;
  private readonly weights: number[] = [0.42, 0.72, 0.94, 1.0, 0.90, 0.68, 0.45];

  aboutToAppear(): void {
    this.timerId = setInterval(() => {
      if (this.isActive) {
        this.phase = (this.phase + 1) % 60;
      }
    }, 70);
  }

  aboutToDisappear(): void {
    if (this.timerId >= 0) {
      clearInterval(this.timerId);
      this.timerId = -1;
    }
  }

  private barHeight(idx: number): number {
    if (!this.isActive) {
      return 5;
    }
    const wave: number = (Math.sin((this.phase * 0.45) + idx * 0.95) + 1) * 0.5;
    const floorRatio: number = 0.22 + wave * 0.16;
    const energyRatio: number = Math.min(1.0, floorRatio + this.audioLevel * (0.62 + wave * 0.38));
    return Math.max(5, Math.round(this.maxBarHeight * this.weights[idx] * energyRatio));
  }

  build() {
    Row({ space: 4 }) {
      ForEach(this.weights, (_w: number, idx: number) => {
        Column()
          .width(3.5)
          .height(this.barHeight(idx))
          .borderRadius(2)
          .backgroundColor(this.barColor)
          .animation({ duration: 85, curve: Curve.EaseOut })
      }, (_w: number, idx: number): string => `wave_${idx}`)
    }
    .height(this.maxBarHeight)
    .alignItems(VerticalAlign.Center)
  }
}

/**
 * 复用的「5 秒本人声纹」原地半模态内容（顶栏入口与设置页共用）：
 * - 居中环形倒计时进度 + 实时声波呼吸圈 + 一句自然朗读词；
 * - 录完震动确认并回调关闭半窗；已录入时可原地切换过滤/多人区分或重录。
 */
@ComponentV2
export struct VoiceprintSheetContent {
  @Param onDismiss: () => void = () => {};

  private remainingSeconds(): number {
    const rem: number = Math.ceil((1 - interpreterStore.enrollProgress) * 5);
    return Math.max(0, Math.min(5, rem));
  }

  private async startEnroll(): Promise<void> {
    const ok: boolean = await interpreterStore.enrollSelfVoiceprint();
    if (ok) {
      interpreterStore.showTransientNotice('本人声纹已生效，自己说话仅记录不播报', 'ok');
      setTimeout(() => {
        this.onDismiss();
      }, 750);
    }
  }

  build() {
    Column({ space: 18 }) {
      // 顶部标题与隐私提示
      Column({ space: 4 }) {
        Text(interpreterStore.hasVoiceprint ? '本人声纹与多人识别' : '5 秒录入本人声纹')
          .fontSize(19)
          .fontWeight(FontWeight.Bold)
          .fontColor($r('sys.color.font_primary'))
        Text('录入后你自己的声音仅记字幕不播报，且自动区分 2~6 位对方 · 特征仅存本机')
          .fontSize(12)
          .fontColor($r('sys.color.font_secondary'))
          .lineHeight(18)
      }
      .width('100%')
      .alignItems(HorizontalAlign.Start)

      // 居中环形进度 + 实时声波圈
      Column({ space: 12 }) {
        Stack({ alignContent: Alignment.Center }) {
          Circle()
            .width(106)
            .height(106)
            .fill($r('app.color.fluid_aura_soft'))
            .scale({
              x: interpreterStore.enrolling ? (0.95 + interpreterStore.enrollLevel * 0.30) : 0.92,
              y: interpreterStore.enrolling ? (0.95 + interpreterStore.enrollLevel * 0.30) : 0.92,
            })
            .animation({ duration: 100, curve: Curve.EaseOut })

          Progress({
            value: Math.round(interpreterStore.enrollProgress * 100),
            total: 100,
            type: ProgressType.Ring,
          })
            .width(96)
            .height(96)
            .color($r('app.color.fluid_blue'))
            .backgroundColor($r('app.color.surface_elevated'))
            .style({ strokeWidth: 5 })

          if (interpreterStore.enrolling) {
            Text(`${this.remainingSeconds()}s`)
              .fontSize(26)
              .fontWeight(FontWeight.Bold)
              .fontColor($r('app.color.fluid_blue'))
          } else {
            SymbolGlyph(interpreterStore.hasVoiceprint
              ? $r('sys.symbol.checkmark_circle_fill')
              : $r('sys.symbol.waveform'))
              .fontSize(32)
              .fontColor([interpreterStore.hasVoiceprint ? $r('sys.color.confirm') : $r('app.color.fluid_blue')])
          }
        }
        .width(120)
        .height(120)

        Text('请用平时聊天语速自然朗读：')
          .fontSize(12)
          .fontColor($r('sys.color.font_tertiary'))

        Text('“你好，我正在录入离线同传声纹，接下来请帮我过滤掉我自己的声音。”')
          .fontSize(15)
          .fontWeight(FontWeight.Medium)
          .fontColor($r('sys.color.font_primary'))
          .textAlign(TextAlign.Center)
          .lineHeight(23)
          .padding({ left: 10, right: 10 })

        if (interpreterStore.enrollError || interpreterStore.enrolling) {
          Text(interpreterStore.enrollStatus)
            .fontSize(12)
            .fontColor(interpreterStore.enrollError ? $r('sys.color.warning') : $r('app.color.fluid_blue'))
            .textAlign(TextAlign.Center)
        }
      }
      .width('100%')
      .padding({ top: 14, bottom: 14, left: 14, right: 14 })
      .borderRadius(18)
      .backgroundColor($r('app.color.surface_elevated'))

      // 已录入时原地快捷开关
      if (interpreterStore.hasVoiceprint && !interpreterStore.enrolling) {
        Column({ space: 0 }) {
          Row() {
            Text('过滤本人声音（不播报）')
              .fontSize(15)
              .fontColor($r('sys.color.font_primary'))
              .layoutWeight(1)
            Toggle({ type: ToggleType.Switch, isOn: interpreterStore.voiceprintEnabled })
              .selectedColor($r('app.color.fluid_blue'))
              .onChange((isOn: boolean) => {
                interpreterStore.setVoiceprintEnabled(isOn);
              })
          }
          .width('100%')
          .padding({ left: 14, right: 14, top: 10, bottom: 10 })

          Divider()
            .color($r('app.color.hairline_divider'))
            .margin({ left: 14, right: 14 })

          Row() {
            Text('多人自动区分（2~6 人色标）')
              .fontSize(15)
              .fontColor($r('sys.color.font_primary'))
              .layoutWeight(1)
            Toggle({ type: ToggleType.Switch, isOn: interpreterStore.multiSpeakerEnabled })
              .selectedColor($r('app.color.fluid_blue'))
              .onChange((isOn: boolean) => {
                interpreterStore.setMultiSpeakerEnabled(isOn);
              })
          }
          .width('100%')
          .padding({ left: 14, right: 14, top: 10, bottom: 10 })
        }
        .width('100%')
        .borderRadius(16)
        .backgroundColor($r('app.color.surface_card'))
      }

      // 操作按钮区
      Row({ space: 10 }) {
        Button(interpreterStore.enrolling
          ? '正在采集声纹…'
          : (interpreterStore.hasVoiceprint ? '重新录入 5 秒' : '开始录入 5 秒声纹'))
          .layoutWeight(1)
          .height(46)
          .type(ButtonType.Capsule)
          .enabled(!interpreterStore.enrolling)
          .backgroundColor($r('app.color.fluid_blue'))
          .fontColor(Color.White)
          .fontWeight(FontWeight.Medium)
          .onClick(() => {
            this.startEnroll();
          })

        if (interpreterStore.hasVoiceprint && !interpreterStore.enrolling) {
          Button('清除')
            .height(46)
            .padding({ left: 18, right: 18 })
            .type(ButtonType.Capsule)
            .backgroundColor($r('app.color.danger_soft'))
            .fontColor($r('app.color.danger_solid'))
            .onClick(() => {
              interpreterStore.deleteSelfVoiceprint();
              interpreterStore.showTransientNotice('已清除本人声纹', 'info');
            })
        }
      }
      .width('100%')
    }
    .width('100%')
    .padding({ left: 20, right: 20, top: 8, bottom: 28 })
  }
}
