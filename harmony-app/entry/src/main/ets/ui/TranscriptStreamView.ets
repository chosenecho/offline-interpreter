import { pasteboard } from '@kit.BasicServicesKit';
import {
  findLanguageOption, getSpeakerDisplayName, SessionSpeakerItem, SPEAKER_PALETTE,
  SpeakerColorSwatch, SubtitleRecord, SubtitleSentenceItem,
} from '../model/InterpreterModels';
import { InterpreterAppStore, interpreterStore } from '../viewmodel/InterpreterState';

@ComponentV2
export struct TranscriptStreamView {
  @Param onSelectSpeaker: (speakerId: string) => void = (_id: string): void => {};
  @Param onOpenModels: () => void = (): void => {};
  @Param onStartPrimary: () => void = (): void => {};

  @Local storeRef: InterpreterAppStore = interpreterStore;
  @Local isNearBottom: boolean = true;
  @Local shimmerTick: number = 0;

  private readonly scroller: Scroller = new Scroller();
  private shimmerTimerId: number = -1;

  aboutToAppear(): void { this.syncShimmerTimer(); }
  aboutToDisappear(): void { this.stopShimmerTimer(); }

  @Computed
  get hasTranslatingSkeleton(): boolean {
    const items: SubtitleRecord[] = this.storeRef.subtitles;
    if (items.length === 0) return false;
    const last: SubtitleRecord = items[items.length - 1];
    if (last.sentences.length > 0) {
      return last.sentences.some((s: SubtitleSentenceItem): boolean => s.state === 'translating' && s.translation.length === 0);
    }
    return last.isTranslating && !last.isStreamingAsr && (last.translatedText === null || last.translatedText.length === 0);
  }

  @Monitor('hasTranslatingSkeleton')
  onTranslatingSkeletonChanged(): void { this.syncShimmerTimer(); }

  private syncShimmerTimer(): void {
    if (this.hasTranslatingSkeleton) {
      if (this.shimmerTimerId < 0) {
        this.shimmerTimerId = setInterval((): void => {
          if (!this.hasTranslatingSkeleton) { this.stopShimmerTimer(); return; }
          this.shimmerTick = (this.shimmerTick + 1) % 8;
        }, 280);
      }
    } else this.stopShimmerTimer();
  }

  private stopShimmerTimer(): void { if (this.shimmerTimerId >= 0) { clearInterval(this.shimmerTimerId); this.shimmerTimerId = -1; } }

  @Computed
  get streamTailSignature(): string {
    const list: SubtitleRecord[] = this.storeRef.subtitles;
    if (list.length === 0) return '0';
    const last: SubtitleRecord = list[list.length - 1];
    return `${list.length}_${last.id}_${last.sentences.length}_${last.originalText.length}_${last.unstableTail.length}_${last.translatedText !== null ? last.translatedText.length : 0}`;
  }

  @Monitor('streamTailSignature')
  onStreamTailChanged(): void { if (this.storeRef.subtitles.length > 0 && this.isNearBottom) this.scrollToLatest(); }

  private scrollToLatest(): void {
    this.isNearBottom = true;
    setTimeout((): void => { this.scroller.scrollEdge(Edge.Bottom); }, 24);
  }

  private shimmerOpacity(): number { return 0.36 + (Math.sin((this.shimmerTick * Math.PI) / 4) + 1) * 0.22; }
  private getDownloadPercent(): number { return this.storeRef.totalRequiredMb <= 0 ? 0 : Math.min(100, Math.round((this.storeRef.completedRequiredMb * 100) / this.storeRef.totalRequiredMb)); }

  private getDirectionSubtitle(): string {
    const src: string = this.storeRef.lockedSourceLang === 'auto' ? '自动识别语言' : findLanguageOption(this.storeRef.lockedSourceLang).displayName;
    return `${src} → 译为${this.storeRef.targetLang.displayName}`;
  }

  private findSpeakerProfile(speakerId: string | null): SessionSpeakerItem | null {
    if (speakerId === null) return null;
    return this.storeRef.speakerProfiles.find((p: SessionSpeakerItem): boolean => p.id === speakerId) ?? null;
  }

  private shouldShowSpeakerBadge(record: SubtitleRecord): boolean {
    if (record.role !== 'OTHER') return false;
    if (this.storeRef.speakerProfiles.length >= 2) return true;
    const prof: SessionSpeakerItem | null = this.findSpeakerProfile(record.speakerId);
    return prof !== null && prof.customName !== null && prof.customName.trim().length > 0;
  }

  private getSpeakerLabel(record: SubtitleRecord): string {
    const prof: SessionSpeakerItem | null = this.findSpeakerProfile(record.speakerId);
    return prof !== null ? getSpeakerDisplayName(prof) : '对方';
  }

  private getSpeakerSwatch(record: SubtitleRecord): SpeakerColorSwatch {
    const prof: SessionSpeakerItem | null = this.findSpeakerProfile(record.speakerId);
    return SPEAKER_PALETTE[prof !== null ? (prof.colorIndex % SPEAKER_PALETTE.length) : 0];
  }

  private formatLatencyLine(record: SubtitleRecord): string {
    const st = record.stageLatency;
    if (st === null) return record.latencyMs !== null ? `耗时 ${record.latencyMs}ms` : '';
    return `听写 ${st.asrMs}ms · 翻译 ${st.translateMs}ms`;
  }

  private copyText(text: string): void {
    const clean: string = text.trim();
    if (clean.length === 0) return;
    try {
      pasteboard.getSystemPasteboard().setDataSync(pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, clean));
      this.storeRef.showTransientNotice('已复制到剪贴板', 'ok', 1500);
    } catch (_e) { this.storeRef.showTransientNotice('复制失败', 'warn', 1500); }
  }

  @Builder
  private buildShimmer(w1: string, w2: string, h: number): void {
    Column({ space: h === 13 ? 6 : 7 }) {
      Row().width(w1).height(h).borderRadius(Math.floor(h / 2)).backgroundColor($r('app.color.shimmer_base')).opacity(this.shimmerOpacity())
      Row().width(w2).height(h).borderRadius(Math.floor(h / 2)).backgroundColor($r('app.color.shimmer_base')).opacity(this.shimmerOpacity() * 0.8)
    }.width('100%').alignItems(HorizontalAlign.Start).padding({ top: 3, bottom: 2 })
  }

  @Builder
  private buildModelSetupEmptyState(): void {
    Column({ space: 18 }) {
      Stack({ alignContent: Alignment.Center }) {
        Column().width(88).height(88).borderRadius(44).backgroundColor($r('app.color.fluid_aura_soft'))
        Column().width(62).height(62).borderRadius(31).backgroundColor($r('app.color.surface_card'))
          .border({ width: 0.6, color: $r('app.color.hairline_divider') }).shadow({ radius: 18, color: $r('app.color.fluid_aura_soft'), offsetY: 6 })
        SymbolGlyph($r('sys.symbol.translate')).fontSize(26).fontColor([$r('app.color.fluid_blue')])
      }.width(88).height(88)

      Column({ space: 6 }) {
        Text('准备离线语音与翻译包').fontSize(21).fontWeight(FontWeight.Medium).fontColor($r('sys.color.font_primary'))
        Text('下载后即可断网使用，录音仅在手机本地处理').fontSize(13).fontColor($r('sys.color.font_secondary')).textAlign(TextAlign.Center)
      }.alignItems(HorizontalAlign.Center)

      Column({ space: 10 }) {
        Row() {
          Text(this.storeRef.isDownloadingAny ? '正在下载必需语音包' : '必需语音包进度').fontSize(13).fontWeight(FontWeight.Medium).fontColor($r('sys.color.font_primary'))
          Blank()
          Text(`${this.storeRef.completedRequiredMb} / ${this.storeRef.totalRequiredMb} MB`).fontSize(12).fontColor($r('sys.color.font_secondary'))
        }.width('100%')
        Progress({ value: this.getDownloadPercent(), total: 100, type: ProgressType.Linear })
          .width('100%').height(6).color($r('app.color.fluid_blue')).backgroundColor($r('app.color.surface_elevated'))
        Button(this.storeRef.isDownloadingAny ? `下载中 ${this.getDownloadPercent()}%…` : '下载必需语音包')
          .width('100%').height(44).type(ButtonType.Capsule).fontSize(15).fontWeight(FontWeight.Medium).fontColor(Color.White)
          .backgroundColor($r('app.color.fluid_blue')).enabled(!this.storeRef.isDownloadingAny).margin({ top: 4 })
          .onClick((): void => { this.storeRef.downloadAllRequired(); })
        Button('查看全部语音包').width('100%').height(38).type(ButtonType.Capsule).fontSize(13).fontWeight(FontWeight.Medium)
          .fontColor($r('sys.color.font_secondary')).backgroundColor(Color.Transparent).onClick((): void => { this.onOpenModels(); })
      }.width('100%').constraintSize({ maxWidth: 320 }).padding(18).borderRadius(22)
        .backgroundColor($r('app.color.surface_card')).border({ width: 0.6, color: $r('app.color.hairline_divider') })
    }.width('100%').height('100%').padding({ left: 28, right: 28, bottom: 88 }).justifyContent(FlexAlign.Center).alignItems(HorizontalAlign.Center)
  }

  @Builder
  private buildReadyEmptyState(): void {
    Column({ space: 14 }) {
      Stack({ alignContent: Alignment.Center }) {
        Column().width(88).height(88).borderRadius(44).backgroundColor($r('app.color.fluid_aura_soft'))
          .opacity(this.storeRef.isRunning && !this.storeRef.isPaused ? 0.65 : 0.42)
          .scale({
            x: this.storeRef.isRunning && !this.storeRef.isPaused ? (1.0 + this.storeRef.liveAudioLevel * 0.35) : 1.0,
            y: this.storeRef.isRunning && !this.storeRef.isPaused ? (1.0 + this.storeRef.liveAudioLevel * 0.35) : 1.0,
          }).animation({ duration: 140, curve: Curve.EaseOut })
        Column().width(60).height(60).borderRadius(30).backgroundColor($r('app.color.surface_card'))
          .border({ width: 0.6, color: $r('app.color.glass_dock_border') }).shadow({ radius: 16, color: $r('app.color.fluid_aura_soft'), offsetY: 4 })
        SymbolGlyph(this.storeRef.isRunning && !this.storeRef.isPaused ? $r('sys.symbol.waveform') : $r('sys.symbol.mic_fill'))
          .fontSize(24).fontColor([$r('app.color.fluid_blue')])
      }.width(88).height(88).onClick((): void => { this.onStartPrimary(); })

      Text(this.storeRef.isRunning ? (this.storeRef.isPaused ? '已暂停' : '正在听译…') : '准备就绪').fontSize(22).fontWeight(FontWeight.Medium).fontColor($r('sys.color.font_primary'))
      Text(this.getDirectionSubtitle()).fontSize(14).fontColor($r('sys.color.font_secondary'))
      Text(this.storeRef.isRunning ? (this.storeRef.isPaused ? '点击下方播放按钮继续' : '对方说话时会自动显示字幕并播报') : '点击下方按钮开始，全程离线不联网')
        .fontSize(12).fontColor($r('sys.color.font_tertiary')).margin({ top: 2 })
    }.width('100%').height('100%').padding({ left: 32, right: 32, bottom: 96 }).justifyContent(FlexAlign.Center).alignItems(HorizontalAlign.Center)
  }

  @Builder
  private buildSelfNoteItem(record: SubtitleRecord): void {
    Column({ space: 3 }) {
      Text('我（不翻译）').fontSize(11).fontWeight(FontWeight.Medium).fontColor($r('sys.color.font_tertiary'))
      Text(record.originalText).fontSize(this.storeRef.largeSubtitleFont ? 17 : 14).fontColor($r('sys.color.font_secondary'))
        .lineHeight(this.storeRef.largeSubtitleFont ? 25 : 21).width('100%')
    }.width('100%').alignItems(HorizontalAlign.Start).padding({ left: 12, right: 8, top: 6, bottom: 6 })
      .border({ width: { left: 2 }, color: { left: $r('app.color.self_bar_color') } }).onClick((): void => { this.copyText(record.originalText); })
  }

  @Builder
  private buildOtherTrackItem(record: SubtitleRecord): void {
    Column({ space: 6 }) {
      Row({ space: 8 }) {
        if (this.shouldShowSpeakerBadge(record) && record.speakerId !== null) {
          Row({ space: 6 }) {
            Column().width(6).height(6).borderRadius(3).backgroundColor(this.getSpeakerSwatch(record).accentHex)
            Text(this.getSpeakerLabel(record)).fontSize(this.storeRef.largeSubtitleFont ? 13 : 12).fontWeight(FontWeight.Medium).fontColor(this.getSpeakerSwatch(record).accentHex)
          }.padding({ left: 8, right: 9, top: 3, bottom: 3 }).borderRadius(10).backgroundColor($r('app.color.surface_elevated'))
            .onClick((): void => { if (record.speakerId !== null) this.onSelectSpeaker(record.speakerId); })
        } else {
          Text('对方').fontSize(12).fontWeight(FontWeight.Medium).fontColor($r('sys.color.font_tertiary'))
        }

        if (record.isStreamingAsr) Text('实时听写中').fontSize(11).fontWeight(FontWeight.Medium).fontColor($r('app.color.fluid_blue'))
        else if (this.storeRef.playingSubtitleId === record.id) Text('播报中').fontSize(11).fontWeight(FontWeight.Medium).fontColor($r('app.color.fluid_blue'))
        Blank()

        if (!record.isStreamingAsr && record.translatedText !== null && record.translatedText.length > 0) {
          Button() {
            SymbolGlyph($r('sys.symbol.speaker_wave_2')).fontSize(15)
              .fontColor([this.storeRef.playingSubtitleId === record.id ? $r('app.color.fluid_blue') : $r('sys.color.icon_secondary')])
          }.width(28).height(28).type(ButtonType.Circle).backgroundColor(Color.Transparent).onClick((): void => { this.storeRef.replaySubtitle(record); })

          Button() { SymbolGlyph($r('sys.symbol.doc_text')).fontSize(14).fontColor([$r('sys.color.icon_secondary')]) }
            .width(28).height(28).type(ButtonType.Circle).backgroundColor(Color.Transparent).onClick((): void => { this.copyText(record.translatedText ?? ''); })
        }
      }.width('100%').alignItems(VerticalAlign.Center)

      if (record.sentences.length > 0) {
        Column({ space: 10 }) {
          ForEach(record.sentences, (sent: SubtitleSentenceItem) => {
            Column({ space: 3 }) {
              Text(sent.source).fontSize(this.storeRef.largeSubtitleFont ? 16 : 13).fontColor($r('sys.color.font_secondary'))
                .lineHeight(this.storeRef.largeSubtitleFont ? 23 : 19).width('100%')
              if (sent.translation.length > 0) {
                Text(sent.translation).fontSize(this.storeRef.largeSubtitleFont ? 24 : 19).fontWeight(FontWeight.Medium)
                  .fontColor($r('sys.color.font_primary')).lineHeight(this.storeRef.largeSubtitleFont ? 35 : 28).width('100%')
              } else if (sent.state === 'translating') {
                this.buildShimmer('76%', '48%', 13)
              } else if (sent.state === 'failed') {
                Text('翻译失败').fontSize(12).fontColor($r('sys.color.font_tertiary'))
              }
            }.width('100%').alignItems(HorizontalAlign.Start)
              .onClick((): void => { if (sent.translation.length > 0) this.storeRef.replaySentenceText(record.id, sent.translation); })
          }, (sent: SubtitleSentenceItem): string => `${record.id}_${sent.idx}`)

          if (record.isStreamingAsr && record.unstableTail.trim().length > 0) {
            Text(record.unstableTail).fontSize(this.storeRef.largeSubtitleFont ? 16 : 13).fontColor($r('sys.color.font_tertiary'))
              .lineHeight(this.storeRef.largeSubtitleFont ? 23 : 19).width('100%')
          }
        }.width('100%').alignItems(HorizontalAlign.Start)
      } else {
        if (record.isStreamingAsr && record.unstableTail.length > 0) {
          Text() {
            if (record.originalText.length > 0) Span(record.originalText).fontColor($r('sys.color.font_secondary'))
            Span(record.unstableTail).fontColor($r('sys.color.font_tertiary'))
          }.fontSize(this.storeRef.largeSubtitleFont ? 16 : 13).lineHeight(this.storeRef.largeSubtitleFont ? 23 : 19).width('100%')
        } else {
          Text(record.originalText).fontSize(this.storeRef.largeSubtitleFont ? 16 : 13).fontColor($r('sys.color.font_secondary'))
            .lineHeight(this.storeRef.largeSubtitleFont ? 23 : 19).width('100%')
        }
        if (record.translatedText !== null && record.translatedText.length > 0) {
          Text(record.translatedText).fontSize(this.storeRef.largeSubtitleFont ? 24 : 19).fontWeight(FontWeight.Medium)
            .fontColor(record.isStreamingAsr ? $r('sys.color.font_secondary') : $r('sys.color.font_primary'))
            .lineHeight(this.storeRef.largeSubtitleFont ? 35 : 28).width('100%')
        } else if (record.isTranslating && !record.isStreamingAsr) {
          this.buildShimmer('82%', '52%', 14)
        }
      }

      if (this.storeRef.showLatencyDebug && this.formatLatencyLine(record).length > 0) {
        Text(this.formatLatencyLine(record)).fontSize(11).fontColor($r('sys.color.font_tertiary')).margin({ top: 2 })
      }
    }.width('100%').alignItems(HorizontalAlign.Start).padding({ left: 13, right: 10, top: 10, bottom: 10 })
      .border({ width: { left: 3 }, color: { left: this.shouldShowSpeakerBadge(record) ? this.getSpeakerSwatch(record).accentHex : $r('app.color.fluid_blue') } })
      .borderRadius({ topRight: 14, bottomRight: 14 })
      .backgroundColor(this.storeRef.playingSubtitleId === record.id ? $r('app.color.playing_highlight_bg') : Color.Transparent)
      .animation({ duration: 220, curve: Curve.EaseOut })
      .onClick((): void => { if (record.translatedText !== null && record.translatedText.length > 0) this.storeRef.replaySubtitle(record); })
  }

  build() {
    Stack({ alignContent: Alignment.BottomEnd }) {
      if (!this.storeRef.interpretationModelsInstalled && this.storeRef.subtitles.length === 0) {
        this.buildModelSetupEmptyState()
      } else if (this.storeRef.subtitles.length === 0) {
        this.buildReadyEmptyState()
      } else {
        List({ space: 14, scroller: this.scroller }) {
          ForEach(this.storeRef.subtitles, (record: SubtitleRecord) => {
            ListItem() { if (record.role === 'SELF') this.buildSelfNoteItem(record); else this.buildOtherTrackItem(record); }
          }, (record: SubtitleRecord): string => String(record.id))
        }.width('100%').height('100%').scrollBar(BarState.Off).edgeEffect(EdgeEffect.Spring)
          .padding({ left: 16, right: 16, top: 104, bottom: 156 })
          .onScrollIndex((_start: number, end: number): void => { const t: number = this.storeRef.subtitles.length; this.isNearBottom = t === 0 || end >= t - 2; })
      }

      if (this.storeRef.subtitles.length > 0 && !this.isNearBottom) {
        Button() {
          Row({ space: 5 }) {
            SymbolGlyph($r('sys.symbol.arrow_down')).fontSize(13).fontColor([$r('app.color.fluid_blue')])
            Text('回到最新').fontSize(12).fontWeight(FontWeight.Medium).fontColor($r('app.color.fluid_blue'))
          }.padding({ left: 12, right: 14 })
        }.height(34).type(ButtonType.Capsule).backgroundColor($r('app.color.glass_dock_bg'))
          .border({ width: 0.6, color: $r('app.color.glass_dock_border') }).shadow({ radius: 14, color: '#18000000', offsetY: 4 })
          .margin({ right: 20, bottom: 128 }).onClick((): void => { this.scrollToLatest(); })
      }
    }.width('100%').height('100%')
  }
}
