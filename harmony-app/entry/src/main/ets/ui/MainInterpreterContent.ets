import { pasteboard } from '@kit.BasicServicesKit';
import {
  getSpeakerDisplayName,
  LanguageOption,
  SessionSpeakerItem,
  SPEAKER_PALETTE,
  SpeakerColorSwatch,
  SubtitleRecord,
  SUPPORTED_LANGUAGES,
} from '../model/InterpreterModels';
import { interpreterStore } from '../viewmodel/InterpreterState';
import { FluidVoiceOrb, LiveWaveformStrip, VoiceprintSheetContent } from './FluidVisuals';

@ComponentV2
export struct MainInterpreterContent {
  @Param onOpenSettings: () => void = () => {};
  @Param onOpenModels: () => void = () => {};

  @Local showLangSheet: boolean = false;
  @Local showVoiceprintSheet: boolean = false;
  @Local showSpeakerSheet: boolean = false;
  @Local editingSpeakerId: string = '';
  @Local editingSpeakerInput: string = '';

  @Local stopConfirmPending: boolean = false;
  @Local isNearBottom: boolean = true;
  @Local shimmerPhase: number = 0;

  private stopConfirmTimerId: number = -1;
  private shimmerTimerId: number = -1;
  private lastSubtitleCount: number = 0;
  private listScroller: Scroller = new Scroller();

  aboutToAppear(): void {
    this.shimmerTimerId = setInterval(() => {
      this.shimmerPhase = (this.shimmerPhase + 1) % 20;
    }, 120);
  }

  aboutToDisappear(): void {
    this.clearStopConfirm();
    if (this.shimmerTimerId >= 0) {
      clearInterval(this.shimmerTimerId);
      this.shimmerTimerId = -1;
    }
  }

  private clearStopConfirm(): void {
    if (this.stopConfirmTimerId >= 0) {
      clearTimeout(this.stopConfirmTimerId);
      this.stopConfirmTimerId = -1;
    }
    this.stopConfirmPending = false;
  }

  private handleStopButtonTap(): void {
    if (this.stopConfirmPending) {
      this.clearStopConfirm();
      interpreterStore.stopInterpreting();
      return;
    }
    this.stopConfirmPending = true;
    interpreterStore.triggerHaptic(18);
    if (this.stopConfirmTimerId >= 0) {
      clearTimeout(this.stopConfirmTimerId);
    }
    this.stopConfirmTimerId = setTimeout(() => {
      this.stopConfirmPending = false;
      this.stopConfirmTimerId = -1;
    }, 2400);
  }

  private handleStopLongPress(): void {
    this.clearStopConfirm();
    interpreterStore.stopInterpreting();
  }

  private handlePrimaryOrbTap(): void {
    if (!interpreterStore.requiredModelsReady) {
      if (!interpreterStore.isDownloadingAny) {
        interpreterStore.downloadAllRequired();
      }
      return;
    }
    if (!interpreterStore.isRunning) {
      interpreterStore.startInterpreting();
    } else {
      interpreterStore.togglePause();
    }
  }

  private handleOutputIconTap(): void {
    if (interpreterStore.routeInfo.isHeadphoneConnected) {
      const dev: string = interpreterStore.routeInfo.headphoneName ??
        interpreterStore.routeInfo.headphoneTypeLabel ?? '耳机';
      interpreterStore.showTransientNotice(`当前已连 ${dev} · 私密播报`, 'ok');
    } else {
      interpreterStore.toggleSpeakerPlayback();
    }
  }

  private copyToClipboard(text: string, label: string): void {
    try {
      const data: pasteboard.PasteData = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, text);
      pasteboard.getSystemPasteboard().setDataSync(data);
      interpreterStore.showTransientNotice(`已复制${label}`, 'ok', 1600);
    } catch (_err) {
      interpreterStore.showTransientNotice('复制失败', 'warn', 1600);
    }
  }

  private formatElapsed(sec: number): string {
    const mins: number = Math.floor(sec / 60);
    const rem: number = sec % 60;
    const mStr: string = mins < 10 ? `0${mins}` : `${mins}`;
    const sStr: string = rem < 10 ? `0${rem}` : `${rem}`;
    return `${mStr}:${sStr}`;
  }

  private getDownloadPercent(): number {
    if (interpreterStore.totalRequiredMb <= 0) {
      return 0;
    }
    return Math.min(100, Math.round((interpreterStore.completedRequiredMb * 100) / interpreterStore.totalRequiredMb));
  }

  private findSpeakerProfile(speakerId: string | null): SessionSpeakerItem | null {
    if (speakerId === null) {
      return null;
    }
    const list: SessionSpeakerItem[] = interpreterStore.speakerProfiles;
    for (let i = 0; i < list.length; i++) {
      if (list[i].id === speakerId) {
        return list[i];
      }
    }
    return null;
  }

  private shouldShowSpeakerName(record: SubtitleRecord): boolean {
    if (record.role !== 'OTHER') {
      return false;
    }
    if (interpreterStore.speakerProfiles.length >= 2) {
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

  private openSpeakerManager(speakerId: string): void {
    const prof: SessionSpeakerItem | null = this.findSpeakerProfile(speakerId);
    this.editingSpeakerId = speakerId;
    this.editingSpeakerInput = prof !== null ? getSpeakerDisplayName(prof) : `说话人 ${speakerId}`;
    this.showSpeakerSheet = true;
  }

  private getMergeCandidates(): SessionSpeakerItem[] {
    const out: SessionSpeakerItem[] = [];
    const list: SessionSpeakerItem[] = interpreterStore.speakerProfiles;
    for (let i = 0; i < list.length; i++) {
      if (list[i].id !== this.editingSpeakerId) {
        out.push(list[i]);
      }
    }
    return out;
  }

  private scrollToLatest(): void {
    if (interpreterStore.subtitles.length > 0) {
      this.listScroller.scrollToIndex(interpreterStore.subtitles.length - 1, true, ScrollAlign.END);
      this.isNearBottom = true;
    }
  }

  private maybeAutoScroll(): void {
    const count: number = interpreterStore.subtitles.length;
    if (count > this.lastSubtitleCount && this.isNearBottom) {
      setTimeout(() => {
        if (interpreterStore.subtitles.length > 0) {
          this.listScroller.scrollToIndex(interpreterStore.subtitles.length - 1, true, ScrollAlign.END);
        }
      }, 40);
    }
    this.lastSubtitleCount = count;
  }

  private shimmerOpacity(): number {
    return 0.35 + (Math.sin((this.shimmerPhase * Math.PI) / 10) + 1) * 0.25;
  }

  private formatLatencyLine(record: SubtitleRecord): string {
    const b = record.stageLatency;
    if (b === null) {
      return record.latencyMs !== null ? `${record.latencyMs}ms` : '';
    }
    const tpsText: string =
      b.translateTokensPerSec !== null && b.translateTokensPerSec > 0
        ? ` · ${b.translateTokensPerSec.toFixed(1)} tok/s`
        : '';
    const ttfaText: string = b.totalAudioTtfaMs !== null ? ` · TTFA ${b.totalAudioTtfaMs}ms` : '';
    return `ASR ${b.asrMs}ms · 译 ${b.translateMs}ms${tpsText}${ttfaText}`;
  }

  private async handleSelectLang(opt: LanguageOption): Promise<void> {
    await interpreterStore.selectTargetLang(opt.code);
    this.showLangSheet = false;
    if (!opt.supportsSystemNpuTts && !interpreterStore.modelManager.isKindReady('KOKORO_MULTILINGUAL_TTS')) {
      interpreterStore.showTransientNotice(`${opt.displayName}语音播报可在设置中按需下载语音包`, 'info', 3000);
    } else {
      interpreterStore.showTransientNotice(`目标语已切为 ${opt.displayName}`, 'ok', 1600);
    }
  }

  @Builder
  private buildLangSheet(): void {
    Column({ space: 10 }) {
      Text('翻译成什么语言')
        .fontSize(18)
        .fontWeight(FontWeight.Bold)
        .fontColor($r('sys.color.font_primary'))
        .width('100%')
        .margin({ bottom: 4 })

      ForEach(SUPPORTED_LANGUAGES, (lang: LanguageOption) => {
        Row({ space: 12 }) {
          Column({ space: 2 }) {
            Text(lang.displayName)
              .fontSize(16)
              .fontWeight(FontWeight.Medium)
              .fontColor($r('sys.color.font_primary'))
            Text(lang.supportsSystemNpuTts ? '系统离线语音 · 即开即播' : '支持实时字幕 · 可按需补装语音包')
              .fontSize(12)
              .fontColor($r('sys.color.font_secondary'))
          }
          .alignItems(HorizontalAlign.Start)
          .layoutWeight(1)

          if (interpreterStore.targetLang.code === lang.code) {
            SymbolGlyph($r('sys.symbol.checkmark_circle_fill'))
              .fontSize(22)
              .fontColor([$r('app.color.fluid_blue')])
          }
        }
        .width('100%')
        .padding({ left: 16, right: 16, top: 13, bottom: 13 })
        .borderRadius(16)
        .backgroundColor(
          interpreterStore.targetLang.code === lang.code
            ? $r('app.color.playing_highlight_bg')
            : $r('app.color.surface_card')
        )
        .onClick(() => {
          this.handleSelectLang(lang);
        })
      }, (lang: LanguageOption): string => lang.code)
    }
    .width('100%')
    .padding({ left: 20, right: 20, top: 8, bottom: 32 })
  }

  @Builder
  private buildSpeakerSheet(): void {
    Column({ space: 16 }) {
      Text('说话人名称与合并')
        .fontSize(18)
        .fontWeight(FontWeight.Bold)
        .fontColor($r('sys.color.font_primary'))
        .width('100%')

      Column({ space: 8 }) {
        Text('自定义称呼（同步优化后续代词翻译）')
          .fontSize(12)
          .fontColor($r('sys.color.font_secondary'))
          .width('100%')

        Row({ space: 10 }) {
          TextInput({ text: this.editingSpeakerInput, placeholder: '例如：Alex / 张总' })
            .layoutWeight(1)
            .height(44)
            .backgroundColor($r('app.color.surface_elevated'))
            .onChange((val: string) => {
              this.editingSpeakerInput = val;
            })
          Button('保存')
            .height(44)
            .padding({ left: 20, right: 20 })
            .type(ButtonType.Capsule)
            .backgroundColor($r('app.color.fluid_blue'))
            .fontColor(Color.White)
            .onClick(() => {
              interpreterStore.renameSpeaker(this.editingSpeakerId, this.editingSpeakerInput);
              this.showSpeakerSheet = false;
              interpreterStore.showTransientNotice('已更新说话人名称', 'ok', 1600);
            })
        }
        .width('100%')
      }

      if (this.getMergeCandidates().length > 0) {
        Column({ space: 8 }) {
          Text('其实是同一个人？合并并融合声纹')
            .fontSize(12)
            .fontColor($r('sys.color.font_secondary'))
            .width('100%')

          ForEach(this.getMergeCandidates(), (cand: SessionSpeakerItem) => {
            Row({ space: 10 }) {
              Circle()
                .width(8)
                .height(8)
                .fill(SPEAKER_PALETTE[cand.colorIndex % SPEAKER_PALETTE.length].accentHex)
              Text(`合并至 ${getSpeakerDisplayName(cand)}`)
                .fontSize(15)
                .fontColor($r('sys.color.font_primary'))
                .layoutWeight(1)
              SymbolGlyph($r('sys.symbol.chevron_right'))
                .fontSize(15)
                .fontColor([$r('sys.color.icon_secondary')])
            }
            .width('100%')
            .padding({ left: 16, right: 16, top: 13, bottom: 13 })
            .borderRadius(14)
            .backgroundColor($r('app.color.surface_elevated'))
            .onClick(() => {
              interpreterStore.mergeSpeakers(this.editingSpeakerId, cand.id);
              this.showSpeakerSheet = false;
              interpreterStore.showTransientNotice(`已合并至 ${getSpeakerDisplayName(cand)}`, 'ok', 1800);
            })
          }, (cand: SessionSpeakerItem): string => cand.id)
        }
        .width('100%')
      }
    }
    .width('100%')
    .padding({ left: 20, right: 20, top: 8, bottom: 32 })
  }

  @Builder
  private buildVoiceprintSheet(): void {
    VoiceprintSheetContent({
      onDismiss: (): void => {
        this.showVoiceprintSheet = false;
      },
    })
  }

  @Builder
  private buildParagraphContextMenu(record: SubtitleRecord): void {
    Menu() {
      if (record.translatedText !== null && record.translatedText.length > 0) {
        MenuItem({ content: '复制译文' })
          .onClick(() => {
            this.copyToClipboard(record.translatedText ?? '', '译文');
          })
      }
      MenuItem({ content: '复制原文' })
        .onClick(() => {
          this.copyToClipboard(record.originalText, '原文');
        })
      if (record.role === 'OTHER' && record.translatedText !== null && record.translatedText.length > 0) {
        MenuItem({ content: '播报本段译文' })
          .onClick(() => {
            interpreterStore.replaySubtitle(record);
          })
      }
    }
  }

  /**
   * 无边框连续速记流单段（Q6=B / Q8=A / Q9=A / Q12=A / Q15=A）
   */
  @Builder
  private buildTranscriptSegment(record: SubtitleRecord): void {
    if (record.role === 'SELF') {
      // 本人发言：极简弱化，细竖线 + 浅灰 14fp，绝不抢译文视线
      Row({ space: 10 }) {
        Column()
          .width(2.5)
          .height(22)
          .borderRadius(2)
          .backgroundColor($r('app.color.self_bar_color'))
          .margin({ top: 2 })

        Column({ space: 2 }) {
          Text('我')
            .fontSize(11)
            .fontColor($r('sys.color.font_tertiary'))
          Text(record.originalText)
            .fontSize(interpreterStore.largeSubtitleFont ? 16 : 14)
            .fontColor($r('sys.color.font_secondary'))
            .lineHeight(interpreterStore.largeSubtitleFont ? 24 : 21)
        }
        .alignItems(HorizontalAlign.Start)
        .layoutWeight(1)
      }
      .width('100%')
      .padding({ left: 8, right: 8, top: 4, bottom: 4 })
      .alignItems(VerticalAlign.Top)
      .bindContextMenu(this.buildParagraphContextMenu(record), ResponseType.LongPress)
    } else {
      // 对方译文：无边框通栏排布，译文 20fp 主角 + 原文 13fp 轻衬
      Column({ space: 6 }) {
        // 顶部克制元数据行
        Row({ space: 7 }) {
          Circle()
            .width(6)
            .height(6)
            .fill(this.getSpeakerSwatch(record).accentHex)

          if (this.shouldShowSpeakerName(record)) {
            Text(this.getSpeakerLabel(record))
              .fontSize(12)
              .fontWeight(FontWeight.Medium)
              .fontColor(this.getSpeakerSwatch(record).accentHex)
              .onClick(() => {
                if (record.speakerId !== null) {
                  this.openSpeakerManager(record.speakerId);
                }
              })
          }

          Text(record.detectedLang.toUpperCase())
            .fontSize(11)
            .fontColor($r('sys.color.font_tertiary'))

          if (interpreterStore.playingSubtitleId === record.id) {
            SymbolGlyph($r('sys.symbol.speaker_wave_2'))
              .fontSize(13)
              .fontColor([$r('app.color.fluid_blue')])
              .margin({ left: 2 })
          }
        }
        .width('100%')
        .alignItems(VerticalAlign.Center)

        // 译文正文 / 柔和流体微光占位条
        if (record.isTranslating) {
          Column({ space: 8 }) {
            Column()
              .width('86%')
              .height(18)
              .borderRadius(9)
              .backgroundColor($r('app.color.shimmer_base'))
              .opacity(this.shimmerOpacity())
              .animation({ duration: 240, curve: Curve.EaseInOut })
            Column()
              .width('56%')
              .height(18)
              .borderRadius(9)
              .backgroundColor($r('app.color.shimmer_base'))
              .opacity(this.shimmerOpacity() * 0.8)
              .animation({ duration: 240, curve: Curve.EaseInOut })
          }
          .alignItems(HorizontalAlign.Start)
          .width('100%')
          .padding({ top: 3, bottom: 3 })
        } else if (record.translatedText !== null && record.translatedText.length > 0) {
          Text(record.translatedText)
            .fontSize(interpreterStore.largeSubtitleFont ? 24 : 20)
            .fontWeight(FontWeight.Medium)
            .fontColor($r('sys.color.font_primary'))
            .lineHeight(interpreterStore.largeSubtitleFont ? 34 : 29)
            .width('100%')
        }

        // 原文轻衬
        Text(record.originalText)
          .fontSize(interpreterStore.largeSubtitleFont ? 15 : 13)
          .fontColor($r('sys.color.font_secondary'))
          .lineHeight(interpreterStore.largeSubtitleFont ? 22 : 19)
          .width('100%')

        // 仅在实验室开启调试微标时展示延迟
        if (interpreterStore.showLatencyDebug && this.formatLatencyLine(record).length > 0) {
          Text(this.formatLatencyLine(record))
            .fontSize(11)
            .fontColor($r('sys.color.font_tertiary'))
            .margin({ top: 2 })
        }
      }
      .width('100%')
      .padding({ left: 10, right: 10, top: 8, bottom: 8 })
      .borderRadius(14)
      .backgroundColor(
        interpreterStore.playingSubtitleId === record.id
          ? $r('app.color.playing_highlight_bg')
          : Color.Transparent
      )
      .animation({ duration: 180, curve: Curve.EaseOut })
      .onClick(() => {
        if (record.translatedText !== null && record.translatedText.length > 0) {
          interpreterStore.replaySubtitle(record);
        }
      })
      .bindContextMenu(this.buildParagraphContextMenu(record), ResponseType.LongPress)
    }
  }

  /**
   * 底部悬浮毛玻璃听译舱（Q10=A）
   */
  @Builder
  private buildFloatingGlassDock(): void {
    Column({ space: 10 }) {
      // 上滑浏览历史时的「回到最新」浮胶囊
      if (interpreterStore.subtitles.length > 0 && !this.isNearBottom) {
        Button() {
          Row({ space: 6 }) {
            Text('↓ 回到最新')
              .fontSize(13)
              .fontWeight(FontWeight.Medium)
              .fontColor($r('app.color.fluid_blue'))
          }
          .padding({ left: 14, right: 14 })
        }
        .height(34)
        .type(ButtonType.Capsule)
        .backgroundColor($r('app.color.glass_dock_bg'))
        .backgroundBlurStyle(BlurStyle.COMPONENT_THICK)
        .border({ width: 0.8, color: $r('app.color.glass_dock_border') })
        .shadow({ radius: 14, color: '#18000000', offsetY: 4 })
        .onClick(() => {
          this.scrollToLatest();
        })
      }

      // 停止二次确认轻提示胶囊
      if (this.stopConfirmPending) {
        Text('再点一次结束同传，或长按直接停止')
          .fontSize(12)
          .fontWeight(FontWeight.Medium)
          .fontColor(Color.White)
          .padding({ left: 14, right: 14, top: 7, bottom: 7 })
          .borderRadius(16)
          .backgroundColor($r('app.color.danger_solid'))
          .shadow({ radius: 14, color: '#33E84026', offsetY: 4 })
      }

      // 主操作舱体
      if (!interpreterStore.requiredModelsReady) {
        // 模型未就绪：底部胶囊原地变身平滑下载进度条（Q4=A）
        Stack({ alignContent: Alignment.Start }) {
          Row()
            .width(`${interpreterStore.isDownloadingAny ? Math.max(8, this.getDownloadPercent()) : 100}%`)
            .height('100%')
            .borderRadius(28)
            .linearGradient({
              angle: 90,
              colors: [
                [$r('app.color.fluid_blue'), 0.0],
                [$r('app.color.fluid_cyan'), 1.0],
              ],
            })
            .opacity(interpreterStore.isDownloadingAny ? 0.92 : 1.0)
            .animation({ duration: 220, curve: Curve.EaseOut })

          Row({ space: 8 }) {
            SymbolGlyph($r('sys.symbol.arrow_down_circle'))
              .fontSize(18)
              .fontColor([Color.White])
            Text(interpreterStore.isDownloadingAny
              ? `正在下载离线核心包 ${this.getDownloadPercent()}%`
              : `下载离线核心包（${interpreterStore.totalRequiredMb} MB）`)
              .fontSize(15)
              .fontWeight(FontWeight.Medium)
              .fontColor(Color.White)
          }
          .width('100%')
          .height('100%')
          .justifyContent(FlexAlign.Center)
        }
        .width(268)
        .height(54)
        .borderRadius(27)
        .clip(true)
        .backgroundColor($r('app.color.surface_elevated'))
        .shadow({ radius: 22, color: $r('app.color.fluid_aura_soft'), offsetY: 8 })
        .onClick(() => {
          if (!interpreterStore.isDownloadingAny) {
            interpreterStore.downloadAllRequired();
          }
        })
      } else if (!interpreterStore.isRunning) {
        // 待机态：居中悬浮流光主胶囊
        Button() {
          Row({ space: 9 }) {
            SymbolGlyph($r('sys.symbol.mic_fill'))
              .fontSize(19)
              .fontColor([Color.White])
            Text('开始同传')
              .fontSize(16)
              .fontWeight(FontWeight.Medium)
              .fontColor(Color.White)
          }
          .padding({ left: 32, right: 34 })
        }
        .height(54)
        .type(ButtonType.Capsule)
        .linearGradient({
          angle: 120,
          colors: [
            [$r('app.color.fluid_blue'), 0.0],
            [$r('app.color.fluid_cyan'), 1.0],
          ],
        })
        .shadow({ radius: 24, color: $r('app.color.fluid_aura_soft'), offsetY: 8 })
        .onClick(() => {
          interpreterStore.startInterpreting();
        })
      } else {
        // 听译态：边缘流体呼吸光晕 + 三段式毛玻璃胶囊舱
        Stack({ alignContent: Alignment.Center }) {
          // 舱体周边流体呼吸光晕（随实时 RMS 柔和扩张）
          Row()
            .width(276)
            .height(66)
            .borderRadius(33)
            .linearGradient({
              angle: 90,
              colors: [
                [$r('app.color.fluid_aura_soft'), 0.0],
                [$r('app.color.fluid_cyan_soft'), 0.5],
                [$r('app.color.fluid_aura_soft'), 1.0],
              ],
            })
            .scale({
              x: interpreterStore.isPaused ? 0.96 : (1.0 + interpreterStore.liveAudioLevel * 0.10),
              y: interpreterStore.isPaused ? 0.96 : (1.0 + interpreterStore.liveAudioLevel * 0.16),
            })
            .opacity(interpreterStore.isPaused ? 0.25 : (0.55 + interpreterStore.liveAudioLevel * 0.45))
            .animation({ duration: 120, curve: Curve.EaseOut })

          // 毛玻璃三段舱
          Row({ space: 14 }) {
            // 左：暂停 / 继续
            Button() {
              SymbolGlyph(interpreterStore.isPaused ? $r('sys.symbol.play_fill') : $r('sys.symbol.pause_fill'))
                .fontSize(18)
                .fontColor([$r('app.color.fluid_blue')])
            }
            .width(42)
            .height(42)
            .type(ButtonType.Circle)
            .backgroundColor($r('app.color.surface_elevated'))
            .onClick(() => {
              this.clearStopConfirm();
              interpreterStore.togglePause();
            })

            // 中：实时动态声纹条 + 已听译计时
            Row({ space: 10 }) {
              LiveWaveformStrip({
                audioLevel: interpreterStore.liveAudioLevel,
                isActive: !interpreterStore.isPaused,
                barColor: $r('app.color.fluid_blue'),
                maxBarHeight: 22,
              })
              Text(interpreterStore.isPaused ? '已暂停' : this.formatElapsed(interpreterStore.sessionElapsedSec))
                .fontSize(14)
                .fontWeight(FontWeight.Medium)
                .fontColor(interpreterStore.isPaused ? $r('sys.color.font_secondary') : $r('sys.color.font_primary'))
                .width(46)
                .textAlign(TextAlign.Center)
            }
            .layoutWeight(1)
            .justifyContent(FlexAlign.Center)

            // 右：停止圆钮（轻点二次确认 / 长按 0.4s 立即停止）
            Button() {
              SymbolGlyph($r('sys.symbol.square_fill'))
                .fontSize(15)
                .fontColor([this.stopConfirmPending ? Color.White : $r('app.color.danger_solid')])
            }
            .width(42)
            .height(42)
            .type(ButtonType.Circle)
            .backgroundColor(this.stopConfirmPending ? $r('app.color.danger_solid') : $r('app.color.danger_soft'))
            .onClick(() => {
              this.handleStopButtonTap();
            })
            .gesture(
              LongPressGesture({ duration: 400 })
                .onAction(() => {
                  this.handleStopLongPress();
                })
            )
          }
          .width(264)
          .height(58)
          .padding({ left: 8, right: 8 })
          .borderRadius(29)
          .backgroundColor($r('app.color.glass_dock_bg'))
          .backgroundBlurStyle(BlurStyle.COMPONENT_THICK)
          .border({ width: 0.8, color: $r('app.color.glass_dock_border') })
          .shadow({ radius: 22, color: '#1F000000', offsetY: 8 })
        }
        .width(292)
        .height(74)
      }
    }
    .alignItems(HorizontalAlign.Center)
    .padding({ bottom: 20 })
  }

  build() {
    Stack({ alignContent: Alignment.Bottom }) {
      // 主纵向布局：极简单行顶栏 + 80%+ 字幕/声球画布
      Column() {
        // 1. 极简单行顶栏（Q5=A / Q11=A）
        Row({ space: 8 }) {
          // 左侧：目标语切换胶囊
          Button() {
            Row({ space: 5 }) {
              Text(`译为 ${interpreterStore.targetLang.displayName}`)
                .fontSize(15)
                .fontWeight(FontWeight.Medium)
                .fontColor($r('sys.color.font_primary'))
              SymbolGlyph($r('sys.symbol.chevron_right'))
                .fontSize(13)
                .fontColor([$r('sys.color.icon_secondary')])
                .rotate({ angle: 90 })
            }
            .padding({ left: 15, right: 12 })
          }
          .height(38)
          .type(ButtonType.Capsule)
          .backgroundColor($r('app.color.surface_card'))
          .border({ width: 0.6, color: $r('app.color.hairline_divider') })
          .onClick(() => {
            this.showLangSheet = true;
          })
          .bindSheet(this.showLangSheet, this.buildLangSheet(), {
            detents: [SheetSize.MEDIUM],
            dragBar: true,
            onDisappear: () => {
              this.showLangSheet = false;
            },
          })

          Blank()

          // 右侧 1：音频输出通道按钮（耳机状态 / 一键切外放）
          Button() {
            SymbolGlyph(
              interpreterStore.routeInfo.isHeadphoneConnected
                ? $r('sys.symbol.headphones')
                : (interpreterStore.allowSpeakerPlayback
                  ? $r('sys.symbol.speaker_wave_2')
                  : $r('sys.symbol.speaker_slash'))
            )
              .fontSize(18)
              .fontColor([
                interpreterStore.routeInfo.isHeadphoneConnected
                  ? $r('sys.color.confirm')
                  : (interpreterStore.allowSpeakerPlayback
                    ? $r('app.color.fluid_blue')
                    : $r('sys.color.icon_secondary')),
              ])
          }
          .width(38)
          .height(38)
          .type(ButtonType.Circle)
          .backgroundColor(
            interpreterStore.routeInfo.isHeadphoneConnected || interpreterStore.allowSpeakerPlayback
              ? $r('app.color.playing_highlight_bg')
              : $r('app.color.surface_card')
          )
          .border({ width: 0.6, color: $r('app.color.hairline_divider') })
          .onClick(() => {
            this.handleOutputIconTap();
          })

          // 右侧 2：声纹半窗入口（未录入带微蓝点提醒）
          Stack({ alignContent: Alignment.TopEnd }) {
            Button() {
              SymbolGlyph($r('sys.symbol.waveform'))
                .fontSize(18)
                .fontColor([
                  interpreterStore.hasVoiceprint && interpreterStore.voiceprintEnabled
                    ? $r('app.color.fluid_blue')
                    : $r('sys.color.icon_primary'),
                ])
            }
            .width(38)
            .height(38)
            .type(ButtonType.Circle)
            .backgroundColor($r('app.color.surface_card'))
            .border({ width: 0.6, color: $r('app.color.hairline_divider') })
            .onClick(() => {
              this.showVoiceprintSheet = true;
            })
            .bindSheet(this.showVoiceprintSheet, this.buildVoiceprintSheet(), {
              detents: [SheetSize.MEDIUM, SheetSize.LARGE],
              dragBar: true,
              onDisappear: () => {
                this.showVoiceprintSheet = false;
              },
            })

            if (!interpreterStore.hasVoiceprint) {
              Circle()
                .width(7)
                .height(7)
                .fill($r('app.color.fluid_blue'))
                .margin({ top: 3, right: 3 })
            }
          }
          .width(38)
          .height(38)

          // 右侧 3：设置入口
          Button() {
            SymbolGlyph($r('sys.symbol.gearshape'))
              .fontSize(18)
              .fontColor([$r('sys.color.icon_primary')])
          }
          .width(38)
          .height(38)
          .type(ButtonType.Circle)
          .backgroundColor($r('app.color.surface_card'))
          .border({ width: 0.6, color: $r('app.color.hairline_divider') })
          .onClick(() => {
            this.onOpenSettings();
          })
        }
        .width('100%')
        .padding({ left: 16, right: 16, top: 8, bottom: 8 })

        // 2. 主画布：空态流体声球 OR 无边框连续速记流
        if (interpreterStore.subtitles.length === 0) {
          Column({ space: 18 }) {
            FluidVoiceOrb({
              isRunning: interpreterStore.isRunning,
              isPaused: interpreterStore.isPaused,
              audioLevel: interpreterStore.liveAudioLevel,
              onTapOrb: (): void => {
                this.handlePrimaryOrbTap();
              },
            })

            Column({ space: 6 }) {
              Text(
                interpreterStore.isRunning
                  ? (interpreterStore.isPaused ? '已暂停收音' : '正在聆听…')
                  : '离线同传'
              )
                .fontSize(22)
                .fontWeight(FontWeight.Bold)
                .fontColor($r('sys.color.font_primary'))

              Text(
                interpreterStore.isRunning
                  ? '对方开口后，译文将实时呈现于此'
                  : (interpreterStore.requiredModelsReady
                    ? '轻点声球开始 · 端侧实时转译，零云端上传'
                    : '首次使用请先下载离线核心包')
              )
                .fontSize(13)
                .fontColor($r('sys.color.font_secondary'))
                .textAlign(TextAlign.Center)
                .lineHeight(20)
            }
            .alignItems(HorizontalAlign.Center)
            .padding({ left: 32, right: 32 })
          }
          .width('100%')
          .layoutWeight(1)
          .justifyContent(FlexAlign.Center)
          .padding({ bottom: 96 })
        } else {
          List({ space: 18, scroller: this.listScroller }) {
            // 顶部极简会话信息与清空入口（滚到顶自然露出）
            ListItem() {
              Row() {
                if (interpreterStore.speakerProfiles.length >= 2) {
                  Text(`已自动区分 ${interpreterStore.speakerProfiles.length} 位对方 · 轻点名字可改名或合并`)
                    .fontSize(12)
                    .fontColor($r('sys.color.font_tertiary'))
                    .layoutWeight(1)
                } else {
                  Text('轻点段落重播 · 长按复制')
                    .fontSize(12)
                    .fontColor($r('sys.color.font_tertiary'))
                    .layoutWeight(1)
                }

                Text('清空')
                  .fontSize(12)
                  .fontWeight(FontWeight.Medium)
                  .fontColor($r('sys.color.font_secondary'))
                  .padding({ left: 10, right: 4, top: 4, bottom: 4 })
                  .onClick(() => {
                    interpreterStore.clearSubtitlesWithUndo();
                  })
              }
              .width('100%')
              .padding({ left: 10, right: 6, top: 2, bottom: 4 })
            }

            ForEach(interpreterStore.subtitles, (item: SubtitleRecord) => {
              ListItem() {
                this.buildTranscriptSegment(item)
              }
            }, (item: SubtitleRecord): string =>
              `${item.id}_${item.speakerId ?? 'none'}_${item.isTranslating}_${interpreterStore.playingSubtitleId === item.id}`
            )

            // 底部留白，确保最后一句滑过悬浮毛玻璃舱
            ListItem() {
              Column().height(112)
            }
          }
          .width('100%')
          .layoutWeight(1)
          .padding({ left: 14, right: 14, top: 4 })
          .edgeEffect(EdgeEffect.Spring)
          .scrollBar(BarState.Off)
          .onScrollIndex((_start: number, end: number) => {
            const total: number = interpreterStore.subtitles.length;
            this.isNearBottom = total === 0 || end >= total - 1;
          })
          .onAreaChange(() => {
            this.maybeAutoScroll();
          })
        }
      }
      .width('100%')
      .height('100%')

      // 3. 顶部轻浮提醒胶囊（设备变化 / 温控 / 复制成功 / 3秒撤销清空，不占主布局）
      if (interpreterStore.canUndoClear) {
        Row({ space: 12 }) {
          Text('已清空本次记录')
            .fontSize(13)
            .fontColor($r('sys.color.font_primary'))
          Text('撤销')
            .fontSize(13)
            .fontWeight(FontWeight.Bold)
            .fontColor($r('app.color.fluid_blue'))
            .onClick(() => {
              interpreterStore.undoClearSubtitles();
            })
        }
        .padding({ left: 16, right: 16, top: 9, bottom: 9 })
        .borderRadius(20)
        .backgroundColor($r('app.color.glass_dock_bg'))
        .backgroundBlurStyle(BlurStyle.COMPONENT_THICK)
        .border({ width: 0.7, color: $r('app.color.glass_dock_border') })
        .shadow({ radius: 14, color: '#1A000000', offsetY: 4 })
        .position({ x: '50%', y: 60 })
        .markAnchor({ x: '50%', y: 0 })
      } else if (interpreterStore.transientNotice.length > 0) {
        Row({ space: 6 }) {
          Circle()
            .width(6)
            .height(6)
            .fill(
              interpreterStore.transientNoticeKind === 'warn'
                ? $r('sys.color.warning')
                : (interpreterStore.transientNoticeKind === 'ok'
                  ? $r('sys.color.confirm')
                  : $r('app.color.fluid_blue'))
            )
          Text(interpreterStore.transientNotice)
            .fontSize(12)
            .fontWeight(FontWeight.Medium)
            .fontColor($r('sys.color.font_primary'))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
        .constraintSize({ maxWidth: '86%' })
        .padding({ left: 14, right: 14, top: 8, bottom: 8 })
        .borderRadius(18)
        .backgroundColor($r('app.color.glass_dock_bg'))
        .backgroundBlurStyle(BlurStyle.COMPONENT_THICK)
        .border({ width: 0.7, color: $r('app.color.glass_dock_border') })
        .shadow({ radius: 12, color: '#18000000', offsetY: 4 })
        .position({ x: '50%', y: 60 })
        .markAnchor({ x: '50%', y: 0 })
      }

      // 4. 底部悬浮毛玻璃听译舱
      this.buildFloatingGlassDock()
    }
    .width('100%')
    .height('100%')
    .backgroundColor($r('app.color.canvas_bg'))
    .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.BOTTOM])
    .bindSheet(this.showSpeakerSheet, this.buildSpeakerSheet(), {
      detents: [SheetSize.MEDIUM],
      dragBar: true,
      onDisappear: () => {
        this.showSpeakerSheet = false;
      },
    })
  }
}
