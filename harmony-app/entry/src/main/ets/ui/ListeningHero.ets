import { interpreterStore } from '../viewmodel/InterpreterState';

// Draw the recorder trace once at the native canvas size. Only its amplitude
// changes during capture, so audio updates don't redraw the dot matrix.
@ComponentV2
export struct ListeningHero {
  @Param onPreview: () => void = (): void => {};
  private readonly storeRef = interpreterStore;
  private readonly grid: CanvasRenderingContext2D = new CanvasRenderingContext2D(new RenderingContextSettings(true));
  private readonly bars: CanvasRenderingContext2D = new CanvasRenderingContext2D(new RenderingContextSettings(true));

  private drawGrid(): void {
    const ctx = this.grid;
    const pitch: number = ctx.width / 56;
    ctx.clearRect(0, 0, ctx.width, ctx.height);
    const cx: number = ctx.width / 2;
    const cy: number = ctx.height / 2;
    const glow = ctx.createRadialGradient(cx, cy, 0, cx, cy, cy);
    glow.addColorStop(0, 'rgba(255, 103, 43, 0.11)');
    glow.addColorStop(0.65, 'rgba(255, 95, 34, 0.045)');
    glow.addColorStop(1, 'rgba(255, 115, 50, 0)');
    ctx.fillStyle = glow;
    ctx.fillRect(0, 0, ctx.width, ctx.height);
    ctx.fillStyle = '#B89987';
    for (let x: number = -27; x <= 27; ++x) {
      for (let y: number = -13; y <= 13; ++y) {
        ctx.globalAlpha = 0.22 * Math.max(0, 1 - Math.pow(x / 28, 4) - Math.pow(y / 14, 2));
        ctx.beginPath();
        ctx.arc(ctx.width / 2 + x * pitch, ctx.height / 2 + y * pitch, pitch * 0.12, 0, Math.PI * 2);
        ctx.fill();
      }
    }
    ctx.globalAlpha = 1;
  }

  private peak(distance: number, spread: number): number {
    return Math.exp(-Math.pow(distance / spread, 2));
  }

  private drawWave(): void {
    const ctx = this.bars;
    const pitch: number = ctx.width / 56;
    ctx.clearRect(0, 0, ctx.width, ctx.height);
    const ink = ctx.createLinearGradient(0, 0, ctx.width, 0);
    ink.addColorStop(0, '#FFAD68');
    ink.addColorStop(0.35, '#FF582B');
    ink.addColorStop(0.67, '#F33B25');
    ink.addColorStop(1, '#FF9667');
    ctx.strokeStyle = ink;
    ctx.lineWidth = pitch * 0.57;
    ctx.lineCap = 'round';
    for (let i: number = -27; i <= 27; ++i) {
      const x: number = ctx.width / 2 + i * pitch;
      const envelope: number = 0.96 * this.peak(i + 4, 4.7) + 0.43 * this.peak(i + 13, 3.2) +
        0.8 * this.peak(i - 5, 3.7) + 0.33 * this.peak(i - 13, 4) + 0.11 * this.peak(i - 20, 2.4);
      const dy: number = Math.max(0.1, envelope * (0.74 + 0.26 * Math.cos(i * 1.46)) * ctx.height * 0.46);
      ctx.globalAlpha = Math.max(0.18, Math.min(1, 1.58 - Math.abs(i) / 19));
      ctx.beginPath();
      ctx.moveTo(x, ctx.height / 2 - dy);
      ctx.lineTo(x, ctx.height / 2 + dy);
      ctx.stroke();
    }
    ctx.globalAlpha = 1;
  }

  private amplitude(): number {
    if (!this.storeRef.isRunning) return 1;
    if (this.storeRef.isPaused) return 0.08;
    return 0.23 + Math.min(1, this.storeRef.liveAudioLevel) * 0.9;
  }

  build() {
    Scroll() {
      Column() {
        Stack() {
          Canvas(this.grid).width('100%').height('100%').onReady((): void => { this.drawGrid(); })
          Canvas(this.bars).width('100%').height('100%').onReady((): void => { this.drawWave(); })
            .scale({ y: this.amplitude() }).animation({ duration: 140, curve: Curve.EaseOut })
        }.width('100%').aspectRatio(2.32).accessibilityLevel('no')
        Text(this.storeRef.isRunning ? (this.storeRef.isPaused ? '听译已暂停' : '正在聆听') : '离线同传')
          .fontFamily('HarmonyOS Sans,HarmonyOS Sans SC').textAlign(TextAlign.Center).fontSize(30).fontWeight(FontWeight.Medium).letterSpacing(0.5).fontColor($r('app.color.action_fill')).margin({ top: 20 })
        Text(this.storeRef.isRunning ? (this.storeRef.isPaused ? '继续听译后恢复收音' : '识别到语音后，这里会出现字幕') :
          (this.storeRef.isMuted ? '自动播报已关闭，可点译文重播' : '语音仅在本机处理'))
          .fontFamily('HarmonyOS Sans,HarmonyOS Sans SC').fontSize(15).fontColor($r('app.color.ink_muted')).margin({ top: 10 }).textAlign(TextAlign.Center)
        if (!this.storeRef.isRunning) {
          Button() {
            Row({ space: 8 }) {
              SymbolGlyph($r('sys.symbol.play_fill')).fontColor([$r('app.color.signal')]).fontSize(13)
              Text('体验示例对话').fontColor($r('app.color.action_fill')).fontFamily('HarmonyOS Sans,HarmonyOS Sans SC').fontSize(15).fontWeight(FontWeight.Medium)
            }.padding({ left: 20, right: 20 })
          }.id('btn_preview').type(ButtonType.Capsule).height(46).margin({ top: 24 })
            .backgroundColor($r('app.color.surface_elevated')).onClick(this.onPreview)
            .enabled(!this.storeRef.enrolling && !this.storeRef.isReplayingBenchmark && !this.storeRef.captureStopPending)
        }
      }.width('100%').constraintSize({ maxWidth: 440 }).padding({ left: 16, right: 16, bottom: 12 })
    }.width('100%').height('100%').align(Alignment.Center).scrollBar(BarState.Off)
  }
}
