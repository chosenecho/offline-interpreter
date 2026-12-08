import { interpreterStore } from '../viewmodel/InterpreterState';

/**
 * 我的声音与多人区分半窗（VoiceprintEnrollSheet）：
 * - 标题由原生 bindSheet title 承载，彻底避免关闭钮遮挡；
 * - 全部文案平实自解释：录 7 秒中英声音 → 自己说话不重复翻译播报；多人区分开关独立可用。
 */
@ComponentV2
export struct VoiceprintEnrollSheet {
  private readonly storeRef = interpreterStore;

  private remainingSec(): number {
    return Math.max(1, Math.ceil((1 - this.storeRef.enrollProgress) * 7));
  }

  private isFirstHalfActive(): boolean {
    return this.storeRef.enrolling && this.storeRef.enrollProgress < 0.5;
  }

  private isSecondHalfActive(): boolean {
    return this.storeRef.enrolling && this.storeRef.enrollProgress >= 0.5;
  }

  private async handleStartEnroll(): Promise<void> {
    const ok: boolean = await this.storeRef.enrollSelfVoiceprint();
    if (ok) {
      this.storeRef.showTransientNotice('已记住你的声音，之后说话不重复翻译', 'ok', 2200);
    }
  }

  @Builder
  private buildPromptSegment(badge: string, sentence: string, active: boolean): void {
    Column({ space: 4 }) {
      Row({ space: 6 }) {
        Column()
          .width(6)
          .height(6)
          .borderRadius(3)
          .backgroundColor(active ? $r('app.color.fluid_blue') : $r('sys.color.font_tertiary'))
        Text(badge)
          .fontSize(12)
          .fontWeight(FontWeight.Medium)
          .fontColor(active ? $r('app.color.fluid_blue') : $r('sys.color.font_secondary'))
      }
      Text(sentence)
        .fontSize(14)
        .fontWeight(active ? FontWeight.Medium : FontWeight.Regular)
        .fontColor(active ? $r('sys.color.font_primary') : $r('sys.color.font_secondary'))
        .lineHeight(20)
        .width('100%')
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
    .padding({ left: 12, right: 12, top: 10, bottom: 10 })
    .borderRadius(14)
    .backgroundColor(active ? $r('app.color.playing_highlight_bg') : $r('app.color.surface_elevated'))
    .border({
      width: active ? 1.2 : 0.5,
      color: active ? $r('app.color.fluid_blue') : $r('app.color.hairline_divider'),
    })
    .animation({ duration: 220, curve: Curve.EaseOut })
  }

  build() {
    Scroll() {
      Column({ space: 16 }) {
        Text('录 7 秒你的声音，之后你说话时不会重复翻译和播报')
          .fontSize(13)
          .fontColor($r('sys.color.font_secondary'))
          .width('100%')

        // 108vp 居中录入进度环
        Stack({ alignContent: Alignment.Center }) {
          Column()
            .width(114)
            .height(114)
            .borderRadius(57)
            .backgroundColor($r('app.color.fluid_aura_soft'))
            .opacity(this.storeRef.enrolling ? (0.35 + this.storeRef.enrollLevel * 0.5) : 0.18)
            .scale({
              x: this.storeRef.enrolling ? (0.96 + this.storeRef.enrollLevel * 0.24) : 1.0,
              y: this.storeRef.enrolling ? (0.96 + this.storeRef.enrollLevel * 0.24) : 1.0,
            })
            .animation({ duration: 120, curve: Curve.EaseOut })

          Progress({
            value: Math.round(this.storeRef.enrollProgress * 100),
            total: 100,
            type: ProgressType.Ring,
          })
            .width(102)
            .height(102)
            .color($r('app.color.fluid_blue'))
            .backgroundColor($r('app.color.surface_elevated'))
            .style({ strokeWidth: 5, shadow: false })

          Column({ space: 2 }) {
            if (this.storeRef.enrolling) {
              Text(`${this.remainingSec()}s`)
                .fontSize(26)
                .fontWeight(FontWeight.Bold)
                .fontColor($r('app.color.fluid_blue'))
              Text(this.isSecondHalfActive() ? '请读英文' : '请读中文')
                .fontSize(11)
                .fontColor($r('sys.color.font_secondary'))
            } else {
              SymbolGlyph(this.storeRef.hasVoiceprint
                ? $r('sys.symbol.checkmark_circle_fill')
                : $r('sys.symbol.waveform'))
                .fontSize(30)
                .fontColor([
                  this.storeRef.hasVoiceprint
                    ? $r('sys.color.confirm')
                    : $r('app.color.fluid_blue'),
                ])
              Text(this.storeRef.hasVoiceprint ? '已记住' : '未录制')
                .fontSize(11)
                .fontColor($r('sys.color.font_secondary'))
            }
          }
          .alignItems(HorizontalAlign.Center)
        }
        .width('100%')
        .height(120)

        // 中英两段动态朗读提示
        Column({ space: 8 }) {
          this.buildPromptSegment(
            '先读中文（前 3.5 秒）',
            '“今天我们来同步一下项目进度和下周计划。”',
            this.isFirstHalfActive()
          )
          this.buildPromptSegment(
            '再读英文（后 3.5 秒）',
            '“Let’s align on the key milestones for next week.”',
            this.isSecondHalfActive()
          )
        }
        .width('100%')

        if (this.storeRef.enrollError || this.storeRef.enrolling) {
          Text(this.storeRef.enrollStatus)
            .fontSize(12)
            .fontColor(this.storeRef.enrollError ? $r('sys.color.warning') : $r('sys.color.font_secondary'))
            .textAlign(TextAlign.Center)
            .width('100%')
        }

        // 录制 / 清除按钮
        Row({ space: 10 }) {
          Button(this.storeRef.enrolling
            ? `正在录制 ${this.remainingSec()}s…`
            : (this.storeRef.hasVoiceprint ? '重新录制 7 秒' : '开始录制 7 秒声音'))
            .layoutWeight(1)
            .height(44)
            .type(ButtonType.Capsule)
            .fontSize(15)
            .fontWeight(FontWeight.Medium)
            .fontColor(Color.White)
            .backgroundColor($r('app.color.fluid_blue'))
            .enabled(!this.storeRef.enrolling)
            .onClick(() => {
              this.handleStartEnroll();
            })

          if (this.storeRef.hasVoiceprint && !this.storeRef.enrolling) {
            Button('删除')
              .height(44)
              .padding({ left: 18, right: 18 })
              .type(ButtonType.Capsule)
              .fontSize(14)
              .fontColor($r('app.color.danger_solid'))
              .backgroundColor($r('app.color.danger_soft'))
              .onClick(() => {
                this.storeRef.deleteSelfVoiceprint();
                this.storeRef.showTransientNotice('已删除你的声音记录', 'info', 1600);
              })
          }
        }
        .width('100%')

        // 独立功能开关
        Column({ space: 12 }) {
          if (this.storeRef.hasVoiceprint) {
            Row({ space: 12 }) {
              Column({ space: 2 }) {
                Text('跳过我自己的话')
                  .fontSize(14)
                  .fontWeight(FontWeight.Medium)
                  .fontColor($r('sys.color.font_primary'))
                Text('自己说话仅留作文字记录，不翻译也不播报')
                  .fontSize(12)
                  .fontColor($r('sys.color.font_secondary'))
              }
              .layoutWeight(1)
              .alignItems(HorizontalAlign.Start)

              Toggle({ type: ToggleType.Switch, isOn: this.storeRef.voiceprintEnabled })
                .selectedColor($r('app.color.fluid_blue'))
                .onChange((isOn: boolean) => {
                  this.storeRef.setVoiceprintEnabled(isOn);
                })
            }
            .width('100%')

            Divider()
              .color($r('app.color.hairline_divider'))
              .strokeWidth(0.5)
          }

          Row({ space: 12 }) {
            Column({ space: 2 }) {
              Text('区分多位说话人')
                .fontSize(14)
                .fontWeight(FontWeight.Medium)
                .fontColor($r('sys.color.font_primary'))
              Text('多人讨论时用不同颜色标出每位发言人')
                .fontSize(12)
                .fontColor($r('sys.color.font_secondary'))
            }
            .layoutWeight(1)
            .alignItems(HorizontalAlign.Start)

            Toggle({ type: ToggleType.Switch, isOn: this.storeRef.multiSpeakerEnabled })
              .selectedColor($r('app.color.fluid_blue'))
              .onChange((isOn: boolean) => {
                this.storeRef.setMultiSpeakerEnabled(isOn);
              })
          }
          .width('100%')
        }
        .width('100%')
        .padding(14)
        .borderRadius(18)
        .backgroundColor($r('app.color.surface_elevated'))
      }
      .width('100%')
      .padding({ left: 20, right: 20, top: 4, bottom: 28 })
    }
    .width('100%')
    .align(Alignment.TopStart)
    .scrollBar(BarState.Off)
  }
}
