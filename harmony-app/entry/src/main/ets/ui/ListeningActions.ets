import { LengthMetrics, SegmentButtonV2Items, TabSegmentButtonV2 } from '@kit.ArkUI';
import { HdsSnackBar, SnackBarOperationType } from '@kit.UIDesignKit';
import { PauseConfirmation } from '../model/PauseConfirmation';

@ComponentV2
export struct ListeningActions {
  @Param gate: PauseConfirmation = new PauseConfirmation();
  @Param reviewing: boolean = false;
  @Param large: boolean = false;
  @Param extended: boolean = false;
  @Param compact: boolean = false;
  @Param onOriginal: (value: boolean) => void = (_v: boolean): void => {};
  @Param onSize: (large: boolean) => void = (_v: boolean): void => {};
  @Param onHistory: () => void = (): void => {};
  @Param onSettings: () => void = (): void => {};
  @Param onExtend: () => void = (): void => {};
  @Local showing: boolean = false;
  @Local moreOpen: boolean = false;
  private readonly sizes = new SegmentButtonV2Items([{ text: '标准' }, { text: '大号' }]);
  @Param preview: boolean = false;
  @Param busy: boolean = false;
  @Param changingPause: boolean = false;
  @Param canClear: boolean = false;
  @Param bilingual: boolean = true;
  @Param speechSupported: boolean = false;
  @Param muted: boolean = false;
  @Param onEnd: () => void = (): void => {};
  @Param onClear: () => boolean = (): boolean => false;
  @Param onUndo: () => void = (): void => {};
  @Param onMute: () => void = (): void => {};
  private snack?: HdsSnackBar;

  aboutToDisappear(): void { this.snack?.dismiss(); }

  private clearWithUndo(): void {
    if (!this.onClear()) return;
    this.snack?.dismiss();
    this.snack = new HdsSnackBar(this.getUIContext());
    this.snack.show({}, { content: '字幕已清空' }, {
      operationType: SnackBarOperationType.TEXT_ONLY, content: '撤销',
      textButtonId: this.preview ? 'preview_undo' : 'session_undo',
      onContentClick: (): void => {
        this.snack?.dismiss();
        this.onUndo();
      },
    }, { duration: 3000, keyboardDownAvoidHeight: LengthMetrics.vp(130) });
  }


  @Builder
  private options(): void {
    Scroll() {
      Column({ space: 12 }) {
        Column({ space: 4 }) {
          Text('我们下周五再见。').fontFamily('HarmonyOS Sans,HarmonyOS Sans SC').fontSize(this.large ? 27 : 21).fontWeight(FontWeight.Medium)
            .fontColor($r('app.color.action_fill'))
          if (this.bilingual) {
            Text('See you next Friday.').fontFamily('HarmonyOS Sans,HarmonyOS Sans SC').fontSize(this.large ? 18 : 15).fontColor($r('app.color.ink_muted'))
          }
        }.width('100%').constraintSize({ minHeight: 108 }).padding(16).justifyContent(FlexAlign.Center)
          .alignItems(HorizontalAlign.Start).backgroundColor($r('app.color.surface_elevated')).borderRadius(20)
        Row() {
          Text('显示原文').fontFamily('HarmonyOS Sans,HarmonyOS Sans SC').fontSize(16).fontColor($r('app.color.action_fill')).layoutWeight(1)
          Toggle({ type: ToggleType.Switch, isOn: this.bilingual }).id('show_original').accessibilityText('显示原文')
            .selectedColor($r('app.color.accent')).onChange(this.onOriginal)
        }.width('100%').constraintSize({ minHeight: 48 })
        Divider().color($r('app.color.hairline_divider'))
        Row({ space: 12 }) {
          Text('字幕大小').fontFamily('HarmonyOS Sans,HarmonyOS Sans SC').fontSize(16).fontColor($r('app.color.action_fill')).layoutWeight(1)
          TabSegmentButtonV2({
            items: this.sizes, selectedIndex: this.large ? 1 : 0,
            $selectedIndex: (index: number): void => { this.onSize(index === 1); },
          }).width('58%')
        }.width('100%').constraintSize({ minHeight: 48 })
      }.width('100%').padding({ left: 24, right: 24, top: 8, bottom: 28 })
    }.width('100%').scrollBar(BarState.Off)
  }

  @Builder
  private menuAction(id: string, icon: Resource, label: string, run: () => void): void {
    Button({ type: ButtonType.Normal }) {
      Row({ space: 12 }) {
        SymbolGlyph(icon).fontSize(19).width(22)
          .fontColor([id === 'clear' && this.canClear ? $r('app.color.danger_solid') : $r('app.color.ink_muted')])
        Text(label).fontFamily('HarmonyOS Sans,HarmonyOS Sans SC').fontSize(16).layoutWeight(1)
          .fontColor(id === 'clear' && this.canClear ? $r('app.color.danger_solid') : $r('app.color.action_fill'))
        if (id === 'speech') {
          Toggle({ type: ToggleType.Switch, isOn: !this.muted }).selectedColor($r('app.color.accent'))
            .hitTestBehavior(HitTestMode.None).focusable(false).accessibilityLevel('no')
        }
      }.width('100%').constraintSize({ minHeight: 48 }).padding({ top: 6, bottom: 6 })
    }.id((this.preview ? 'preview_' : 'session_') + id)
      .width('100%').padding({ left: 12, right: 12 }).borderRadius(14).backgroundColor(Color.Transparent)
      .enabled(id === 'clear' ? this.canClear && !this.busy : (id !== 'end' || !this.busy || this.changingPause))
      .accessibilityText(id === 'speech' ? label + (this.muted ? '，已关闭' : '，已开启') : label)
      .onClick((): void => { this.moreOpen = false; run(); })
  }

  @Builder
  private more(): void {
    Scroll() {
      Column() {
        if (!this.preview) {
          if (this.speechSupported) {
            this.menuAction('speech', $r('sys.symbol.speaker_wave_2'), '自动播报', this.onMute)
            Divider().color($r('app.color.hairline_divider')).margin({ top: 4, bottom: 4 }).width('88%')
          }
          this.menuAction('history', $r('sys.symbol.doc_text'), '会话记录', this.onHistory)
          this.menuAction('settings', $r('sys.symbol.gearshape'), '设置', this.onSettings)
        } else {
          this.menuAction('extend', $r('sys.symbol.doc_text'), this.extended ? '切换到短示例' : '连续阅读示例', this.onExtend)
        }
        Divider().color($r('app.color.hairline_divider')).margin({ top: 4, bottom: 4 }).width('88%')
        this.menuAction('clear', $r('sys.symbol.trash'), '清空字幕', (): void => { this.clearWithUndo(); })
        if (this.compact) {
          this.menuAction('end', $r('sys.symbol.xmark'), this.reviewing ? '完成' : '结束', this.onEnd)
        }
      }.width('100%').padding(8)
    }.width(216).scrollBar(BarState.Off).backgroundColor($r('app.color.surface_card'))
      .borderRadius(20).border({ width: 0.6, color: $r('app.color.floating_border') })
  }

  build() {
    Row({ space: 2 }) {
      Button('字幕').id(this.preview ? 'preview_display' : 'session_display').type(ButtonType.Capsule)
        .fontFamily('HarmonyOS Sans,HarmonyOS Sans SC').fontSize(15).fontWeight(FontWeight.Medium).fontColor($r('app.color.action_fill')).height(44)
        .padding({ left: 12, right: 12 }).backgroundColor(Color.Transparent)
        .onClick((): void => { this.gate.cancel(); this.showing = true; })
        .bindSheet(this.showing, this.options(), {
          detents: [SheetSize.FIT_CONTENT, SheetSize.LARGE], title: { title: '字幕' }, dragBar: true,
          backgroundColor: $r('app.color.surface_card'), onDisappear: (): void => { this.showing = false; },
        })
      Button({ stateEffect: false }) {
        Stack() {
          SymbolGlyph($r('sys.symbol.dot_grid_1x2')).fontSize(22)
            .fontColor([this.moreOpen ? $r('app.color.accent') : $r('app.color.action_fill')])
        }.width(34).height(34).borderRadius(17)
          .backgroundColor(this.moreOpen ? $r('app.color.playing_highlight_bg') : Color.Transparent)
          .animation({ duration: 100, curve: Curve.EaseOut })
      }.id(this.preview ? 'preview_more' : 'session_more').accessibilityText('更多').type(ButtonType.Circle)
        .width(44).height(44).padding(0).backgroundColor(Color.Transparent)
        .onClick((): void => { this.gate.cancel(); this.moreOpen = !this.moreOpen; })
        .bindPopup(this.moreOpen, {
          builder: (): void => { this.more(); },
          placement: Placement.BottomRight, enableArrow: false, targetSpace: 6, radius: 20,
          // Anchor the reveal under the dots and obscure the transcript early.
          transition: TransitionEffect.asymmetric(
            TransitionEffect.scale({ x: 0.94, y: 0.94, centerX: '90%', centerY: '0%' })
              .animation({ duration: 160, curve: Curve.EaseOut })
              .combine(TransitionEffect.opacity(0).animation({ duration: 80, curve: Curve.EaseOut })),
            TransitionEffect.opacity(0).animation({ duration: 90, curve: Curve.EaseIn })
          ),
          popupColor: $r('app.color.surface_card'), backgroundBlurStyle: BlurStyle.NONE, shadow: ShadowStyle.OUTER_DEFAULT_MD,
          autoCancel: true, focusable: true, mask: { color: '#14000000' },
          onStateChange: (event): void => { if (!event.isVisible) this.moreOpen = false; },
        })
      if (!this.compact) {
        Button(this.reviewing ? '完成' : '结束').id(this.preview ? 'preview_end' : 'session_end')
          .fontFamily('HarmonyOS Sans,HarmonyOS Sans SC').fontSize(15).fontColor($r('app.color.accent')).fontWeight(FontWeight.Medium)
          .padding({ left: 7, right: 7 }).height(44).backgroundColor(Color.Transparent).enabled(!this.busy || this.changingPause)
          .onClick((): void => { this.gate.cancel(); this.onEnd(); })
      }
    }
  }
}
