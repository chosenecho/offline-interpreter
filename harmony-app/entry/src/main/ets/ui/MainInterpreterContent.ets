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

@ComponentV2
export struct MainInterpreterContent {
  @Param onOpenSettings: () => void = () => {};
  @Param onOpenModels: () => void = () => {};

  @Local showLangSheet: boolean = false;
  @Local showSpeakerSheet: boolean = false;
  @Local editingSpeakerId: string = '';
  @Local editingSpeakerInput: string = '';

  @Local holdProgress: number = 0;
  @Local isHoldingStop: boolean = false;

  private holdTimerId: number = -1;
  private holdStartMs: number = 0;
  private readonly holdDurationMs: number = 650;
  private listScroller: Scroller = new Scroller();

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

  private getSpeakerLabel(record: SubtitleRecord): string {
    if (record.role === 'SELF') {
      return '我 · 不播报';
    }
    const multiActive: boolean = interpreterStore.speakerProfiles.length >= 2;
    const prof: SessionSpeakerItem | null = this.findSpeakerProfile(record.speakerId);
    if (prof !== null && (multiActive || (prof.customName !== null && prof.customName.length > 0))) {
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

  private startHoldStop(): void {
    if (this.isHoldingStop) {
      return;
    }
    this.isHoldingStop = true;
    this.holdStartMs = Date.now();
    this.holdProgress = 0;
    if (this.holdTimerId >= 0) {
      clearInterval(this.holdTimerId);
    }
    this.holdTimerId = setInterval(() => {
      const elapsed: number = Date.now() - this.holdStartMs;
      const p: number = Math.min(1.0, elapsed / this.holdDurationMs);
      this.holdProgress = p;
      if (p >= 1.0) {
        this.cancelHoldStop();
        interpreterStore.stopInterpreting();
      }
    }, 24);
  }

  private cancelHoldStop(): void {
    if (this.holdTimerId >= 0) {
      clearInterval(this.holdTimerId);
      this.holdTimerId = -1;
    }
    this.isHoldingStop = false;
    this.holdProgress = 0;
  }

  private formatLatencyLine(record: SubtitleRecord): string {
    const b = record.stageLatency;
    if (b === null) {
      return record.latencyMs !== null ? `耗时 ${record.latencyMs}ms` : '';
    }
    const tpsText: string =
      b.translateTokensPerSec !== null && b.translateTokensPerSec > 0
        ? ` (${b.translateTokensPerSec.toFixed(1)} tok/s)`
        : '';
    const ttsText: string = b.ttsFirstClauseMs !== null ? ` · 首音 ${b.ttsFirstClauseMs}ms` : '';
    const ttfaText: string = b.totalAudioTtfaMs !== null ? ` · TTFA ${b.totalAudioTtfaMs}ms` : '';
    return `ASR ${b.asrMs}ms · 声纹 ${b.speakerMs}ms · 译 ${b.translateMs}ms${tpsText}${ttsText}${ttfaText}`;
  }

  private getStatusBannerText(): string {
    if (interpreterStore.thermalTier === 'HOT') {
      return '机身高温保护：已暂停语音播报，保持字幕实时输出';
    }
    if (interpreterStore.thermalTier === 'WARM') {
      return '机身温热：已自动降低 NPU/CPU 功耗档位，播报正常';
    }
    if (interpreterStore.headphoneDisconnectedNotice) {
      return '耳机已断开：已瞬断防公放，当前切换为「仅字幕模式」';
    }
    if (interpreterStore.backpressureWarning) {
      return '语音输入密集：已启用背压保护以追赶实时进度';
    }
    if (interpreterStore.routeInfo.isHeadphoneConnected) {
      const hp: string = interpreterStore.routeInfo.headphoneName ?? '蓝牙耳机';
      const lockTag: string = interpreterStore.routeInfo.isSingleStreamLocked ? '单流已锁 A2DP' : 'A2DP 模式';
      return `${hp}（${lockTag}）· 内置麦收音`;
    }
    return '未连接耳机：自动静默「仅字幕模式」（连上蓝牙耳机自动开启播报）';
  }

  private getStatusBannerIcon(): Resource {
    if (interpreterStore.thermalTier === 'HOT' || interpreterStore.thermalTier === 'WARM') {
      return $r('sys.symbol.flame_fill');
    }
    if (interpreterStore.routeInfo.isHeadphoneConnected) {
      return $r('sys.symbol.headphones');
    }
    return $r('sys.symbol.speaker_slash');
  }

  private getStatusBannerColor(): Resource {
    if (interpreterStore.thermalTier === 'HOT' || interpreterStore.headphoneDisconnectedNotice) {
      return $r('sys.color.warning');
    }
    if (interpreterStore.routeInfo.isHeadphoneConnected) {
      return $r('sys.color.confirm');
    }
    return $r('sys.color.font_secondary');
  }

  private async handleSelectLang(opt: LanguageOption): Promise<void> {
    await interpreterStore.selectTargetLang(opt.code);
    this.showLangSheet = false;
    if (!opt.supportsSystemNpuTts && !interpreterStore.modelManager.isKindReady('KOKORO_MULTILINGUAL_TTS')) {
      this.getUIContext().getPromptAction().showToast({
        message: `${opt.displayName}播报需在设置中按需下载 Kokoro 多语种语音包（当前将显示实时字幕）`,
        duration: 2800,
      });
    }
  }

  @Builder
  private buildLangSheet(): void {
    Column({ space: 12 }) {
      Text('选择目标语种（译成什么语言）')
        .fontSize(17)
        .fontWeight(FontWeight.Bold)
        .fontColor($r('sys.color.font_primary'))
        .width('100%')

      Text('系统自动识别说话人语种，中/英默认直连鸿蒙 CoreSpeechKit 离线 NPU 播报。')
        .fontSize(13)
        .fontColor($r('sys.color.font_secondary'))
        .width('100%')

      ForEach(SUPPORTED_LANGUAGES, (lang: LanguageOption) => {
        Row({ space: 12 }) {
          Column({ space: 2 }) {
            Text(lang.displayName)
              .fontSize(16)
              .fontWeight(FontWeight.Medium)
              .fontColor($r('sys.color.font_primary'))
            Text(lang.supportsSystemNpuTts ? '系统 CoreSpeechKit 麒麟 NPU 零下载播报' : '按需下载 Kokoro-82M 多语种语音包')
              .fontSize(12)
              .fontColor($r('sys.color.font_secondary'))
          }
          .alignItems(HorizontalAlign.Start)
          .layoutWeight(1)

          if (interpreterStore.targetLang.code === lang.code) {
            SymbolGlyph($r('sys.symbol.checkmark_circle_fill'))
              .fontSize(22)
              .fontColor([$r('sys.color.brand')])
          }
        }
        .width('100%')
        .padding({ left: 16, right: 16, top: 12, bottom: 12 })
        .borderRadius(14)
        .backgroundColor(
          interpreterStore.targetLang.code === lang.code
            ? $r('sys.color.comp_background_secondary')
            : $r('sys.color.comp_background_primary')
        )
        .onClick(() => {
          this.handleSelectLang(lang);
        })
      }, (lang: LanguageOption): string => lang.code)
    }
    .width('100%')
    .padding({ left: 20, right: 20, top: 12, bottom: 28 })
  }

  @Builder
  private buildSpeakerSheet(): void {
    Column({ space: 16 }) {
      Text('说话人标签管理（实时生效）')
        .fontSize(17)
        .fontWeight(FontWeight.Bold)
        .fontColor($r('sys.color.font_primary'))
        .width('100%')

      Column({ space: 8 }) {
        Text('自定义称呼（将同步注入 Hy-MT3 上下文提升代词准确度）')
          .fontSize(13)
          .fontColor($r('sys.color.font_secondary'))
          .width('100%')

        Row({ space: 10 }) {
          TextInput({ text: this.editingSpeakerInput, placeholder: '例如：Alex / 张总' })
            .layoutWeight(1)
            .height(42)
            .onChange((val: string) => {
              this.editingSpeakerInput = val;
            })
          Button('保存')
            .height(42)
            .type(ButtonType.Capsule)
            .backgroundColor($r('sys.color.brand'))
            .fontColor($r('sys.color.font_on_primary'))
            .onClick(() => {
              interpreterStore.renameSpeaker(this.editingSpeakerId, this.editingSpeakerInput);
              this.showSpeakerSheet = false;
              this.getUIContext().getPromptAction().showToast({ message: '已更新说话人名称' });
            })
        }
        .width('100%')
      }

      if (this.getMergeCandidates().length > 0) {
        Column({ space: 8 }) {
          Text('误拆成两人？一键合并到同一说话人（融合声纹质心）')
            .fontSize(13)
            .fontColor($r('sys.color.font_secondary'))
            .width('100%')

          ForEach(this.getMergeCandidates(), (cand: SessionSpeakerItem) => {
            Row({ space: 10 }) {
              Circle()
                .width(10)
                .height(10)
                .fill(SPEAKER_PALETTE[cand.colorIndex % SPEAKER_PALETTE.length].accentHex)
              Text(`合并至 ${getSpeakerDisplayName(cand)}`)
                .fontSize(15)
                .fontColor($r('sys.color.font_primary'))
                .layoutWeight(1)
              SymbolGlyph($r('sys.symbol.chevron_right'))
                .fontSize(16)
                .fontColor([$r('sys.color.icon_secondary')])
            }
            .width('100%')
            .padding({ left: 14, right: 14, top: 12, bottom: 12 })
            .borderRadius(12)
            .backgroundColor($r('sys.color.comp_background_secondary'))
            .onClick(() => {
              interpreterStore.mergeSpeakers(this.editingSpeakerId, cand.id);
              this.showSpeakerSheet = false;
              this.getUIContext().getPromptAction().showToast({
                message: `已合并至 ${getSpeakerDisplayName(cand)} 并融合声纹质心`,
              });
            })
          }, (cand: SessionSpeakerItem): string => cand.id)
        }
        .width('100%')
      }
    }
    .width('100%')
    .padding({ left: 20, right: 20, top: 12, bottom: 28 })
  }

  @Builder
  private buildSubtitleBubble(record: SubtitleRecord): void {
    Column({ space: 6 }) {
      Row({ space: 6 }) {
        if (record.role === 'OTHER') {
          Row({ space: 5 }) {
            Circle()
              .width(8)
              .height(8)
              .fill(this.getSpeakerSwatch(record).accentHex)
            Text(this.getSpeakerLabel(record))
              .fontSize(12)
              .fontWeight(FontWeight.Medium)
              .fontColor(this.getSpeakerSwatch(record).accentHex)
          }
          .padding({ left: 10, right: 10, top: 4, bottom: 4 })
          .borderRadius(12)
          .backgroundColor($r('sys.color.comp_background_secondary'))
          .onClick(() => {
            if (record.speakerId !== null) {
              this.openSpeakerManager(record.speakerId);
            }
          })

          Text(record.detectedLang.toUpperCase())
            .fontSize(11)
            .fontColor($r('sys.color.font_tertiary'))
        } else {
          Blank()
          Text('我 · 本人声纹已过滤')
            .fontSize(12)
            .fontColor($r('sys.color.font_secondary'))
        }
      }
      .width('100%')

      Column({ space: 6 }) {
        if (record.role === 'OTHER') {
          if (record.isTranslating) {
            Row({ space: 8 }) {
              LoadingProgress()
                .width(18)
                .height(18)
                .color($r('sys.color.brand'))
              Text('Hy-MT3 离线翻译中...')
                .fontSize(interpreterStore.largeSubtitleFont ? 18 : 15)
                .fontColor($r('sys.color.font_secondary'))
            }
          } else if (record.translatedText !== null && record.translatedText.length > 0) {
            Text(record.translatedText)
              .fontSize(interpreterStore.largeSubtitleFont ? 22 : 17)
              .fontWeight(FontWeight.Medium)
              .fontColor($r('sys.color.font_primary'))
              .lineHeight(interpreterStore.largeSubtitleFont ? 30 : 24)
          }

          Text(record.originalText)
            .fontSize(interpreterStore.largeSubtitleFont ? 15 : 13)
            .fontColor($r('sys.color.font_secondary'))
            .lineHeight(interpreterStore.largeSubtitleFont ? 22 : 19)

          if (interpreterStore.showLatencyDebug && this.formatLatencyLine(record).length > 0) {
            Text(this.formatLatencyLine(record))
              .fontSize(11)
              .fontColor($r('sys.color.font_tertiary'))
          }
        } else {
          Text(record.originalText)
            .fontSize(interpreterStore.largeSubtitleFont ? 18 : 15)
            .fontColor($r('sys.color.font_on_primary'))
            .lineHeight(interpreterStore.largeSubtitleFont ? 26 : 22)
        }
      }
      .alignItems(HorizontalAlign.Start)
      .padding({ left: 14, right: 14, top: 12, bottom: 12 })
      .borderRadius(16)
      .backgroundColor(
        record.role === 'SELF' ? $r('sys.color.brand') : $r('sys.color.comp_background_primary')
      )
      .constraintSize({ maxWidth: '88%' })
      .onClick(() => {
        if (record.role === 'OTHER' && record.translatedText !== null) {
          interpreterStore.replaySubtitle(record).then((played: boolean) => {
            if (!played) {
              this.getUIContext().getPromptAction().showToast({ message: '未连接蓝牙耳机，已拦截外放' });
            }
          });
        }
      })
    }
    .width('100%')
    .alignItems(record.role === 'SELF' ? HorizontalAlign.End : HorizontalAlign.Start)
  }

  build() {
    Column() {
      // 1. 顶部目标语快速切换与硬件路由状态胶囊
      Column({ space: 8 }) {
        Row({ space: 10 }) {
          Button() {
            Row({ space: 6 }) {
              Text(`自动识别 → ${interpreterStore.targetLang.displayName}`)
                .fontSize(14)
                .fontWeight(FontWeight.Medium)
                .fontColor($r('sys.color.font_primary'))
              SymbolGlyph($r('sys.symbol.chevron_right'))
                .fontSize(14)
                .fontColor([$r('sys.color.icon_secondary')])
            }
            .padding({ left: 14, right: 12 })
          }
          .height(36)
          .type(ButtonType.Capsule)
          .backgroundColor($r('sys.color.comp_background_primary'))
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

          if (interpreterStore.speakerProfiles.length >= 2) {
            Row({ space: 4 }) {
              SymbolGlyph($r('sys.symbol.person_2_fill'))
                .fontSize(14)
                .fontColor([$r('sys.color.brand')])
              Text(`${interpreterStore.speakerProfiles.length} 位对方`)
                .fontSize(12)
                .fontWeight(FontWeight.Medium)
                .fontColor($r('sys.color.brand'))
            }
            .padding({ left: 10, right: 10, top: 6, bottom: 6 })
            .borderRadius(14)
            .backgroundColor($r('sys.color.comp_background_primary'))
          }

          if (interpreterStore.subtitles.length > 0) {
            Button() {
              SymbolGlyph($r('sys.symbol.trash'))
                .fontSize(18)
                .fontColor([$r('sys.color.icon_primary')])
            }
            .width(36)
            .height(36)
            .type(ButtonType.Circle)
            .backgroundColor($r('sys.color.comp_background_primary'))
            .onClick(() => {
              interpreterStore.clearSubtitlesWithUndo();
            })
          }

          Button() {
            SymbolGlyph($r('sys.symbol.gearshape'))
              .fontSize(18)
              .fontColor([$r('sys.color.icon_primary')])
          }
          .width(36)
          .height(36)
          .type(ButtonType.Circle)
          .backgroundColor($r('sys.color.comp_background_primary'))
          .onClick(() => {
            this.onOpenSettings();
          })
        }
        .width('100%')

        // 路由与温控状态条
        Row({ space: 8 }) {
          SymbolGlyph(this.getStatusBannerIcon())
            .fontSize(16)
            .fontColor([this.getStatusBannerColor()])
          Text(this.getStatusBannerText())
            .fontSize(12)
            .fontColor($r('sys.color.font_secondary'))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .layoutWeight(1)

          if (interpreterStore.npuInfo.hasNnrtAccelerator) {
            Text('麒麟 NPU')
              .fontSize(11)
              .fontWeight(FontWeight.Medium)
              .fontColor($r('sys.color.brand'))
              .padding({ left: 8, right: 8, top: 2, bottom: 2 })
              .borderRadius(8)
              .backgroundColor($r('sys.color.comp_background_tertiary'))
          }
        }
        .width('100%')
        .padding({ left: 12, right: 12, top: 8, bottom: 8 })
        .borderRadius(12)
        .backgroundColor($r('sys.color.comp_background_primary'))

        // 未下载核心包提示条
        if (!interpreterStore.requiredModelsReady) {
          Row({ space: 8 }) {
            SymbolGlyph($r('sys.symbol.exclamationmark_triangle_fill'))
              .fontSize(16)
              .fontColor([$r('sys.color.warning')])
            Text('离线核心模型未就绪，轻点前往下载（约 924 MB）')
              .fontSize(12)
              .fontColor($r('sys.color.font_primary'))
              .layoutWeight(1)
            SymbolGlyph($r('sys.symbol.chevron_right'))
              .fontSize(14)
              .fontColor([$r('sys.color.icon_secondary')])
          }
          .width('100%')
          .padding({ left: 12, right: 12, top: 8, bottom: 8 })
          .borderRadius(12)
          .backgroundColor($r('sys.color.comp_background_primary'))
          .onClick(() => {
            this.onOpenModels();
          })
        }

        // 清空 3 秒撤销条
        if (interpreterStore.canUndoClear) {
          Row({ space: 10 }) {
            Text('已清空本次对话与说话人记录')
              .fontSize(13)
              .fontColor($r('sys.color.font_primary'))
              .layoutWeight(1)
            Button() {
              Row({ space: 4 }) {
                SymbolGlyph($r('sys.symbol.undo'))
                  .fontSize(14)
                  .fontColor([$r('sys.color.brand')])
                Text('撤销')
                  .fontSize(13)
                  .fontWeight(FontWeight.Medium)
                  .fontColor($r('sys.color.brand'))
              }
              .padding({ left: 10, right: 10 })
            }
            .height(30)
            .type(ButtonType.Capsule)
            .backgroundColor($r('sys.color.comp_background_secondary'))
            .onClick(() => {
              interpreterStore.undoClearSubtitles();
            })
          }
          .width('100%')
          .padding({ left: 14, right: 10, top: 8, bottom: 8 })
          .borderRadius(12)
          .backgroundColor($r('sys.color.comp_background_primary'))
        }
      }
      .width('100%')
      .padding({ left: 16, right: 16, top: 8, bottom: 8 })

      // 2. 实时双语字幕流
      if (interpreterStore.subtitles.length === 0) {
        Column({ space: 14 }) {
          SymbolGlyph($r('sys.symbol.waveform'))
            .fontSize(52)
            .fontColor([$r('sys.color.icon_secondary')])
          Text(interpreterStore.isRunning ? '正在聆听环境语音...' : '准备就绪，随时开始全离线同传')
            .fontSize(17)
            .fontWeight(FontWeight.Medium)
            .fontColor($r('sys.color.font_primary'))
          Text('戴上开放式/夹耳式蓝牙耳机，点击下方按钮开始。\n手机内置麦收音，译文仅通过耳机 A2DP 通道播报。')
            .fontSize(13)
            .fontColor($r('sys.color.font_secondary'))
            .textAlign(TextAlign.Center)
            .lineHeight(20)

          Button('注入模拟多说话人对话预览')
            .height(36)
            .type(ButtonType.Capsule)
            .backgroundColor($r('sys.color.comp_background_primary'))
            .fontColor($r('sys.color.brand'))
            .fontSize(13)
            .onClick(() => {
              interpreterStore.injectPreviewDialogue();
            })
        }
        .width('100%')
        .layoutWeight(1)
        .justifyContent(FlexAlign.Center)
        .padding({ left: 28, right: 28 })
      } else {
        List({ space: 12, scroller: this.listScroller }) {
          ForEach(interpreterStore.subtitles, (item: SubtitleRecord) => {
            ListItem() {
              this.buildSubtitleBubble(item)
            }
          }, (item: SubtitleRecord): string => `${item.id}_${item.speakerId ?? 'none'}_${item.isTranslating}`)
        }
        .width('100%')
        .layoutWeight(1)
        .padding({ left: 16, right: 16, top: 6, bottom: 12 })
        .edgeEffect(EdgeEffect.Spring)
      }

      // 3. 底部听译操作坞（含 0.65s 长按防误触停止进度条）
      Row({ space: 12 }) {
        if (!interpreterStore.isRunning) {
          Button() {
            Row({ space: 10 }) {
              SymbolGlyph($r('sys.symbol.mic_fill'))
                .fontSize(20)
                .fontColor([$r('sys.color.font_on_primary')])
              Text('开始同传')
                .fontSize(17)
                .fontWeight(FontWeight.Bold)
                .fontColor($r('sys.color.font_on_primary'))
            }
          }
          .layoutWeight(1)
          .height(54)
          .type(ButtonType.Capsule)
          .backgroundColor($r('sys.color.brand'))
          .onClick(() => {
            interpreterStore.startInterpreting();
          })
        } else {
          // 静音切换（仅字幕）
          Button() {
            SymbolGlyph(interpreterStore.isMuted ? $r('sys.symbol.speaker_slash') : $r('sys.symbol.speaker_wave_2'))
              .fontSize(20)
              .fontColor([interpreterStore.isMuted ? $r('sys.color.warning') : $r('sys.color.icon_primary')])
          }
          .width(50)
          .height(50)
          .type(ButtonType.Circle)
          .backgroundColor($r('sys.color.comp_background_primary'))
          .onClick(() => {
            interpreterStore.toggleMute();
          })

          // 暂停 / 继续收音
          Button() {
            SymbolGlyph(interpreterStore.isPaused ? $r('sys.symbol.play_fill') : $r('sys.symbol.pause_fill'))
              .fontSize(20)
              .fontColor([$r('sys.color.brand')])
          }
          .width(50)
          .height(50)
          .type(ButtonType.Circle)
          .backgroundColor($r('sys.color.comp_background_primary'))
          .onClick(() => {
            interpreterStore.togglePause();
          })

          // 0.65s 长按填充进度防误触停止按钮
          Stack({ alignContent: Alignment.Start }) {
            Row()
              .width(`${Math.round(this.holdProgress * 100)}%`)
              .height('100%')
              .borderRadius(27)
              .backgroundColor($r('sys.color.alert'))

            Row({ space: 8 }) {
              SymbolGlyph($r('sys.symbol.square_fill'))
                .fontSize(15)
                .fontColor([$r('sys.color.font_on_primary')])
              Text(this.isHoldingStop ? '继续按住以停止...' : '长按 0.65 秒停止')
                .fontSize(15)
                .fontWeight(FontWeight.Medium)
                .fontColor($r('sys.color.font_on_primary'))
            }
            .width('100%')
            .height('100%')
            .justifyContent(FlexAlign.Center)
          }
          .layoutWeight(1)
          .height(54)
          .borderRadius(27)
          .clip(true)
          .backgroundColor($r('sys.color.warning'))
          .onTouch((ev: TouchEvent) => {
            if (ev.type === TouchType.Down) {
              this.startHoldStop();
            } else if (ev.type === TouchType.Up || ev.type === TouchType.Cancel) {
              this.cancelHoldStop();
            }
          })
        }
      }
      .width('100%')
      .padding({ left: 16, right: 16, top: 10, bottom: 18 })
      .backgroundColor($r('sys.color.background_secondary'))
    }
    .width('100%')
    .height('100%')
    .backgroundColor($r('sys.color.background_secondary'))
    .bindSheet(this.showSpeakerSheet, this.buildSpeakerSheet(), {
      detents: [SheetSize.MEDIUM],
      dragBar: true,
      onDisappear: () => {
        this.showSpeakerSheet = false;
      },
    })
  }
}
