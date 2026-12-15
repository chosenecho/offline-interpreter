import { UiTokens } from './theme/UiTokens';
import { ChoiceRow } from './components/ChoiceRow';
import { SettingsRow } from './components/SettingsRow';
import { SubtitlePreferences } from './components/SubtitlePreferences';
import { PlaybackButton } from './PlaybackButton';
import { showInterpreterToast } from './UiFeedback';
import { QWEN3_TTS_VOICES, SPEECH_SPEED_OPTIONS, SpeechSpeedConfig, TtsVoiceOption } from '../model/InterpreterModels';
import { hotwordSummary, needsMuteToggle } from '../model/SettingsValues';
import { VoiceprintEnrollSheet } from './VoiceprintEnrollSheet';
import { interpreterStore } from '../viewmodel/InterpreterState';

@ComponentV2
export struct SettingsPageView {
  @Local choosingVoice: boolean = false;
  @Local choosingSpeed: boolean = false;
  @Local voiceSheet: boolean = false;
  @Require @Param openInfo: (route: string) => void;
  @Param onPreview: () => void = (): void => {};
  @Param onOpenModels: () => void = (): void => {};
  @Param onAdvanced: () => void = (): void => {};
  @Param onHotwords: () => void = (): void => {};
  private readonly storeRef = interpreterStore;

  private getModelSummaryBadge(): string { return this.storeRef.requiredModelsReady ? '已就绪' : (this.storeRef.isDownloadingAny ? '下载中…' : (this.storeRef.interpretationModelsInstalled ? '字幕可用' : '待准备')); }
  private isVoiceSelected(v: TtsVoiceOption): boolean { return this.storeRef.ttsVoice.id === v.id; }
  private handleSelectVoice(v: TtsVoiceOption): void { this.storeRef.triggerHaptic(10); void this.storeRef.selectTtsVoice(v.id); }

  aboutToDisappear(): void { if (this.choosingVoice) this.storeRef.stopPreview(); }

  private async audition(voice: TtsVoiceOption): Promise<void> {
    const notice = await this.storeRef.previewVoice(voice);
    if (notice && this.choosingVoice) {
      if (!this.storeRef.modelManager.isKindReady('QWEN3_TTS_0_6B')) {
        this.choosingVoice = false;
        this.onOpenModels();
      }
      showInterpreterToast(this.getUIContext(), notice);
    }
  }

  @Builder
  private voiceOptions(): void {
    Column({ space: 8 }) {
      Text(this.storeRef.playbackModelNoticeVisible ? '播报模型正在准备' : '轻点名称选择音色，轻点播放键试听')
        .fontSize(UiTokens.caption).fontColor($r('app.color.ink_muted'))
      List({ space: 4 }) {
        ForEach(QWEN3_TTS_VOICES, (voice: TtsVoiceOption) => {
          ListItem() {
            Row({ space: 8 }) {
              ChoiceRow({
                label: voice.name, detail: voice.tag, chosen: this.isVoiceSelected(voice),
                controlId: 'choose_' + voice.id, choose: (): void => { this.handleSelectVoice(voice); },
              }).layoutWeight(1)
              PlaybackButton({
                active: this.storeRef.playback.voiceId === voice.id, label: '试听' + voice.name,
                controlId: 'audition_' + voice.id, activate: (): void => { void this.audition(voice); },
              })
            }.width('100%')
          }
        }, (voice: TtsVoiceOption): string => voice.id)
      }.width('100%').layoutWeight(1)
    }.width('100%').height('100%').padding({ left: 16, right: 16, bottom: UiTokens.bottom })
  }

  @Builder
  private speedOptions(): void {
    Scroll() {
      Column() {
        ForEach(SPEECH_SPEED_OPTIONS, (speed: SpeechSpeedConfig) => {
          ChoiceRow({
            label: speed.label + '  ' + speed.rateLabel, chosen: this.storeRef.speechSpeed.id === speed.id,
            controlId: 'speed_' + speed.id, choose: (): void => {
              void this.storeRef.selectSpeechSpeed(speed.id);
              this.choosingSpeed = false;
            },
          })
        }, (speed: SpeechSpeedConfig): string => speed.id)
      }.width('100%').padding({ left: UiTokens.gutter, right: UiTokens.gutter, bottom: UiTokens.bottom })
    }.width('100%')
  }

  @Builder
  private header(title: string): void {
    Text(title).fontSize(UiTokens.caption).fontWeight(FontWeight.Medium).fontColor($r('sys.color.font_secondary'))
      .width('100%').padding({ left: 20 })
  }

  @Builder
  private divider(): void {
    Divider().margin({ left: 20, right: 20 }).color($r('app.color.hairline_divider'))
  }

  @Builder
  private setting(label: string, checked: () => boolean, change: (value: boolean) => void): void {
    Row({ space: 12 }) {
      Text(label).fontSize(UiTokens.body).fontColor($r('sys.color.font_primary')).layoutWeight(1)
      Toggle({ type: ToggleType.Switch, isOn: checked() }).selectedColor($r('app.color.accent'))
        .accessibilityText(label).onChange(change)
    }.width('100%').constraintSize({ minHeight: 52 }).padding({ left: 20, right: 20, top: 4, bottom: 4 })
  }

  @Builder
  private link(label: string, current: () => string, open: () => void): void {
    SettingsRow({ label: label, detail: current(), open: open })
  }

  @Builder
  private voiceSettings(): void { VoiceprintEnrollSheet() }

  build() {
    Scroll() {
      Column({ space: 16 }) {
        Column({ space: 6 }) {
          Column() {
            this.link('听译环境检查', (): string => !this.storeRef.interpretationModelsInstalled ? '待准备' :
              (!this.storeRef.hasMicPermission ? '待授权' : '查看状态'), (): void => this.openInfo('check'))
            this.divider()
            this.link('离线资源', (): string => this.getModelSummaryBadge(), this.onOpenModels)
          }.width('100%').borderRadius(UiTokens.radius).clip(true).backgroundColor($r('app.color.surface_card'))
        }
        Column({ space: 6 }) {
          this.header('字幕预览')
          Column() {
            SubtitlePreferences({
              large: this.storeRef.largeSubtitleFont, bilingual: this.storeRef.showOriginal,
              onOriginal: (v: boolean): void => { void this.storeRef.setShowOriginal(v); },
              onSize: (v: boolean): void => { this.storeRef.setLargeSubtitleFont(v); },
            })
          }.width('100%').borderRadius(UiTokens.radius).clip(true).backgroundColor($r('app.color.surface_card'))
        }
        Column({ space: 6 }) {
          this.header('声音与播报 · 仅中文和英语译文')
          Column() {
            this.setting('自动播报', (): boolean => !this.storeRef.isMuted, (v: boolean): void => {
              if (needsMuteToggle(v, this.storeRef.isMuted)) this.storeRef.toggleMute();
            })
            this.divider()
            Row() {
              this.link('播报音色', (): string => this.storeRef.ttsVoice.name, (): void => { this.choosingVoice = true; })
            }.width('100%').bindSheet(this.choosingVoice, this.voiceOptions(), {
              detents: [SheetSize.MEDIUM, SheetSize.LARGE], dragBar: true, title: { title: '播报音色' },
              backgroundColor: $r('app.color.surface_card'), onDisappear: (): void => { this.choosingVoice = false; this.storeRef.stopPreview(); },
            })
            this.divider()
            Row() {
              this.link('播报语速', (): string => this.storeRef.speechSpeed.label + ' ' + this.storeRef.speechSpeed.rateLabel,
                (): void => { this.choosingSpeed = true; })
            }.width('100%').bindSheet(this.choosingSpeed, this.speedOptions(), {
              detents: [SheetSize.FIT_CONTENT, SheetSize.LARGE], dragBar: true, title: { title: '播报语速' },
              backgroundColor: $r('app.color.surface_card'), onDisappear: (): void => { this.choosingSpeed = false; },
            })
          }.width('100%').borderRadius(UiTokens.radius).clip(true).backgroundColor($r('app.color.surface_card'))
        }
        Column({ space: 6 }) {
          this.header('听译偏好')
          Column() {
            Row() {
              this.link('声纹与多人区分', (): string => this.storeRef.voiceprintDeletePending ? '声纹待删除' : this.storeRef.hasVoiceprint ?
                (this.storeRef.voiceprintEnabled ? '过滤已开启' : '过滤已关闭') : '未录入', (): void => { this.voiceSheet = true; })
            }.width('100%').bindSheet(this.voiceSheet, this.voiceSettings(), {
              detents: [SheetSize.FIT_CONTENT, SheetSize.LARGE], dragBar: true, title: { title: '我的声音与多人区分' },
              backgroundColor: $r('app.color.surface_card'), onDisappear: (): void => { this.voiceSheet = false; },
            })
            this.divider()
            this.link('专有名词', (): string => hotwordSummary(this.storeRef.asrHotwords), this.onHotwords)
          }.width('100%').borderRadius(UiTokens.radius).clip(true).backgroundColor($r('app.color.surface_card'))
        }
        Column({ space: 6 }) {
          this.header('数据与支持')
          Column() {
            this.link('存储与隐私', (): string => '', (): void => this.openInfo('storage'))
            this.divider()
            this.link('使用指南与常见问题', (): string => '', (): void => this.openInfo('guide'))
            this.divider()
            Row() {
              this.link('体验示例对话', (): string => '', this.onPreview)
            }.width('100%').enabled(!this.storeRef.isRunning && !this.storeRef.enrolling && !this.storeRef.isReplayingBenchmark)
            this.divider()
            this.link('高级设置', (): string => '', this.onAdvanced)
            this.divider()
            this.link('关于耳边译', (): string => '0.9.0', (): void => this.openInfo('about'))
          }.width('100%').borderRadius(UiTokens.radius).clip(true).backgroundColor($r('app.color.surface_card'))
        }
      }.width('100%').constraintSize({ maxWidth: UiTokens.pageWidth }).padding({ left: UiTokens.gutter, right: UiTokens.gutter, top: UiTokens.gutter, bottom: UiTokens.bottom })
    }.width('100%').height('100%').align(Alignment.Top).backgroundColor($r('app.color.settings_bg'))
  }
}
