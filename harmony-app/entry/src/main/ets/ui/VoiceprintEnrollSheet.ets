import { showInterpreterToast } from './UiFeedback';
import { interpreterStore } from '../viewmodel/InterpreterState';

@ComponentV2
export struct VoiceprintEnrollSheet {
  private readonly storeRef = interpreterStore;

  private remainingSec(): number { return Math.max(1, Math.ceil((1 - this.storeRef.enrollProgress) * 7)); }
  private isFirstHalf(): boolean { return this.storeRef.enrolling && this.storeRef.enrollProgress < 0.5; }
  private isSecondHalf(): boolean { return this.storeRef.enrolling && this.storeRef.enrollProgress >= 0.5; }

  private requestEnrollment(): void {
    if (!this.storeRef.modelManager.isKindReady('CAMPP_SPEAKER')) {
      showInterpreterToast(this.getUIContext(), '请先在离线语音包中安装声音识别组件');
      return;
    }
    if (!this.storeRef.isRunning) {
      void this.handleStartEnroll();
      return;
    }
    this.getUIContext().showAlertDialog({
      title: '结束听译并录入声纹？', message: '当前会话将保存，录入结束后可手动继续听译。',
      primaryButton: { value: '取消', action: (): void => {} },
      secondaryButton: { value: '结束并录入', action: (): void => { void this.handleStartEnroll(); } },
    });
  }

  private async handleStartEnroll(): Promise<void> {
    if (await this.storeRef.enrollSelfVoiceprint()) this.storeRef.showTransientNotice('已记住你的声音，之后说话不重复翻译', 'ok', 2200);
  }

  @Builder
  private buildPromptSegment(badge: string, sentence: string, active: boolean): void {
    Column({ space: 4 }) {
      Row({ space: 6 }) {
        Column().width(6).height(6).borderRadius(3).backgroundColor(active ? $r('app.color.accent') : $r('sys.color.font_tertiary'))
        Text(badge).fontFamily('HarmonyOS Sans,HarmonyOS Sans SC').fontSize(13).fontWeight(FontWeight.Medium).fontColor(active ? $r('app.color.accent') : $r('sys.color.font_secondary'))
      }
      Text(sentence).fontFamily('HarmonyOS Sans,HarmonyOS Sans SC').fontSize(14).fontWeight(active ? FontWeight.Medium : FontWeight.Regular)
        .fontColor(active ? $r('sys.color.font_primary') : $r('sys.color.font_secondary')).lineHeight(20).width('100%')
    }.width('100%').alignItems(HorizontalAlign.Start).padding({ left: 12, right: 12, top: 10, bottom: 10 }).borderRadius(14)
      .backgroundColor(active ? $r('app.color.playing_highlight_bg') : $r('app.color.surface_elevated'))
      .border({ width: active ? 1.2 : 0.5, color: active ? $r('app.color.accent') : $r('app.color.hairline_divider') })
      .animation({ duration: 220, curve: Curve.EaseOut })
  }

  @Builder
  private buildSwitchRow(title: string, desc: string, isOn: boolean, onChange: (v: boolean) => void): void {
    Row({ space: 12 }) {
      Column({ space: 2 }) {
        Text(title).fontFamily('HarmonyOS Sans,HarmonyOS Sans SC').fontSize(14).fontWeight(FontWeight.Medium).fontColor($r('sys.color.font_primary'))
        Text(desc).fontFamily('HarmonyOS Sans,HarmonyOS Sans SC').fontSize(13).fontColor($r('sys.color.font_secondary'))
      }.layoutWeight(1).alignItems(HorizontalAlign.Start)
      Toggle({ type: ToggleType.Switch, isOn: isOn }).selectedColor($r('app.color.accent')).onChange(onChange)
    }.width('100%')
  }

  build() {
    Scroll() {
      Column({ space: 16 }) {
        Text('录 7 秒你的声音，之后你说话时不会重复翻译和播报').fontFamily('HarmonyOS Sans,HarmonyOS Sans SC').fontSize(13).fontColor($r('sys.color.font_secondary')).width('100%')

        Stack({ alignContent: Alignment.Center }) {
          Column().width(114).height(114).borderRadius(57).backgroundColor($r('app.color.signal_glow'))
            .opacity(this.storeRef.enrolling ? (0.35 + this.storeRef.enrollLevel * 0.5) : 0.18)
            .scale({
              x: this.storeRef.enrolling ? (0.96 + this.storeRef.enrollLevel * 0.24) : 1.0,
              y: this.storeRef.enrolling ? (0.96 + this.storeRef.enrollLevel * 0.24) : 1.0,
            }).animation({ duration: 120, curve: Curve.EaseOut })

          Progress({ value: Math.round(this.storeRef.enrollProgress * 100), total: 100, type: ProgressType.Ring })
            .width(102).height(102).color($r('app.color.accent')).backgroundColor($r('app.color.surface_elevated')).style({ strokeWidth: 5, shadow: false })

          Column({ space: 2 }) {
            if (this.storeRef.enrolling) {
              Text(`${this.remainingSec()}s`).fontFamily('HarmonyOS Sans,HarmonyOS Sans SC').fontSize(26).fontWeight(FontWeight.Bold).fontColor($r('app.color.accent'))
              Text(this.isSecondHalf() ? '请读英文' : '请读中文').fontFamily('HarmonyOS Sans,HarmonyOS Sans SC').fontSize(11).fontColor($r('sys.color.font_secondary'))
            } else {
              SymbolGlyph(this.storeRef.hasVoiceprint ? $r('sys.symbol.checkmark_circle_fill') : $r('sys.symbol.waveform'))
                .fontSize(30).fontColor([this.storeRef.hasVoiceprint ? $r('sys.color.confirm') : $r('app.color.accent')])
              Text(this.storeRef.voiceprintDeletePending ? '待删除' : this.storeRef.hasVoiceprint ? '已记住' : '未录制').fontFamily('HarmonyOS Sans,HarmonyOS Sans SC').fontSize(11).fontColor($r('sys.color.font_secondary'))
            }
          }.alignItems(HorizontalAlign.Center)
        }.width('100%').height(120)

        Column({ space: 8 }) {
          this.buildPromptSegment('先读中文（前 3.5 秒）', '“今天我们来同步一下项目进度和下周计划。”', this.isFirstHalf())
          this.buildPromptSegment('再读英文（后 3.5 秒）', '“Let’s align on the key milestones for next week.”', this.isSecondHalf())
        }.width('100%')

        if (this.storeRef.enrollError || this.storeRef.enrolling) {
          Text(this.storeRef.enrollStatus).fontFamily('HarmonyOS Sans,HarmonyOS Sans SC').fontSize(13)
            .fontColor(this.storeRef.enrollError ? $r('sys.color.warning') : $r('sys.color.font_secondary'))
            .textAlign(TextAlign.Center).width('100%')
        }

        Row({ space: 10 }) {
          Button(this.storeRef.enrolling ? `正在录制 ${this.remainingSec()}s…` : (this.storeRef.hasVoiceprint ? '重新录制 7 秒' : '开始录制 7 秒声音'))
            .layoutWeight(1).height(44).type(ButtonType.Capsule).fontFamily('HarmonyOS Sans,HarmonyOS Sans SC').fontSize(15).fontWeight(FontWeight.Medium).fontColor($r('app.color.canvas_bg'))
            .backgroundColor($r('app.color.action_fill')).enabled(!this.storeRef.voiceprintDeletePending && !this.storeRef.enrolling && !this.storeRef.isReplayingBenchmark && !this.storeRef.captureStopPending)
            .onClick((): void => { this.requestEnrollment(); })

          if ((this.storeRef.hasVoiceprint || this.storeRef.voiceprintDeletePending) && !this.storeRef.enrolling) {
            Button(this.storeRef.voiceprintDeletePending ? '重试删除' : '删除').height(44).padding({ left: 18, right: 18 }).type(ButtonType.Capsule).fontFamily('HarmonyOS Sans,HarmonyOS Sans SC').fontSize(14)
              .fontColor($r('app.color.danger_solid')).backgroundColor($r('app.color.danger_soft'))
              .onClick((): void => { this.getUIContext().showAlertDialog({
                  title: '删除我的声纹？', message: '删除后将不再过滤你的声音。再次使用需要重新录入，已有对话不会删除。',
                  primaryButton: { value: '取消', action: (): void => {} },
                  secondaryButton: { value: '删除', fontColor: $r('sys.color.warning'), action: (): void => {
                    if (this.storeRef.deleteSelfVoiceprint()) showInterpreterToast(this.getUIContext(), this.storeRef.enrollStatus);
                  } },
                }); })
          }
        }.width('100%')

        Column({ space: 12 }) {
          if (this.storeRef.hasVoiceprint) {
            this.buildSwitchRow('跳过我自己的话', '自己说话仅留作文字记录，不翻译也不播报', this.storeRef.voiceprintEnabled, (v: boolean): void => { this.storeRef.setVoiceprintEnabled(v); })
            Divider().color($r('app.color.hairline_divider')).strokeWidth(0.5)
          }
          this.buildSwitchRow('区分多位说话人', '多人讨论时用不同颜色标出每位发言人', this.storeRef.multiSpeakerEnabled, (v: boolean): void => { this.storeRef.setMultiSpeakerEnabled(v); })
        }.width('100%').padding(14).borderRadius(18).backgroundColor($r('app.color.surface_elevated'))
      }.width('100%').padding({ left: 20, right: 20, top: 4, bottom: 28 })
    }.width('100%').align(Alignment.TopStart).scrollBar(BarState.Off)
  }
}
