import { UiTokens } from './theme/UiTokens';
import { LengthMetrics, SegmentButtonV2ItemOptions, SegmentButtonV2Items, TabSegmentButtonV2 } from '@kit.ArkUI';
import { SettingsRow } from './components/SettingsRow';
import { SENSITIVITY_PRESETS, SensitivityConfig, VAD_SEGMENTATION_PRESETS, VadSegmentationConfig } from '../model/InterpreterModels';
import { changedHotwords } from '../model/SettingsValues';
import { interpreterStore } from '../viewmodel/InterpreterState';

@ComponentV2
export struct HotwordsPage {
  @Param onDone: () => void = (): void => {};
  @Local draft: string = '';
  private readonly storeRef = interpreterStore;

  aboutToAppear(): void { this.draft = this.storeRef.asrHotwords; }
  aboutToDisappear(): void { this.save(); }

  private save(): void {
    const value = changedHotwords(this.draft, this.storeRef.asrHotwords);
    if (value !== undefined) void this.storeRef.setAsrHotwords(value);
  }

  build() {
    Scroll() {
      Column({ space: 16 }) {
        Text('输入人名、公司名或行业词，多个词用逗号隔开。返回时自动保存，清空可移除全部词。')
          .fontSize(UiTokens.caption).fontColor($r('sys.color.font_secondary')).width('100%')
        TextArea({ text: this.draft, placeholder: '例如，星辰科技，林晓' }).constraintSize({ minHeight: 152, maxHeight: 320 }).border({ width: 1, color: $r('app.color.floating_border') }).borderRadius(UiTokens.radius)
          .fontSize(UiTokens.body).padding(16).backgroundColor($r('app.color.surface_card')).enterKeyType(EnterKeyType.Done)
          .onChange((value: string): void => { this.draft = value; })
          .onBlur((): void => { this.save(); }).onSubmit((): void => { this.save(); this.onDone(); })
      }.width('100%').constraintSize({ maxWidth: UiTokens.pageWidth }).padding({ left: UiTokens.gutter, right: UiTokens.gutter, top: UiTokens.gutter, bottom: UiTokens.bottom })
    }.width('100%').height('100%').align(Alignment.Top).backgroundColor($r('app.color.settings_bg'))
  }
}

@ComponentV2
export struct AdvancedSettingsPage {
  @Local showReplay: boolean = false;
  @Param diagnostics: boolean = false;
  @Param onDiagnostics: () => void = (): void => {};
  private readonly storeRef = interpreterStore;
  private readonly pauses = new SegmentButtonV2Items(VAD_SEGMENTATION_PRESETS.map<SegmentButtonV2ItemOptions>(
    (preset: VadSegmentationConfig): SegmentButtonV2ItemOptions => ({ text: preset.label })));
  private readonly sensitivities = new SegmentButtonV2Items(SENSITIVITY_PRESETS.map<SegmentButtonV2ItemOptions>(
    (preset: SensitivityConfig): SegmentButtonV2ItemOptions => ({ text: preset.label })));

  @Builder
  private preferences(): void {
    Scroll() {
      Column({ space: 20 }) {
        Column({ space: 8 }) {
          Column({ space: 6 }) {
            Text('停顿多久算说完一句').fontSize(UiTokens.body).fontWeight(FontWeight.Medium).fontColor($r('sys.color.font_primary'))
            Text(this.storeRef.vadSegmentation.detail).fontSize(UiTokens.caption).fontColor($r('app.color.accent'))
          }.width('100%').alignItems(HorizontalAlign.Start)
          TabSegmentButtonV2({
            itemMaxFontScale: UiTokens.segmentMaxScale, itemMinHeight: LengthMetrics.vp(UiTokens.touch),
            items: this.pauses, selectedIndex: VAD_SEGMENTATION_PRESETS.findIndex(
              (preset: VadSegmentationConfig): boolean => preset.id === this.storeRef.vadSegmentation.id),
            $selectedIndex: (index: number): void => { void this.storeRef.selectVadSegmentation(VAD_SEGMENTATION_PRESETS[index].id); },
          }).width('100%')
        }.width('100%').padding(16).borderRadius(UiTokens.radius).backgroundColor($r('app.color.surface_card'))

        Column({ space: 8 }) {
          Text('辨认我声音的严格度').fontSize(UiTokens.body).fontWeight(FontWeight.Medium).fontColor($r('sys.color.font_primary')).width('100%')
          TabSegmentButtonV2({
            itemMaxFontScale: UiTokens.segmentMaxScale, itemMinHeight: LengthMetrics.vp(UiTokens.touch),
            items: this.sensitivities, selectedIndex: SENSITIVITY_PRESETS.findIndex(
              (preset: SensitivityConfig): boolean => preset.id === this.storeRef.sensitivity.id),
            $selectedIndex: (index: number): void => { void this.storeRef.selectSensitivity(SENSITIVITY_PRESETS[index].id); },
          }).width('100%')
        }.width('100%').padding(16).borderRadius(UiTokens.radius).backgroundColor($r('app.color.surface_card'))

        SettingsRow({ label: '运行与诊断', open: this.onDiagnostics })
          .width('100%').backgroundColor($r('app.color.surface_card')).borderRadius(UiTokens.radius).clip(true)
      }.width('100%').constraintSize({ maxWidth: UiTokens.pageWidth }).padding({ left: UiTokens.gutter, right: UiTokens.gutter, top: UiTokens.gutter, bottom: UiTokens.bottom })
    }.width('100%').height('100%').align(Alignment.Top).backgroundColor($r('app.color.settings_bg'))
  }
  @Builder
  private buildStatusRow(label: string, valText: string): void {
    Row({ space: 10 }) {
      Text(label).fontSize(13).fontColor($r('sys.color.font_secondary'))
        .layoutWeight(1)
      Text(valText).fontSize(13).fontWeight(FontWeight.Medium).fontColor($r('sys.color.font_primary'))
        .textAlign(TextAlign.End).constraintSize({ maxWidth: '62%' })
    }.width('100%').padding({ top: 4, bottom: 4 })
  }

  @Builder
  private runtime(): void {
    Scroll() {
      Column({ space: 20 }) {
        Row({ space: 12 }) {
          Column({ space: 2 }) {
            Text('显示翻译耗时').fontSize(UiTokens.caption).fontWeight(FontWeight.Medium).fontColor($r('sys.color.font_primary'))
            Text('在每条字幕下方显示听写和翻译用时').fontSize(UiTokens.caption).fontColor($r('sys.color.font_secondary'))
          }.layoutWeight(1).alignItems(HorizontalAlign.Start)
          Toggle({ type: ToggleType.Switch, isOn: this.storeRef.showLatencyDebug })
            .accessibilityText('显示翻译耗时').selectedColor($r('app.color.accent')).onChange((isOn: boolean): void => { this.storeRef.setShowLatencyDebug(isOn); })
        }.width('100%').padding(16).borderRadius(UiTokens.radius).backgroundColor($r('app.color.surface_card'))

        Column({ space: 4 }) {
          Row() {
            Text('当前运行状态').fontSize(13).fontWeight(FontWeight.Medium).fontColor($r('sys.color.font_primary'))
            Blank()
            Text(this.storeRef.enginesReady ? '正常' : (this.storeRef.enginesSleepingForIdle ? '休眠省电' : '未就绪'))
              .fontSize(13).fontWeight(FontWeight.Medium).fontColor(this.storeRef.enginesReady ? $r('app.color.success') : $r('sys.color.font_secondary'))
          }.width('100%').margin({ bottom: 4 })
          this.buildStatusRow('收音麦克风', this.storeRef.routeInfo.isMicLocked ? '手机内置麦克风' : '系统默认')
          this.buildStatusRow('多人抢话切分', this.storeRef.engineStatus.segmenterBackend)
          this.buildStatusRow('语音听写', this.storeRef.engineStatus.asrBackend)
          if (this.storeRef.modelManager.getQwen3AsrLlmGgufPath()) {
            this.buildStatusRow('听写量化', this.storeRef.modelManager.getQwen3AsrLlmGgufPath()?.endsWith('q4_k_m.gguf') ? 'Q4' : 'Q8')
          }
          if (this.storeRef.enginesReady && this.storeRef.activeCoreConfig.length > 0) {
            this.buildStatusRow('处理器配置', this.storeRef.activeCoreConfig)
          }
          this.buildStatusRow('声音识别', this.storeRef.engineStatus.speakerBackend)
          this.buildStatusRow('离线翻译', this.storeRef.engineStatus.translatorBackend)
          this.buildStatusRow('语音播报', this.storeRef.engineStatus.ttsBackend)
          this.buildStatusRow('温度状态', this.storeRef.thermalTier === 'HOT' ? '偏热（仅字幕保护）' : (this.storeRef.thermalTier === 'WARM' ? '偏温（已自动节能）' : '正常'))
        }.width('100%').padding(16).borderRadius(UiTokens.radius).backgroundColor($r('app.color.surface_card'))
        Button(this.showReplay ? '收起开发者工具' : '展开开发者工具')
          .constraintSize({ minHeight: UiTokens.touch }).backgroundColor(Color.Transparent)
          .fontColor($r('app.color.ink_muted')).fontSize(UiTokens.caption)
          .onClick((): void => { this.showReplay = !this.showReplay; })
        if (this.showReplay) {
          Column({ space: 12 }) {
            Column({ space: 2 }) {
              Text('离线回放评测').fontSize(UiTokens.caption).fontWeight(FontWeight.Medium).fontColor($r('sys.color.font_primary'))
              Text(this.storeRef.replayStatusText.length > 0 ? this.storeRef.replayStatusText : '回放应用目录 files/replay 中的 PCM 音频，导出基线指标。').fontSize(UiTokens.caption).fontColor($r('sys.color.font_secondary'))
            }.width('100%').alignItems(HorizontalAlign.Start)
            Button(this.storeRef.isReplayingBenchmark ? '回放中…' : '运行回放').width('100%').constraintSize({ minHeight: UiTokens.touch }).type(ButtonType.Capsule).fontSize(UiTokens.caption)
              .fontWeight(FontWeight.Medium).fontColor($r('app.color.accent')).backgroundColor($r('app.color.playing_highlight_bg'))
              .enabled(!this.storeRef.isRunning && !this.storeRef.enrolling && !this.storeRef.isReplayingBenchmark && (this.storeRef.enginesReady || this.storeRef.enginesSleepingForIdle))
              .padding({ left: 14, right: 14 }).onClick((): void => { this.storeRef.runOfflineReplayBenchmark('all'); })
          }.width('100%').padding(16).borderRadius(UiTokens.radius).backgroundColor($r('app.color.surface_card'))
        }
      }.width('100%').constraintSize({ maxWidth: UiTokens.pageWidth }).padding({ left: UiTokens.gutter, right: UiTokens.gutter, top: UiTokens.gutter, bottom: UiTokens.bottom })
    }.width('100%').height('100%').align(Alignment.Top).backgroundColor($r('app.color.settings_bg'))
  }

  build() {
    if (this.diagnostics) {
      this.runtime()
    } else {
      this.preferences()
    }
  }
}
