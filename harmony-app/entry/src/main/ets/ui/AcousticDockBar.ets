import { interpreterStore } from '../viewmodel/InterpreterState';

@ComponentV2
export struct AcousticDockBar {
  @Param onPrepare: () => void = (): void => {};
  @Param onOpenModels: () => void = (): void => {};
  @Local busy: boolean = false;
  private readonly storeRef = interpreterStore;

  private label(): string {
    if (this.busy) return '请稍候…';
    if (this.storeRef.captureStopPending) return '重试停止';
    if (!this.storeRef.isRunning) return '开始听译';
    return this.storeRef.isPaused ? '继续听译' : '暂停听译';
  }

  private async control(stop: boolean): Promise<void> {
    if (this.busy) return;
    this.busy = true;
    this.storeRef.triggerHaptic(12);
    try {
      if (stop || this.storeRef.captureStopPending) await this.storeRef.stopInterpreting();
      else if (this.storeRef.isRunning) await this.storeRef.setPaused(!this.storeRef.isPaused);
      else if (!this.storeRef.interpretationModelsInstalled || !this.storeRef.hasMicPermission) this.onPrepare();
      else await this.storeRef.startInterpreting();
    } catch (_err) {
      this.storeRef.showTransientNotice('操作失败，请稍后重试', 'warn');
    } finally {
      this.busy = false;
    }
  }

  @Computed
  get hasPlaybackModel(): boolean {
    return this.storeRef.modelVersionTick > 0 && this.storeRef.modelManager.isKindReady('QWEN3_TTS_0_6B');
  }

  private status(): string {
    if (this.storeRef.transientNotice.length > 0) return this.storeRef.transientNotice;
    if (this.storeRef.captureStopPending) return '麦克风尚未停止，请重试';
    if (!this.storeRef.initialized) return '正在检查本地资源…';
    if (this.storeRef.isReplayingBenchmark) return '正在运行离线回放评测';
    if (this.storeRef.enrolling) return '正在录入声纹';
    if (this.storeRef.thermalTier === 'HOT') return '设备偏热，暂时仅显示字幕';
    if (this.storeRef.backpressureWarning) return '语速较快，已跳过部分积压语音';
    if (!this.storeRef.interpretationModelsInstalled) {
      return this.storeRef.isDownloadingAny ?
        `下载中 · ${this.storeRef.completedRequiredMb} / ${this.storeRef.totalRequiredMb} MB` : '离线包待下载';
    }
    if (this.storeRef.isPaused) return '已暂停';
    if (!this.hasPlaybackModel) return '仅字幕 · 播报包待导入';
    if (this.storeRef.playbackModelNoticeVisible) return '正在准备播报模型';
    if (this.storeRef.isMuted) return '仅显示字幕';
    return this.storeRef.isRunning ? '正在听译' : '离线听译已就绪';
  }

  private elapsed(): string {
    const sec: number = this.storeRef.sessionElapsedSec;
    return `${Math.floor(sec / 60).toString().padStart(2, '0')}:${(sec % 60).toString().padStart(2, '0')}`;
  }

  build() {
    Column({ space: 10 }) {
      Row({ space: 7 }) {
        if (this.storeRef.canUndoClear) {
          Text('已清空对话').fontSize(14).fontColor($r('sys.color.font_primary'))
          Button('撤销').height(36).fontSize(14).fontColor($r('app.color.fluid_blue'))
            .backgroundColor($r('app.color.playing_highlight_bg')).onClick((): void => { this.storeRef.undoClearSubtitles(); })
        } else {
          if (this.storeRef.isRunning) {
            Column().width(7).height(7).borderRadius(4)
              .backgroundColor(this.storeRef.isPaused ? $r('sys.color.font_tertiary') : $r('app.color.fluid_cyan'))
            Text(this.elapsed()).fontSize(13).fontWeight(FontWeight.Medium).fontColor($r('sys.color.font_primary'))
          }
          Text(this.status()).fontSize(13).maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis }).flexShrink(1)
            .fontColor(this.storeRef.transientNoticeKind === 'warn' && this.storeRef.transientNotice.length > 0 ?
              $r('sys.color.warning') : $r('sys.color.font_secondary'))
          if (this.storeRef.modelRepairActionVisible || (this.storeRef.initialized && !this.storeRef.isRunning &&
            (!this.storeRef.interpretationModelsInstalled || !this.hasPlaybackModel))) {
            Button('查看离线包').fontSize(13).height(36).fontColor($r('app.color.fluid_blue'))
              .backgroundColor(Color.Transparent).onClick(this.onOpenModels)
          }
        }
        if (this.storeRef.isRunning) {
          Button('结束').fontSize(13).height(36).fontColor($r('app.color.danger_solid'))
            .backgroundColor($r('app.color.danger_soft')).enabled(!this.busy).onClick((): void => { void this.control(true); })
        }
      }.constraintSize({ minHeight: 36, maxWidth: '100%' })

      Row({ space: 12 }) {
        Button() {
          SymbolGlyph($r('sys.symbol.trash')).fontSize(21).fontColor([$r('sys.color.icon_secondary')])
        }.width(50).height(50).type(ButtonType.Circle).backgroundColor($r('app.color.surface_card'))
          .accessibilityText('清空字幕').enabled(this.storeRef.subtitles.length > 0)
          .onClick((): void => { this.storeRef.clearSubtitlesWithUndo(); })

        Button() {
          Row({ space: 9 }) {
            if (this.busy || (!this.storeRef.initialized && !this.storeRef.captureStopPending)) {
              LoadingProgress().width(22).height(22).color(Color.White)
            } else if (this.storeRef.isRunning) {
              SymbolGlyph(this.storeRef.isPaused ? $r('sys.symbol.play_fill') : $r('sys.symbol.pause_fill')).fontSize(19).fontColor([Color.White])
            } else if (!this.storeRef.captureStopPending) {
              SymbolGlyph($r('sys.symbol.mic_fill')).fontSize(21).fontColor([Color.White])
            }
            Text(this.label()).fontSize(17).fontWeight(FontWeight.Bold).fontColor(Color.White).maxLines(1).flexShrink(1)
          }
        }.id('btn_interpret').height(56).layoutWeight(1).type(ButtonType.Capsule)
          .backgroundColor(this.storeRef.captureStopPending ? $r('app.color.danger_solid') : $r('app.color.action_fill'))
          .shadow({ radius: 16, color: $r('app.color.fluid_aura_soft'), offsetY: 6 })
          .enabled(this.storeRef.captureStopPending || (this.storeRef.initialized && !this.busy &&
            !this.storeRef.enrolling && !this.storeRef.isReplayingBenchmark))
          .onClick((): void => { void this.control(false); })

        Button() {
          SymbolGlyph(!this.hasPlaybackModel || this.storeRef.isMuted ? $r('sys.symbol.speaker_slash') : $r('sys.symbol.speaker_wave_2'))
            .fontSize(22).fontColor([!this.hasPlaybackModel || this.storeRef.isMuted ? $r('sys.color.icon_secondary') : $r('app.color.fluid_blue')])
        }.width(50).height(50).type(ButtonType.Circle).backgroundColor($r('app.color.surface_card'))
          .accessibilityText(!this.hasPlaybackModel ? '查看播报包' : (this.storeRef.isMuted ? '开启语音播报' : '切换为仅字幕'))
          .onClick((): void => {
            if (!this.hasPlaybackModel) {
              this.onOpenModels();
              return;
            }
            this.storeRef.triggerHaptic(10);
            this.storeRef.toggleMute();
          })
      }.width('100%')
    }.width('100%').constraintSize({ maxWidth: 520 }).padding({ left: 18, right: 18, bottom: 18, top: 4 })
  }
}
