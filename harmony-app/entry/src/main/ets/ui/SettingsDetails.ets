import { SegmentButtonV2ItemOptions, SegmentButtonV2Items, TabSegmentButtonV2 } from '@kit.ArkUI';
import { HdsListItemCard, SuffixArrow } from '@kit.UIDesignKit';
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
          .fontFamily('HarmonyOS Sans,HarmonyOS Sans SC').fontSize(14).fontColor($r('sys.color.font_secondary')).width('100%')
        TextArea({ text: this.draft, placeholder: '例如，星辰科技，林晓' }).height(152).borderRadius(20)
          .fontFamily('HarmonyOS Sans,HarmonyOS Sans SC').fontSize(16).padding(16).backgroundColor($r('app.color.surface_card')).enterKeyType(EnterKeyType.Done)
          .onChange((value: string): void => { this.draft = value; })
          .onBlur((): void => { this.save(); }).onSubmit((): void => { this.save(); })
        Button('完成').height(48).width('100%').backgroundColor($r('app.color.action_fill')).fontColor($r('app.color.canvas_bg'))
          .onClick((): void => { this.save(); this.onDone(); })
      }.width('100%').constraintSize({ maxWidth: 600 }).padding({ left: 16, right: 16, top: 68, bottom: 28 })
    }.width('100%').height('100%').align(Alignment.Top).backgroundColor($r('app.color.settings_bg'))
  }
}

@ComponentV2
export struct AdvancedSettingsPage {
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
            Text('停顿多久算说完一句').fontFamily('HarmonyOS Sans,HarmonyOS Sans SC').fontSize(16).fontWeight(FontWeight.Medium).fontColor($r('sys.color.font_primary'))
            Text(this.storeRef.vadSegmentation.detail).fontFamily('HarmonyOS Sans,HarmonyOS Sans SC').fontSize(14).fontColor($r('app.color.accent'))
          }.width('100%').alignItems(HorizontalAlign.Start)
          TabSegmentButtonV2({
            items: this.pauses, selectedIndex: VAD_SEGMENTATION_PRESETS.findIndex(
              (preset: VadSegmentationConfig): boolean => preset.id === this.storeRef.vadSegmentation.id),
            $selectedIndex: (index: number): void => { void this.storeRef.selectVadSegmentation(VAD_SEGMENTATION_PRESETS[index].id); },
          }).width('100%')
        }.width('100%').padding(16).borderRadius(20).backgroundColor($r('app.color.surface_card'))

        Column({ space: 8 }) {
          Text('辨认我声音的严格度').fontFamily('HarmonyOS Sans,HarmonyOS Sans SC').fontSize(16).fontWeight(FontWeight.Medium).fontColor($r('sys.color.font_primary')).width('100%')
          TabSegmentButtonV2({
            items: this.sensitivities, selectedIndex: SENSITIVITY_PRESETS.findIndex(
              (preset: SensitivityConfig): boolean => preset.id === this.storeRef.sensitivity.id),
            $selectedIndex: (index: number): void => { void this.storeRef.selectSensitivity(SENSITIVITY_PRESETS[index].id); },
          }).width('100%')
        }.width('100%').padding(16).borderRadius(20).backgroundColor($r('app.color.surface_card'))

        HdsListItemCard({
          textItem: { primaryText: { text: '运行与诊断' } },
          suffixItem: new SuffixArrow({ color: $r('sys.color.icon_secondary') }),
          cardBackgroundColor: $r('app.color.surface_card'), cardBorderRadius: 20, onClick: this.onDiagnostics,
        })
      }.width('100%').constraintSize({ maxWidth: 600 }).padding({ left: 16, right: 16, top: 68, bottom: 28 })
    }.width('100%').height('100%').align(Alignment.Top).backgroundColor($r('app.color.settings_bg'))
  }
  @Builder
  private buildStatusRow(label: string, valText: string): void {
    Row({ space: 10 }) {
      Text(label).fontFamily('HarmonyOS Sans,HarmonyOS Sans SC').fontSize(13).fontColor($r('sys.color.font_secondary'))
      Blank()
      Text(valText).fontFamily('HarmonyOS Sans,HarmonyOS Sans SC').fontSize(13).fontWeight(FontWeight.Medium).fontColor($r('sys.color.font_primary'))
        .textAlign(TextAlign.End).constraintSize({ maxWidth: '62%' })
    }.width('100%').padding({ top: 4, bottom: 4 })
  }

  @Builder
  private runtime(): void {
    Scroll() {
      Column({ space: 20 }) {
        Row({ space: 12 }) {
          Column({ space: 2 }) {
            Text('显示翻译耗时').fontFamily('HarmonyOS Sans,HarmonyOS Sans SC').fontSize(14).fontWeight(FontWeight.Medium).fontColor($r('sys.color.font_primary'))
            Text('在每条字幕下方显示听写和翻译用时').fontFamily('HarmonyOS Sans,HarmonyOS Sans SC').fontSize(14).fontColor($r('sys.color.font_secondary'))
          }.layoutWeight(1).alignItems(HorizontalAlign.Start)
          Toggle({ type: ToggleType.Switch, isOn: this.storeRef.showLatencyDebug })
            .selectedColor($r('app.color.accent')).onChange((isOn: boolean): void => { this.storeRef.setShowLatencyDebug(isOn); })
        }.width('100%').padding(16).borderRadius(20).backgroundColor($r('app.color.surface_card'))

        Column({ space: 12 }) {
          Column({ space: 2 }) {
            Text('离线回放评测').fontFamily('HarmonyOS Sans,HarmonyOS Sans SC').fontSize(14).fontWeight(FontWeight.Medium).fontColor($r('sys.color.font_primary'))
            Text(this.storeRef.replayStatusText.length > 0 ? this.storeRef.replayStatusText : '回放 files/replay/*.pcm 并导出基线指标').fontFamily('HarmonyOS Sans,HarmonyOS Sans SC').fontSize(14).fontColor($r('sys.color.font_secondary'))
          }.width('100%').alignItems(HorizontalAlign.Start)
          Button(this.storeRef.isReplayingBenchmark ? '回放中…' : '运行回放').width('100%').height(44).type(ButtonType.Capsule).fontFamily('HarmonyOS Sans,HarmonyOS Sans SC').fontSize(14)
            .fontWeight(FontWeight.Medium).fontColor($r('app.color.canvas_bg')).backgroundColor($r('app.color.action_fill'))
            .enabled(!this.storeRef.isRunning && !this.storeRef.enrolling && !this.storeRef.isReplayingBenchmark && (this.storeRef.enginesReady || this.storeRef.enginesSleepingForIdle))
            .padding({ left: 14, right: 14 }).onClick((): void => { this.storeRef.runOfflineReplayBenchmark('all'); })
        }.width('100%').padding(16).borderRadius(20).backgroundColor($r('app.color.surface_card'))

        Column({ space: 4 }) {
          Row() {
            Text('当前运行状态').fontFamily('HarmonyOS Sans,HarmonyOS Sans SC').fontSize(13).fontWeight(FontWeight.Medium).fontColor($r('sys.color.font_primary'))
            Blank()
            Text(this.storeRef.enginesReady ? '正常' : (this.storeRef.enginesSleepingForIdle ? '休眠省电' : '未就绪'))
              .fontFamily('HarmonyOS Sans,HarmonyOS Sans SC').fontSize(13).fontWeight(FontWeight.Medium).fontColor(this.storeRef.enginesReady ? $r('sys.color.confirm') : $r('sys.color.font_secondary'))
          }.width('100%').margin({ bottom: 4 })
          this.buildStatusRow('收音麦克风', this.storeRef.routeInfo.isMicLocked ? '手机内置麦克风' : '系统默认')
          this.buildStatusRow('多人抢话切分', this.storeRef.engineStatus.segmenterBackend)
          this.buildStatusRow('语音听写', this.storeRef.engineStatus.asrBackend)
          this.buildStatusRow('声音识别', this.storeRef.engineStatus.speakerBackend)
          this.buildStatusRow('离线翻译', this.storeRef.engineStatus.translatorBackend)
          this.buildStatusRow('语音播报', this.storeRef.engineStatus.ttsBackend)
          this.buildStatusRow('温度状态', this.storeRef.thermalTier === 'HOT' ? '偏热（仅字幕保护）' : (this.storeRef.thermalTier === 'WARM' ? '偏温（已自动节能）' : '正常'))
        }.width('100%').padding(16).borderRadius(20).backgroundColor($r('app.color.surface_card'))
      }.width('100%').constraintSize({ maxWidth: 600 }).padding({ left: 16, right: 16, top: 68, bottom: 28 })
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
