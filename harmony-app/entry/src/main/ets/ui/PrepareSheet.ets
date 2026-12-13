import { DownloadSourcePicker } from './DownloadSourcePicker';
import { interpreterStore } from '../viewmodel/InterpreterState';

@ComponentV2
export struct PrepareSheet {
  @Param onModels: () => void = (): void => {};
  @Param onReady: () => void = (): void => {};
  @Param onVoice: () => void = (): void => {};
  @Local denied: boolean = false;
  @Local requesting: boolean = false;
  private readonly storeRef = interpreterStore;

  private async grant(): Promise<void> {
    if (this.requesting) return;
    this.requesting = true;
    this.denied = !(await this.storeRef.requestMicPermission());
    this.requesting = false;
  }

  @Builder
  private step(number: string, title: string, detail: () => string, ready: () => boolean, action: () => string, tap: () => void): void {
    Row({ space: 12 }) {
      if (ready()) {
        SymbolGlyph($r('sys.symbol.checkmark_circle_fill')).fontSize(24).fontColor([$r('sys.color.confirm')])
      } else {
        Text(number).width(24).height(24).borderRadius(12).textAlign(TextAlign.Center)
          .fontFamily('HarmonyOS Sans,HarmonyOS Sans SC').fontSize(13).fontColor($r('app.color.accent')).backgroundColor($r('app.color.playing_highlight_bg'))
      }
      Column({ space: 4 }) {
        Text(title).fontFamily('HarmonyOS Sans,HarmonyOS Sans SC').fontSize(16).fontWeight(FontWeight.Medium).fontColor($r('sys.color.font_primary'))
        Text(detail()).fontFamily('HarmonyOS Sans,HarmonyOS Sans SC').fontSize(13).lineHeight(19).fontColor($r('sys.color.font_secondary'))
      }.alignItems(HorizontalAlign.Start).layoutWeight(1)
      if (!ready()) {
        Button(action()).height(44).fontFamily('HarmonyOS Sans,HarmonyOS Sans SC').fontSize(14).fontColor($r('app.color.accent'))
          .backgroundColor($r('app.color.playing_highlight_bg')).enabled(!this.requesting).onClick(tap)
      }
    }.width('100%').padding({ top: 14, bottom: 14 })
  }

  build() {
    Scroll() {
      Column() {
        Text('选择对方说的语言和译文语言，准备好前两项即可开始。')
          .fontFamily('HarmonyOS Sans,HarmonyOS Sans SC').fontSize(14).lineHeight(21).fontColor($r('app.color.ink_muted')).width('100%')
        this.step('1', '麦克风权限', (): string => this.denied && !this.storeRef.hasMicPermission ?
          '请在系统设置中允许耳边译使用麦克风' : '在本机识别语音，不上传录音',
          (): boolean => this.storeRef.hasMicPermission, (): string => this.denied ? '重试' : '授权', (): void => { void this.grant(); })
        Divider().color($r('app.color.hairline_divider'))
        if (!this.storeRef.interpretationModelsInstalled && !this.storeRef.isDownloadingAny) {
          DownloadSourcePicker().margin({ top: 12 })
        }
        this.step('2', '离线听译包', (): string => this.storeRef.interpretationModelsInstalled ? '听写与翻译模型已安装' :
          `已准备 ${this.storeRef.completedRequiredMb} / ${this.storeRef.totalRequiredMb} MB，建议使用 Wi-Fi`,
          (): boolean => this.storeRef.interpretationModelsInstalled, (): string => this.storeRef.isDownloadingAny ? '进度' : '一键下载', this.onModels)
        Divider().color($r('app.color.hairline_divider'))
        this.step('3', '我的声音（可选）', (): string => '录入声纹后可跳过自己的发言', (): boolean => this.storeRef.hasVoiceprint,
          (): string => '录入', this.onVoice)
        Button('开始听译').width('100%').height(50).margin({ top: 18 }).fontColor($r('app.color.canvas_bg'))
          .backgroundColor($r('app.color.action_fill')).enabled(this.storeRef.hasMicPermission &&
            this.storeRef.interpretationModelsInstalled && !this.requesting).onClick(this.onReady)
      }.width('100%').padding({ left: 22, right: 22, bottom: 24 })
    }.width('100%')
  }
}
