import { findLanguageOption } from '../model/InterpreterModels';
import { interpreterStore } from '../viewmodel/InterpreterState';
import { ListeningHero } from './ListeningHero';
import { PrepareSheet } from './PrepareSheet';
import { AcousticDockBar } from './AcousticDockBar';
import { LanguagePopover } from './LanguagePopover';
import { SessionSidebarDrawer } from './SessionSidebarDrawer';
import { SpeakerManageSheet } from './SpeakerManageSheet';
import { TranscriptStreamView } from './TranscriptStreamView';
import { VoiceprintEnrollSheet } from './VoiceprintEnrollSheet';

@ComponentV2
export struct InterpreterWorkspace {
  @Param onPreview: () => void = (): void => {};
  @Param onOpenSettings: () => void = (): void => {};
  @Param onOpenModels: () => void = (): void => {};

  @Local showPrepare: boolean = false;
  @Local showSidebar: boolean = false;
  @Local sidebarDragActive: boolean = false;
  @Local sidebarDragProgress: number = 0;
  @Local showLangPopover: boolean = false;
  @Local showVoiceprintSheet: boolean = false;
  @Local showSpeakerSheet: boolean = false;
  @Local selectedSpeakerId: string = '';

  private readonly storeRef = interpreterStore;
  private sidebarPanEligible: boolean = false;
  private sidebarPanLocked: boolean = false;

  private canStartSidebarSwipe(): boolean {
    return !this.showPrepare && !this.showSidebar && !this.sidebarDragActive && !this.showLangPopover && !this.showVoiceprintSheet && !this.showSpeakerSheet;
  }

  private finishSidebarDrag(velocityX: number): void {
    const wasLocked: boolean = this.sidebarPanLocked;
    this.sidebarPanEligible = false; this.sidebarPanLocked = false;
    if (!wasLocked) return;
    if (this.sidebarDragProgress >= 0.24 || velocityX > 480) {
      this.storeRef.triggerHaptic(10); this.showSidebar = true; this.sidebarDragActive = false;
    } else {
      this.getUIContext().animateTo(
        { duration: 160, curve: Curve.EaseOut, onFinish: (): void => { if (!this.showSidebar) this.sidebarDragActive = false; } },
        (): void => { this.sidebarDragProgress = 0; }
      );
    }
  }

  private async play(id: number, text: string): Promise<void> {
    if (text.trim().length === 0) return;
    if (this.storeRef.isMuted || this.storeRef.thermalTier === 'HOT') {
      this.storeRef.showTransientNotice('当前仅显示字幕');
      return;
    }
    if (!this.storeRef.modelManager.isKindReady('QWEN3_TTS_0_6B')) {
      this.storeRef.showTransientNotice('请先导入播报包');
      return;
    }
    try {
      if (await this.storeRef.replaySentenceText(id, text)) return;
    } catch (_err) {}
    this.storeRef.showTransientNotice('暂时无法播报，请检查语音包', 'warn');
  }

  private openVoice(): void {
    if (this.storeRef.modelManager.isKindReady('CAMPP_SPEAKER')) {
      this.showVoiceprintSheet = true;
    } else {
      this.getUIContext().getPromptAction().showToast({ message: '请先安装声音识别组件' });
      this.onOpenModels();
    }
  }

  @Builder private buildVoiceprintSheet(): void { VoiceprintEnrollSheet() }
  @Builder private buildSpeakerSheet(): void { SpeakerManageSheet({ speakerId: this.selectedSpeakerId, onClose: (): void => { this.showSpeakerSheet = false; } }) }

  @Builder
  private languageSheet(): void {
    LanguagePopover({ onClose: (): void => { this.showLangPopover = false; } })
  }

  @Builder
  private prepareSheet(): void {
    PrepareSheet({
      onModels: (): void => { this.showPrepare = false; this.onOpenModels(); },
      onVoice: (): void => { this.showPrepare = false; this.openVoice(); },
      onReady: (): void => { this.showPrepare = false; void this.storeRef.startInterpreting(); },
    })
  }

  @Builder
  private topBar(): void {
    Row({ space: 8 }) {
      Button() {
        SymbolGlyph($r('sys.symbol.line_3_horizontal')).fontSize(22).fontColor([$r('sys.color.icon_primary')])
      }.id('btn_open_sidebar').accessibilityText('会话记录').width(44).height(44).type(ButtonType.Circle)
        .backgroundColor(Color.Transparent).onClick((): void => {
          this.storeRef.persistCurrentSessionNow();
          this.sidebarDragActive = false;
          this.sidebarDragProgress = 0;
          this.showSidebar = true;
        })

      Blank()
      Button() {
        Row({ space: 8 }) {
          Text(this.storeRef.lockedSourceLang === 'auto' ? '自动识别' : findLanguageOption(this.storeRef.lockedSourceLang).displayName)
            .fontSize(14).fontColor($r('sys.color.font_secondary')).maxLines(1).flexShrink(1)
          Text('→').fontSize(17).fontColor($r('sys.color.font_secondary'))
          Text(this.storeRef.targetLang.displayName).fontSize(15).fontWeight(FontWeight.Bold)
            .fontColor($r('app.color.fluid_blue')).maxLines(1).flexShrink(1)
          SymbolGlyph($r('sys.symbol.chevron_down')).fontSize(12).fontColor([$r('sys.color.icon_secondary')])
        }.padding({ left: 16, right: 16 })
      }.height(44).type(ButtonType.Capsule).flexShrink(1).backgroundColor($r('app.color.surface_card'))
        .border({ width: 0.5, color: $r('app.color.hairline_divider') })
        .onClick((): void => { this.showLangPopover = true; })
        .bindSheet(this.showLangPopover, this.languageSheet(), {
          detents: [SheetSize.MEDIUM, SheetSize.LARGE], dragBar: true, title: { title: '选择语言' },
          backgroundColor: $r('app.color.surface_card'), onDisappear: (): void => { this.showLangPopover = false; },
        })
      Blank()

      Button() {
        SymbolGlyph($r('sys.symbol.gearshape')).fontSize(22).fontColor([$r('sys.color.icon_primary')])
      }.accessibilityText('设置').width(44).height(44).type(ButtonType.Circle)
        .backgroundColor(Color.Transparent).onClick(this.onOpenSettings)
    }.width('100%').padding({ left: 12, right: 12, top: 8, bottom: 10 })
  }

  build() {
    Stack({ alignContent: Alignment.Top }) {
      Column() {
        this.topBar()
        if (this.storeRef.subtitles.length === 0) {
          ListeningHero({
            onPreview: this.onPreview,
            onVoice: (): void => { this.openVoice(); },
          }).layoutWeight(1)
        } else {
          TranscriptStreamView({
            records: this.storeRef.subtitles,
            streamId: this.storeRef.currentSessionId,
            speakerProfiles: this.storeRef.speakerProfiles,
            playingSubtitleId: this.storeRef.playingSubtitleId,
            largeSubtitleFont: this.storeRef.largeSubtitleFont,
            showLatencyDebug: this.storeRef.showLatencyDebug,
            onReplay: (id: number, text: string): void => { void this.play(id, text); },
            onSelectSpeaker: (speakerId: string): void => {
              this.selectedSpeakerId = speakerId;
              this.showSpeakerSheet = true;
            },
          }).layoutWeight(1).constraintSize({ maxWidth: 760 }).bindSheet(this.showSpeakerSheet, this.buildSpeakerSheet(), {
            detents: [SheetSize.FIT_CONTENT, SheetSize.MEDIUM], dragBar: true, title: { title: '编辑说话人' },
            backgroundColor: $r('app.color.surface_card'), onDisappear: (): void => { this.showSpeakerSheet = false; },
          })
        }

        AcousticDockBar({
          onPrepare: (): void => { this.showPrepare = true; },
          onOpenModels: this.onOpenModels,
        }).bindSheet(this.showPrepare, this.prepareSheet(), {
          detents: [SheetSize.MEDIUM, SheetSize.LARGE], dragBar: true, title: { title: '听译前的准备' },
          backgroundColor: $r('app.color.surface_card'), onDisappear: (): void => { this.showPrepare = false; },
        })
      }.width('100%').height('100%').bindSheet(this.showVoiceprintSheet, this.buildVoiceprintSheet(), {
        detents: [SheetSize.LARGE], dragBar: true, title: { title: '我的声音与多人区分' },
        backgroundColor: $r('app.color.surface_card'), onDisappear: (): void => { this.showVoiceprintSheet = false; },
      })

      if (this.showSidebar || this.sidebarDragActive) {
        SessionSidebarDrawer({
          externalDragging: this.sidebarDragActive, externalDragProgress: this.sidebarDragProgress,
          onClose: (): void => { this.showSidebar = false; this.sidebarDragActive = false; this.sidebarDragProgress = 0; },
        }).zIndex(30)
      }
    }.width('100%').height('100%').backgroundColor($r('app.color.canvas_bg'))
      .parallelGesture(
        PanGesture({ direction: PanDirection.Right, distance: 12 })
          .onActionStart((_e: GestureEvent): void => { this.sidebarPanEligible = this.canStartSidebarSwipe(); this.sidebarPanLocked = false; })
          .onActionUpdate((e: GestureEvent): void => {
            if (!this.sidebarPanEligible) return;
            if (!this.sidebarPanLocked) {
              const ax: number = Math.abs(e.offsetX); const ay: number = Math.abs(e.offsetY);
              if (ay > 10 && ay > ax * 0.85) { this.sidebarPanEligible = false; return; }
              if (e.offsetX > 14 && e.offsetX > ay * 1.25) {
                this.sidebarPanLocked = true; this.storeRef.persistCurrentSessionNow(); this.showLangPopover = false; this.sidebarDragActive = true;
              } else return;
            }
            this.sidebarDragProgress = Math.max(0, Math.min(1, e.offsetX / 300));
          })
          .onActionEnd((e: GestureEvent): void => { this.finishSidebarDrag(e.velocityX); })
          .onActionCancel((): void => { this.finishSidebarDrag(0); })
      )
  }
}
