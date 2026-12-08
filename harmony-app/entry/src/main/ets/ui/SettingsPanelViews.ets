import {
  ModelDownloadStatus,
  OfflineModelCatalogItem,
  SENSITIVITY_PRESETS,
  SensitivityConfig,
  SPEECH_SPEED_OPTIONS,
  SpeechSpeedConfig,
} from '../model/InterpreterModels';
import { interpreterStore } from '../viewmodel/InterpreterState';

@ComponentV2
export struct SettingsHomeView {
  @Param onOpenVoiceprint: () => void = () => {};
  @Param onOpenModels: () => void = () => {};
  @Param onOpenDiagnostics: () => void = () => {};

  @Builder
  private buildGroupHeader(title: string): void {
    Text(title)
      .fontSize(13)
      .fontWeight(FontWeight.Medium)
      .fontColor($r('sys.color.font_secondary'))
      .padding({ left: 16, top: 14, bottom: 6 })
      .width('100%')
  }

  build() {
    List({ space: 0 }) {
      // 分组 1：声纹与多人说话人
      ListItemGroup({ header: this.buildGroupHeader('声纹与多人说话人') }) {
        ListItem() {
          Row({ space: 12 }) {
            SymbolGlyph($r('sys.symbol.person_fill'))
              .fontSize(20)
              .fontColor([$r('sys.color.brand')])
            Column({ space: 2 }) {
              Text('本人声纹（5 秒注册）')
                .fontSize(16)
                .fontColor($r('sys.color.font_primary'))
              Text(interpreterStore.hasVoiceprint ? '已注册 · 本人开口仅记字幕不播报' : '未注册 · 当前使用语种过滤兜底')
                .fontSize(12)
                .fontColor($r('sys.color.font_secondary'))
            }
            .alignItems(HorizontalAlign.Start)
            .layoutWeight(1)
            SymbolGlyph($r('sys.symbol.chevron_right'))
              .fontSize(16)
              .fontColor([$r('sys.color.icon_secondary')])
          }
          .width('100%')
          .padding(14)
          .onClick(() => {
            this.onOpenVoiceprint();
          })
        }

        ListItem() {
          Row({ space: 12 }) {
            Column({ space: 2 }) {
              Text('启用本人声纹过滤')
                .fontSize(16)
                .fontColor($r('sys.color.font_primary'))
              Text('关闭后将仅按目标语种判定是否翻译')
                .fontSize(12)
                .fontColor($r('sys.color.font_secondary'))
            }
            .alignItems(HorizontalAlign.Start)
            .layoutWeight(1)
            Toggle({ type: ToggleType.Switch, isOn: interpreterStore.voiceprintEnabled })
              .selectedColor($r('sys.color.brand'))
              .enabled(interpreterStore.hasVoiceprint)
              .onChange((isOn: boolean) => {
                interpreterStore.setVoiceprintEnabled(isOn);
              })
          }
          .width('100%')
          .padding(14)
        }

        ListItem() {
          Column({ space: 8 }) {
            Row({ space: 12 }) {
              Column({ space: 2 }) {
                Text('自动区分多位对方（2~6 人）')
                  .fontSize(16)
                  .fontColor(interpreterStore.hasVoiceprint ? $r('sys.color.font_primary') : $r('sys.color.font_tertiary'))
                Text(interpreterStore.hasVoiceprint
                  ? '复用并行 CAM++ 声纹零延迟色标区分，支持轻点改名与合并'
                  : '请先录入 5 秒本人声纹以启用多人色标区分')
                  .fontSize(12)
                  .fontColor($r('sys.color.font_secondary'))
              }
              .alignItems(HorizontalAlign.Start)
              .layoutWeight(1)
              Toggle({ type: ToggleType.Switch, isOn: interpreterStore.multiSpeakerEnabled && interpreterStore.hasVoiceprint })
                .selectedColor($r('sys.color.brand'))
                .enabled(interpreterStore.hasVoiceprint)
                .onChange((isOn: boolean) => {
                  interpreterStore.setMultiSpeakerEnabled(isOn);
                })
            }
            .width('100%')
          }
          .padding(14)
        }

        ListItem() {
          Column({ space: 8 }) {
            Text('声纹过滤灵敏度')
              .fontSize(15)
              .fontColor($r('sys.color.font_primary'))
              .width('100%')
            Row({ space: 8 }) {
              ForEach(SENSITIVITY_PRESETS, (preset: SensitivityConfig) => {
                Button(preset.label)
                  .layoutWeight(1)
                  .height(34)
                  .type(ButtonType.Capsule)
                  .fontSize(13)
                  .backgroundColor(
                    interpreterStore.sensitivity.id === preset.id
                      ? $r('sys.color.brand')
                      : $r('sys.color.comp_background_secondary')
                  )
                  .fontColor(
                    interpreterStore.sensitivity.id === preset.id
                      ? $r('sys.color.font_on_primary')
                      : $r('sys.color.font_primary')
                  )
                  .onClick(() => {
                    interpreterStore.selectSensitivity(preset.id);
                  })
              }, (preset: SensitivityConfig): string => preset.id)
            }
            .width('100%')
          }
          .padding(14)
        }
      }
      .backgroundColor($r('sys.color.comp_background_primary'))
      .borderRadius(16)
      .divider({ strokeWidth: 0.5, color: $r('sys.color.comp_divider'), startMargin: 14, endMargin: 14 })

      // 分组 2：离线模型与 NPU 加速包
      ListItemGroup({ header: this.buildGroupHeader('离线模型与 NPU 加速') }) {
        ListItem() {
          Row({ space: 12 }) {
            SymbolGlyph($r('sys.symbol.arrow_down_circle'))
              .fontSize(20)
              .fontColor([$r('sys.color.brand')])
            Column({ space: 2 }) {
              Text('离线模型管理中心')
                .fontSize(16)
                .fontColor($r('sys.color.font_primary'))
              Text(interpreterStore.requiredModelsReady
                ? '必选 4 套件已就绪 · 中/英 TTS 走系统 NPU 零占用'
                : `已就绪 ${interpreterStore.completedRequiredMb} / ${interpreterStore.totalRequiredMb} MB`)
                .fontSize(12)
                .fontColor($r('sys.color.font_secondary'))
            }
            .alignItems(HorizontalAlign.Start)
            .layoutWeight(1)
            SymbolGlyph($r('sys.symbol.chevron_right'))
              .fontSize(16)
              .fontColor([$r('sys.color.icon_secondary')])
          }
          .width('100%')
          .padding(14)
          .onClick(() => {
            this.onOpenModels();
          })
        }
      }
      .backgroundColor($r('sys.color.comp_background_primary'))
      .borderRadius(16)

      // 分组 3：听译播报与显示偏好
      ListItemGroup({ header: this.buildGroupHeader('播报与字幕显示') }) {
        ListItem() {
          Column({ space: 8 }) {
            Text('耳机译文播报语速')
              .fontSize(15)
              .fontColor($r('sys.color.font_primary'))
              .width('100%')
            Row({ space: 8 }) {
              ForEach(SPEECH_SPEED_OPTIONS, (opt: SpeechSpeedConfig) => {
                Button(`${opt.label} ${opt.rateLabel}`)
                  .layoutWeight(1)
                  .height(34)
                  .type(ButtonType.Capsule)
                  .fontSize(13)
                  .backgroundColor(
                    interpreterStore.speechSpeed.id === opt.id
                      ? $r('sys.color.brand')
                      : $r('sys.color.comp_background_secondary')
                  )
                  .fontColor(
                    interpreterStore.speechSpeed.id === opt.id
                      ? $r('sys.color.font_on_primary')
                      : $r('sys.color.font_primary')
                  )
                  .onClick(() => {
                    interpreterStore.selectSpeechSpeed(opt.id);
                  })
              }, (opt: SpeechSpeedConfig): string => opt.id)
            }
            .width('100%')
          }
          .padding(14)
        }

        ListItem() {
          Row({ space: 12 }) {
            Column({ space: 2 }) {
              Text('大号字幕模式')
                .fontSize(16)
                .fontColor($r('sys.color.font_primary'))
              Text('放大译文与原文字号，方便会议室远距离扫读')
                .fontSize(12)
                .fontColor($r('sys.color.font_secondary'))
            }
            .alignItems(HorizontalAlign.Start)
            .layoutWeight(1)
            Toggle({ type: ToggleType.Switch, isOn: interpreterStore.largeSubtitleFont })
              .selectedColor($r('sys.color.brand'))
              .onChange((isOn: boolean) => {
                interpreterStore.setLargeSubtitleFont(isOn);
              })
          }
          .width('100%')
          .padding(14)
        }

        ListItem() {
          Row({ space: 12 }) {
            Column({ space: 2 }) {
              Text('字幕气泡显示单句耗时')
                .fontSize(16)
                .fontColor($r('sys.color.font_primary'))
              Text('展示 ASR / 声纹 / 翻译 tok/s / 首子句 TTFA 调试信息')
                .fontSize(12)
                .fontColor($r('sys.color.font_secondary'))
            }
            .alignItems(HorizontalAlign.Start)
            .layoutWeight(1)
            Toggle({ type: ToggleType.Switch, isOn: interpreterStore.showLatencyDebug })
              .selectedColor($r('sys.color.brand'))
              .onChange((isOn: boolean) => {
                interpreterStore.setShowLatencyDebug(isOn);
              })
          }
          .width('100%')
          .padding(14)
        }
      }
      .backgroundColor($r('sys.color.comp_background_primary'))
      .borderRadius(16)
      .divider({ strokeWidth: 0.5, color: $r('sys.color.comp_divider'), startMargin: 14, endMargin: 14 })

      // 分组 4：麒麟 NPU / 音频诊断与性能测速
      ListItemGroup({ header: this.buildGroupHeader('硬件诊断与离线测速') }) {
        ListItem() {
          Row({ space: 12 }) {
            SymbolGlyph($r('sys.symbol.bolt_fill'))
              .fontSize(20)
              .fontColor([$r('sys.color.brand')])
            Column({ space: 2 }) {
              Text('麒麟 NPU、音频路由与全链路测速')
                .fontSize(16)
                .fontColor($r('sys.color.font_primary'))
              Text(interpreterStore.npuInfo.nnrtDeviceSummary)
                .fontSize(12)
                .fontColor($r('sys.color.font_secondary'))
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
            }
            .alignItems(HorizontalAlign.Start)
            .layoutWeight(1)
            SymbolGlyph($r('sys.symbol.chevron_right'))
              .fontSize(16)
              .fontColor([$r('sys.color.icon_secondary')])
          }
          .width('100%')
          .padding(14)
          .onClick(() => {
            this.onOpenDiagnostics();
          })
        }
      }
      .backgroundColor($r('sys.color.comp_background_primary'))
      .borderRadius(16)
    }
    .width('100%')
    .height('100%')
    .padding({ left: 16, right: 16, bottom: 28 })
    .backgroundColor($r('sys.color.background_secondary'))
    .edgeEffect(EdgeEffect.Spring)
  }
}

@ComponentV2
export struct VoiceprintEnrollPageView {
  build() {
    Scroll() {
      Column({ space: 16 }) {
        Column({ space: 12 }) {
          SymbolGlyph($r('sys.symbol.waveform'))
            .fontSize(48)
            .fontColor([$r('sys.color.brand')])

          Text(interpreterStore.hasVoiceprint ? '本人声纹已生效' : '录入 5 秒本人声纹')
            .fontSize(20)
            .fontWeight(FontWeight.Bold)
            .fontColor($r('sys.color.font_primary'))

          Text('请靠近手机以自然语速朗读约 5 秒：\n「你好，我正在录制离线同声传译声纹，之后系统会自动过滤我自己的声音并开启多人区分。」')
            .fontSize(14)
            .fontColor($r('sys.color.font_secondary'))
            .lineHeight(22)
            .textAlign(TextAlign.Center)

          Progress({ value: Math.round(interpreterStore.enrollProgress * 100), total: 100, type: ProgressType.Linear })
            .width('100%')
            .color($r('sys.color.brand'))

          Text(interpreterStore.enrollStatus)
            .fontSize(13)
            .fontColor(interpreterStore.enrollError ? $r('sys.color.warning') : $r('sys.color.font_secondary'))
            .textAlign(TextAlign.Center)

          Button(interpreterStore.enrolling ? '采集中（5 秒）...' : (interpreterStore.hasVoiceprint ? '重新录入 5 秒声纹' : '开始录入 5 秒声纹'))
            .width('100%')
            .height(44)
            .type(ButtonType.Capsule)
            .enabled(!interpreterStore.enrolling)
            .backgroundColor($r('sys.color.brand'))
            .fontColor($r('sys.color.font_on_primary'))
            .onClick(() => {
              interpreterStore.enrollSelfVoiceprint();
            })

          if (interpreterStore.hasVoiceprint) {
            Button('清除已注册声纹')
              .width('100%')
              .height(40)
              .type(ButtonType.Capsule)
              .backgroundColor($r('sys.color.comp_background_tertiary'))
              .fontColor($r('sys.color.warning'))
              .onClick(() => {
                interpreterStore.deleteSelfVoiceprint();
              })
          }
        }
        .width('100%')
        .padding(20)
        .borderRadius(18)
        .backgroundColor($r('sys.color.comp_background_primary'))
      }
      .width('100%')
      .padding(16)
    }
    .width('100%')
    .height('100%')
    .backgroundColor($r('sys.color.background_secondary'))
    .align(Alignment.Top)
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
    if (st.status === 'VERIFYING') {
      return '校验中';
    }
    if (st.status === 'ERROR') {
      return `失败: ${st.errorMessage}`;
    }
    return '未下载';
  }

  build() {
    List({ space: 12 }) {
      ListItem() {
        Column({ space: 10 }) {
          Row() {
            Text('首次必装核心包')
              .fontSize(16)
              .fontWeight(FontWeight.Bold)
              .fontColor($r('sys.color.font_primary'))
            Blank()
            Text(`${interpreterStore.completedRequiredMb} / ${interpreterStore.totalRequiredMb} MB`)
              .fontSize(13)
              .fontColor($r('sys.color.brand'))
          }
          .width('100%')

          Text('中/英文播报直接走系统 CoreSpeechKit 离线 NPU，免下载 160 MB 语音包。放置 campplus.ms / sensevoice.ms 后自动开启麒麟 NNRt 加速。')
            .fontSize(12)
            .fontColor($r('sys.color.font_secondary'))
            .lineHeight(18)

          Row({ space: 10 }) {
            Button(interpreterStore.requiredModelsReady ? '必选核心包已全部就绪' : '一键下载全部必选包')
              .layoutWeight(1)
              .height(40)
              .type(ButtonType.Capsule)
              .enabled(!interpreterStore.requiredModelsReady && !interpreterStore.isDownloadingAny)
              .backgroundColor($r('sys.color.brand'))
              .fontColor($r('sys.color.font_on_primary'))
              .onClick(() => {
                interpreterStore.downloadAllRequired();
              })

            Button('重新扫描')
              .height(40)
              .type(ButtonType.Capsule)
              .backgroundColor($r('sys.color.comp_background_secondary'))
              .fontColor($r('sys.color.font_primary'))
              .onClick(() => {
                interpreterStore.reloadEngines();
                this.getUIContext().getPromptAction().showToast({ message: '已重新扫描沙箱权重并热重载引擎' });
              })
          }
          .width('100%')
        }
        .padding(16)
        .borderRadius(16)
        .backgroundColor($r('sys.color.comp_background_primary'))
      }

      ForEach(interpreterStore.modelManager.catalog, (spec: OfflineModelCatalogItem) => {
        ListItem() {
          Column({ space: 8 }) {
            Row({ space: 8 }) {
              Text(spec.name)
                .fontSize(15)
                .fontWeight(FontWeight.Medium)
                .fontColor($r('sys.color.font_primary'))
                .layoutWeight(1)
              Text(`${spec.sizeMb} MB`)
                .fontSize(12)
                .fontColor($r('sys.color.font_secondary'))
            }
            .width('100%')

            Text(spec.description)
              .fontSize(12)
              .fontColor($r('sys.color.font_secondary'))
              .width('100%')

            if (this.statusFor(spec.id).status === 'DOWNLOADING') {
              Progress({ value: Math.round(this.statusFor(spec.id).progress * 100), total: 100, type: ProgressType.Linear })
                .width('100%')
                .color($r('sys.color.brand'))
            }

            Row({ space: 10 }) {
              Text(this.statusLabel(this.statusFor(spec.id)))
                .fontSize(12)
                .fontColor(this.statusFor(spec.id).status === 'READY'
                  ? $r('sys.color.confirm')
                  : (this.statusFor(spec.id).status === 'ERROR' ? $r('sys.color.warning') : $r('sys.color.font_secondary')))
                .layoutWeight(1)

              if (this.statusFor(spec.id).status === 'READY') {
                Button('删除')
                  .height(30)
                  .fontSize(12)
                  .type(ButtonType.Capsule)
                  .backgroundColor($r('sys.color.comp_background_secondary'))
                  .fontColor($r('sys.color.warning'))
                  .onClick(() => {
                    interpreterStore.deleteSingleModel(spec);
                  })
              } else {
                Button(this.statusFor(spec.id).status === 'DOWNLOADING' ? '下载中...' : '下载')
                  .height(30)
                  .fontSize(12)
                  .type(ButtonType.Capsule)
                  .enabled(this.statusFor(spec.id).status !== 'DOWNLOADING')
                  .backgroundColor($r('sys.color.brand'))
                  .fontColor($r('sys.color.font_on_primary'))
                  .onClick(() => {
                    interpreterStore.downloadSingleModel(spec);
                  })
              }
            }
            .width('100%')
          }
          .padding(14)
          .borderRadius(16)
          .backgroundColor($r('sys.color.comp_background_primary'))
        }
      }, (spec: OfflineModelCatalogItem): string => `${spec.id}_${interpreterStore.modelVersionTick}`)
    }
    .width('100%')
    .height('100%')
    .padding({ left: 16, right: 16, top: 8, bottom: 28 })
    .backgroundColor($r('sys.color.background_secondary'))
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
        .width(108)
      Text(valText)
        .fontSize(13)
        .fontColor($r('sys.color.font_primary'))
        .layoutWeight(1)
        .textAlign(TextAlign.End)
    }
    .width('100%')
    .padding({ top: 4, bottom: 4 })
  }

  build() {
    Scroll() {
      Column({ space: 14 }) {
        // 1. 麒麟 NPU 与原生推理后端卡片
        Column({ space: 6 }) {
          Text('麒麟 NPU 与端侧推理引擎')
            .fontSize(16)
            .fontWeight(FontWeight.Bold)
            .fontColor($r('sys.color.font_primary'))
            .width('100%')

          this.buildDiagRow('CPU 架构与指令', `${interpreterStore.npuInfo.arch} (${interpreterStore.npuInfo.cpuFeatures})`)
          this.buildDiagRow('MindSpore NNRt', interpreterStore.npuInfo.nnrtDeviceSummary)
          this.buildDiagRow('CANNKit LLM 库', interpreterStore.npuInfo.hasCannLlmLibrary ? '系统已支持 (API 24+)' : '当前设备未提供（走 KleidiAI/AVX2）')
          this.buildDiagRow('ASR 语音识别', interpreterStore.npuInfo.asrBackend)
          this.buildDiagRow('CAM++ 声纹', interpreterStore.npuInfo.speakerBackend)
          this.buildDiagRow('Hy-MT3 翻译', interpreterStore.npuInfo.translatorBackend)
          this.buildDiagRow('TTS 语音合成', interpreterStore.npuInfo.ttsBackend)
        }
        .width('100%')
        .padding(16)
        .borderRadius(16)
        .backgroundColor($r('sys.color.comp_background_primary'))

        // 2. 音频单流路由与温控卡片
        Column({ space: 6 }) {
          Text('音频路由锁死与温控状态')
            .fontSize(16)
            .fontWeight(FontWeight.Bold)
            .fontColor($r('sys.color.font_primary'))
            .width('100%')

          this.buildDiagRow('录音输入源', interpreterStore.routeInfo.builtInMicName ?? '未检测到内置麦')
          this.buildDiagRow('耳机输出通道', interpreterStore.routeInfo.isHeadphoneConnected
            ? `${interpreterStore.routeInfo.headphoneName ?? '已连接'} (${interpreterStore.routeInfo.headphoneTypeLabel ?? 'A2DP'})`
            : '未连接（静默仅字幕防公放）')
          this.buildDiagRow('26.0 单流硬锁', interpreterStore.routeInfo.isSingleStreamLocked ? '已启用 AudioDeviceEnhanceManager' : '系统默认路由')
          this.buildDiagRow('机身温控档位', interpreterStore.thermalTier)
          this.buildDiagRow('模型沙箱目录', interpreterStore.modelManager.getModelsRoot())
        }
        .width('100%')
        .padding(16)
        .borderRadius(16)
        .backgroundColor($r('sys.color.comp_background_primary'))

        // 3. 一键全链路离线测速卡片
        Column({ space: 10 }) {
          Text('一键全链路离线测速')
            .fontSize(16)
            .fontWeight(FontWeight.Bold)
            .fontColor($r('sys.color.font_primary'))
            .width('100%')

          Text('无需开口，使用 2.5 秒测试音频实测 ASR + CAM++ + Hy-MT3 Prefill/Decode/tok/s + TTS 首子句延迟。')
            .fontSize(12)
            .fontColor($r('sys.color.font_secondary'))
            .width('100%')

          Row({ space: 10 }) {
            Button(interpreterStore.benchmarkRunning ? '正在测速...' : '开始离线测速')
              .layoutWeight(1)
              .height(40)
              .type(ButtonType.Capsule)
              .enabled(!interpreterStore.benchmarkRunning)
              .backgroundColor($r('sys.color.brand'))
              .fontColor($r('sys.color.font_on_primary'))
              .onClick(() => {
                interpreterStore.runOfflineBenchmark();
              })

            Button('注入模拟对话')
              .height(40)
              .type(ButtonType.Capsule)
              .backgroundColor($r('sys.color.comp_background_secondary'))
              .fontColor($r('sys.color.font_primary'))
              .onClick(() => {
                interpreterStore.injectPreviewDialogue();
                this.getUIContext().getPromptAction().showToast({ message: '已在主字幕流注入多说话人演示对话' });
              })
          }
          .width('100%')

          if (interpreterStore.benchmarkStatusText.length > 0) {
            Text(interpreterStore.benchmarkStatusText)
              .fontSize(12)
              .fontColor($r('sys.color.brand'))
              .width('100%')
          }

          if (interpreterStore.benchmarkReport !== null) {
            Column({ space: 4 }) {
              this.buildDiagRow('并行语音 (ASR/声纹)', `${interpreterStore.benchmarkReport.breakdown.asrMs}ms / ${interpreterStore.benchmarkReport.breakdown.speakerMs}ms`)
              this.buildDiagRow('Hy-MT3 翻译总耗时', `${interpreterStore.benchmarkReport.breakdown.translateMs}ms`)
              this.buildDiagRow('翻译 Prefill / Decode', `${interpreterStore.benchmarkReport.breakdown.translatePrefillMs ?? 0}ms / ${interpreterStore.benchmarkReport.breakdown.translateDecodeMs ?? 0}ms`)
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
            .backgroundColor($r('sys.color.comp_background_secondary'))
          }
        }
        .width('100%')
        .padding(16)
        .borderRadius(16)
        .backgroundColor($r('sys.color.comp_background_primary'))
      }
      .width('100%')
      .padding({ left: 16, right: 16, top: 8, bottom: 28 })
    }
    .width('100%')
    .height('100%')
    .backgroundColor($r('sys.color.background_secondary'))
    .align(Alignment.Top)
  }
}
