import { connection } from '@kit.NetworkKit';
import { ModelDownloadStatus, ModelRemoteFile, OfflineModelCatalogItem } from '../model/InterpreterModels';
import { interpreterStore } from '../viewmodel/InterpreterState';

@ComponentV2
export struct ModelManagerPageView {
  @Local downloading: boolean = false;
  private readonly storeRef = interpreterStore;

  private statusOf(spec: OfflineModelCatalogItem): ModelDownloadStatus { return this.storeRef.modelManager.getStatus(spec.id); }
  private formatSize(mb: number): string { return mb >= 1024 ? `${(mb / 1024).toFixed(2)} GB` : `${mb} MB`; }

  private downloadable(spec: OfflineModelCatalogItem): boolean {
    return spec.files.length > 0 && spec.files.every((file: ModelRemoteFile): boolean => file.url.trim().length > 0);
  }

  @Computed
  get pendingDownloads(): OfflineModelCatalogItem[] {
    // The manager's status map is not observable. The store increments this after each change.
    if (this.storeRef.modelVersionTick === 0) return [];
    return this.storeRef.modelManager.catalog.filter((spec: OfflineModelCatalogItem): boolean =>
      spec.required && this.downloadable(spec) && this.statusOf(spec).status !== 'READY');
  }

  private async download(items: OfflineModelCatalogItem[]): Promise<void> {
    if (this.downloading || this.storeRef.isDownloadingAny || items.length === 0) return;
    this.downloading = true;
    try {
      for (const spec of items) {
        if (this.statusOf(spec).status !== 'READY') await this.storeRef.modelManager.downloadModel(spec);
      }
      await this.storeRef.reloadEngines();
    } catch (_err) {
      this.getUIContext().getPromptAction().showToast({ message: '请检查网络与可用空间后重试' });
    } finally {
      this.downloading = false;
    }
  }

  private confirmDownload(items: OfflineModelCatalogItem[]): void {
    let wifi: boolean = false;
    try {
      const net = connection.getDefaultNetSync();
      wifi = connection.getNetCapabilitiesSync(net).bearerTypes.includes(connection.NetBearType.BEARER_WIFI);
    } catch (_err) {
      // Unknown networks also require confirmation.
    }
    if (wifi) {
      void this.download(items);
      return;
    }
    let mb: number = 0;
    for (const spec of items) mb += spec.sizeMb;
    this.getUIContext().showAlertDialog({
      title: '继续下载？', message: `未检测到 Wi-Fi，下载约 ${this.formatSize(mb)} 的离线包可能使用移动流量。`,
      primaryButton: { value: '取消', action: (): void => {} },
      secondaryButton: { value: '继续下载', action: (): void => { void this.download(items); } },
    });
  }

  private confirmRemove(spec: OfflineModelCatalogItem): void {
    this.getUIContext().showAlertDialog({
      title: `移除「${spec.name}」？`,
      message: this.downloadable(spec) ? '移除后需重新下载才能使用此功能。' : '移除后需通过 hdc 重新导入。',
      primaryButton: { value: '取消', action: (): void => {} },
      secondaryButton: { value: '移除', fontColor: $r('app.color.danger_solid'),
        action: (): void => { this.storeRef.deleteSingleModel(spec); } },
    });
  }

  @Builder
  private buildModelCard(spec: OfflineModelCatalogItem): void {
    Column({ space: 10 }) {
      Row({ space: 10 }) {
        Column({ space: 4 }) {
          Row({ space: 6 }) {
            Text(spec.name).fontSize(15).fontWeight(FontWeight.Medium).fontColor($r('sys.color.font_primary'))
              .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis }).layoutWeight(1)
            Text(this.formatSize(spec.sizeMb)).fontSize(11).fontColor($r('sys.color.font_tertiary'))
          }.width('100%').alignItems(VerticalAlign.Center)
          Text(!this.downloadable(spec) && this.statusOf(spec).status !== 'READY' ?
            '需通过 hdc 导入，导入后请点「重新加载」。未导入时可使用双语字幕。' : spec.description).fontSize(12).fontColor($r('sys.color.font_secondary')).lineHeight(18).width('100%')
        }.layoutWeight(1).alignItems(HorizontalAlign.Start)

        if (this.statusOf(spec).status === 'READY') {
          Row({ space: 6 }) {
            SymbolGlyph($r('sys.symbol.checkmark_circle_fill')).fontSize(20).fontColor([$r('sys.color.confirm')])
            Button() { SymbolGlyph($r('sys.symbol.trash')).fontSize(15).fontColor([$r('sys.color.icon_secondary')]) }
              .width(34).height(34).type(ButtonType.Circle).backgroundColor($r('app.color.surface_elevated'))
              .enabled(!this.storeRef.isRunning && !this.downloading && !this.storeRef.isDownloadingAny &&
                !this.storeRef.enrolling && !this.storeRef.isReplayingBenchmark && !this.storeRef.loadingEngines)
              .accessibilityText('移除' + spec.name).onClick((): void => { this.confirmRemove(spec); })
          }
        } else if (this.statusOf(spec).status === 'DOWNLOADING' || this.statusOf(spec).status === 'VERIFYING') {
          Text(`${Math.round(this.statusOf(spec).progress * 100)}%`).fontSize(12).fontWeight(FontWeight.Medium)
            .fontColor($r('app.color.fluid_blue')).width(42).textAlign(TextAlign.End)
        } else if (!this.downloadable(spec)) {
          Text('待导入').fontSize(12).fontColor($r('sys.color.font_secondary'))
        } else {
          Button() { SymbolGlyph($r('sys.symbol.arrow_down_circle')).fontSize(22).fontColor([$r('app.color.fluid_blue')]) }
            .width(38).height(38).type(ButtonType.Circle).backgroundColor($r('app.color.playing_highlight_bg'))
            .enabled(!this.downloading && !this.storeRef.isDownloadingAny).accessibilityText('下载' + spec.name)
            .onClick((): void => { this.confirmDownload([spec]); })
        }
      }.width('100%').alignItems(VerticalAlign.Center)

      if (this.statusOf(spec).status === 'DOWNLOADING' || this.statusOf(spec).status === 'VERIFYING') {
        Progress({ value: Math.round(this.statusOf(spec).progress * 100), total: 100, type: ProgressType.Linear })
          .width('100%').height(5).color($r('app.color.fluid_blue')).backgroundColor($r('app.color.surface_elevated'))
      }
      if (this.statusOf(spec).status === 'ERROR' && this.statusOf(spec).errorMessage.length > 0) {
        Text(this.statusOf(spec).errorMessage).fontSize(11).fontColor($r('sys.color.warning')).lineHeight(16).width('100%')
      }
    }.width('100%').padding(15).borderRadius(18).backgroundColor($r('app.color.surface_card')).border({ width: 0.5, color: $r('app.color.hairline_divider') })
  }

  build() {
    Scroll() {
      Column({ space: 14 }) {
        Column({ space: 12 }) {
          Row({ space: 10 }) {
            SymbolGlyph($r('sys.symbol.wand_and_stars')).fontSize(20).fontColor([$r('app.color.fluid_blue')])
            Column({ space: 2 }) {
              Text(this.storeRef.requiredModelsReady ? '全部离线语音包已就绪' :
                (this.storeRef.interpretationModelsInstalled ? '离线字幕已就绪' : '准备离线听译包'))
                .fontSize(16).fontWeight(FontWeight.Bold).fontColor($r('sys.color.font_primary'))
              Text(`已准备 ${this.storeRef.completedRequiredMb} / ${this.storeRef.totalRequiredMb} MB · 下载后全程断网可用`)
                .fontSize(12).fontColor($r('sys.color.font_secondary'))
            }.layoutWeight(1).alignItems(HorizontalAlign.Start)
          }.width('100%')

          Progress({ value: this.storeRef.completedRequiredMb, total: Math.max(1, this.storeRef.totalRequiredMb),
            type: ProgressType.Linear }).width('100%').height(7).color($r('app.color.fluid_blue'))
            .backgroundColor($r('app.color.surface_elevated'))

          Row({ space: 10 }) {
            if (this.pendingDownloads.length > 0 || this.downloading || this.storeRef.isDownloadingAny) {
              Button(this.downloading || this.storeRef.isDownloadingAny ? '正在下载…' : '下载可用组件')
                .layoutWeight(1).height(44).fontSize(14).fontColor(Color.White).backgroundColor($r('app.color.action_fill'))
                .enabled(!this.downloading && !this.storeRef.isDownloadingAny)
                .onClick((): void => { this.confirmDownload(this.pendingDownloads); })
            }

            Button() {
              Row({ space: 5 }) {
                SymbolGlyph($r('sys.symbol.arrow_clockwise')).fontSize(15).fontColor([$r('sys.color.icon_primary')])
                Text('重新加载').fontSize(13).fontWeight(FontWeight.Medium).fontColor($r('sys.color.font_primary'))
              }.padding({ left: 13, right: 15 })
            }.height(42).type(ButtonType.Capsule).backgroundColor($r('app.color.surface_elevated')).enabled(!this.storeRef.loadingEngines && !this.downloading && !this.storeRef.isDownloadingAny)
              .onClick((): void => { this.storeRef.modelManager.refreshStates(); this.storeRef.reloadEngines(); })
          }.width('100%')
        }.width('100%').padding(16).borderRadius(20).backgroundColor($r('app.color.surface_card')).border({ width: 0.5, color: $r('app.color.hairline_divider') })

        Row() {
          Text(`离线组件（${this.storeRef.modelManager.catalog.length} 项）`).fontSize(13).fontWeight(FontWeight.Medium).fontColor($r('sys.color.font_primary'))
          Blank()
          Text('均保存于手机本地').fontSize(11).fontColor($r('sys.color.font_tertiary'))
        }.width('100%').padding({ left: 6, right: 6, top: 4 })

        Column({ space: 10 }) {
          ForEach(this.storeRef.modelManager.catalog, (spec: OfflineModelCatalogItem) => {
            this.buildModelCard(spec)
          }, (spec: OfflineModelCatalogItem): string => `${spec.id}_${this.storeRef.modelVersionTick}`)
        }.width('100%')

        Column().height(28)
      }.width('100%').padding({ left: 16, right: 16, top: 68, bottom: 28 })
    }.width('100%').height('100%').align(Alignment.TopStart).scrollBar(BarState.Off).backgroundColor($r('app.color.canvas_bg'))
  }
}
