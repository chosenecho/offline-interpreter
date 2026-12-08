import {
  ModelDownloadStatus,
  OfflineModelCatalogItem,
  SENSITIVITY_PRESETS,
  SensitivityConfig,
  SPEECH_SPEED_OPTIONS,
  SpeechSpeedConfig,
} from '../model/InterpreterModels';
import { interpreterStore } from '../viewmodel/InterpreterState';
import { VoiceprintSheetContent } from './FluidVisuals';

@ComponentV2
export struct SettingsHomeView {
  @Param onOpenModels: () => void = () => {};
  @Param onOpenDiagnostics: () => void = () => {};

  @Local showVoiceprintSheet: boolean = false;

  @Builder
  private buildGroupHeader(title: string): void {
    Text(title)
      .fontSize(12)
      .fontWeight(FontWeight.Medium)
      .fontColor($r('sys.color.font_secondary'))
      .padding({ left: 12, top: 18, bottom: 8 })
      .width('100%')
  }

  @Builder
  private buildVoiceprintSheet(): void {
    VoiceprintSheetContent({
      onDismiss: (): void => {
        this.showVoiceprintSheet = false;
      },
    })
  }

  build() {
    List({ space: 0 }) {
      // 顶部避让 HdsNavDestination 56vp 标题栏（滚入毛玻璃背后）
      ListItem() {
        Column().height(56)
      }

      // 组 1：播报与字幕
      ListItemGroup({ header: this.buildGroupHeader('播报与字幕') }) {
        ListItem() {
          Column({ space: 10 }) {
            Row() {
              Text('播报语速')
                .fontSize(15)
                .fontColor($r('sys.color.font_primary'))
              Blank()
              Text(interpreterStore.speechSpeed.rateLabel)
                .fontSize(13)
                .fontColor($r('app.color.fluid_blue'))
                .fontWeight(FontWeight.Medium)
            }
            .width('100%')

            Row({ space: 6 }) {
              ForEach(SPEECH_SPEED_OPTIONS, (opt: SpeechSpeedConfig) => {
                Button(`${opt.label} ${opt.rateLabel}`)
                  .layoutWeight(1)
                  .height(34)
                  .fontSize(12)
                  .type(ButtonType.Capsule)
                  .backgroundColor(
                    interpreterStore.speechSpeed.id === opt.id
                      ? $r('app.color.fluid_blue')
                      : $r('app.color.surface_elevated')
                  )
                  .fontColor(
                    interpreterStore.speechSpeed.id === opt.id
                      ? Color.White
                      : $r('sys.color.font_primary')
                  )
                  .onClick(() => {
                    interpreterStore.selectSpeechSpeed(opt.id);
                  })
              }, (opt: SpeechSpeedConfig): string => opt.id)
            }
            .width('100%')
          }
          .padding(16)
        }

        ListItem() {
          Row({ space: 12 }) {
            Column({ space: 2 }) {
              Text('大号字幕')
                .fontSize(15)
                .fontColor($r('sys.color.font_primary'))
              Text('译文放大至 24fp，适合会议远距离扫视')
                .fontSize(12)
                .fontColor($r('sys.color.font_secondary'))
            }
            .alignItems(HorizontalAlign.Start)
            .layoutWeight(1)

            Toggle({ type: ToggleType.Switch, isOn: interpreterStore.largeSubtitleFont })
              .selectedColor($r('app.color.fluid_blue'))
              .onChange((isOn: boolean) => {
                interpreterStore.setLargeSubtitleFont(isOn);
              })
          }
          .width('100%')
          .padding(16)
        }

        ListItem() {
          Row({ space: 12 }) {
            Column({ space: 2 }) {
              Text('无耳机时允许扬声器外放')
                .fontSize(15)
                .fontColor($r('sys.color.font_primary'))
              Text('接入星闪 / 蓝牙 / 有线耳机时仍自动优先走耳机私密播报')
                .fontSize(12)
                .fontColor($r('sys.color.font_secondary'))
            }
            .alignItems(HorizontalAlign.Start)
            .layoutWeight(1)

            Toggle({ type: ToggleType.Switch, isOn: interpreterStore.allowSpeakerPlayback })
              .selectedColor($r('app.color.fluid_blue'))
              .onChange((isOn: boolean) => {
                interpreterStore.setAllowSpeakerPlayback(isOn);
              })
          }
          .width('100%')
          .padding(16)
        }
      }
      .divider({ strokeWidth: 0.5, color: $r('app.color.hairline_divider'), startMargin: 16, endMargin: 16 })
      .borderRadius(18)
      .backgroundColor($r('app.color.surface_card'))

      // 组 2：声纹与多人
      ListItemGroup({ header: this.buildGroupHeader('声纹与多人') }) {
        ListItem() {
          Row({ space: 12 }) {
            SymbolGlyph($r('sys.symbol.waveform'))
              .fontSize(20)
              .fontColor([$r('app.color.fluid_blue')])

            Column({ space: 2 }) {
              Text('本人 5 秒声纹')
                .fontSize(15)
                .fontColor($r('sys.color.font_primary'))
              Text(interpreterStore.hasVoiceprint ? '已录入 · 自己开口仅记字幕不播报' : '未录入 · 轻点 5 秒快速录入')
                .fontSize(12)
                .fontColor($r('sys.color.font_secondary'))
            }
            .alignItems(HorizontalAlign.Start)
            .layoutWeight(1)

            SymbolGlyph($r('sys.symbol.chevron_right'))
              .fontSize(15)
              .fontColor([$r('sys.color.icon_secondary')])
          }
          .width('100%')
          .padding(16)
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
        }

        ListItem() {
          Column({ space: 10 }) {
            Row() {
              Text('声纹过滤灵敏度')
                .fontSize(15)
                .fontColor($r('sys.color.font_primary'))
              Blank()
              Text(interpreterStore.sensitivity.label)
                .fontSize(13)
                .fontColor($r('app.color.fluid_blue'))
                .fontWeight(FontWeight.Medium)
            }
            .width('100%')

            Row({ space: 6 }) {
              ForEach(SENSITIVITY_PRESETS, (preset: SensitivityConfig) => {
                Button(preset.label)
                  .layoutWeight(1)
                  .height(34)
                  .fontSize(13)
                  .type(ButtonType.Capsule)
                  .backgroundColor(
                    interpreterStore.sensitivity.id === preset.id
                      ? $r('app.color.fluid_blue')
                      : $r('app.color.surface_elevated')
                  )
                  .fontColor(
                    interpreterStore.sensitivity.id === preset.id
                      ? Color.White
                      : $r('sys.color.font_primary')
                  )
                  .onClick(() => {
                    interpreterStore.selectSensitivity(preset.id);
                  })
              }, (preset: SensitivityConfig): string => preset.id)
            }
            .width('100%')
          }
          .padding(16)
        }

        ListItem() {
          Row({ space: 12 }) {
            Column({ space: 2 }) {
              Text('自动区分多位对方（2~6 人）')
                .fontSize(15)
                .fontColor(interpreterStore.hasVoiceprint ? $r('sys.color.font_primary') : $r('sys.color.font_tertiary'))
              Text(interpreterStore.hasVoiceprint
                ? '单人极简隐藏标签，第 2 位对方出现自动启用色标区分'
                : '录入本人 5 秒声纹后自动启用')
                .fontSize(12)
                .fontColor($r('sys.color.font_secondary'))
            }
            .alignItems(HorizontalAlign.Start)
            .layoutWeight(1)

            Toggle({
              type: ToggleType.Switch,
              isOn: interpreterStore.multiSpeakerEnabled && interpreterStore.hasVoiceprint,
            })
              .selectedColor($r('app.color.fluid_blue'))
              .enabled(interpreterStore.hasVoiceprint)
              .onChange((isOn: boolean) => {
                interpreterStore.setMultiSpeakerEnabled(isOn);
              })
          }
          .width('100%')
          .padding(16)
        }
      }
      .divider({ strokeWidth: 0.5, color: $r('app.color.hairline_divider'), startMargin: 16, endMargin: 16 })
      .borderRadius(18)
      .backgroundColor($r('app.color.surface_card'))

      // 组 3：离线与高级
      ListItemGroup({ header: this.buildGroupHeader('离线与高级') }) {
        ListItem() {
          Row({ space: 12 }) {
            SymbolGlyph($r('sys.symbol.arrow_down_circle'))
              .fontSize(20)
              .fontColor([$r('app.color.fluid_blue')])

            Column({ space: 2 }) {
              Text('离线模型包')
                .fontSize(15)
                .fontColor($r('sys.color.font_primary'))
              Text(interpreterStore.requiredModelsReady
                ? '全部核心离线包已就绪 · 100% 本机运行'
                : `已就绪 ${interpreterStore.completedRequiredMb} / ${interpreterStore.totalRequiredMb} MB`)
                .fontSize(12)
                .fontColor($r('sys.color.font_secondary'))
            }
            .alignItems(HorizontalAlign.Start)
            .layoutWeight(1)

            SymbolGlyph($r('sys.symbol.chevron_right'))
              .fontSize(15)
              .fontColor([$r('sys.color.icon_secondary')])
          }
          .width('100%')
          .padding(16)
          .onClick(() => {
            this.onOpenModels();
          })
        }

        ListItem() {
          Row({ space: 12 }) {
            SymbolGlyph($r('sys.symbol.bolt_fill'))
              .fontSize(20)
              .fontColor([$r('sys.color.icon_secondary')])

            Column({ space: 2 }) {
              Text('实验室与硬件诊断')
                .fontSize(15)
                .fontColor($r('sys.color.font_primary'))
              Text('麒麟 NPU 探测、性能测速、耗时微标与演示数据')
                .fontSize(12)
                .fontColor($r('sys.color.font_secondary'))
            }
            .alignItems(HorizontalAlign.Start)
            .layoutWeight(1)

            SymbolGlyph($r('sys.symbol.chevron_right'))
              .fontSize(15)
              .fontColor([$r('sys.color.icon_secondary')])
          }
          .width('100%')
          .padding(16)
          .onClick(() => {
            this.onOpenDiagnostics();
          })
        }
      }
      .divider({ strokeWidth: 0.5, color: $r('app.color.hairline_divider'), startMargin: 16, endMargin: 16 })
      .borderRadius(18)
      .backgroundColor($r('app.color.surface_card'))

      ListItem() {
        Column().height(32)
      }
    }
    .width('100%')
    .height('100%')
    .padding({ left: 16, right: 16 })
    .backgroundColor($r('app.color.canvas_bg'))
    .edgeEffect(EdgeEffect.Spring)
    .scrollBar(BarState.Off)
  }
}

@ComponentV2
export struct ModelManagerPageView {
  private statusFor(id: string): ModelDownloadStatus {
    const _tick: number = interpreterStore.modelVersionTick;
    return interpreterStore.modelManager.getStatus(id);
  }

  private statusLabel(st: ModelDownloadStatus): string {
    if (st.status === 'READY') {
      return '已就绪';
    }
    if (st.status === 'DOWNLOADING') {
      return `下载中 ${Math.round(st.progress * 100)}%`;
    }
    if (st.status === 'ERROR') {
      return st.errorMessage.length > 0 ? st.errorMessage : '下载失败';
    }
    return '未下载';
  }

  build() {
    List({ space: 12 }) {
      ListItem() {
        Column().height(56)
      }

      ListItem() {
        Column({ space: 12 }) {
          Row() {
            Column({ space: 2 }) {
              Text(interpreterStore.requiredModelsReady ? '核心离线包已全部就绪' : '下载核心离线包（约 924 MB）')
                .fontSize(16)
                .fontWeight(FontWeight.Bold)
                .fontColor($r('sys.color.font_primary'))
              Text('中/英文播报直连鸿蒙系统离线 NPU 语音，无需额外下载语音包')
                .fontSize(12)
                .fontColor($r('sys.color.font_secondary'))
            }
            .alignItems(HorizontalAlign.Start)
            .layoutWeight(1)
          }
          .width('100%')

          Row({ space: 10 }) {
            if (!interpreterStore.requiredModelsReady) {
              Button(interpreterStore.isDownloadingAny ? '正在高速下载…' : '一键下载全部必选')
                .layoutWeight(1)
                .height(40)
                .type(ButtonType.Capsule)
                .enabled(!interpreterStore.isDownloadingAny)
                .backgroundColor($r('app.color.fluid_blue'))
                .fontColor(Color.White)
                .onClick(() => {
                  interpreterStore.downloadAllRequired();
                })
            }

            Button('重新扫描本机')
              .height(40)
              .padding({ left: 18, right: 18 })
              .type(ButtonType.Capsule)
              .backgroundColor($r('app.color.surface_elevated'))
              .fontColor($r('sys.color.font_primary'))
              .onClick(() => {
                interpreterStore.modelManager.refreshStates();
                interpreterStore.reloadEngines();
              })
          }
          .width('100%')
        }
        .width('100%')
        .padding(16)
        .borderRadius(18)
        .backgroundColor($r('app.color.surface_card'))
      }

      ForEach(interpreterStore.modelManager.catalog, (spec: OfflineModelCatalogItem) => {
        ListItem() {
          Column({ space: 10 }) {
            Row({ space: 8 }) {
              Column({ space: 3 }) {
                Row({ space: 6 }) {
                  Text(spec.name)
                    .fontSize(15)
                    .fontWeight(FontWeight.Medium)
                    .fontColor($r('sys.color.font_primary'))
                  Text(spec.required ? '必选' : '可选')
                    .fontSize(10)
                    .fontColor(spec.required ? $r('app.color.fluid_blue') : $r('sys.color.font_secondary'))
                    .padding({ left: 6, right: 6, top: 2, bottom: 2 })
                    .borderRadius(6)
                    .backgroundColor($r('app.color.surface_elevated'))
                }
                Text(`${spec.sizeMb} MB · ${spec.description}`)
                  .fontSize(12)
                  .fontColor($r('sys.color.font_secondary'))
                  .lineHeight(18)
              }
              .alignItems(HorizontalAlign.Start)
              .layoutWeight(1)

              Text(this.statusLabel(this.statusFor(spec.id)))
                .fontSize(12)
                .fontWeight(FontWeight.Medium)
                .fontColor(
                  this.statusFor(spec.id).status === 'READY'
                    ? $r('sys.color.confirm')
                    : (this.statusFor(spec.id).status === 'ERROR'
                      ? $r('sys.color.warning')
                      : $r('app.color.fluid_blue'))
                )
            }
            .width('100%')

            if (this.statusFor(spec.id).status === 'DOWNLOADING') {
              Progress({
                value: Math.round(this.statusFor(spec.id).progress * 100),
                total: 100,
                type: ProgressType.Linear,
              })
                .width('100%')
                .color($r('app.color.fluid_blue'))
            }

            Row({ space: 10 }) {
              if (this.statusFor(spec.id).status !== 'READY') {
                Button(this.statusFor(spec.id).status === 'DOWNLOADING' ? '下载中…' : '下载')
                  .height(34)
                  .padding({ left: 18, right: 18 })
                  .fontSize(13)
                  .type(ButtonType.Capsule)
                  .enabled(this.statusFor(spec.id).status !== 'DOWNLOADING')
                  .backgroundColor($r('app.color.fluid_blue'))
                  .fontColor(Color.White)
                  .onClick(() => {
                    interpreterStore.downloadSingleModel(spec);
                  })
              } else {
                Button('删除释放空间')
                  .height(34)
                  .padding({ left: 16, right: 16 })
                  .fontSize(13)
                  .type(ButtonType.Capsule)
                  .backgroundColor($r('app.color.surface_elevated'))
                  .fontColor($r('sys.color.font_secondary'))
                  .onClick(() => {
                    interpreterStore.deleteSingleModel(spec);
                  })
              }
            }
            .width('100%')
            .justifyContent(FlexAlign.End)
          }
          .width('100%')
          .padding(16)
          .borderRadius(18)
          .backgroundColor($r('app.color.surface_card'))
        }
      }, (spec: OfflineModelCatalogItem): string => `${spec.id}_${interpreterStore.modelVersionTick}`)

      ListItem() {
        Column().height(32)
      }
    }
    .width('100%')
    .height('100%')
    .padding({ left: 16, right: 16 })
    .backgroundColor($r('app.color.canvas_bg'))
    .edgeEffect(EdgeEffect.Spring)
    .scrollBar(BarState.Off)
  }
}

@ComponentV2
export struct DiagnosticsPageView {
  @Builder
  private buildDiagRow(label: string, valText: string): void {
    Row({ space: 8 }) {
      Text(label)
        .fontSize(13)
        .fontColor($r('sys.color.font_secondary'))
      Blank()
      Text(valText)
        .fontSize(13)
        .fontWeight(FontWeight.Medium)
        .fontColor($r('sys.color.font_primary'))
        .textAlign(TextAlign.End)
        .constraintSize({ maxWidth: '62%' })
    }
    .width('100%')
    .padding({ top: 5, bottom: 5 })
  }

  build() {
    Scroll() {
      Column({ space: 14 }) {
        Column().height(56)

        // 开发者调试开关卡片
        Row({ space: 12 }) {
          Column({ space: 2 }) {
            Text('字幕下方显示耗时微标')
              .fontSize(15)
              .fontColor($r('sys.color.font_primary'))
            Text('展示每段 ASR、翻译、tok/s 与首音 TTFA 指标')
              .fontSize(12)
              .fontColor($r('sys.color.font_secondary'))
          }
          .alignItems(HorizontalAlign.Start)
          .layoutWeight(1)

          Toggle({ type: ToggleType.Switch, isOn: interpreterStore.showLatencyDebug })
            .selectedColor($r('app.color.fluid_blue'))
            .onChange((isOn: boolean) => {
              interpreterStore.setShowLatencyDebug(isOn);
            })
        }
        .width('100%')
        .padding(16)
        .borderRadius(18)
        .backgroundColor($r('app.color.surface_card'))

        // 麒麟 NPU 与后端硬件探测卡片
        Column({ space: 6 }) {
          Row() {
            Text('硬件加速与推理后端')
              .fontSize(15)
              .fontWeight(FontWeight.Bold)
              .fontColor($r('sys.color.font_primary'))
            Blank()
            Text(interpreterStore.npuInfo.hasNnrtAccelerator ? 'NPU 就绪' : 'CPU 回退')
              .fontSize(11)
              .fontWeight(FontWeight.Medium)
              .fontColor(interpreterStore.npuInfo.hasNnrtAccelerator ? $r('sys.color.confirm') : $r('sys.color.font_secondary'))
              .padding({ left: 8, right: 8, top: 3, bottom: 3 })
              .borderRadius(8)
              .backgroundColor($r('app.color.surface_elevated'))
          }
          .width('100%')
          .margin({ bottom: 4 })

          this.buildDiagRow('芯片架构', `${interpreterStore.npuInfo.arch} (${interpreterStore.npuInfo.cpuFeatures})`)
          this.buildDiagRow('NNRt 加速设备', interpreterStore.npuInfo.nnrtDeviceSummary)
          this.buildDiagRow('CANNKit LLM', interpreterStore.npuInfo.hasCannLlmLibrary ? '可用' : '当前走 llama.cpp KleidiAI')
          this.buildDiagRow('语音识别 (ASR)', interpreterStore.npuInfo.asrBackend)
          this.buildDiagRow('声纹与多人聚类', interpreterStore.npuInfo.speakerBackend)
          this.buildDiagRow('翻译引擎', interpreterStore.npuInfo.translatorBackend)
          this.buildDiagRow('语音合成 (TTS)', interpreterStore.npuInfo.ttsBackend)
          this.buildDiagRow('当前温控档位', interpreterStore.thermalTier)
        }
        .width('100%')
        .padding(16)
        .borderRadius(18)
        .backgroundColor($r('app.color.surface_card'))

        // 实时会话 6 阶段均值卡片
        Column({ space: 6 }) {
          Text(`当前会话均值（${interpreterStore.perfSummary.sampleCount} 句）`)
            .fontSize(15)
            .fontWeight(FontWeight.Bold)
            .fontColor($r('sys.color.font_primary'))
            .width('100%')
            .margin({ bottom: 2 })

          this.buildDiagRow('ASR / 声纹平均', `${interpreterStore.perfSummary.avgAsrMs}ms / ${interpreterStore.perfSummary.avgSpeakerMs}ms`)
          this.buildDiagRow('Hy-MT3 翻译平均', `${interpreterStore.perfSummary.avgTranslateMs}ms (${interpreterStore.perfSummary.avgTokensPerSec.toFixed(1)} tok/s)`)
          this.buildDiagRow('首子句 TTS 合成', interpreterStore.perfSummary.avgTtsFirstClauseMs !== null ? `${interpreterStore.perfSummary.avgTtsFirstClauseMs}ms` : '-')
          this.buildDiagRow('字幕上屏 / 首音 TTFA', `${interpreterStore.perfSummary.avgSubtitleTotalMs}ms / ${interpreterStore.perfSummary.avgAudioTtfaMs !== null ? `${interpreterStore.perfSummary.avgAudioTtfaMs}ms` : '-'}`)
        }
        .width('100%')
        .padding(16)
        .borderRadius(18)
        .backgroundColor($r('app.color.surface_card'))

        // 一键离线测速与演示数据
        Column({ space: 10 }) {
          Text('全链路离线测速与演示')
            .fontSize(15)
            .fontWeight(FontWeight.Bold)
            .fontColor($r('sys.color.font_primary'))
            .width('100%')

          Text('无需开口，实测 ASR + CAM++ + Hy-MT3 Prefill/Decode/tok/s + TTS 首子句延迟。')
            .fontSize(12)
            .fontColor($r('sys.color.font_secondary'))
            .width('100%')

          Row({ space: 10 }) {
            Button(interpreterStore.benchmarkRunning ? '正在测速…' : '开始离线测速')
              .layoutWeight(1)
              .height(40)
              .type(ButtonType.Capsule)
              .enabled(!interpreterStore.benchmarkRunning)
              .backgroundColor($r('app.color.fluid_blue'))
              .fontColor(Color.White)
              .onClick(() => {
                interpreterStore.runOfflineBenchmark();
              })

            Button('注入演示对话')
              .height(40)
              .padding({ left: 16, right: 16 })
              .type(ButtonType.Capsule)
              .backgroundColor($r('app.color.surface_elevated'))
              .fontColor($r('sys.color.font_primary'))
              .onClick(() => {
                interpreterStore.injectPreviewDialogue();
                interpreterStore.showTransientNotice('已在主屏注入多说话人演示对话', 'ok', 2000);
              })
          }
          .width('100%')

          if (interpreterStore.benchmarkStatusText.length > 0) {
            Text(interpreterStore.benchmarkStatusText)
              .fontSize(12)
              .fontColor($r('app.color.fluid_blue'))
              .width('100%')
          }

          if (interpreterStore.benchmarkReport !== null) {
            Column({ space: 4 }) {
              this.buildDiagRow('并行语音 (ASR/声纹)', `${interpreterStore.benchmarkReport.breakdown.asrMs}ms / ${interpreterStore.benchmarkReport.breakdown.speakerMs}ms`)
              this.buildDiagRow('Hy-MT3 翻译总耗时', `${interpreterStore.benchmarkReport.breakdown.translateMs}ms`)
              this.buildDiagRow('Prefill / Decode', `${interpreterStore.benchmarkReport.breakdown.translatePrefillMs ?? 0}ms / ${interpreterStore.benchmarkReport.breakdown.translateDecodeMs ?? 0}ms`)
              this.buildDiagRow('解码吞吐', `${(interpreterStore.benchmarkReport.breakdown.translateTokensPerSec ?? 0).toFixed(1)} tok/s (${interpreterStore.benchmarkReport.breakdown.translateGenTokens ?? 0} tok)`)
              this.buildDiagRow('TTS 首子句 / 整句', `${interpreterStore.benchmarkReport.breakdown.ttsFirstClauseMs ?? 0}ms / ${interpreterStore.benchmarkReport.ttsFullSentenceMs}ms`)
              this.buildDiagRow('字幕上屏 / 首音 TTFA', `${interpreterStore.benchmarkReport.breakdown.totalSubtitleMs}ms / ${interpreterStore.benchmarkReport.breakdown.totalAudioTtfaMs ?? 0}ms`)
              Text(`译文结果：${interpreterStore.benchmarkReport.translatedText}`)
                .fontSize(12)
                .fontColor($r('sys.color.font_secondary'))
                .width('100%')
                .margin({ top: 6 })
            }
            .width('100%')
            .padding(12)
            .borderRadius(12)
            .backgroundColor($r('app.color.surface_elevated'))
          }
        }
        .width('100%')
        .padding(16)
        .borderRadius(18)
        .backgroundColor($r('app.color.surface_card'))

        Column().height(28)
      }
      .width('100%')
      .padding({ left: 16, right: 16 })
    }
    .width('100%')
    .height('100%')
    .backgroundColor($r('app.color.canvas_bg'))
    .align(Alignment.Top)
    .edgeEffect(EdgeEffect.Spring)
    .scrollBar(BarState.Off)
  }
}
