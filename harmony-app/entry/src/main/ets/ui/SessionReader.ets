import { UiTokens, speakerTint } from './theme/UiTokens';
import { PlaybackButton } from './PlaybackButton';
import { supportsOfflineSpeech, findLanguageOption, getSpeakerDisplayName, SessionSpeakerItem, StoredSessionPayload, StoredSubtitleItem } from '../model/InterpreterModels';
import { matchLines, SessionHit } from '../model/SessionLibrary';
import { formatSessionDuration } from '../model/SessionUtils';
import { interpreterStore } from '../viewmodel/InterpreterState';

@ComponentV2
export struct SessionExcerpt {
  @Param line: string = '';
  @Param term: string = '';
  @Param lines: number = 2;
  @Param prominent: boolean = false;
  @Param fontPt: number = 14;

  @Computed
  get offsetInText(): number { return this.term ? this.line.toLowerCase().indexOf(this.term.toLowerCase()) : -1; }

  build() {
    Text() {
      if (this.offsetInText < 0) {
        Span(this.line)
      } else {
        Span(this.line.slice(0, this.offsetInText))
        Span(this.line.slice(this.offsetInText, this.offsetInText + this.term.length))
          .fontColor($r('app.color.accent')).fontWeight(FontWeight.Bold)
        Span(this.line.slice(this.offsetInText + this.term.length))
      }
    }.fontSize(this.fontPt).fontWeight(this.prominent ? FontWeight.Medium : FontWeight.Regular)
      .fontColor(this.prominent ? $r('sys.color.font_primary') : $r('sys.color.font_secondary'))
      .maxLines(this.lines).textOverflow({ overflow: TextOverflow.Ellipsis }).width('100%').copyOption(this.lines > 2 ? CopyOptions.LocalDevice : CopyOptions.None)
  }
}

@ComponentV2
export struct LiveSessionLink {
  @Require @Param onReturn: () => void;
  private readonly storeRef = interpreterStore;

  build() {
    Row({ space: 8 }) {
      Column().width(7).height(7).borderRadius(4).backgroundColor($r('app.color.live_indicator'))
      Text(this.storeRef.captureStopPending ? '麦克风待停止' : (this.storeRef.isPaused ? '已暂停' : '正在收音')).flexShrink(1)
        .fontSize(13).fontWeight(FontWeight.Medium).fontColor($r('app.color.action_fill'))
      Text(formatSessionDuration(this.storeRef.sessionElapsedSec)).fontSize(13).fontColor($r('app.color.ink_muted'))
      Blank()
      Text('返回听译').fontSize(14).fontColor($r('app.color.action_fill'))
      SymbolGlyph($r('sys.symbol.chevron_right')).fontSize(14).fontColor([$r('app.color.ink_muted')])
    }.width('100%').constraintSize({ minHeight: UiTokens.touch }).padding({ left: 14, right: 14, top: 6, bottom: 6 }).borderRadius(16)
      .backgroundColor($r('app.color.playing_highlight_bg')).onClick(this.onReturn)
  }
}

@ComponentV2
export struct SessionReader {
  @Require @Param payload: StoredSessionPayload;
  @Require @Param onBack: () => void;
  @Require @Param onReturn: () => void;
  @Require @Param onMore: () => void;
  @Require @Param onContinue: (listen: boolean) => void;
  @Param term: string = '';
  @Local keyword: string = '';
  @Local finding: boolean = false;
  @Local bilingual: boolean = true;
  aboutToAppear(): void {
    this.keyword = this.term;
    this.finding = this.term.length > 0;
  }

  aboutToDisappear(): void {
    if (this.storeRef.playback.sentenceKey.startsWith('history/' + this.payload.meta.id + '/')) this.storeRef.stopPlayback();
  }

  private changeQuery(query: string): void {
    this.cursor = 0;
    this.keyword = query;
    if (query.trim()) { this.bilingual = true; this.move(0); }
  }

  private play(sub: StoredSubtitleItem): void {
    const key: string = 'history/' + this.payload.meta.id + '/' + sub.id;
    if (this.storeRef.playback.sentenceKey === key) this.storeRef.stopPlayback();
    else void this.storeRef.replaySentenceText(sub.id, sub.translatedText ?? '', key, this.payload.meta.targetLangCode);
  }

  @Local cursor: number = 0;
  private readonly scroller: Scroller = new Scroller();
  private readonly storeRef = interpreterStore;

  @Computed
  get hits(): SessionHit[] { return matchLines(this.payload.subtitles, this.keyword); }

  private clock(ms: number): string {
    const time: Date = new Date(ms);
    return [time.getHours(), time.getMinutes(), time.getSeconds()].map((n: number): string => n < 10 ? '0' + n : String(n)).join(':');
  }

  private dateLabel(ms: number): string {
    const date: Date = new Date(ms);
    return date.getFullYear() + '年' + (date.getMonth() + 1) + '月' + date.getDate() + '日';
  }

  private speakerProfile(sub: StoredSubtitleItem): SessionSpeakerItem | undefined {
    return this.payload.speakers.find((item: SessionSpeakerItem): boolean => item.id === sub.speakerId);
  }

  private speaker(sub: StoredSubtitleItem): string {
    if (sub.role === 'SELF') return '我';
    const speaker = this.speakerProfile(sub);
    return speaker ? getSpeakerDisplayName(speaker) : '对方';
  }

  private move(step: number): void {
    if (!this.hits.length) return;
    this.cursor = (this.cursor + step + this.hits.length) % this.hits.length;
    this.scroller.scrollToIndex(this.hits[this.cursor].index, false, ScrollAlign.START);
  }

  build() {
    Column() {
      Column({ space: 12 }) {
        Row({ space: 10 }) {
          Button() { SymbolGlyph($r('sys.symbol.chevron_left')).fontSize(19).fontColor([$r('sys.color.icon_primary')]) }
            .width(44).height(44).backgroundColor($r('app.color.surface_card'))
            .border({ width: 0.6, color: $r('app.color.hairline_divider') }).accessibilityText('返回记录').onClick(this.onBack)
          Column({ space: 3 }) {
            Text(this.payload.meta.title).fontSize(18).fontWeight(FontWeight.Bold).fontColor($r('sys.color.font_primary'))
              .maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
            Text(this.dateLabel(this.payload.meta.createdAtMs) + ' · ' + findLanguageOption(this.payload.meta.targetLangCode).displayName + ' · ' +
              this.payload.subtitles.length + ' 条').fontSize(13).fontColor($r('app.color.ink_muted'))
          }.layoutWeight(1).alignItems(HorizontalAlign.Start)
          Button() { SymbolGlyph($r('sys.symbol.magnifyingglass')).fontSize(18).fontColor([$r('sys.color.icon_primary')]) }
            .width(44).height(44).accessibilityText('搜索这场对话').backgroundColor($r('app.color.surface_card'))
            .border({ width: 0.6, color: $r('app.color.hairline_divider') })
            .onClick((): void => { this.finding = !this.finding; if (!this.finding) this.changeQuery(''); })
        }.width('100%')
        if (this.finding) {
          TextInput({ text: this.keyword, placeholder: '搜索这场对话' }).constraintSize({ minHeight: UiTokens.touch }).backgroundColor($r('app.color.surface_card'))
            .border({ width: 0.6, color: $r('app.color.hairline_divider') }).cancelButton({ style: CancelButtonStyle.INPUT })
            .onChange((v: string): void => { this.changeQuery(v); })
        }
        Row({ space: 6 }) {
          Button(this.bilingual ? '仅看译文' : '显示双语').layoutWeight(1).constraintSize({ minHeight: UiTokens.touch }).padding({ left: 4, right: 4 }).maxFontScale(1.5).fontSize(13).fontColor($r('app.color.ink_muted'))
            .backgroundColor($r('app.color.surface_card'))
            .border({ width: 0.6, color: $r('app.color.hairline_divider') }).onClick((): void => { this.bilingual = !this.bilingual; })
          Button('复制双语').layoutWeight(1).constraintSize({ minHeight: UiTokens.touch }).padding({ left: 4, right: 4 }).maxFontScale(1.5).fontSize(13).fontColor($r('app.color.ink_muted')).backgroundColor($r('app.color.surface_card'))
            .border({ width: 0.6, color: $r('app.color.hairline_divider') })
            .onClick((): void => { void this.storeRef.copySessionToClipboard(this.payload.meta.id, 'BILINGUAL'); })
          Button('更多操作').layoutWeight(1).constraintSize({ minHeight: UiTokens.touch }).padding({ left: 4, right: 4 }).maxFontScale(1.5).fontSize(13)
            .fontColor($r('app.color.ink_muted')).backgroundColor(Color.Transparent).onClick(this.onMore)
        }.width('100%')
        if (this.storeRef.isRunning || this.storeRef.captureStopPending) {
          LiveSessionLink({ onReturn: this.onReturn })
        }
        if (this.keyword.trim() && !this.hits.length) {
          Text('没有匹配的字幕').fontSize(13).fontColor($r('app.color.ink_muted'))
        }
        if (this.hits.length > 0) {
          Row({ space: 8 }) {
            Text('匹配字幕  ' + (this.cursor + 1) + ' / ' + this.hits.length).fontSize(13).fontColor($r('app.color.ink_muted')).layoutWeight(1)
            Button('上一条').constraintSize({ minHeight: UiTokens.touch }).padding({ left: 10, right: 10 }).fontSize(13).fontColor($r('app.color.action_fill')).backgroundColor($r('app.color.surface_card'))
            .border({ width: 0.6, color: $r('app.color.hairline_divider') }).onClick((): void => this.move(-1))
            Button('下一条').constraintSize({ minHeight: UiTokens.touch }).padding({ left: 10, right: 10 }).fontSize(13).fontColor($r('app.color.action_fill')).backgroundColor($r('app.color.surface_card'))
            .border({ width: 0.6, color: $r('app.color.hairline_divider') }).onClick((): void => this.move(1))
          }.width('100%')
        }
        List({ space: 10, scroller: this.scroller, initialIndex: this.hits.length ? this.hits[0].index : 0 }) {
          ForEach(this.payload.subtitles, (sub: StoredSubtitleItem, index: number) => {
            ListItem() {
              Column({ space: 7 }) {
                Row({ space: 6 }) {
                  if (sub.role !== 'SELF' && this.speakerProfile(sub)) {
                    Column().width(9).height(9).borderRadius(5)
                      .backgroundColor(speakerTint(this.speakerProfile(sub)?.colorIndex ?? 0))
                  }
                  Text(this.speaker(sub) + ' · ' + this.clock(sub.timestampMs))
                    .fontSize(12).fontColor($r('app.color.ink_muted')).layoutWeight(1)
                  if (sub.translatedText && supportsOfflineSpeech(this.payload.meta.targetLangCode)) {
                    PlaybackButton({ label: '朗读译文', controlId: 'history_play_' + sub.id,
                      active: this.storeRef.playback.sentenceKey === 'history/' + this.payload.meta.id + '/' + sub.id,
                      activate: (): void => { this.play(sub); } })
                  }
                }.width('100%')
                if (this.bilingual || (this.keyword.trim() && sub.originalText.toLowerCase().includes(this.keyword.trim().toLowerCase())) || !sub.translatedText || sub.translatedText === sub.originalText) {
                  SessionExcerpt({ line: sub.originalText, term: this.keyword.trim(), prominent: !sub.translatedText, lines: 1000, fontPt: 16 })
                }
                if (sub.translatedText && sub.translatedText !== sub.originalText) {
                  SessionExcerpt({ line: sub.translatedText ?? '', term: this.keyword.trim(), prominent: true, lines: 1000, fontPt: 17 })
                }
              }.width('100%').alignItems(HorizontalAlign.Start).padding(UiTokens.gutter).borderRadius(UiTokens.radius)
                .border({ width: 0.6, color: $r('app.color.hairline_divider') })
                .backgroundColor(this.hits.length && this.hits[this.cursor].index === index ?
                  $r('app.color.playing_highlight_bg') : $r('app.color.surface_card'))
            }
          }, (sub: StoredSubtitleItem, index: number): string => sub.id + '_' + index)
        }.layoutWeight(1).width('100%').contentEndOffset(UiTokens.bottom)
        if (this.storeRef.transientNotice) {
          Text(this.storeRef.transientNotice).fontSize(13).fontColor($r('sys.color.font_secondary'))
        }
        if (this.payload.meta.id !== this.storeRef.currentSessionId || !this.storeRef.isRunning) {
          Row({ space: 10 }) {
            Button('接着听译').fontSize(15).height(48).layoutWeight(1).backgroundColor($r('app.color.action_fill'))
              .fontColor($r('app.color.canvas_bg')).onClick((): void => { this.onContinue(true); })
          }.width('100%')
        }
      }.padding(UiTokens.gutter).width('100%').constraintSize({ maxWidth: 760 }).height('100%')
    }.width('100%').height('100%').backgroundColor($r('app.color.settings_bg'))
      .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM])
  }
}
