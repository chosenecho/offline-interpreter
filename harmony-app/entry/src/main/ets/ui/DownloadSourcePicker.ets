import { SegmentButtonV2Items, TabSegmentButtonV2 } from '@kit.ArkUI';
import { interpreterStore } from '../viewmodel/InterpreterState';

@ComponentV2
export struct DownloadSourcePicker {
  @Param disabled: boolean = false;
  private readonly storeRef = interpreterStore;
  private readonly sources = new SegmentButtonV2Items([{ text: 'ModelScope' }, { text: 'Hugging Face' }]);

  build() {
    Column({ space: 6 }) {
      Text('首选下载源').fontSize(13).fontFamily('HarmonyOS Sans,HarmonyOS Sans SC')
        .fontColor($r('app.color.ink_muted')).margin({ left: 4 })
      TabSegmentButtonV2({
        items: this.sources, selectedIndex: this.storeRef.preferHuggingFace ? 1 : 0,
        $selectedIndex: (index: number): void => { this.storeRef.setDownloadSource(index === 1); },
      }).width('100%').enabled(!this.disabled && !this.storeRef.isDownloadingAny)
      if (this.storeRef.preferHuggingFace) {
        Text('听写模型由 ModelScope 提供，其他文件下载失败时也会自动切回 ModelScope。')
          .fontSize(13).lineHeight(19).fontFamily('HarmonyOS Sans,HarmonyOS Sans SC')
          .fontColor($r('app.color.ink_muted')).margin({ left: 4, right: 4 })
      }
    }.width('100%').constraintSize({ maxWidth: 440 }).alignItems(HorizontalAlign.Start)
  }
}
