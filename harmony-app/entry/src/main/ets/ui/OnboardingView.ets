import { interpreterStore } from '../viewmodel/InterpreterState';

@ComponentV2
export struct OnboardingView {
  @Local currentStep: number = 0;

  private getDownloadPercent(): number {
    if (interpreterStore.totalRequiredMb <= 0) {
      return 0;
    }
    return Math.min(100, Math.round((interpreterStore.completedRequiredMb * 100) / interpreterStore.totalRequiredMb));
  }

  private async handleRequestMic(): Promise<void> {
    const granted: boolean = await interpreterStore.requestMicPermission();
    if (granted) {
      this.currentStep = 1;
    } else {
      this.getUIContext().getPromptAction().showToast({ message: '未授予麦克风权限，仍可先浏览离线设置' });
    }
  }

  private async handleFinish(): Promise<void> {
    await interpreterStore.completeOnboarding();
  }

  @Builder
  private buildStepIndicator(stepIdx: number, title: string): void {
    Row({ space: 6 }) {
      Text(`${stepIdx + 1}`)
        .fontSize(12)
        .fontWeight(FontWeight.Medium)
        .fontColor(this.currentStep >= stepIdx ? $r('sys.color.font_on_primary') : $r('sys.color.font_secondary'))
        .width(22)
        .height(22)
        .textAlign(TextAlign.Center)
        .borderRadius(11)
        .backgroundColor(this.currentStep >= stepIdx ? $r('sys.color.brand') : $r('sys.color.comp_background_tertiary'))

      Text(title)
        .fontSize(13)
        .fontWeight(this.currentStep === stepIdx ? FontWeight.Medium : FontWeight.Regular)
        .fontColor(this.currentStep === stepIdx ? $r('sys.color.font_primary') : $r('sys.color.font_secondary'))
    }
  }

  @Builder
  private buildStep1Permissions(): void {
    Column({ space: 16 }) {
      SymbolGlyph($r('sys.symbol.mic_fill'))
        .fontSize(48)
        .fontColor([$r('sys.color.brand')])

      Text('100% 端侧离线收音与隐私保护')
        .fontSize(20)
        .fontWeight(FontWeight.Bold)
        .fontColor($r('sys.color.font_primary'))
        .textAlign(TextAlign.Center)

      Text('录音仅绑定手机内置麦克风在内存中实时转译，零录音落盘、零云端上传；译文通过蓝牙 A2DP 通道播报到开放式/夹耳式耳机，绝不外放。')
        .fontSize(14)
        .fontColor($r('sys.color.font_secondary'))
        .lineHeight(22)
        .textAlign(TextAlign.Center)

      Row({ space: 8 }) {
        SymbolGlyph(interpreterStore.hasMicPermission
          ? $r('sys.symbol.checkmark_circle_fill')
          : $r('sys.symbol.info_circle'))
          .fontSize(18)
          .fontColor([interpreterStore.hasMicPermission ? $r('sys.color.confirm') : $r('sys.color.brand')])
        Text(interpreterStore.hasMicPermission ? '麦克风权限已就绪' : '需要麦克风权限用于实时听译与 5 秒声纹注册')
          .fontSize(13)
          .fontColor($r('sys.color.font_primary'))
      }
      .padding(12)
      .width('100%')
      .borderRadius(14)
      .backgroundColor($r('sys.color.comp_background_secondary'))

      Button(interpreterStore.hasMicPermission ? '下一步：离线模型包' : '授予麦克风权限并继续')
        .width('100%')
        .height(44)
        .type(ButtonType.Capsule)
        .backgroundColor($r('sys.color.brand'))
        .fontColor($r('sys.color.font_on_primary'))
        .onClick(() => {
          if (interpreterStore.hasMicPermission) {
            this.currentStep = 1;
          } else {
            this.handleRequestMic();
          }
        })

      Button('稍后授权，先跳过')
        .width('100%')
        .height(40)
        .type(ButtonType.Capsule)
        .backgroundColor($r('sys.color.comp_background_tertiary'))
        .fontColor($r('sys.color.font_primary'))
        .onClick(() => {
          this.currentStep = 1;
        })
    }
    .width('100%')
    .padding(20)
    .borderRadius(20)
    .backgroundColor($r('sys.color.comp_background_primary'))
  }

  @Builder
  private buildStep2Models(): void {
    Column({ space: 16 }) {
      SymbolGlyph($r('sys.symbol.arrow_down_circle'))
        .fontSize(48)
        .fontColor([$r('sys.color.brand')])

      Text('下载离线 AI 核心包（约 924 MB）')
        .fontSize(20)
        .fontWeight(FontWeight.Bold)
        .fontColor($r('sys.color.font_primary'))
        .textAlign(TextAlign.Center)

      Text('包含 Silero-VAD + SenseVoice-Small + CAM++ 声纹 + Hy-MT3-1.8B 翻译。中/英文语音播报直接调用鸿蒙 CoreSpeechKit 系统离线 NPU，免下载 160 MB 语音包。')
        .fontSize(14)
        .fontColor($r('sys.color.font_secondary'))
        .lineHeight(22)
        .textAlign(TextAlign.Center)

      Column({ space: 8 }) {
        Row() {
          Text(interpreterStore.requiredModelsReady ? '全部必选离线模型已就绪' : '核心包下载进度')
            .fontSize(13)
            .fontColor($r('sys.color.font_primary'))
          Blank()
          Text(`${interpreterStore.completedRequiredMb} / ${interpreterStore.totalRequiredMb} MB`)
            .fontSize(13)
            .fontColor($r('sys.color.brand'))
            .fontWeight(FontWeight.Medium)
        }
        .width('100%')

        Progress({ value: this.getDownloadPercent(), total: 100, type: ProgressType.Linear })
          .width('100%')
          .color($r('sys.color.brand'))
      }
      .width('100%')
      .padding(14)
      .borderRadius(14)
      .backgroundColor($r('sys.color.comp_background_secondary'))

      if (interpreterStore.requiredModelsReady) {
        Button('下一步：5 秒本人声纹注册')
          .width('100%')
          .height(44)
          .type(ButtonType.Capsule)
          .backgroundColor($r('sys.color.brand'))
          .fontColor($r('sys.color.font_on_primary'))
          .onClick(() => {
            this.currentStep = 2;
          })
      } else {
        Button(interpreterStore.isDownloadingAny ? '正在从 ModelScope 高速下载...' : '一键下载全部离线核心包')
          .width('100%')
          .height(44)
          .type(ButtonType.Capsule)
          .enabled(!interpreterStore.isDownloadingAny)
          .backgroundColor($r('sys.color.brand'))
          .fontColor($r('sys.color.font_on_primary'))
          .onClick(() => {
            interpreterStore.downloadAllRequired();
          })

        Button('稍后在设置中下载（或通过 hdc 推送），先跳过')
          .width('100%')
          .height(40)
          .type(ButtonType.Capsule)
          .backgroundColor($r('sys.color.comp_background_tertiary'))
          .fontColor($r('sys.color.font_primary'))
          .onClick(() => {
            this.currentStep = 2;
          })
      }
    }
    .width('100%')
    .padding(20)
    .borderRadius(20)
    .backgroundColor($r('sys.color.comp_background_primary'))
  }

  @Builder
  private buildStep3Voiceprint(): void {
    Column({ space: 16 }) {
      SymbolGlyph($r('sys.symbol.waveform'))
        .fontSize(48)
        .fontColor([$r('sys.color.brand')])

      Text('5 秒本人声纹注册（强烈推荐）')
        .fontSize(20)
        .fontWeight(FontWeight.Bold)
        .fontColor($r('sys.color.font_primary'))
        .textAlign(TextAlign.Center)

      Text('录入后你自己的声音仅记字幕不播报，且自动解锁 2~6 位对方多说话人色标区分。请用自然语速朗读：\n「你好，我正在注册离线同声传译声纹，之后请过滤我自己的声音。」')
        .fontSize(14)
        .fontColor($r('sys.color.font_secondary'))
        .lineHeight(22)
        .textAlign(TextAlign.Center)

      Column({ space: 8 }) {
        Text(interpreterStore.enrollStatus)
          .fontSize(13)
          .fontColor(interpreterStore.enrollError ? $r('sys.color.warning') : $r('sys.color.font_primary'))
          .textAlign(TextAlign.Center)
        Progress({ value: Math.round(interpreterStore.enrollProgress * 100), total: 100, type: ProgressType.Linear })
          .width('100%')
          .color($r('sys.color.brand'))
      }
      .width('100%')
      .padding(14)
      .borderRadius(14)
      .backgroundColor($r('sys.color.comp_background_secondary'))

      Button(interpreterStore.enrolling ? '正在采集 5 秒声纹...' : (interpreterStore.hasVoiceprint ? '重新录入 5 秒声纹' : '开始录入 5 秒声纹'))
        .width('100%')
        .height(44)
        .type(ButtonType.Capsule)
        .enabled(!interpreterStore.enrolling)
        .backgroundColor($r('sys.color.brand'))
        .fontColor($r('sys.color.font_on_primary'))
        .onClick(() => {
          interpreterStore.enrollSelfVoiceprint();
        })

      Button(interpreterStore.hasVoiceprint ? '进入同声传译' : '跳过（降级为语种过滤），直接进入')
        .width('100%')
        .height(42)
        .type(ButtonType.Capsule)
        .backgroundColor(interpreterStore.hasVoiceprint ? $r('sys.color.confirm') : $r('sys.color.comp_background_tertiary'))
        .fontColor(interpreterStore.hasVoiceprint ? $r('sys.color.font_on_primary') : $r('sys.color.font_primary'))
        .onClick(() => {
          this.handleFinish();
        })
    }
    .width('100%')
    .padding(20)
    .borderRadius(20)
    .backgroundColor($r('sys.color.comp_background_primary'))
  }

  build() {
    Scroll() {
      Column({ space: 20 }) {
        Column({ space: 6 }) {
          Text('离线同传')
            .fontSize(28)
            .fontWeight(FontWeight.Bold)
            .fontColor($r('sys.color.font_primary'))
          Text('HarmonyOS 原生端侧同声传译 · 麒麟 NPU 优先')
            .fontSize(13)
            .fontColor($r('sys.color.font_secondary'))
        }
        .alignItems(HorizontalAlign.Center)
        .margin({ top: 24 })

        Row({ space: 12 }) {
          this.buildStepIndicator(0, '权限')
          this.buildStepIndicator(1, '离线包')
          this.buildStepIndicator(2, '本人声纹')
        }
        .justifyContent(FlexAlign.Center)

        if (this.currentStep === 0) {
          this.buildStep1Permissions()
        } else if (this.currentStep === 1) {
          this.buildStep2Models()
        } else {
          this.buildStep3Voiceprint()
        }
      }
      .width('100%')
      .constraintSize({ maxWidth: 520 })
      .padding({ left: 20, right: 20, bottom: 32 })
    }
    .width('100%')
    .height('100%')
    .backgroundColor($r('sys.color.background_secondary'))
    .align(Alignment.Top)
  }
}
