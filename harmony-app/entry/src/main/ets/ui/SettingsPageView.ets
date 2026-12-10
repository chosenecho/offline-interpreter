import {
  SENSITIVITY_PRESETS,
  SensitivityConfig,
  SPEECH_SPEED_OPTIONS,
  SpeechSpeedConfig,
  SUPERTONIC_VOICES,
  TtsVoiceLangGroup,
  TtsVoiceOption,
  VAD_SEGMENTATION_PRESETS,
  VadSegmentationConfig,
  ZH_CORE_VOICES,
} from '../model/InterpreterModels';
import { interpreterStore } from '../viewmodel/InterpreterState';

/**
 * 极简 3 组设置页（SettingsPageView）：
 * - 全部文案平实易懂，零工程术语；
 * - 顶部严格预留 HdsTitleBar 安全距离，Scroll 顶部对齐。
 */
@ComponentV2
export struct SettingsPageView {
  @Param onOpenModels: () => void = (): void => {};

  @Local hotwordsDraft: string = '';
  @Local advancedExpanded: boolean = false;
  @Local activeVoiceTab: TtsVoiceLangGroup = 'zh';

  private readonly storeRef = interpreterStore;

  aboutToAppear(): void {
    this.hotwordsDraft = this.storeRef.asrHotwords;
  }

  private getModelSummaryBadge(): string {
    if (!this.storeRef.requiredModelsReady) {
      return this.storeRef.isDownloadingAny ? '下载中…' : '需下载';
    }
    return '已就绪';
  }

  private saveHotwordsIfChanged(): void {
    const trimmed: string = this.hotwordsDraft.trim();
    if (trimmed !== this.storeRef.asrHotwords) {
      this.storeRef.setAsrHotwords(trimmed);
      this.storeRef.showTransientNotice(trimmed.length > 0 ? '专有名词已保存' : '已清空专有名词', 'ok', 1500);
    }
  }

  private isVoiceSelected(voice: TtsVoiceOption): boolean {
    if (voice.langGroup === 'foreign') {
      return this.storeRef.enVoice.id === voice.id;
    }
    return this.storeRef.zhVoice.id === voice.id;
  }

  private handleSelectVoice(voice: TtsVoiceOption): void {
    this.storeRef.triggerHaptic(10);
    if (voice.langGroup === 'foreign') {
      void this.storeRef.selectEnVoice(voice.id);
    } else {
      void this.storeRef.selectZhVoice(voice.id);
    }
  }

  @Builder
  private buildVoiceChip(voice: TtsVoiceOption): void {
    Row({ space: 6 }) {
      Column({ space: 2 }) {
        Text(voice.name)
          .fontSize(13)
          .fontWeight(this.isVoiceSelected(voice) ? FontWeight.Bold : FontWeight.Medium)
          .fontColor(
            this.isVoiceSelected(voice)
              ? $r('app.color.fluid_blue')
              : $r('sys.color.font_primary')
          )
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .width('100%')

        Text(voice.tag)
          .fontSize(11)
          .fontColor($r('sys.color.font_tertiary'))
          .maxLines(1)
          .width('100%')
      }
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Start)

      // 离线试听按钮
      Button() {
        SymbolGlyph($r('sys.symbol.speaker_wave_2'))
          .fontSize(14)
          .fontColor([
            this.storeRef.previewingVoiceId === voice.id
              ? Color.White
              : (this.isVoiceSelected(voice) ? $r('app.color.fluid_blue') : $r('sys.color.icon_secondary')),
          ])
      }
      .width(28)
      .height(28)
      .type(ButtonType.Circle)
      .backgroundColor(
        this.storeRef.previewingVoiceId === voice.id
          ? $r('app.color.fluid_blue')
          : $r('app.color.surface_card')
      )
      .hitTestBehavior(HitTestMode.Block)
      .onClick(() => {
        this.handleSelectVoice(voice);
        void this.storeRef.previewVoice(voice);
      })
    }
    .width('48.5%')
    .padding({ left: 11, right: 8, top: 9, bottom: 9 })
    .margin({ bottom: 8 })
    .borderRadius(14)
    .backgroundColor(
      this.isVoiceSelected(voice)
        ? $r('app.color.playing_highlight_bg')
        : $r('app.color.surface_elevated')
    )
    .border({
      width: this.isVoiceSelected(voice) ? 1.0 : 0.5,
      color: this.isVoiceSelected(voice)
        ? $r('app.color.fluid_blue')
        : $r('app.color.hairline_divider'),
    })
    .alignItems(VerticalAlign.Center)
    .onClick(() => {
      this.handleSelectVoice(voice);
    })
  }

  @Builder
  private buildSectionHeader(title: string): void {
    Text(title)
      .fontSize(12)
      .fontWeight(FontWeight.Medium)
      .fontColor($r('sys.color.font_secondary'))
      .width('100%')
      .padding({ left: 6, bottom: 2 })
  }

  @Builder
  private buildStatusRow(label: string, valText: string): void {
    Row({ space: 10 }) {
      Text(label)
        .fontSize(13)
        .fontColor($r('sys.color.font_secondary'))
      Blank()
      Text(valText)
        .fontSize(13)
        .fontWeight(FontWeight.Medium)
        .fontColor($r('sys.color.font_primary'))
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .constraintSize({ maxWidth: '62%' })
    }
    .width('100%')
    .padding({ top: 4, bottom: 4 })
  }

  build() {
    Scroll() {
      Column({ space: 16 }) {
        // 分组 1：听译体验
        Column({ space: 8 }) {
          this.buildSectionHeader('听译体验')

          Column({ space: 16 }) {
            // 播报语速
            Column({ space: 8 }) {
              Row() {
                Text('播报语速')
                  .fontSize(15)
                  .fontWeight(FontWeight.Medium)
                  .fontColor($r('sys.color.font_primary'))
                Blank()
                Text(this.storeRef.speechSpeed.rateLabel)
                  .fontSize(12)
                  .fontColor($r('app.color.fluid_blue'))
              }
              .width('100%')

              Row({ space: 6 }) {
                ForEach(
                  SPEECH_SPEED_OPTIONS,
                  (opt: SpeechSpeedConfig) => {
                    Button(`${opt.label} ${opt.rateLabel}`)
                      .layoutWeight(1)
                      .height(34)
                      .type(ButtonType.Capsule)
                      .fontSize(12)
                      .fontWeight(this.storeRef.speechSpeed.id === opt.id ? FontWeight.Medium : FontWeight.Regular)
                      .fontColor(
                        this.storeRef.speechSpeed.id === opt.id
                          ? Color.White
                          : $r('sys.color.font_primary')
                      )
                      .backgroundColor(
                        this.storeRef.speechSpeed.id === opt.id
                          ? $r('app.color.fluid_blue')
                          : Color.Transparent
                      )
                      .onClick(() => {
                        this.storeRef.selectSpeechSpeed(opt.id);
                      })
                  },
                  (opt: SpeechSpeedConfig): string => opt.id
                )
              }
              .width('100%')
              .padding(3)
              .borderRadius(20)
              .backgroundColor($r('app.color.surface_elevated'))
            }
            .width('100%')

            Divider().color($r('app.color.hairline_divider')).strokeWidth(0.5)

            // 播报音色（中文系统 NPU + Supertonic 3 离线外语音色）
            Column({ space: 10 }) {
              Row() {
                Text('播报音色')
                  .fontSize(15)
                  .fontWeight(FontWeight.Medium)
                  .fontColor($r('sys.color.font_primary'))
                Blank()
                Text(`${this.storeRef.zhVoice.name} · ${this.storeRef.enVoice.name}`)
                  .fontSize(12)
                  .fontColor($r('app.color.fluid_blue'))
                  .maxLines(1)
              }
              .width('100%')

              Row({ space: 8 }) {
                Row({ space: 4 }) {
                  Button('中文 (NPU)')
                    .height(30)
                    .padding({ left: 12, right: 12 })
                    .type(ButtonType.Capsule)
                    .fontSize(12)
                    .fontWeight(this.activeVoiceTab === 'zh' ? FontWeight.Medium : FontWeight.Regular)
                    .fontColor(this.activeVoiceTab === 'zh' ? Color.White : $r('sys.color.font_primary'))
                    .backgroundColor(this.activeVoiceTab === 'zh' ? $r('app.color.fluid_blue') : Color.Transparent)
                    .onClick(() => {
                      this.activeVoiceTab = 'zh';
                    })

                  Button('外语 (Supertonic)')
                    .height(30)
                    .padding({ left: 12, right: 12 })
                    .type(ButtonType.Capsule)
                    .fontSize(12)
                    .fontWeight(this.activeVoiceTab === 'foreign' ? FontWeight.Medium : FontWeight.Regular)
                    .fontColor(this.activeVoiceTab === 'foreign' ? Color.White : $r('sys.color.font_primary'))
                    .backgroundColor(this.activeVoiceTab === 'foreign' ? $r('app.color.fluid_blue') : Color.Transparent)
                    .onClick(() => {
                      this.activeVoiceTab = 'foreign';
                    })
                }
                .padding(3)
                .borderRadius(18)
                .backgroundColor($r('app.color.surface_elevated'))

                Blank()

                Text(this.storeRef.playbackModelNoticeVisible ? '播报模型正在准备' : '点喇叭试听')
                  .fontSize(11)
                  .fontColor($r('sys.color.font_tertiary'))
              }
              .width('100%')
              .alignItems(VerticalAlign.Center)

              Flex({ wrap: FlexWrap.Wrap, justifyContent: FlexAlign.SpaceBetween }) {
                ForEach(
                  this.activeVoiceTab === 'zh' ? ZH_CORE_VOICES : SUPERTONIC_VOICES,
                  (voice: TtsVoiceOption) => {
                    this.buildVoiceChip(voice)
                  },
                  (voice: TtsVoiceOption): string => voice.id
                )
              }
              .width('100%')
            }
            .width('100%')

            Divider().color($r('app.color.hairline_divider')).strokeWidth(0.5)

            // 大字号字幕
            Row({ space: 12 }) {
              Column({ space: 2 }) {
                Text('大字号字幕')
                  .fontSize(15)
                  .fontWeight(FontWeight.Medium)
                  .fontColor($r('sys.color.font_primary'))
                Text('放大屏幕上的译文字体，方便会议桌远看')
                  .fontSize(12)
                  .fontColor($r('sys.color.font_secondary'))
              }
              .layoutWeight(1)
              .alignItems(HorizontalAlign.Start)

              Toggle({ type: ToggleType.Switch, isOn: this.storeRef.largeSubtitleFont })
                .selectedColor($r('app.color.fluid_blue'))
                .onChange((isOn: boolean) => {
                  this.storeRef.setLargeSubtitleFont(isOn);
                })
            }
            .width('100%')

            Divider().color($r('app.color.hairline_divider')).strokeWidth(0.5)

            // 常用专有名词
            Column({ space: 8 }) {
              Row() {
                Text('常用专有名词')
                  .fontSize(15)
                  .fontWeight(FontWeight.Medium)
                  .fontColor($r('sys.color.font_primary'))
                Blank()
                Text('逗号隔开，提高听写准确度')
                  .fontSize(11)
                  .fontColor($r('sys.color.font_tertiary'))
              }
              .width('100%')

              Row({ space: 8 }) {
                TextInput({ text: this.hotwordsDraft, placeholder: '输入人名、公司名或行业词，用逗号隔开' })
                  .layoutWeight(1)
                  .height(40)
                  .borderRadius(12)
                  .backgroundColor($r('app.color.surface_elevated'))
                  .fontSize(14)
                  .fontColor($r('sys.color.font_primary'))
                  .onChange((val: string) => {
                    this.hotwordsDraft = val;
                  })
                  .onBlur(() => {
                    this.saveHotwordsIfChanged();
                  })
                  .onSubmit(() => {
                    this.saveHotwordsIfChanged();
                  })

                if (this.hotwordsDraft.trim() !== this.storeRef.asrHotwords) {
                  Button('保存')
                    .height(40)
                    .padding({ left: 14, right: 14 })
                    .type(ButtonType.Capsule)
                    .fontSize(13)
                    .fontWeight(FontWeight.Medium)
                    .fontColor(Color.White)
                    .backgroundColor($r('app.color.fluid_blue'))
                    .onClick(() => {
                      this.saveHotwordsIfChanged();
                    })
                }
              }
              .width('100%')
            }
            .width('100%')
          }
          .width('100%')
          .padding(16)
          .borderRadius(20)
          .backgroundColor($r('app.color.surface_card'))
          .border({ width: 0.5, color: $r('app.color.hairline_divider') })
        }
        .width('100%')

        // 分组 2：离线语音与翻译包
        Column({ space: 8 }) {
          this.buildSectionHeader('离线语音包')

          Row({ space: 10 }) {
            Column({ space: 3 }) {
              Text('离线语音与翻译包')
                .fontSize(15)
                .fontWeight(FontWeight.Medium)
                .fontColor($r('sys.color.font_primary'))
              Text('管理必需翻译包、多人抢话增强与多语播报')
                .fontSize(12)
                .fontColor($r('sys.color.font_secondary'))
            }
            .layoutWeight(1)
            .alignItems(HorizontalAlign.Start)

            Text(this.getModelSummaryBadge())
              .fontSize(12)
              .fontWeight(FontWeight.Medium)
              .fontColor(
                this.storeRef.requiredModelsReady
                  ? $r('sys.color.confirm')
                  : $r('app.color.fluid_blue')
              )
              .padding({ left: 10, right: 10, top: 4, bottom: 4 })
              .borderRadius(10)
              .backgroundColor(
                this.storeRef.requiredModelsReady
                  ? $r('app.color.ok_soft')
                  : $r('app.color.playing_highlight_bg')
              )

            SymbolGlyph($r('sys.symbol.chevron_right'))
              .fontSize(16)
              .fontColor([$r('sys.color.icon_secondary')])
          }
          .width('100%')
          .padding(16)
          .borderRadius(20)
          .backgroundColor($r('app.color.surface_card'))
          .border({ width: 0.5, color: $r('app.color.hairline_divider') })
          .onClick(() => {
            this.onOpenModels();
          })
        }
        .width('100%')

        // 分组 3：高级选项（默认折叠）
        Column({ space: 8 }) {
          this.buildSectionHeader('更多')

          Column({ space: 14 }) {
            Row({ space: 10 }) {
              Column({ space: 2 }) {
                Text('高级选项')
                  .fontSize(15)
                  .fontWeight(FontWeight.Medium)
                  .fontColor($r('sys.color.font_primary'))
                Text('断句停顿节奏、辨认我声音的严格度与运行状态')
                  .fontSize(12)
                  .fontColor($r('sys.color.font_secondary'))
              }
              .layoutWeight(1)
              .alignItems(HorizontalAlign.Start)

              SymbolGlyph(this.advancedExpanded ? $r('sys.symbol.chevron_up') : $r('sys.symbol.chevron_down'))
                .fontSize(16)
                .fontColor([$r('sys.color.icon_secondary')])
            }
            .width('100%')
            .onClick(() => {
              this.advancedExpanded = !this.advancedExpanded;
            })

            if (this.advancedExpanded) {
              Divider().color($r('app.color.hairline_divider')).strokeWidth(0.5)

              Column({ space: 8 }) {
                Row() {
                  Text('停顿多久算说完一句')
                    .fontSize(14)
                    .fontWeight(FontWeight.Medium)
                    .fontColor($r('sys.color.font_primary'))
                  Blank()
                  Text(this.storeRef.vadSegmentation.detail)
                    .fontSize(12)
                    .fontColor($r('app.color.fluid_blue'))
                }
                .width('100%')

                Row({ space: 6 }) {
                  ForEach(
                    VAD_SEGMENTATION_PRESETS,
                    (preset: VadSegmentationConfig) => {
                      Button(preset.label)
                        .layoutWeight(1)
                        .height(34)
                        .type(ButtonType.Capsule)
                        .fontSize(12)
                        .fontWeight(this.storeRef.vadSegmentation.id === preset.id ? FontWeight.Medium : FontWeight.Regular)
                        .fontColor(
                          this.storeRef.vadSegmentation.id === preset.id
                            ? Color.White
                            : $r('sys.color.font_primary')
                        )
                        .backgroundColor(
                          this.storeRef.vadSegmentation.id === preset.id
                            ? $r('app.color.fluid_blue')
                            : Color.Transparent
                        )
                        .onClick(() => {
                          this.storeRef.selectVadSegmentation(preset.id);
                        })
                    },
                    (preset: VadSegmentationConfig): string => preset.id
                  )
                }
                .width('100%')
                .padding(3)
                .borderRadius(20)
                .backgroundColor($r('app.color.surface_elevated'))
              }
              .width('100%')

              Column({ space: 8 }) {
                Text('辨认我声音的严格度')
                  .fontSize(14)
                  .fontWeight(FontWeight.Medium)
                  .fontColor($r('sys.color.font_primary'))
                  .width('100%')

                Row({ space: 6 }) {
                  ForEach(
                    SENSITIVITY_PRESETS,
                    (sens: SensitivityConfig) => {
                      Button(sens.label)
                        .layoutWeight(1)
                        .height(34)
                        .type(ButtonType.Capsule)
                        .fontSize(12)
                        .fontWeight(this.storeRef.sensitivity.id === sens.id ? FontWeight.Medium : FontWeight.Regular)
                        .fontColor(
                          this.storeRef.sensitivity.id === sens.id
                            ? Color.White
                            : $r('sys.color.font_primary')
                        )
                        .backgroundColor(
                          this.storeRef.sensitivity.id === sens.id
                            ? $r('app.color.fluid_blue')
                            : Color.Transparent
                        )
                        .onClick(() => {
                          this.storeRef.selectSensitivity(sens.id);
                        })
                    },
                    (sens: SensitivityConfig): string => sens.id
                  )
                }
                .width('100%')
                .padding(3)
                .borderRadius(20)
                .backgroundColor($r('app.color.surface_elevated'))
              }
              .width('100%')

              Row({ space: 12 }) {
                Column({ space: 2 }) {
                  Text('显示翻译耗时')
                    .fontSize(14)
                    .fontWeight(FontWeight.Medium)
                    .fontColor($r('sys.color.font_primary'))
                  Text('在每条字幕下方显示听写和翻译用时')
                    .fontSize(12)
                    .fontColor($r('sys.color.font_secondary'))
                }
                .layoutWeight(1)
                .alignItems(HorizontalAlign.Start)

                Toggle({ type: ToggleType.Switch, isOn: this.storeRef.showLatencyDebug })
                  .selectedColor($r('app.color.fluid_blue'))
                  .onChange((isOn: boolean) => {
                    this.storeRef.setShowLatencyDebug(isOn);
                  })
              }
              .width('100%')

              Row({ space: 12 }) {
                Column({ space: 2 }) {
                  Text('离线回放评测')
                    .fontSize(14)
                    .fontWeight(FontWeight.Medium)
                    .fontColor($r('sys.color.font_primary'))
                  Text(
                    this.storeRef.replayStatusText.length > 0
                      ? this.storeRef.replayStatusText
                      : '回放 files/replay/*.pcm 并导出基线指标'
                  )
                    .fontSize(12)
                    .fontColor($r('sys.color.font_secondary'))
                }
                .layoutWeight(1)
                .alignItems(HorizontalAlign.Start)

                Button(this.storeRef.isReplayingBenchmark ? '回放中…' : '运行回放')
                  .height(32)
                  .type(ButtonType.Capsule)
                  .fontSize(12)
                  .fontWeight(FontWeight.Medium)
                  .fontColor(Color.White)
                  .backgroundColor($r('app.color.fluid_blue'))
                  .enabled(!this.storeRef.isReplayingBenchmark && this.storeRef.enginesReady)
                  .padding({ left: 14, right: 14 })
                  .onClick(() => {
                    this.storeRef.runOfflineReplayBenchmark('all');
                  })
              }
              .width('100%')

              Divider().color($r('app.color.hairline_divider')).strokeWidth(0.5)

              Column({ space: 4 }) {
                Row() {
                  Text('当前运行状态')
                    .fontSize(13)
                    .fontWeight(FontWeight.Medium)
                    .fontColor($r('sys.color.font_primary'))
                  Blank()
                  Text(this.storeRef.enginesReady ? '正常' : '未就绪')
                    .fontSize(11)
                    .fontWeight(FontWeight.Medium)
                    .fontColor(this.storeRef.enginesReady ? $r('sys.color.confirm') : $r('sys.color.font_secondary'))
                }
                .width('100%')
                .margin({ bottom: 4 })

                this.buildStatusRow('收音麦克风', this.storeRef.routeInfo.isMicLocked ? '手机内置麦克风' : '系统默认')
                this.buildStatusRow('多人抢话切分', this.storeRef.engineStatus.segmenterBackend)
                this.buildStatusRow('语音听写', this.storeRef.engineStatus.asrBackend)
                this.buildStatusRow('声音识别', this.storeRef.engineStatus.speakerBackend)
                this.buildStatusRow('离线翻译', this.storeRef.engineStatus.translatorBackend)
                this.buildStatusRow('语音播报', this.storeRef.engineStatus.ttsBackend)
                this.buildStatusRow(
                  '温度状态',
                  this.storeRef.thermalTier === 'HOT'
                    ? '偏热（仅字幕保护）'
                    : (this.storeRef.thermalTier === 'WARM' ? '偏温（已自动节能）' : '正常')
                )
              }
              .width('100%')
              .padding(12)
              .borderRadius(14)
              .backgroundColor($r('app.color.surface_elevated'))
            }
          }
          .width('100%')
          .padding(16)
          .borderRadius(20)
          .backgroundColor($r('app.color.surface_card'))
          .border({ width: 0.5, color: $r('app.color.hairline_divider') })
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
