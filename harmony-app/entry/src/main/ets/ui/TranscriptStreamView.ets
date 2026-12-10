import { pasteboard } from '@kit.BasicServicesKit';
import {
  findLanguageOption,
  getSpeakerDisplayName,
  SessionSpeakerItem,
  SPEAKER_PALETTE,
  SpeakerColorSwatch,
  SubtitleRecord,
  SubtitleSentenceItem,
} from '../model/InterpreterModels';
import { InterpreterAppStore, interpreterStore } from '../viewmodel/InterpreterState';

/**
 * 声轨字幕流（TranscriptStreamView）：
 * - 对方发言：左侧 3vp 彩色竖线（直接贴合内容自然高度，绝不撑满整屏）+ 原文小字 + 大字译文 + 点按重播/复制；
 * - 本人发言：左侧极细灰线，仅保留原文记录，不抢视觉；
 * - 智能滚底：监听末尾内容签名，新增与流式译出自动跟底，上翻历史时浮现「回到最新」。
 */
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

  aboutToAppear(): void {
    this.shimmerTimerId = setInterval(() => {
      if (this.hasActiveStreamingOrRunning()) {
        this.shimmerTick = (this.shimmerTick + 1) % 24;
      }
    }, 110);
  }

  aboutToDisappear(): void {
    if (this.shimmerTimerId >= 0) {
      clearInterval(this.shimmerTimerId);
      this.shimmerTimerId = -1;
    }
  }

  @Computed
  get streamTailSignature(): string {
    const list: SubtitleRecord[] = this.storeRef.subtitles;
    if (list.length === 0) {
      return '0';
    }
    const last: SubtitleRecord = list[list.length - 1];
    const transLen: number = last.translatedText !== null ? last.translatedText.length : 0;
    return `${list.length}_${last.id}_${last.sentences.length}_${last.originalText.length}_${last.unstableTail.length}_${transLen}`;
  }

  @Monitor('streamTailSignature')
  onStreamTailChanged(): void {
    if (this.storeRef.subtitles.length > 0 && this.isNearBottom) {
      this.scrollToLatest();
    }
  }

  private hasActiveStreamingOrRunning(): boolean {
    if (this.storeRef.isRunning && !this.storeRef.isPaused) {
      return true;
    }
    const items: SubtitleRecord[] = this.storeRef.subtitles;
    if (items.length === 0) {
      return false;
    }
    return items[items.length - 1].isTranslating;
  }

  private scrollToLatest(): void {
    this.isNearBottom = true;
    setTimeout(() => {
      this.scroller.scrollEdge(Edge.Bottom);
    }, 24);
  }

  private shimmerOpacity(): number {
    return 0.34 + (Math.sin((this.shimmerTick * Math.PI) / 12) + 1) * 0.24;
  }

  private getDownloadPercent(): number {
    if (this.storeRef.totalRequiredMb <= 0) {
      return 0;
    }
    return Math.min(
      100,
      Math.round((this.storeRef.completedRequiredMb * 100) / this.storeRef.totalRequiredMb)
    );
  }

  private getDirectionSubtitle(): string {
    const srcLabel: string = this.storeRef.lockedSourceLang === 'auto'
      ? '自动识别语言'
      : findLanguageOption(this.storeRef.lockedSourceLang).displayName;
    return `${srcLabel} → 译为${this.storeRef.targetLang.displayName}`;
  }

  private findSpeakerProfile(speakerId: string | null): SessionSpeakerItem | null {
    if (speakerId === null) {
      return null;
    }
    const list: SessionSpeakerItem[] = this.storeRef.speakerProfiles;
    for (let i = 0; i < list.length; i++) {
      if (list[i].id === speakerId) {
        return list[i];
      }
    }
    return null;
  }

  private shouldShowSpeakerBadge(record: SubtitleRecord): boolean {
    if (record.role !== 'OTHER') {
      return false;
    }
    if (this.storeRef.speakerProfiles.length >= 2) {
      return true;
    }
    const prof: SessionSpeakerItem | null = this.findSpeakerProfile(record.speakerId);
    return prof !== null && prof.customName !== null && prof.customName.trim().length > 0;
  }

  private getSpeakerLabel(record: SubtitleRecord): string {
    const prof: SessionSpeakerItem | null = this.findSpeakerProfile(record.speakerId);
    if (prof !== null) {
      return getSpeakerDisplayName(prof);
    }
    return '对方';
  }

  private getSpeakerSwatch(record: SubtitleRecord): SpeakerColorSwatch {
    const prof: SessionSpeakerItem | null = this.findSpeakerProfile(record.speakerId);
    const idx: number = prof !== null ? (prof.colorIndex % SPEAKER_PALETTE.length) : 0;
    return SPEAKER_PALETTE[idx];
  }

  private formatLatencyLine(record: SubtitleRecord): string {
    const st = record.stageLatency;
    if (st === null) {
      return record.latencyMs !== null ? `耗时 ${record.latencyMs}ms` : '';
    }
    return `听写 ${st.asrMs}ms · 翻译 ${st.translateMs}ms`;
  }

  private copyText(text: string): void {
    const clean: string = text.trim();
    if (clean.length === 0) {
      return;
    }
    try {
      const data: pasteboard.PasteData = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, clean);
      pasteboard.getSystemPasteboard().setDataSync(data);
      this.storeRef.showTransientNotice('已复制到剪贴板', 'ok', 1500);
    } catch (_e) {
      this.storeRef.showTransientNotice('复制失败', 'warn', 1500);
    }
  }

  @Builder
  private buildModelSetupEmptyState(): void {
    Column({ space: 18 }) {
      Stack({ alignContent: Alignment.Center }) {
        Column()
          .width(88)
          .height(88)
          .borderRadius(44)
          .backgroundColor($r('app.color.fluid_aura_soft'))
        Column()
          .width(62)
          .height(62)
          .borderRadius(31)
          .backgroundColor($r('app.color.surface_card'))
          .border({ width: 0.6, color: $r('app.color.hairline_divider') })
          .shadow({ radius: 18, color: $r('app.color.fluid_aura_soft'), offsetY: 6 })
        SymbolGlyph($r('sys.symbol.translate'))
          .fontSize(26)
          .fontColor([$r('app.color.fluid_blue')])
      }
      .width(88)
      .height(88)

      Column({ space: 6 }) {
        Text('准备离线语音与翻译包')
          .fontSize(21)
          .fontWeight(FontWeight.Medium)
          .fontColor($r('sys.color.font_primary'))
        Text('下载后即可断网使用，录音仅在手机本地处理')
          .fontSize(13)
          .fontColor($r('sys.color.font_secondary'))
          .textAlign(TextAlign.Center)
      }
      .alignItems(HorizontalAlign.Center)

      Column({ space: 10 }) {
        Row() {
          Text(this.storeRef.isDownloadingAny ? '正在下载必需语音包' : '必需语音包进度')
            .fontSize(13)
            .fontWeight(FontWeight.Medium)
            .fontColor($r('sys.color.font_primary'))
          Blank()
          Text(`${this.storeRef.completedRequiredMb} / ${this.storeRef.totalRequiredMb} MB`)
            .fontSize(12)
            .fontColor($r('sys.color.font_secondary'))
        }
        .width('100%')

        Progress({
          value: this.getDownloadPercent(),
          total: 100,
          type: ProgressType.Linear,
        })
          .width('100%')
          .height(6)
          .color($r('app.color.fluid_blue'))
          .backgroundColor($r('app.color.surface_elevated'))

        Button(this.storeRef.isDownloadingAny
          ? `下载中 ${this.getDownloadPercent()}%…`
          : '下载必需语音包')
          .width('100%')
          .height(44)
          .type(ButtonType.Capsule)
          .fontSize(15)
          .fontWeight(FontWeight.Medium)
          .fontColor(Color.White)
          .backgroundColor($r('app.color.fluid_blue'))
          .enabled(!this.storeRef.isDownloadingAny)
          .margin({ top: 4 })
          .onClick(() => {
            this.storeRef.downloadAllRequired();
          })

        Button('查看全部语音包')
          .width('100%')
          .height(38)
          .type(ButtonType.Capsule)
          .fontSize(13)
          .fontWeight(FontWeight.Medium)
          .fontColor($r('sys.color.font_secondary'))
          .backgroundColor(Color.Transparent)
          .onClick(() => {
            this.onOpenModels();
          })
      }
      .width('100%')
      .constraintSize({ maxWidth: 320 })
      .padding(18)
      .borderRadius(22)
      .backgroundColor($r('app.color.surface_card'))
      .border({ width: 0.6, color: $r('app.color.hairline_divider') })
    }
    .width('100%')
    .height('100%')
    .padding({ left: 28, right: 28, bottom: 88 })
    .justifyContent(FlexAlign.Center)
    .alignItems(HorizontalAlign.Center)
  }

  @Builder
  private buildReadyEmptyState(): void {
    Column({ space: 14 }) {
      Stack({ alignContent: Alignment.Center }) {
        Column()
          .width(88)
          .height(88)
          .borderRadius(44)
          .backgroundColor($r('app.color.fluid_aura_soft'))
          .opacity(this.storeRef.isRunning && !this.storeRef.isPaused ? 0.65 : 0.42)
          .scale({
            x: this.storeRef.isRunning && !this.storeRef.isPaused ? (1.0 + this.storeRef.liveAudioLevel * 0.35) : 1.0,
            y: this.storeRef.isRunning && !this.storeRef.isPaused ? (1.0 + this.storeRef.liveAudioLevel * 0.35) : 1.0,
          })
          .animation({ duration: 140, curve: Curve.EaseOut })
        Column()
          .width(60)
          .height(60)
          .borderRadius(30)
          .backgroundColor($r('app.color.surface_card'))
          .border({ width: 0.6, color: $r('app.color.glass_dock_border') })
          .shadow({ radius: 16, color: $r('app.color.fluid_aura_soft'), offsetY: 4 })
        SymbolGlyph(this.storeRef.isRunning && !this.storeRef.isPaused
          ? $r('sys.symbol.waveform')
          : $r('sys.symbol.mic_fill'))
          .fontSize(24)
          .fontColor([$r('app.color.fluid_blue')])
      }
      .width(88)
      .height(88)
      .onClick(() => {
        this.onStartPrimary();
      })

      Text(this.storeRef.isRunning
        ? (this.storeRef.isPaused ? '已暂停' : '正在听译…')
        : '准备就绪')
        .fontSize(22)
        .fontWeight(FontWeight.Medium)
        .fontColor($r('sys.color.font_primary'))

      Text(this.getDirectionSubtitle())
        .fontSize(14)
        .fontColor($r('sys.color.font_secondary'))

      Text(this.storeRef.isRunning
        ? (this.storeRef.isPaused ? '点击下方播放按钮继续' : '对方说话时会自动显示字幕并播报')
        : '点击下方按钮开始，全程离线不联网')
        .fontSize(12)
        .fontColor($r('sys.color.font_tertiary'))
        .margin({ top: 2 })
    }
    .width('100%')
    .height('100%')
    .padding({ left: 32, right: 32, bottom: 96 })
    .justifyContent(FlexAlign.Center)
    .alignItems(HorizontalAlign.Center)
  }

  @Builder
  private buildSelfNoteItem(record: SubtitleRecord): void {
    Column({ space: 3 }) {
      Text('我（不翻译）')
        .fontSize(11)
        .fontWeight(FontWeight.Medium)
        .fontColor($r('sys.color.font_tertiary'))
      Text(record.originalText)
        .fontSize(this.storeRef.largeSubtitleFont ? 17 : 14)
        .fontColor($r('sys.color.font_secondary'))
        .lineHeight(this.storeRef.largeSubtitleFont ? 25 : 21)
        .width('100%')
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
    .padding({ left: 12, right: 8, top: 6, bottom: 6 })
    .border({
      width: { left: 2 },
      color: { left: $r('app.color.self_bar_color') },
    })
    .onClick(() => {
      this.copyText(record.originalText);
    })
  }

  @Builder
  private buildOtherTrackItem(record: SubtitleRecord): void {
    Column({ space: 6 }) {
      // 顶行：发言人标签（可点击编辑/合并）+ 右侧重播与复制
      Row({ space: 8 }) {
        if (this.shouldShowSpeakerBadge(record) && record.speakerId !== null) {
          Row({ space: 6 }) {
            Column()
              .width(6)
              .height(6)
              .borderRadius(3)
              .backgroundColor(this.getSpeakerSwatch(record).accentHex)
            Text(this.getSpeakerLabel(record))
              .fontSize(this.storeRef.largeSubtitleFont ? 13 : 12)
              .fontWeight(FontWeight.Medium)
              .fontColor(this.getSpeakerSwatch(record).accentHex)
          }
          .padding({ left: 8, right: 9, top: 3, bottom: 3 })
          .borderRadius(10)
          .backgroundColor($r('app.color.surface_elevated'))
          .onClick(() => {
            if (record.speakerId !== null) {
              this.onSelectSpeaker(record.speakerId);
            }
          })
        } else {
          Text('对方')
            .fontSize(12)
            .fontWeight(FontWeight.Medium)
            .fontColor($r('sys.color.font_tertiary'))
        }

        if (record.isStreamingAsr) {
          Text('实时听写中')
            .fontSize(11)
            .fontWeight(FontWeight.Medium)
            .fontColor($r('app.color.fluid_blue'))
        } else if (this.storeRef.playingSubtitleId === record.id) {
          Text('播报中')
            .fontSize(11)
            .fontWeight(FontWeight.Medium)
            .fontColor($r('app.color.fluid_blue'))
        }

        Blank()

        if (!record.isStreamingAsr && record.translatedText !== null && record.translatedText.length > 0) {
          Button() {
            SymbolGlyph($r('sys.symbol.speaker_wave_2'))
              .fontSize(15)
              .fontColor([
                this.storeRef.playingSubtitleId === record.id
                  ? $r('app.color.fluid_blue')
                  : $r('sys.color.icon_secondary'),
              ])
          }
          .width(28)
          .height(28)
          .type(ButtonType.Circle)
          .backgroundColor(Color.Transparent)
          .onClick(() => {
            this.storeRef.replaySubtitle(record);
          })

          Button() {
            SymbolGlyph($r('sys.symbol.doc_text'))
              .fontSize(14)
              .fontColor([$r('sys.color.icon_secondary')])
          }
          .width(28)
          .height(28)
          .type(ButtonType.Circle)
          .backgroundColor(Color.Transparent)
          .onClick(() => {
            this.copyText(record.translatedText ?? '');
          })
        }
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)

      // 句级交替展示（英1→中1→英2→中2），末尾带灰字实时听写
      if (record.sentences.length > 0) {
        Column({ space: 10 }) {
          ForEach(
            record.sentences,
            (sent: SubtitleSentenceItem) => {
              Column({ space: 3 }) {
                Text(sent.source)
                  .fontSize(this.storeRef.largeSubtitleFont ? 16 : 13)
                  .fontColor($r('sys.color.font_secondary'))
                  .lineHeight(this.storeRef.largeSubtitleFont ? 23 : 19)
                  .width('100%')

                if (sent.translation.length > 0) {
                  Text(sent.translation)
                    .fontSize(this.storeRef.largeSubtitleFont ? 24 : 19)
                    .fontWeight(FontWeight.Medium)
                    .fontColor($r('sys.color.font_primary'))
                    .lineHeight(this.storeRef.largeSubtitleFont ? 35 : 28)
                    .width('100%')
                } else if (sent.state === 'translating') {
                  Column({ space: 6 }) {
                    Row()
                      .width('76%')
                      .height(13)
                      .borderRadius(6)
                      .backgroundColor($r('app.color.shimmer_base'))
                      .opacity(this.shimmerOpacity())
                    Row()
                      .width('48%')
                      .height(13)
                      .borderRadius(6)
                      .backgroundColor($r('app.color.shimmer_base'))
                      .opacity(this.shimmerOpacity() * 0.8)
                  }
                  .width('100%')
                  .alignItems(HorizontalAlign.Start)
                  .padding({ top: 3, bottom: 2 })
                } else if (sent.state === 'failed') {
                  Text('翻译失败')
                    .fontSize(12)
                    .fontColor($r('sys.color.font_tertiary'))
                }
              }
              .width('100%')
              .alignItems(HorizontalAlign.Start)
              .onClick(() => {
                if (sent.translation.length > 0) {
                  this.storeRef.replaySentenceText(record.id, sent.translation);
                }
              })
            },
            (sent: SubtitleSentenceItem): string => `${record.id}_${sent.idx}`
          )

          if (record.isStreamingAsr && record.unstableTail.trim().length > 0) {
            Text(record.unstableTail)
              .fontSize(this.storeRef.largeSubtitleFont ? 16 : 13)
              .fontColor($r('sys.color.font_tertiary'))
              .lineHeight(this.storeRef.largeSubtitleFont ? 23 : 19)
              .width('100%')
          }
        }
        .width('100%')
        .alignItems(HorizontalAlign.Start)
      } else {
        // 尚无已提交句的实时首句灰字听写或兼容旧记录
        if (record.isStreamingAsr && record.unstableTail.length > 0) {
          Text() {
            if (record.originalText.length > 0) {
              Span(record.originalText)
                .fontColor($r('sys.color.font_secondary'))
            }
            Span(record.unstableTail)
              .fontColor($r('sys.color.font_tertiary'))
          }
          .fontSize(this.storeRef.largeSubtitleFont ? 16 : 13)
          .lineHeight(this.storeRef.largeSubtitleFont ? 23 : 19)
          .width('100%')
        } else {
          Text(record.originalText)
            .fontSize(this.storeRef.largeSubtitleFont ? 16 : 13)
            .fontColor($r('sys.color.font_secondary'))
            .lineHeight(this.storeRef.largeSubtitleFont ? 23 : 19)
            .width('100%')
        }

        if (record.translatedText !== null && record.translatedText.length > 0) {
          Text(record.translatedText)
            .fontSize(this.storeRef.largeSubtitleFont ? 24 : 19)
            .fontWeight(FontWeight.Medium)
            .fontColor(record.isStreamingAsr ? $r('sys.color.font_secondary') : $r('sys.color.font_primary'))
            .lineHeight(this.storeRef.largeSubtitleFont ? 35 : 28)
            .width('100%')
        } else if (record.isTranslating && !record.isStreamingAsr) {
          Column({ space: 7 }) {
            Row()
              .width('82%')
              .height(14)
              .borderRadius(7)
              .backgroundColor($r('app.color.shimmer_base'))
              .opacity(this.shimmerOpacity())
            Row()
              .width('52%')
              .height(14)
              .borderRadius(7)
              .backgroundColor($r('app.color.shimmer_base'))
              .opacity(this.shimmerOpacity() * 0.8)
          }
          .width('100%')
          .alignItems(HorizontalAlign.Start)
          .padding({ top: 4, bottom: 2 })
        }
      }

      if (this.storeRef.showLatencyDebug && this.formatLatencyLine(record).length > 0) {
        Text(this.formatLatencyLine(record))
          .fontSize(11)
          .fontColor($r('sys.color.font_tertiary'))
          .margin({ top: 2 })
      }
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
    .padding({ left: 13, right: 10, top: 10, bottom: 10 })
    .border({
      width: { left: 3 },
      color: {
        left: this.shouldShowSpeakerBadge(record)
          ? this.getSpeakerSwatch(record).accentHex
          : $r('app.color.fluid_blue'),
      },
    })
    .borderRadius({ topRight: 14, bottomRight: 14 })
    .backgroundColor(
      this.storeRef.playingSubtitleId === record.id
        ? $r('app.color.playing_highlight_bg')
        : Color.Transparent
    )
    .animation({ duration: 220, curve: Curve.EaseOut })
    .onClick(() => {
      if (record.translatedText !== null && record.translatedText.length > 0) {
        this.storeRef.replaySubtitle(record);
      }
    })
  }

  build() {
    Stack({ alignContent: Alignment.BottomEnd }) {
      if (!this.storeRef.interpretationModelsInstalled && this.storeRef.subtitles.length === 0) {
        this.buildModelSetupEmptyState()
      } else if (this.storeRef.subtitles.length === 0) {
        this.buildReadyEmptyState()
      } else {
        List({ space: 14, scroller: this.scroller }) {
          ForEach(
            this.storeRef.subtitles,
            (record: SubtitleRecord) => {
              ListItem() {
                if (record.role === 'SELF') {
                  this.buildSelfNoteItem(record)
                } else {
                  this.buildOtherTrackItem(record)
                }
              }
            },
            (record: SubtitleRecord): string => String(record.id)
          )
        }
        .width('100%')
        .height('100%')
        .scrollBar(BarState.Off)
        .edgeEffect(EdgeEffect.Spring)
        .padding({ left: 16, right: 16, top: 104, bottom: 156 })
        .onScrollIndex((_start: number, end: number) => {
          const total: number = this.storeRef.subtitles.length;
          this.isNearBottom = total === 0 || end >= total - 2;
        })
      }

      if (this.storeRef.subtitles.length > 0 && !this.isNearBottom) {
        Button() {
          Row({ space: 5 }) {
            SymbolGlyph($r('sys.symbol.arrow_down'))
              .fontSize(13)
              .fontColor([$r('app.color.fluid_blue')])
            Text('回到最新')
              .fontSize(12)
              .fontWeight(FontWeight.Medium)
              .fontColor($r('app.color.fluid_blue'))
          }
          .padding({ left: 12, right: 14 })
        }
        .height(34)
        .type(ButtonType.Capsule)
        .backgroundColor($r('app.color.glass_dock_bg'))
        .backgroundBlurStyle(BlurStyle.COMPONENT_ULTRA_THICK)
        .border({ width: 0.6, color: $r('app.color.glass_dock_border') })
        .shadow({ radius: 14, color: '#18000000', offsetY: 4 })
        .margin({ right: 20, bottom: 128 })
        .onClick(() => {
          this.scrollToLatest();
        })
      }
    }
    .width('100%')
    .height('100%')
  }
}
