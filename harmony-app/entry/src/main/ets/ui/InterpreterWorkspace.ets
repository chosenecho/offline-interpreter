import { SessionControl, SessionAction } from '../model/SessionControl';
import { ListeningActions } from './ListeningActions';
import { PauseConfirmation } from '../model/PauseConfirmation';
import { showInterpreterToast } from './UiFeedback';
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
  @Require @Param onDownload: () => void;
  @Require @Param onCheck: () => void;
  aboutToAppear(): void {
    this.controlState.requestSession = (id: string, listen: boolean): void => this.requestChange(id, listen);
  }

  @Param onOpenSettings: () => void = (): void => {};
  @Param onOpenModels: () => void = (): void => {};

  @Computed
  get reviewing(): boolean { return this.controlState.resumeId(this.storeRef.currentSessionId).length > 0; }

  @Require @Param controlState: SessionControl;
  @Computed
  get busy(): boolean { return this.controlState.busy; }

  aboutToDisappear(): void { this.controlState.requestSession = null; this.controlState.hideProgress(); }
  @Param gate: PauseConfirmation = new PauseConfirmation();
  @Local compact: boolean = false;
  @Local dockHeight: number = 0;

  @Computed
  get active(): boolean { return this.reviewing || this.storeRef.isRunning || this.storeRef.captureStopPending; }

  @Computed
  get sessionKey(): string {
    return this.storeRef.currentSessionId + '_' + this.storeRef.isRunning + '_' + this.storeRef.isPaused;
  }

  @Monitor('sessionKey')
  resetPause(): void { this.controlState.hideProgress(); this.gate.cancel(); }

  private end(): void {
    if (this.busy) return;
    this.gate.cancel();
    if (!this.storeRef.isRunning) { void this.control(true); return; }
    const owner = this.storeRef.currentSessionId;
    this.getUIContext().showAlertDialog({
      title: '结束本次听译？', message: '已有字幕将保存在会话记录中。',
      primaryButton: { value: '取消', action: (): void => {} },
      secondaryButton: { value: '结束并保存', fontColor: $r('app.color.accent'), action: (): void => {
        if (owner === this.storeRef.currentSessionId && this.storeRef.isRunning) void this.control(true);
      } },
    });
  }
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

  private async control(end: boolean, pause: boolean = false): Promise<void> {
    if (this.busy || (pause && (!this.storeRef.isRunning || this.storeRef.captureStopPending))) return;
    this.gate.cancel();
    const action = this.storeRef.captureStopPending ? SessionAction.RetryStop :
      (end ? SessionAction.End : (!this.storeRef.isRunning ? SessionAction.Start :
        (pause ? SessionAction.Pause : SessionAction.Resume)));
    if (!this.controlState.begin(action)) return;
    this.storeRef.triggerHaptic(12);
    try {
      if (this.storeRef.captureStopPending || end) {
        if (this.storeRef.isRunning || this.storeRef.captureStopPending) {
          if (!(await this.storeRef.stopInterpreting())) return;
          this.controlState.reviewId = this.storeRef.subtitles.length > 0 ? this.storeRef.currentSessionId : '';
        } else if (await this.storeRef.createNewSession()) {
          this.controlState.reviewId = '';
        }
      } else if (this.storeRef.isRunning) {
        await this.storeRef.setPaused(pause);
      } else if (!this.storeRef.interpretationModelsInstalled || !this.storeRef.hasMicPermission) {
        this.showPrepare = true;
      } else {
        const resumeId = this.controlState.resumeId(this.storeRef.currentSessionId);
        if (await this.storeRef.startInterpreting(resumeId)) this.controlState.reviewId = this.storeRef.currentSessionId;
      }
    } catch (_err) {
      this.storeRef.showTransientNotice('操作失败，请重试', 'warn');
    } finally {
      this.controlState.finish();
    }
  }

  private async changeConversation(id: string, listen: boolean): Promise<void> {
    if (!this.controlState.begin(SessionAction.End)) return;
    let changed: boolean = false;
    try {
      changed = id.length > 0 ? await this.storeRef.switchSession(id) : await this.storeRef.createNewSession();
      if (changed) {
        this.controlState.reviewId = id;
        this.showSidebar = false;
        this.sidebarDragActive = false;
        this.sidebarDragProgress = 0;
      }
    } finally { this.controlState.finish(); }
    if (changed && listen && id.length > 0) await this.control(false);
  }

  private requestChange(id: string, listen: boolean = false): void {
    if (this.busy) return;
    this.gate.cancel();
    if (this.storeRef.captureStopPending) {
      this.storeRef.showTransientNotice('请先返回听译页重试停止麦克风', 'warn');
      return;
    }
    if (!this.storeRef.isRunning) { void this.changeConversation(id, listen); return; }
    const owner: string = this.storeRef.currentSessionId;
    this.getUIContext().showAlertDialog({
      title: '结束当前听译？',
      message: id ? (listen ? '保存当前记录后，将在所选对话中继续收音。' : '保存当前记录并打开所选对话，麦克风将停止收音。') :
        '保存当前记录并回到新对话首页。',
      primaryButton: { value: '取消', action: (): void => {} },
      secondaryButton: { value: id ? '保存并切换' : '保存并新建', action: (): void => {
        if (owner === this.storeRef.currentSessionId) void this.changeConversation(id, listen);
      } },
    });
  }

  private openVoice(): void {
    if (this.storeRef.modelManager.isKindReady('CAMPP_SPEAKER')) {
      this.showVoiceprintSheet = true;
    } else {
      showInterpreterToast(this.getUIContext(), '请先安装声音识别组件');
      this.onOpenModels();
    }
  }

  @Builder private buildVoiceprintSheet(): void { VoiceprintEnrollSheet() }
  @Builder private buildSpeakerSheet(): void { SpeakerManageSheet({ speakerId: this.selectedSpeakerId, onClose: (): void => { this.showSpeakerSheet = false; } }) }

  @Builder
  private languageSheet(): void {
    LanguagePopover({ home: !this.reviewing && !this.storeRef.isRunning, onClose: (): void => { this.showLangPopover = false; } })
  }

  @Builder
  private prepareSheet(): void {
    PrepareSheet({
      onModels: (): void => { this.showPrepare = false; if (this.storeRef.isDownloadingAny) this.onOpenModels(); else this.onDownload(); },
      onVoice: (): void => { this.showPrepare = false; this.openVoice(); },
      onReady: (): void => { this.showPrepare = false; void this.control(false); },
    })
  }

  @Builder
  private topBar(): void {
    Row({ space: 4 }) {
      if (!this.active) {
      Button() {
        SymbolGlyph($r('sys.symbol.line_3_horizontal')).fontSize(22).fontColor([$r('sys.color.icon_primary')])
      }.id('btn_open_sidebar').accessibilityText('会话记录').width(44).height(44).type(ButtonType.Circle)
        .backgroundColor($r('app.color.surface_elevated')).onClick((): void => {
          if (this.reviewing || this.storeRef.isRunning) this.storeRef.persistCurrentSessionNow();
          this.sidebarDragActive = false;
          this.sidebarDragProgress = 0;
          this.showSidebar = true;
        })

      Blank()
      }
      Button() {
        Row({ space: 6 }) {
          Text(this.storeRef.lockedSourceLang === 'auto' ? (this.active && this.compact ? '自动' : '自动识别') : findLanguageOption(this.storeRef.lockedSourceLang).displayName)
            .fontSize(16).fontColor($r('app.color.ink_muted')).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis }).flexShrink(1)
          SymbolGlyph($r('sys.symbol.arrow_down')).fontSize(16).rotate({ angle: -90 }).fontColor([$r('app.color.ink_muted')])
          Text(this.storeRef.targetLang.displayName).fontSize(17).fontWeight(FontWeight.Bold)
            .fontColor($r('app.color.action_fill')).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis }).flexShrink(1)
          SymbolGlyph($r('sys.symbol.chevron_down')).fontSize(12).fontColor([$r('sys.color.icon_secondary')])
        }.padding({ left: this.active ? 4 : 12, right: this.active ? 4 : 12 })
      }.id('btn_language').constraintSize({ minHeight: 44 }).type(ButtonType.Capsule).flexShrink(1)
        .padding(0).backgroundColor(this.active ? Color.Transparent : $r('app.color.surface_elevated'))
        .onClick((): void => { this.gate.cancel(); this.showLangPopover = true; })
        .bindSheet(this.showLangPopover, this.languageSheet(), {
          detents: [SheetSize.MEDIUM, SheetSize.LARGE], dragBar: true, title: { title: '选择语言' },
          backgroundColor: $r('app.color.surface_card'), onDisappear: (): void => { this.showLangPopover = false; },
        })
      Blank()
      if (this.active) {
        ListeningActions({
          dockHeight: this.dockHeight, gate: this.gate, compact: this.compact, changingPause: this.controlState.changingPause, busy: this.busy, reviewing: !this.storeRef.isRunning,
          canClear: this.storeRef.subtitles.length > 0, bilingual: this.storeRef.showOriginal,
          large: this.storeRef.largeSubtitleFont, muted: this.storeRef.isMuted, speechSupported: this.storeRef.targetLang.supportsTts,
          onOriginal: (v: boolean): void => { void this.storeRef.setShowOriginal(v); },
          onSize: (v: boolean): void => { void this.storeRef.setLargeSubtitleFont(v); },
          onMute: (): void => { this.storeRef.toggleMute(); },
          onHistory: (): void => { this.storeRef.persistCurrentSessionNow(); this.showSidebar = true; },
          onSettings: this.onOpenSettings, onEnd: (): void => { this.end(); },
          onClear: (): boolean => { this.storeRef.clearSubtitlesWithUndo(); return this.storeRef.canUndoClear; },
          onUndo: (): void => { this.storeRef.undoClearSubtitles(); },
        })
      } else {
      Button() {
        SymbolGlyph($r('sys.symbol.gearshape')).fontSize(22).fontColor([$r('sys.color.icon_primary')])
      }.id('btn_settings').accessibilityText('设置').width(44).height(44).type(ButtonType.Circle)
        .backgroundColor($r('app.color.surface_elevated')).onClick(this.onOpenSettings)
      }
    }.width('100%').constraintSize({ maxWidth: 760 }).padding({ left: 16, right: 16, top: 8, bottom: 8 })
      .onAreaChange((_old: Area, area: Area): void => { this.compact = Number(area.width) < 390; })
  }

  build() {
    Stack({ alignContent: Alignment.Top }) {
      Column() {
        this.topBar()
        if (!this.active) {
          ListeningHero({ onCheck: (): void => {
            if (this.storeRef.isDownloadingAny) this.onOpenModels();
            else if (!this.storeRef.requiredModelsReady) this.onDownload();
            else this.onCheck();
          } }).layoutWeight(1)
            .transition(TransitionEffect.scale({ x: 0.94, y: 0.94 }).combine(TransitionEffect.OPACITY)
              .animation({ duration: 240, curve: Curve.EaseOut }))
        } else {
          Row({ space: 6 }) {
            SymbolGlyph($r('sys.symbol.line_3_horizontal')).fontSize(16).fontColor([$r('app.color.ink_muted')])
            Text(this.storeRef.currentSessionTitle || '新对话').fontSize(14).fontWeight(FontWeight.Medium)
              .fontColor($r('sys.color.font_primary')).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis }).layoutWeight(1)
            Button() {
              Row({ space: 4 }) {
                SymbolGlyph($r('sys.symbol.plus')).fontSize(14).fontColor([$r('app.color.accent')])
                Text('新建').fontSize(13).fontColor($r('app.color.accent')).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
              }.padding({ left: 12, right: 12 })
            }.type(ButtonType.Capsule).height(44).padding(0).flexShrink(0).accessibilityText('新建对话')
              .backgroundColor($r('app.color.playing_highlight_bg')).onClick((): void => { this.requestChange(''); })
          }.width('100%').constraintSize({ maxWidth: 760 }).padding({ left: 20, right: 16, bottom: 6 }).enabled(!this.busy)
            .onClick((): void => { this.gate.cancel(); this.storeRef.persistCurrentSessionNow(); this.showSidebar = true; })
          TranscriptStreamView({
            speechSupported: this.storeRef.targetLang.supportsTts, records: this.storeRef.subtitles, bilingual: this.storeRef.showOriginal,
            emptyLabel: this.storeRef.isRunning ? (this.storeRef.isPaused ? '已暂停' : '正在聆听…') : '暂无字幕',
            streamId: this.storeRef.currentSessionId,
            speakerProfiles: this.storeRef.speakerProfiles,
            playingSubtitleId: this.storeRef.playback.recordId, playingKey: this.storeRef.playback.sentenceKey,
            largeSubtitleFont: this.storeRef.largeSubtitleFont,
            showLatencyDebug: this.storeRef.showLatencyDebug,
            onReplay: (id: number, text: string, key: string): void => {
              this.gate.cancel();
              void this.storeRef.replaySentenceText(id, text, key);
            },
            onStop: (): void => { this.storeRef.stopPlayback(); },
            onSelectSpeaker: (speakerId: string): void => {
              this.gate.cancel(); this.selectedSpeakerId = speakerId;
              this.showSpeakerSheet = true;
            },
          }).layoutWeight(1).constraintSize({ maxWidth: 760 })
            .transition(TransitionEffect.OPACITY.animation({ duration: 200 })).bindSheet(this.showSpeakerSheet, this.buildSpeakerSheet(), {
            detents: [SheetSize.FIT_CONTENT, SheetSize.LARGE], dragBar: true, title: { title: '编辑说话人' },
            backgroundColor: $r('app.color.surface_card'), onDisappear: (): void => { this.showSpeakerSheet = false; },
          })
        }

        AcousticDockBar({
          reviewing: this.reviewing, progress: this.controlState.progress, action: this.controlState.action, gate: this.gate,
          onControl: (): void => { void this.control(false); },
          onPause: (): void => { void this.control(false, true); },
          onOpenModels: this.onOpenModels,
        }).onAreaChange((_prev: Area, area: Area): void => { this.dockHeight = Number(area.height); })
          .bindSheet(this.showPrepare, this.prepareSheet(), {
          detents: [SheetSize.MEDIUM, SheetSize.LARGE], dragBar: true, title: { title: '听译前的准备' },
          backgroundColor: $r('app.color.surface_card'), onDisappear: (): void => { this.showPrepare = false; },
        })
      }.width('100%').height('100%').bindSheet(this.showVoiceprintSheet, this.buildVoiceprintSheet(), {
        detents: [SheetSize.MEDIUM, SheetSize.LARGE], dragBar: true, title: { title: '我的声音与多人区分' },
        backgroundColor: $r('app.color.surface_card'), onDisappear: (): void => { this.showVoiceprintSheet = false; },
      })

      if (this.showSidebar || this.sidebarDragActive) {
        SessionSidebarDrawer({
          controlState: this.controlState, onChangeSession: (id: string, listen: boolean): void => { this.requestChange(id, listen); },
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
                this.gate.cancel(); this.sidebarPanLocked = true;
                if (this.reviewing || this.storeRef.isRunning) this.storeRef.persistCurrentSessionNow();
                this.showLangPopover = false;
                this.sidebarDragActive = true;
              } else return;
            }
            this.sidebarDragProgress = Math.max(0, Math.min(1, e.offsetX / 300));
          })
          .onActionEnd((e: GestureEvent): void => { this.finishSidebarDrag(e.velocityX); })
          .onActionCancel((): void => { this.finishSidebarDrag(0); })
      )
  }
}
