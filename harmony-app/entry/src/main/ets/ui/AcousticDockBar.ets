import { accessibility } from '@kit.AccessibilityKit';
import { PauseConfirmation } from '../model/PauseConfirmation';
import { SessionAction, showPauseChoices, showResumeControl } from '../model/SessionControl';
import { interpreterStore } from '../viewmodel/InterpreterState';

@ComponentV2
export struct CaptionControls {
  @Param preview: boolean = false;
  @Param elapsed: number = 0;
  @Param statusText: string = '';
  @Param output: string = '';
  @Param label: string = '';
  @Param icon: Resource = $r('sys.symbol.play_fill');
  @Param action: SessionAction = SessionAction.Idle;
  @Computed
  get busy(): boolean { return this.action !== SessionAction.Idle; }
  @Computed
  get changingPause(): boolean { return this.action === SessionAction.Pause || this.action === SessionAction.Resume; }
  @Param pausable: boolean = false;
  @Param gate: PauseConfirmation = new PauseConfirmation();
  @Param onPause: () => void = (): void => {};
  @Param onControl: () => void = (): void => {};

  aboutToDisappear(): void { this.gate.cancel(); }

  @Monitor('pausable', 'busy')
  resetConfirmation(): void { this.gate.cancel(); }

  private press(): void {
    if (this.busy || this.gate.pending) return;
    if (!this.pausable) { this.onControl(); return; }
    this.gate.begin(accessibility.isScreenReaderOpenSync());
  }

  private time(): string {
    return Math.floor(this.elapsed / 60).toString().padStart(2, '0') + ':' + (this.elapsed % 60).toString().padStart(2, '0');
  }

  @Builder
  private choice(yes: boolean): void {
    Button(yes ? '确认暂停' : (this.preview ? '继续播放' : '继续听译')).id((this.preview ? 'preview_' : 'session_') + (yes ? 'yes' : 'no'))
      .type(ButtonType.Capsule).height(56).layoutWeight(1).padding({ left: 6, right: 6 }).fontSize(17).maxFontScale(1.6).fontWeight(FontWeight.Medium)
      .fontColor(yes ? $r('app.color.canvas_bg') : $r('app.color.action_fill'))
      .backgroundColor(yes ? $r('app.color.action_fill') : $r('app.color.surface_elevated'))
      .accessibilityText((yes ? '确认暂停' : '继续') + (this.preview ? '播放' : '听译'))
      .stateEffect(false)
      .onClick((): void => {
        if (this.busy) return;
        if (!yes) { this.gate.cancel(); return; }
        if (this.pausable && this.gate.accept()) this.onPause();
      })
  }

  build() {
    Column() {
      Divider().color($r('app.color.hairline_divider')).strokeWidth(0.6)
      Row({ space: 8 }) {
        SymbolGlyph($r('sys.symbol.waveform')).fontSize(17).fontColor([$r('app.color.signal')])
        if (showPauseChoices(this.pausable, this.gate.pending, this.action)) {
          Text(this.preview ? '暂停播放？' : '暂停听译？').fontSize(16).fontWeight(FontWeight.Medium)
            .fontColor($r('app.color.action_fill')).layoutWeight(1)
        } else {
          Text(this.time()).fontSize(15).fontWeight(FontWeight.Medium).fontColor($r('app.color.action_fill'))
            .fontFeature('tnum')
          Text(this.statusText).fontSize(13).fontColor($r('app.color.ink_muted')).layoutWeight(1)
          if (this.output.length > 0) {
            Text(this.output).fontSize(13).constraintSize({ maxWidth: '38%' }).fontColor($r('app.color.ink_muted'))
          }
        }
      }.width('100%').constraintSize({ minHeight: 48 }).padding({ left: 4, right: 4, top: 6, bottom: 6 })
      Row({ space: 12 }) {
        if (showPauseChoices(this.pausable, this.gate.pending, this.action)) {
          this.choice(false)
          this.choice(true)
        } else {
          Button() {
            Row({ space: 8 }) {
              if (this.busy && !this.changingPause) {
                LoadingProgress().width(21).height(21).color($r('app.color.canvas_bg'))
              } else {
                SymbolGlyph(this.icon).width(21).height(21).fontSize(18).fontColor([$r('app.color.canvas_bg')])
              }
              Text(this.label).fontSize(17).fontWeight(FontWeight.Medium).fontColor($r('app.color.canvas_bg'))
            }
          }.id(this.preview ? 'preview_control' : 'session_control').height(56).layoutWeight(1).type(ButtonType.Capsule)
            .backgroundColor($r('app.color.action_fill')).enabled(!this.busy || this.changingPause)
            .onClick((): void => { this.press(); })
        }
      }.width('100%').height(56)
    }.width('100%').constraintSize({ maxWidth: 600 }).padding({ left: 20, right: 20, bottom: 18 })
  }
}

@ComponentV2
export struct AcousticDockBar {
  @Param reviewing: boolean = false;
  @Param action: SessionAction = SessionAction.Idle;
  @Computed
  get busy(): boolean { return this.action !== SessionAction.Idle; }
  @Param onControl: () => void = (): void => {};
  @Param onOpenModels: () => void = (): void => {};
  @Param gate: PauseConfirmation = new PauseConfirmation();
  @Param onPause: () => void = (): void => {};
  private readonly storeRef = interpreterStore;

  @Param progress: string = '';

  private status(): string {
    if (this.storeRef.captureStopPending) return '麦克风尚未停止';
    if (this.storeRef.thermalTier === 'HOT') return '设备偏热，仅显示字幕';
    if (this.storeRef.backpressureWarning) return '语速较快，已跳过积压语音';
    if (this.progress.length > 0) return this.progress;
    if (this.storeRef.isPaused) return '已暂停';
    if (this.storeRef.playbackModelNoticeVisible) return '播报模型正在准备';
    if (!this.storeRef.isRunning) return '历史对话';
    return '正在听译';
  }

  private label(): string {
    if (this.storeRef.captureStopPending) return '重试停止';
    if (!this.storeRef.isRunning) return '接着听译';
    return showResumeControl(this.storeRef.isPaused, this.action) ? '继续听译' : '暂停听译';
  }

  build() {
    Column() {
      if (this.storeRef.transientNotice.length > 0 || this.storeRef.modelRepairActionVisible) {
        Row() {
          Text(this.storeRef.transientNotice).fontSize(13).fontColor($r('app.color.ink_muted')).flexShrink(1).maxLines(3)
          if (this.storeRef.modelRepairActionVisible) {
            Button('检查模型').fontSize(13).backgroundColor(Color.Transparent)
              .fontColor($r('app.color.accent')).onClick(this.onOpenModels)
          }
        }.padding({ left: 22, right: 22, bottom: 8 })
      }
      if (this.reviewing || this.storeRef.isRunning || this.storeRef.captureStopPending) {
        CaptionControls({
          elapsed: this.storeRef.sessionElapsedSec, statusText: this.status(), action: this.action, label: this.label(),
          icon: this.storeRef.isRunning && !showResumeControl(this.storeRef.isPaused, this.action) ?
            $r('sys.symbol.pause_fill') : $r('sys.symbol.play_fill'),
          gate: this.gate, onControl: this.onControl, onPause: this.onPause,
          pausable: this.storeRef.isRunning && !this.storeRef.isPaused && !this.storeRef.captureStopPending,
          output: this.storeRef.isRunning && this.storeRef.thermalTier !== 'HOT' &&
            !this.storeRef.playbackModelNoticeVisible && !this.storeRef.captureStopPending ?
            (!this.storeRef.targetLang.supportsTts ? '仅字幕' : (this.storeRef.isMuted ? '自动播报已关' : '自动播报已开')) : '',
        })
      } else {
        Button() {
          Column({ space: 11 }) {
            Stack() {
              Column().width(80).height(80).borderRadius(40)
                .backgroundColor($r('app.color.signal'))
              if (this.busy || !this.storeRef.initialized) {
                LoadingProgress().width(30).height(30).color(Color.White)
              } else {
                SymbolGlyph($r('sys.symbol.mic_fill')).fontSize(32).fontColor([Color.White])
              }
            }.width(94).height(94).borderRadius(47).backgroundColor($r('app.color.signal_glow'))
            Text(this.storeRef.initialized && (!this.storeRef.hasMicPermission || !this.storeRef.interpretationModelsInstalled) ? '准备听译' : '开始听译').fontSize(15).fontWeight(FontWeight.Medium).fontColor($r('app.color.action_fill'))
          }.padding(8)
        }.id('btn_interpret').type(ButtonType.Normal).stateEffect(false).backgroundColor(Color.Transparent)
          .enabled(this.storeRef.initialized && !this.busy && !this.storeRef.isReplayingBenchmark && !this.storeRef.enrolling)
          .accessibilityText(this.storeRef.initialized && (!this.storeRef.hasMicPermission || !this.storeRef.interpretationModelsInstalled) ? '准备听译' : '开始听译').onClick(this.onControl).margin({ bottom: 18 })
      }
    }.width('100%')
  }
}
