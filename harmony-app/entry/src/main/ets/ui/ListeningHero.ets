import { interpreterStore } from '../viewmodel/InterpreterState';

const WAVE: number[] = [5, 10, 18, 11, 24, 39, 55, 36, 19, 42, 76, 94, 64, 36, 15, 26, 51, 72, 48, 29, 14, 23, 34, 18, 11, 6];

@ComponentV2
export struct ListeningHero {
  @Param onPreview: () => void = (): void => {};
  @Param onVoice: () => void = (): void => {};
  private readonly storeRef = interpreterStore;

  private amplitude(): number {
    if (!this.storeRef.isRunning) return 0.8;
    if (this.storeRef.isPaused) return 0.16;
    return 0.22 + Math.min(1, this.storeRef.liveAudioLevel);
  }

  build() {
    Scroll() {
      Column({ space: 12 }) {
        Stack() {
          Column().width(244).height(144).borderRadius(72).radialGradient({
            center: ['50%', '50%'], radius: 120,
            colors: [[$r('app.color.fluid_aura_soft'), 0], [Color.Transparent, 1]],
          })
          Row({ space: 4 }) {
            ForEach(WAVE, (h: number, i: number) => {
              Column().width(5).height(Math.max(5, h * this.amplitude())).borderRadius(3)
                .backgroundColor(i < 14 ? $r('app.color.fluid_blue') : $r('app.color.fluid_cyan'))
                .opacity(0.35 + Math.min(0.65, h / 95)).animation({ duration: 110, curve: Curve.EaseOut })
            }, (_h: number, i: number): string => i.toString())
          }
        }.height(144).accessibilityLevel('no')
        Text(this.storeRef.isRunning ? (this.storeRef.isPaused ? '听译已暂停' : '正在聆听…') : '离线同传')
          .fontSize(28).fontWeight(FontWeight.Bold).fontColor($r('sys.color.font_primary'))
        Text(this.storeRef.isRunning ? (this.storeRef.isPaused ? '轻点「继续听译」恢复收音' : '听到说话声后，字幕会出现在这里') :
          '语音在本机处理，双语字幕实时呈现')
          .fontSize(14).lineHeight(22).fontColor($r('sys.color.font_secondary')).textAlign(TextAlign.Center)
        if (!this.storeRef.isRunning) {
          Button() {
            Row({ space: 7 }) {
              SymbolGlyph($r('sys.symbol.play_fill')).fontSize(13).fontColor([$r('app.color.fluid_blue')])
              Text('体验示例对话').fontSize(14).fontWeight(FontWeight.Medium).fontColor($r('app.color.fluid_blue'))
            }.padding({ left: 18, right: 18 })
          }.height(44).type(ButtonType.Capsule).backgroundColor($r('app.color.playing_highlight_bg'))
            .margin({ top: 12 }).enabled(!this.storeRef.enrolling && !this.storeRef.isReplayingBenchmark &&
              !this.storeRef.captureStopPending).onClick(this.onPreview)
          if (!this.storeRef.hasVoiceprint && this.storeRef.interpretationModelsInstalled) {
            Button('录入我的声音').fontSize(13).height(40).fontColor($r('sys.color.font_secondary'))
              .backgroundColor(Color.Transparent).onClick(this.onVoice)
          }
        }
      }.width('100%').padding({ left: 20, right: 20, bottom: 32 })
    }.width('100%').height('100%').scrollBar(BarState.Off)
  }
}
