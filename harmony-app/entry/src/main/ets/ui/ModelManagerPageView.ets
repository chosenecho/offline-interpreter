import { ModelDownloadStatus, OfflineModelCatalogItem } from '../model/InterpreterModels';
import { interpreterStore } from '../viewmodel/InterpreterState';

/**
 * 离线语音与翻译包管理页（ModelManagerPageView）：
 * - 全部 6 项统一为必需离线包，一键下载即启用完整多人抢话切分与多语播报能力。
 */
@ComponentV2
export struct ModelManagerPageView {
  private readonly storeRef = interpreterStore;

  private statusOf(spec: OfflineModelCatalogItem): ModelDownloadStatus {
    return this.storeRef.modelManager.getStatus(spec.id);
  }

  private formatSize(mb: number): string {
    if (mb >= 1024) {
      return `${(mb / 1024).toFixed(2)} GB`;
    }
    return `${mb} MB`;
  }

  @Builder
  private buildModelCard(spec: OfflineModelCatalogItem): void {
    Column({ space: 10 }) {
      Row({ space: 10 }) {
        Column({ space: 4 }) {
          Row({ space: 6 }) {
            Text(spec.name)
              .fontSize(15)
              .fontWeight(FontWeight.Medium)
              .fontColor($r('sys.color.font_primary'))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .layoutWeight(1)

            Text(this.formatSize(spec.sizeMb))
              .fontSize(11)
              .fontColor($r('sys.color.font_tertiary'))
          }
          .width('100%')
          .alignItems(VerticalAlign.Center)

          Text(spec.description)
            .fontSize(12)
            .fontColor($r('sys.color.font_secondary'))
            .lineHeight(18)
            .width('100%')
        }
        .layoutWeight(1)
        .alignItems(HorizontalAlign.Start)

        if (this.statusOf(spec).status === 'READY') {
          Row({ space: 6 }) {
            SymbolGlyph($r('sys.symbol.checkmark_circle_fill'))
              .fontSize(20)
              .fontColor([$r('sys.color.confirm')])

            Button() {
              SymbolGlyph($r('sys.symbol.trash'))
                .fontSize(15)
                .fontColor([$r('sys.color.icon_secondary')])
            }
            .width(34)
            .height(34)
            .type(ButtonType.Circle)
            .backgroundColor($r('app.color.surface_elevated'))
            .onClick(() => {
              this.storeRef.deleteSingleModel(spec);
              this.storeRef.showTransientNotice(`已移除「${spec.name}」`, 'info', 1600);
            })
          }
        } else if (this.statusOf(spec).status === 'DOWNLOADING' || this.statusOf(spec).status === 'VERIFYING') {
          Text(`${Math.round(this.statusOf(spec).progress * 100)}%`)
            .fontSize(12)
            .fontWeight(FontWeight.Medium)
            .fontColor($r('app.color.fluid_blue'))
            .width(42)
            .textAlign(TextAlign.End)
        } else {
          Button() {
            SymbolGlyph($r('sys.symbol.arrow_down_circle'))
              .fontSize(22)
              .fontColor([$r('app.color.fluid_blue')])
          }
          .width(38)
          .height(38)
          .type(ButtonType.Circle)
          .backgroundColor($r('app.color.playing_highlight_bg'))
          .onClick(() => {
            this.storeRef.downloadSingleModel(spec);
          })
        }
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)

      if (this.statusOf(spec).status === 'DOWNLOADING' || this.statusOf(spec).status === 'VERIFYING') {
        Progress({
          value: Math.round(this.statusOf(spec).progress * 100),
          total: 100,
          type: ProgressType.Linear,
        })
          .width('100%')
          .height(5)
          .color($r('app.color.fluid_blue'))
          .backgroundColor($r('app.color.surface_elevated'))
      }

      if (this.statusOf(spec).status === 'ERROR' && this.statusOf(spec).errorMessage.length > 0) {
        Text(this.statusOf(spec).errorMessage)
          .fontSize(11)
          .fontColor($r('sys.color.warning'))
          .lineHeight(16)
          .width('100%')
      }
    }
    .width('100%')
    .padding(15)
    .borderRadius(18)
    .backgroundColor($r('app.color.surface_card'))
    .border({ width: 0.5, color: $r('app.color.hairline_divider') })
  }

  build() {
    Scroll() {
      Column({ space: 14 }) {
        Column({ space: 12 }) {
          Row({ space: 10 }) {
            SymbolGlyph($r('sys.symbol.wand_and_stars'))
              .fontSize(20)
              .fontColor([$r('app.color.fluid_blue')])
            Column({ space: 2 }) {
              Text(this.storeRef.requiredModelsReady ? '全部离线语音包已就绪' : '需要下载离线语音与翻译包')
                .fontSize(16)
                .fontWeight(FontWeight.Bold)
                .fontColor($r('sys.color.font_primary'))
              Text(`已安装 ${this.storeRef.completedRequiredMb} / ${this.storeRef.totalRequiredMb} MB · 下载后全程断网可用`)
                .fontSize(12)
                .fontColor($r('sys.color.font_secondary'))
            }
            .layoutWeight(1)
            .alignItems(HorizontalAlign.Start)
          }
          .width('100%')

          Row({ space: 10 }) {
            Button(this.storeRef.isDownloadingAny
              ? '正在下载…'
              : (this.storeRef.requiredModelsReady ? '检查完整性' : '一键下载全部'))
              .layoutWeight(1)
              .height(42)
              .type(ButtonType.Capsule)
              .fontSize(14)
              .fontWeight(FontWeight.Medium)
              .fontColor(Color.White)
              .backgroundColor($r('app.color.fluid_blue'))
              .enabled(!this.storeRef.isDownloadingAny)
              .onClick(() => {
                this.storeRef.downloadAllRequired();
              })

            Button() {
              Row({ space: 5 }) {
                SymbolGlyph($r('sys.symbol.arrow_clockwise'))
                  .fontSize(15)
                  .fontColor([$r('sys.color.icon_primary')])
                Text('重新加载')
                  .fontSize(13)
                  .fontWeight(FontWeight.Medium)
                  .fontColor($r('sys.color.font_primary'))
              }
              .padding({ left: 13, right: 15 })
            }
            .height(42)
            .type(ButtonType.Capsule)
            .backgroundColor($r('app.color.surface_elevated'))
            .enabled(!this.storeRef.loadingEngines)
            .onClick(() => {
              this.storeRef.modelManager.refreshStates();
              this.storeRef.reloadEngines();
            })
          }
          .width('100%')
        }
        .width('100%')
        .padding(16)
        .borderRadius(20)
        .backgroundColor($r('app.color.surface_card'))
        .border({ width: 0.5, color: $r('app.color.hairline_divider') })

        Row() {
          Text(`全部必需语音包（${this.storeRef.modelManager.catalog.length} 项）`)
            .fontSize(13)
            .fontWeight(FontWeight.Medium)
            .fontColor($r('sys.color.font_primary'))
          Blank()
          Text('均保存于手机本地')
            .fontSize(11)
            .fontColor($r('sys.color.font_tertiary'))
        }
        .width('100%')
        .padding({ left: 6, right: 6, top: 4 })

        Column({ space: 10 }) {
          ForEach(
            this.storeRef.modelManager.catalog,
            (spec: OfflineModelCatalogItem) => {
              this.buildModelCard(spec)
            },
            (spec: OfflineModelCatalogItem): string => `${spec.id}_${this.storeRef.modelVersionTick}`
          )
        }
        .width('100%')

        Column().height(28)
      }
      .width('100%')
      .padding({ left: 16, right: 16, top: 68, bottom: 28 })
    }
    .width('100%')
    .height('100%')
    .align(Alignment.TopStart)
    .scrollBar(BarState.Off)
    .backgroundColor($r('app.color.canvas_bg'))
  }
}
