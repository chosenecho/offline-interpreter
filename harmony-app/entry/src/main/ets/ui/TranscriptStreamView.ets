import { LengthMetrics } from '@kit.ArkUI';
import { speakerTint } from './theme/UiTokens';
import { PlaybackButton } from './PlaybackButton';
import { showInterpreterToast } from './UiFeedback';
import { pasteboard } from '@kit.BasicServicesKit';
import {
  getSpeakerDisplayName, SessionSpeakerItem, SubtitleRecord, SubtitleSentenceItem,
} from '../model/InterpreterModels';

// Read @Trace fields during rendering. Primitive @Builder arguments would
// keep the first (often empty) translation when ForEach reuses a row.
class LiveCaption {
  private record: SubtitleRecord;
  private sentence: SubtitleSentenceItem | null;

  constructor(record: SubtitleRecord, sentence: SubtitleSentenceItem | null = null) {
    this.record = record;
    this.sentence = sentence;
  }

  get source(): string { return this.sentence?.source ?? this.record.originalText; }
  get translation(): string { return this.sentence?.translation ?? this.record.translatedText ?? ''; }
  get pending(): boolean {
    return this.sentence !== null ? this.sentence.state === 'translating' :
      this.record.isTranslating && !this.record.isStreamingAsr;
  }
  get failed(): boolean { return this.sentence?.state === 'failed'; }
}

@ComponentV2
export struct TranscriptStreamView {
  @Param onSelectSpeaker: (speakerId: string) => void = (_id: string): void => {};
  @Param streamId: string = '';
  @Param records: SubtitleRecord[] = [];
  @Param bilingual: boolean = true;
  @Param emptyLabel: string = '等待下一句…';
  @Param speechSupported: boolean = false;
  @Param preview: boolean = false;
  @Param speakerProfiles: SessionSpeakerItem[] = [];
  @Param playingSubtitleId: number | null = null;
  @Param largeSubtitleFont: boolean = false;
  @Param showLatencyDebug: boolean = false;
  @Param playingKey: string = '';
  @Param onStop: () => void = (): void => {};
  @Param onReplay: (id: number, text: string, key: string) => void = (_id: number, _text: string, _key: string): void => {};

  @Local seenCount: number = 0;
  @Local isNearBottom: boolean = true;
  @Local opened: string = '';
  private firstVisible: number = 0;
  private anchorTimer: number = -1;

  @Monitor('bilingual', 'largeSubtitleFont')
  onReadingOptionsChanged(): void {
    if (this.bilingual) this.opened = '';
    if (this.records.length === 0) return;
    if (this.isNearBottom) { this.scrollToLatest(); return; }
    const anchor = this.firstVisible;
    const stream = this.streamId;
    if (this.anchorTimer >= 0) clearTimeout(this.anchorTimer);
    this.anchorTimer = setTimeout((): void => {
      this.anchorTimer = -1;
      if (!this.isNearBottom && stream === this.streamId && anchor >= 0 && anchor < this.records.length) {
        this.scroller.scrollToIndex(anchor, false, ScrollAlign.START);
      }
    }, 20);
  }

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
    if (this.anchorTimer >= 0) clearTimeout(this.anchorTimer);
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
    this.opened = '';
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

  private timeLabel(record: SubtitleRecord): string {
    if (this.records.length === 0) return '';
    const start: number = this.preview ? 0 : this.records[0].timestampMs;
    const seconds: number = Math.max(0, Math.floor((record.timestampMs - start) / 1000));
    return Math.floor(seconds / 60).toString().padStart(2, '0') + ':' + (seconds % 60).toString().padStart(2, '0');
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
      showInterpreterToast(this.getUIContext(), '已复制到剪贴板');
    } catch (_e) { showInterpreterToast(this.getUIContext(), '复制失败'); }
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
        Text('我   ' + this.timeLabel(record)).fontSize(12).fontColor($r('app.color.ink_muted'))
        Text(record.originalText + record.unstableTail).fontSize(this.largeSubtitleFont ? 19 : 16)
          .fontColor($r('app.color.action_fill')).lineHeight(this.largeSubtitleFont ? 28 : 24)
      }.constraintSize({ maxWidth: this.largeSubtitleFont ? '90%' : '85%' }).padding({ left: 16, right: 16, top: 12, bottom: 12 })
        .alignItems(HorizontalAlign.Start).borderRadius(20).backgroundColor($r('app.color.surface_elevated'))
        .bindContextMenu(this.copyMenu(record), ResponseType.LongPress)
    }.width('100%').justifyContent(FlexAlign.End)
  }

  @Builder
  private speakerLine(record: SubtitleRecord): void {
    Row({ space: 8 }) {
      if (this.shouldShowSpeakerBadge(record) && record.speakerId !== null) {
        Row({ space: 6 }) {
          Column().width(9).height(9).borderRadius(5)
            .backgroundColor(speakerTint(this.findSpeakerProfile(record.speakerId)?.colorIndex ?? 0))
          Text(this.getSpeakerLabel(record)).fontSize(13).fontColor($r('app.color.ink_muted'))
            .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis }).flexShrink(1)
        }.constraintSize({ minHeight: 44, minWidth: 44 }).flexShrink(1)
          .accessibilityGroup(true).accessibilityText('编辑说话人，' + this.getSpeakerLabel(record))
          .onClick((): void => { if (record.speakerId !== null) this.onSelectSpeaker(record.speakerId); })
      } else {
        Text('对方').fontSize(13).fontColor($r('app.color.ink_muted'))
      }
      Text(this.timeLabel(record)).fontSize(12).fontColor($r('app.color.ink_muted'))
      if (record.isStreamingAsr || this.playingSubtitleId === record.id) {
        Text(this.playingSubtitleId === record.id ? '正在播放' : '听写中').fontSize(12).fontColor($r('app.color.accent'))
      }
    }.width('100%').margin({ bottom: 3 })
  }

  @Builder
  private caption(caption: LiveCaption, id: number, key: string): void {
    Column({ space: 4 }) {
      if (caption.translation.length > 0) {
        Text(caption.translation).fontSize(this.largeSubtitleFont ? 27 : 21).fontWeight(FontWeight.Medium)
          .fontColor($r('app.color.action_fill')).lineHeight(this.largeSubtitleFont ? 39 : 31).width('100%')
          .transition(TransitionEffect.OPACITY.animation({ duration: 120 }))
          .borderRadius(8).backgroundColor(this.playingSubtitleId === id && this.playingKey === key ?
            $r('app.color.playing_highlight_bg') : Color.Transparent)
          .onClick((): void => {
            if (this.playingSubtitleId === id && this.playingKey === key) this.onStop();
            else if (this.speechSupported) this.onReplay(id, caption.translation, key);
          })
      } else if (caption.pending) {
        this.buildShimmer('76%', '48%', 13)
      } else if (caption.failed) {
        Text('翻译失败').fontSize(12).fontColor($r('app.color.accent'))
      }
      if (caption.source.length > 0 && (caption.translation.length === 0 || ((this.bilingual || this.opened === key) && caption.source !== caption.translation))) {
        Text(caption.source).fontSize(this.largeSubtitleFont ? 18 : 15).fontColor($r('app.color.ink_muted'))
          .lineHeight(this.largeSubtitleFont ? 27 : 23).width('100%')
          .transition(TransitionEffect.OPACITY.animation({ duration: 160 }))
      }
      if (!this.bilingual && caption.source.length > 0 && caption.translation.length > 0 && caption.source !== caption.translation) {
        Button() {
          Row({ space: 5 }) {
            Text(this.opened === key ? '收起' : '原文').fontSize(14).fontColor($r('app.color.accent'))
            SymbolGlyph($r('sys.symbol.chevron_down')).fontSize(11).fontColor([$r('app.color.accent')])
              .rotate({ angle: this.opened === key ? 180 : 0 }).animation({ duration: 160 })
          }
        }.height(44).padding({ left: 4, right: 12 }).backgroundColor(Color.Transparent)
          .accessibilityText(this.opened === key ? '收起原文' : '查看原文')
          .onClick((): void => {
            this.getUIContext().animateTo({ duration: 160, curve: Curve.EaseOut }, (): void => {
              this.opened = this.opened === key ? '' : key;
            });
          })
      }
    }.width('100%').alignItems(HorizontalAlign.Start)
  }

  private showHeader(record: SubtitleRecord): boolean {
    const index = this.records.indexOf(record);
    if (index <= 0) return true;
    const last = this.records[index - 1];
    return last.role !== record.role || last.speakerId !== record.speakerId ||
      record.timestampMs - last.timestampMs >= 15000 || index % 5 === 0;
  }

  private replayText(record: SubtitleRecord): string {
    if (record.sentences.length === 0) return (record.translatedText ?? '').trim();
    return record.sentences.map((part: SubtitleSentenceItem): string => part.translation.trim())
      .filter((part: string): boolean => part.length > 0).join(' ');
  }

  @Builder
  private buildOtherTrackItem(record: SubtitleRecord): void {
    Column({ space: 8 }) {
      if (this.showHeader(record) || record.isStreamingAsr) {
        this.speakerLine(record)
      }
      Row({ space: 6 }) {
        Column({ space: 8 }) {
          if (record.sentences.length > 0) {
            ForEach(record.sentences, (sent: SubtitleSentenceItem) => {
              this.caption(new LiveCaption(record, sent),
                record.id, record.id.toString() + '_' + sent.idx.toString())
            }, (sent: SubtitleSentenceItem): string => record.id.toString() + '_' + sent.idx.toString())
          } else {
            this.caption(new LiveCaption(record), record.id, record.id.toString())
          }
        }.layoutWeight(1).alignItems(HorizontalAlign.Start)
        if (!this.preview && this.speechSupported && this.replayText(record).length > 0) {
          PlaybackButton({
            active: this.playingSubtitleId === record.id, controlId: 'replay_' + record.id.toString(),
            label: '播放译文，' + this.replayText(record),
            activate: (): void => {
              if (this.playingSubtitleId === record.id) this.onStop();
              else this.onReplay(record.id, this.replayText(record), '');
            },
          })
        }
      }.width('100%').alignItems(VerticalAlign.Top)
      if (record.isStreamingAsr && record.unstableTail.trim().length > 0) {
        Text(record.unstableTail).fontSize(this.largeSubtitleFont ? 18 : 15).fontColor($r('sys.color.font_tertiary'))
      }
      if (this.showLatencyDebug && this.formatLatencyLine(record).length > 0) {
        Text(this.formatLatencyLine(record)).fontSize(11).fontColor($r('sys.color.font_tertiary'))
      }
    }.width('100%').alignItems(HorizontalAlign.Start).padding({ left: 6, right: 6, top: 4, bottom: 4 })
      .borderRadius(10).backgroundColor(this.playingSubtitleId === record.id && !this.playingKey ? $r('app.color.playing_highlight_bg') : Color.Transparent)
      .bindContextMenu(this.copyMenu(record), ResponseType.LongPress)

  }

  build() {
    Column() {
      if (this.records.length === 0) {
        Text(this.emptyLabel).fontSize(16).fontColor($r('sys.color.font_secondary')).textAlign(TextAlign.Center)
          .width('100%').height('100%')
      } else {
        List({ space: 14, scroller: this.scroller }) {
          ForEach(this.records, (record: SubtitleRecord) => {
            ListItem() { if (record.role === 'SELF') this.buildSelfNoteItem(record); else this.buildOtherTrackItem(record); }
          }, (record: SubtitleRecord): string => `${this.streamId}_${record.id}`)
        }.width('100%').layoutWeight(1).scrollBar(BarState.Off).edgeEffect(EdgeEffect.Spring)
          .padding({ left: 16, right: 16 }).contentStartOffset(16).contentEndOffset(12)
          .fadingEdge(true, { fadingEdgeLength: LengthMetrics.vp(12) })
          .onScrollIndex((first: number): void => { this.firstVisible = first; })
          .onDidScroll((offset: number, state: ScrollState): void => {
            if (state === ScrollState.Scroll && offset < 0 && this.isNearBottom) {
              this.seenCount = this.records.length;
              this.isNearBottom = false;
            }
          })
          .onReachEnd((): void => { this.isNearBottom = true; })
      }

      // Keep a separate slot so scrolling never changes the viewport or hides a line.
      if (this.records.length > 0) {
        Button() {
          Row({ space: 5 }) {
            SymbolGlyph($r('sys.symbol.arrow_down')).fontSize(13).fontColor([$r('app.color.accent')])
            Text(this.records.length > this.seenCount ? (this.records.length - this.seenCount) + ' 条新字幕' : '回到最新').fontSize(12).fontWeight(FontWeight.Medium).fontColor($r('app.color.accent'))
          }.padding({ left: 12, right: 14 })
        }.height(44).type(ButtonType.Capsule).backgroundColor($r('app.color.floating_bg'))
          .border({ width: 0.6, color: $r('app.color.floating_border') }).shadow({ radius: 14, color: '#18000000', offsetY: 4 })
          .visibility(this.isNearBottom ? Visibility.Hidden : Visibility.Visible)
          .margin({ top: 4, bottom: 6 }).onClick((): void => { this.scrollToLatest(); })
      }
    }.width('100%').height('100%')
  }
}
