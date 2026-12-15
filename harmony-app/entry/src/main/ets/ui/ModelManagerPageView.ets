import { UiTokens } from './theme/UiTokens';
import { DownloadSourcePicker } from './DownloadSourcePicker';
import { showInterpreterToast } from './UiFeedback';
import { connection } from '@kit.NetworkKit';
import { ModelDownloadStatus, ModelRemoteFile, OfflineModelCatalogItem } from '../model/InterpreterModels';
import { interpreterStore } from '../viewmodel/InterpreterState';

@ComponentV2
export struct ModelManagerPageView {
  @Param startDownload: boolean = false;
  @Local managing: boolean = false;
  @Local downloading: boolean = false;
  private readonly storeRef = interpreterStore;

  aboutToAppear(): void {
    if (this.startDownload && !this.storeRef.isDownloadingAny && this.pendingDownloads.length > 0) {
      this.confirmDownload(this.pendingDownloads);
    }
  }

  private componentName(spec: OfflineModelCatalogItem): string {
    if (spec.kind === 'QWEN3_ASR_0_6B') return '多语言听写';
    if (spec.kind === 'HY_MT3_TRANSLATOR') return '离线翻译';
    if (spec.kind === 'CAMPP_SPEAKER') return '说话人区分';
    if (spec.kind === 'QWEN3_TTS_0_6B') return '中英语音播报';
    return '人声检测';
  }

  private purpose(spec: OfflineModelCatalogItem): string {
    if (spec.kind === 'QWEN3_ASR_0_6B') return '将对方的语音转成文字';
    if (spec.kind === 'HY_MT3_TRANSLATOR') return '将原文翻译成目标语言';
    if (spec.kind === 'CAMPP_SPEAKER') return '区分不同发言人，支持过滤自己的声音';
    if (spec.kind === 'QWEN3_TTS_0_6B') return '朗读中文和英语译文';
    return '识别说话和停顿，帮助字幕断句';
  }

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
    const preferHuggingFace = this.storeRef.preferHuggingFace;
    try {
      for (const spec of items) {
        if (this.statusOf(spec).status !== 'READY') await this.storeRef.modelManager.downloadModel(spec, preferHuggingFace);
      }
      await this.storeRef.reloadEngines();
    } catch (_err) {
      showInterpreterToast(this.getUIContext(), '请检查网络与可用空间后重试');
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
      title: `移除「${this.componentName(spec)}」？`,
      message: spec.kind === 'QWEN3_ASR_0_6B' && this.storeRef.modelManager.getQwen3AsrLlmGgufPath()?.endsWith('q4_k_m.gguf') ?
        '将移除听写组件及本地 Q4、Q8 模型。重新下载提供 Q8，Q4 需单独导入。' : this.downloadable(spec) ? '移除后需重新下载才能使用此功能。' : '当前无法重新下载，请谨慎移除。',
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
          Text(this.componentName(spec)).fontSize(UiTokens.body).fontWeight(FontWeight.Medium)
            .fontColor($r('sys.color.font_primary'))
          Text(this.formatSize(this.storeRef.modelManager.modelSizeMb(spec)) + ' · ' +
            (!this.downloadable(spec) && this.statusOf(spec).status !== 'READY' ? '暂不可下载' : this.purpose(spec)))
            .fontSize(UiTokens.caption).fontColor($r('app.color.ink_muted')).width('100%')
            .lineBreakStrategy(LineBreakStrategy.BALANCED)
        }.layoutWeight(1).alignItems(HorizontalAlign.Start)

        if (this.statusOf(spec).status === 'READY') {
          if (this.managing) {
            Button('移除').fontSize(UiTokens.caption).fontColor($r('app.color.danger_solid'))
              .constraintSize({ minHeight: UiTokens.touch }).backgroundColor($r('app.color.danger_soft'))
              .enabled(!this.storeRef.isRunning && !this.downloading && !this.storeRef.isDownloadingAny &&
                !this.storeRef.enrolling && !this.storeRef.isReplayingBenchmark && !this.storeRef.loadingEngines)
              .accessibilityText('移除' + this.componentName(spec)).onClick((): void => { this.confirmRemove(spec); })
          } else {
            SymbolGlyph($r('sys.symbol.checkmark_circle_fill')).fontSize(22).fontColor([$r('app.color.success')])
              .accessibilityText('已就绪')
          }
        } else if (this.statusOf(spec).status === 'DOWNLOADING' || this.statusOf(spec).status === 'VERIFYING') {
          Text(this.statusOf(spec).status === 'VERIFYING' ? '校验中' : `${Math.round(this.statusOf(spec).progress * 100)}%`).fontSize(UiTokens.caption).fontWeight(FontWeight.Medium)
            .fontColor($r('app.color.accent')).width(70).textAlign(TextAlign.End)
        } else if (!this.downloadable(spec)) {
          Text('暂不可用').fontSize(UiTokens.caption).fontColor($r('sys.color.font_secondary'))
        } else {
          Button() { SymbolGlyph($r('sys.symbol.arrow_down_circle')).fontSize(22).fontColor([$r('app.color.accent')]) }
            .width(44).height(44).type(ButtonType.Circle).backgroundColor($r('app.color.playing_highlight_bg'))
            .enabled(!this.downloading && !this.storeRef.isDownloadingAny).accessibilityText('下载' + this.componentName(spec))
            .onClick((): void => { this.confirmDownload([spec]); })
        }
      }.width('100%').alignItems(VerticalAlign.Center)

      if (this.statusOf(spec).status === 'DOWNLOADING' || this.statusOf(spec).status === 'VERIFYING') {
        Progress({ value: Math.round(this.statusOf(spec).progress * 100), total: 100, type: ProgressType.Linear })
          .width('100%').height(5).color($r('app.color.accent')).backgroundColor($r('app.color.surface_elevated'))
      }
      if (this.statusOf(spec).status === 'ERROR' && this.statusOf(spec).errorMessage.length > 0) {
        Text(this.statusOf(spec).errorMessage).fontSize(UiTokens.caption).fontColor($r('sys.color.warning')).width('100%')
      }
    }.width('100%').padding(UiTokens.gutter).borderRadius(UiTokens.radius).backgroundColor($r('app.color.surface_card')).border({ width: 0.5, color: $r('app.color.hairline_divider') })
  }

  build() {
    Scroll() {
      Column({ space: 14 }) {
        DownloadSourcePicker({ disabled: this.downloading })
        Column({ space: 12 }) {
          Row({ space: 10 }) {
            SymbolGlyph(this.storeRef.requiredModelsReady ? $r('sys.symbol.checkmark_circle_fill') : $r('sys.symbol.arrow_down_circle'))
              .fontSize(24).fontColor([this.storeRef.requiredModelsReady ? $r('app.color.success') : $r('app.color.accent')])
            Column({ space: 2 }) {
              Text(this.storeRef.requiredModelsReady ? (this.storeRef.loadingEngines ? '正在加载听译引擎' : '离线资源已就绪') :
                (this.storeRef.interpretationModelsInstalled ? '离线字幕已就绪' : '准备离线听译包'))
                .fontSize(UiTokens.body).fontWeight(FontWeight.Bold).fontColor($r('sys.color.font_primary'))
              Text(this.storeRef.requiredModelsReady ? '基础包约 ' + this.formatSize(this.storeRef.totalRequiredMb) + '，不含缓存与可选包' : `已准备 ${this.storeRef.completedRequiredMb} / ${this.storeRef.totalRequiredMb} MB · 就绪后可离线使用`)
                .fontSize(UiTokens.caption).fontColor($r('sys.color.font_secondary'))
                .lineBreakStrategy(LineBreakStrategy.BALANCED)
            }.layoutWeight(1).alignItems(HorizontalAlign.Start)
          }.width('100%')

          if (!this.storeRef.requiredModelsReady) {
            Progress({ value: this.storeRef.completedRequiredMb, total: Math.max(1, this.storeRef.totalRequiredMb),
              type: ProgressType.Linear }).width('100%').height(7).color($r('app.color.accent'))
              .backgroundColor($r('app.color.surface_elevated'))
          }

          Column({ space: 8 }) {
            if (this.pendingDownloads.length > 0 || this.downloading || this.storeRef.isDownloadingAny) {
              Button(this.storeRef.isDownloadingAny ? (this.storeRef.modelManager.isCheckingInstalled() ? '正在校验…' : '正在下载…') : this.downloading ? '正在加载…' : (this.storeRef.completedRequiredMb > 0 ? '下载缺少的资源' : '一键下载全部模型'))
                .width('100%').constraintSize({ minHeight: UiTokens.touch }).fontSize(UiTokens.caption).fontColor($r('app.color.canvas_bg')).backgroundColor($r('app.color.action_fill'))
                .enabled(!this.downloading && !this.storeRef.isDownloadingAny)
                .onClick((): void => { this.confirmDownload(this.pendingDownloads); })
            }

            Button('重新加载').width('100%').constraintSize({ minHeight: UiTokens.touch })
              .type(ButtonType.Capsule).fontSize(UiTokens.caption).fontColor($r('sys.color.font_primary'))
              .backgroundColor($r('app.color.surface_elevated'))
              .enabled(!this.storeRef.isRunning && !this.storeRef.enrolling && !this.storeRef.loadingEngines && !this.downloading && !this.storeRef.isDownloadingAny)
              .onClick((): void => { void this.storeRef.modelManager.verifyInstalled(true).then((): void => { void this.storeRef.reloadEngines(); }); })
          }.width('100%')
        }.width('100%').padding(16).borderRadius(UiTokens.radius).backgroundColor($r('app.color.surface_card')).border({ width: 0.5, color: $r('app.color.hairline_divider') })

        Row() {
          Text(`离线组件（${this.storeRef.modelManager.catalog.length} 项）`).fontSize(13).fontWeight(FontWeight.Medium).fontColor($r('sys.color.font_primary'))
            .layoutWeight(1)
          Button(this.managing ? '完成' : '管理').constraintSize({ minHeight: UiTokens.touch })
            .backgroundColor(Color.Transparent).fontSize(UiTokens.caption).fontColor($r('app.color.accent'))
            .onClick((): void => { this.managing = !this.managing; })
        }.width('100%').padding({ left: 6, right: 6, top: 4 })

        Column({ space: 10 }) {
          ForEach(this.storeRef.modelManager.catalog, (spec: OfflineModelCatalogItem) => {
            this.buildModelCard(spec)
          }, (spec: OfflineModelCatalogItem): string => `${spec.id}_${this.storeRef.modelVersionTick}`)
        }.width('100%')

      }.width('100%').constraintSize({ maxWidth: UiTokens.pageWidth }).padding({ left: UiTokens.gutter, right: UiTokens.gutter, top: UiTokens.gutter, bottom: UiTokens.bottom })
    }.width('100%').height('100%').align(Alignment.Top).scrollBar(BarState.Off).backgroundColor($r('app.color.settings_bg'))
  }
}
