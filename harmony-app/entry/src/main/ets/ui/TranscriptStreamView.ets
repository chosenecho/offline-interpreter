import { pasteboard } from '@kit.BasicServicesKit';
import {
  SUPPORTED_LANGUAGES, LanguageOption, getSpeakerDisplayName, SessionSpeakerItem, SPEAKER_PALETTE,
  SpeakerColorSwatch, SubtitleRecord, SubtitleSentenceItem,
} from '../model/InterpreterModels';

@ComponentV2
export struct TranscriptStreamView {
  @Param onSelectSpeaker: (speakerId: string) => void = (_id: string): void => {};
  @Param streamId: string = '';
  @Param records: SubtitleRecord[] = [];
  @Param preview: boolean = false;
  @Param speakerProfiles: SessionSpeakerItem[] = [];
  @Param playingSubtitleId: number | null = null;
  @Param largeSubtitleFont: boolean = false;
  @Param showLatencyDebug: boolean = false;
  @Param onReplay: (id: number, text: string) => void = (_id: number, _text: string): void => {};

  @Local isNearBottom: boolean = true;
  @Local shimmerTick: number = 0;

  private readonly scroller: Scroller = new Scroller();
  private scrollTimerId: number = -1;
  private shimmerTimerId: number = -1;

  aboutToAppear(): void {
    this.syncShimmerTimer();
    if (this.records.length > 0) this.scrollToLatest();
  }
  aboutToDisappear(): void {
    this.stopShimmerTimer();
    if (this.scrollTimerId >= 0) clearTimeout(this.scrollTimerId);
  }

  @Computed
  get hasTranslatingSkeleton(): boolean {
    const items: SubtitleRecord[] = this.records;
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
    const list: SubtitleRecord[] = this.records;
    if (list.length === 0) return '0';
    const last: SubtitleRecord = list[list.length - 1];
    return `${list.length}_${last.id}_${last.sentences.length}_${last.originalText.length}_${last.unstableTail.length}_${last.translatedText !== null ? last.translatedText.length : 0}`;
  }

  @Monitor('streamId')
  onStreamChanged(): void {
    this.isNearBottom = true;
    if (this.records.length > 0) this.scrollToLatest();
  }

  @Monitor('streamTailSignature')
  onStreamTailChanged(): void {
    if (this.records.length === 0) this.isNearBottom = true;
    else if (this.isNearBottom) this.scrollToLatest();
  }

  private scrollToLatest(): void {
    this.isNearBottom = true;
    if (this.scrollTimerId >= 0) return;
    this.scrollTimerId = setTimeout((): void => {
      this.scrollTimerId = -1;
      if (this.records.length > 0 && this.isNearBottom) this.scroller.scrollEdge(Edge.Bottom);
    }, 24);
  }

  private shimmerOpacity(): number { return 0.36 + (Math.sin((this.shimmerTick * Math.PI) / 4) + 1) * 0.22; }

  private languageLabel(code: string): string {
    const lang = SUPPORTED_LANGUAGES.find((item: LanguageOption): boolean => item.code === code.toLowerCase());
    return lang === undefined ? '' : lang.displayName;
  }

  private findSpeakerProfile(speakerId: string | null): SessionSpeakerItem | null {
    if (speakerId === null) return null;
    return this.speakerProfiles.find((p: SessionSpeakerItem): boolean => p.id === speakerId) ?? null;
  }

  private shouldShowSpeakerBadge(record: SubtitleRecord): boolean {
    if (record.role !== 'OTHER') return false;
    if (this.speakerProfiles.length >= 2) return true;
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
      this.getUIContext().getPromptAction().showToast({ message: '已复制到剪贴板' });
    } catch (_e) { this.getUIContext().getPromptAction().showToast({ message: '复制失败' }); }
  }

  @Builder
  private buildShimmer(w1: string, w2: string, h: number): void {
    Column({ space: h === 13 ? 6 : 7 }) {
      Row().width(w1).height(h).borderRadius(Math.floor(h / 2)).backgroundColor($r('app.color.shimmer_base')).opacity(this.shimmerOpacity())
      Row().width(w2).height(h).borderRadius(Math.floor(h / 2)).backgroundColor($r('app.color.shimmer_base')).opacity(this.shimmerOpacity() * 0.8)
    }.width('100%').alignItems(HorizontalAlign.Start).padding({ top: 3, bottom: 2 })
  }

  @Builder
  private copyMenu(record: SubtitleRecord): void {
    Menu() {
      if (record.role !== 'SELF' && record.translatedText !== null && record.translatedText.length > 0) {
        MenuItem({ content: '复制译文' }).onClick((): void => { this.copyText(record.translatedText ?? ''); })
      }
      MenuItem({ content: '复制原文' }).onClick((): void => { this.copyText(record.originalText + record.unstableTail); })
    }
  }

  @Builder
  private buildSelfNoteItem(record: SubtitleRecord): void {
    Row() {
      Column({ space: 5 }) {
        Text('我 · 已跳过播报').fontSize(12).fontColor($r('sys.color.font_secondary'))
        Text(record.originalText + record.unstableTail).fontSize(this.largeSubtitleFont ? 18 : 15)
          .fontColor($r('sys.color.font_primary')).lineHeight(this.largeSubtitleFont ? 26 : 22)
      }.constraintSize({ maxWidth: '84%' }).padding({ left: 16, right: 16, top: 12, bottom: 12 })
        .alignItems(HorizontalAlign.End).borderRadius({ topLeft: 20, topRight: 6, bottomLeft: 20, bottomRight: 20 })
        .backgroundColor($r('app.color.surface_elevated'))
        .bindContextMenu(this.copyMenu(record), ResponseType.LongPress)
    }.width('100%').justifyContent(FlexAlign.End)
  }

  @Builder
  private buildOtherTrackItem(record: SubtitleRecord): void {
    Column({ space: 6 }) {
      Row({ space: 8 }) {
        if (this.shouldShowSpeakerBadge(record) && record.speakerId !== null) {
          Row({ space: 6 }) {
            Column().width(6).height(6).borderRadius(3).backgroundColor(this.getSpeakerSwatch(record).accentHex)
            Text(this.getSpeakerLabel(record)).fontSize(this.largeSubtitleFont ? 13 : 12).fontWeight(FontWeight.Medium).fontColor(this.getSpeakerSwatch(record).accentHex)
              .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis }).flexShrink(1)
          }.padding({ left: 8, right: 9, top: 3, bottom: 3 }).borderRadius(10).backgroundColor($r('app.color.surface_elevated')).flexShrink(1)
            .onClick((): void => { if (record.speakerId !== null) this.onSelectSpeaker(record.speakerId); })
        } else {
          Column().width(7).height(7).borderRadius(4).backgroundColor($r('app.color.fluid_cyan'))
          Text('对方').fontSize(13).fontWeight(FontWeight.Medium).fontColor($r('sys.color.font_secondary'))
        }

        if (this.languageLabel(record.detectedLang).length > 0) {
          Text(this.languageLabel(record.detectedLang)).fontSize(12).fontColor($r('sys.color.font_secondary'))
        }
        if (record.isStreamingAsr) Text('实时听写中').fontSize(11).fontWeight(FontWeight.Medium).fontColor($r('app.color.fluid_blue'))
        else if (!this.preview && this.playingSubtitleId === record.id) Text('播报中').fontSize(11).fontWeight(FontWeight.Medium).fontColor($r('app.color.fluid_blue'))
        Blank()

        if (!this.preview && !record.isStreamingAsr && record.translatedText !== null && record.translatedText.length > 0) {
          Button() {
            SymbolGlyph($r('sys.symbol.speaker_wave_2')).fontSize(15)
              .fontColor([!this.preview && this.playingSubtitleId === record.id ? $r('app.color.fluid_blue') : $r('sys.color.icon_secondary')])
          }.width(36).height(36).type(ButtonType.Circle).backgroundColor(Color.Transparent).accessibilityText('重播译文')
            .onClick((): void => { this.onReplay(record.id, record.translatedText ?? ''); })
        }
      }.width('100%').alignItems(VerticalAlign.Center)

      if (record.sentences.length > 0) {
        Column({ space: 10 }) {
          ForEach(record.sentences, (sent: SubtitleSentenceItem) => {
            Column({ space: 3 }) {
              if (sent.translation.length > 0) {
                Text(sent.translation).fontSize(this.largeSubtitleFont ? 23 : 18).fontWeight(FontWeight.Bold)
                  .fontColor($r('sys.color.font_primary')).lineHeight(this.largeSubtitleFont ? 35 : 28).width('100%')
              } else if (sent.state === 'translating') {
                this.buildShimmer('76%', '48%', 13)
              } else if (sent.state === 'failed') {
                Text('翻译失败').fontSize(12).fontColor($r('sys.color.font_tertiary'))
              }
              Text(sent.source).fontSize(this.largeSubtitleFont ? 16 : 13).fontColor($r('sys.color.font_secondary'))
                .lineHeight(this.largeSubtitleFont ? 23 : 19).width('100%')
            }.width('100%').alignItems(HorizontalAlign.Start)
              .onClick((): void => { if (sent.translation.length > 0) this.onReplay(record.id, sent.translation); })
          }, (sent: SubtitleSentenceItem): string => `${record.id}_${sent.idx}`)

          if (record.isStreamingAsr && record.unstableTail.trim().length > 0) {
            Text(record.unstableTail).fontSize(this.largeSubtitleFont ? 16 : 13).fontColor($r('sys.color.font_tertiary'))
              .lineHeight(this.largeSubtitleFont ? 23 : 19).width('100%')
          }
        }.width('100%').alignItems(HorizontalAlign.Start)
      } else {
        if (record.translatedText !== null && record.translatedText.length > 0) {
          Text(record.translatedText).fontSize(this.largeSubtitleFont ? 23 : 18).fontWeight(FontWeight.Bold)
            .fontColor(record.isStreamingAsr ? $r('sys.color.font_secondary') : $r('sys.color.font_primary'))
            .lineHeight(this.largeSubtitleFont ? 35 : 28).width('100%')
        } else if (record.isTranslating && !record.isStreamingAsr) {
          this.buildShimmer('82%', '52%', 14)
        }
        if (record.isStreamingAsr && record.unstableTail.length > 0) {
          Text() {
            if (record.originalText.length > 0) Span(record.originalText).fontColor($r('sys.color.font_secondary'))
            Span(record.unstableTail).fontColor($r('sys.color.font_tertiary'))
          }.fontSize(this.largeSubtitleFont ? 16 : 13).lineHeight(this.largeSubtitleFont ? 23 : 19).width('100%')
        } else {
          Text(record.originalText).fontSize(this.largeSubtitleFont ? 16 : 13).fontColor($r('sys.color.font_secondary'))
            .lineHeight(this.largeSubtitleFont ? 23 : 19).width('100%')
        }
      }

      if (this.showLatencyDebug && this.formatLatencyLine(record).length > 0) {
        Text(this.formatLatencyLine(record)).fontSize(11).fontColor($r('sys.color.font_tertiary')).margin({ top: 2 })
      }
    }.width('100%').alignItems(HorizontalAlign.Start).padding({ left: 16, right: 16, top: 12, bottom: 16 })
      .borderRadius({ topLeft: 6, topRight: 20, bottomLeft: 20, bottomRight: 20 })
      .backgroundColor(!this.preview && this.playingSubtitleId === record.id ?
        $r('app.color.playing_highlight_bg') : $r('app.color.surface_card'))
      .border({ width: 0.5, color: $r('app.color.hairline_divider') })
      .bindContextMenu(this.copyMenu(record), ResponseType.LongPress)
      .onClick((): void => { if (record.translatedText !== null && record.translatedText.length > 0) this.onReplay(record.id, record.translatedText); })
  }

  build() {
    Stack({ alignContent: Alignment.BottomEnd }) {
      if (this.records.length === 0) {
        Text('示例字幕已清空').fontSize(16).fontColor($r('sys.color.font_secondary')).textAlign(TextAlign.Center)
          .width('100%').height('100%')
      } else {
        List({ space: 14, scroller: this.scroller }) {
          ForEach(this.records, (record: SubtitleRecord) => {
            ListItem() { if (record.role === 'SELF') this.buildSelfNoteItem(record); else this.buildOtherTrackItem(record); }
          }, (record: SubtitleRecord): string => `${this.streamId}_${record.id}`)
        }.width('100%').height('100%').scrollBar(BarState.Off).edgeEffect(EdgeEffect.Spring)
          .padding({ left: 16, right: 16, top: 10, bottom: 14 })
          .onDidScroll((offset: number, state: ScrollState): void => {
            if (state === ScrollState.Scroll && offset < 0) this.isNearBottom = false;
          })
          .onReachEnd((): void => { this.isNearBottom = true; })
      }

      if (this.records.length > 0 && !this.isNearBottom) {
        Button() {
          Row({ space: 5 }) {
            SymbolGlyph($r('sys.symbol.arrow_down')).fontSize(13).fontColor([$r('app.color.fluid_blue')])
            Text('回到最新').fontSize(12).fontWeight(FontWeight.Medium).fontColor($r('app.color.fluid_blue'))
          }.padding({ left: 12, right: 14 })
        }.height(34).type(ButtonType.Capsule).backgroundColor($r('app.color.glass_dock_bg'))
          .border({ width: 0.6, color: $r('app.color.glass_dock_border') }).shadow({ radius: 14, color: '#18000000', offsetY: 4 })
          .margin({ right: 20, bottom: 14 }).onClick((): void => { this.scrollToLatest(); })
      }
    }.width('100%').height('100%')
  }
}
