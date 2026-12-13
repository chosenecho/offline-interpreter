import { findLanguageOption, InterpretationSessionMeta, SessionExportFormat, SessionGroupSection } from '../model/InterpreterModels';
import { formatSessionDuration, groupSessionsByDate } from '../system/SessionStorage';
import { interpreterStore } from '../viewmodel/InterpreterState';

type SessionPopupMode = 'ACTIONS' | 'COPY' | 'EXPORT' | 'RENAME';

@ComponentV2
export struct SessionSidebarDrawer {
  @Param onSessionOpened: (opened: boolean) => void = (_opened: boolean): void => {};
  @Param onClose: () => void = (): void => {};
  @Param externalDragging: boolean = false;
  @Param externalDragProgress: number = 0;

  @Local searchQuery: string = '';
  @Local drawerTranslateX: number = -312;
  @Local backdropAlpha: number = 0;
  @Local isClosing: boolean = false;
  @Local popupSessionId: string = '';
  @Local popupMode: SessionPopupMode = 'ACTIONS';
  @Local renameDraft: string = '';

  private readonly storeRef = interpreterStore;

  @Monitor('externalDragging')
  onExternalDraggingChanged(): void {
    if (!this.externalDragging && !this.isClosing) {
      const c: number = Math.max(0, Math.min(1, this.externalDragProgress));
      this.drawerTranslateX = -312 * (1 - c);
      this.backdropAlpha = c;
      this.animateOpen();
    }
  }

  private effectiveTranslateX(): number {
    return this.externalDragging ? -312 * (1 - Math.max(0, Math.min(1, this.externalDragProgress))) : this.drawerTranslateX;
  }

  private effectiveBackdropAlpha(): number {
    return this.externalDragging ? Math.max(0, Math.min(1, this.externalDragProgress)) : this.backdropAlpha;
  }

  private animateOpen(): void {
    this.getUIContext().animateTo({ duration: 220, curve: Curve.FastOutSlowIn }, (): void => {
      this.drawerTranslateX = 0; this.backdropAlpha = 1;
    });
  }

  private requestClose(): void {
    if (this.isClosing) return;
    this.isClosing = true;
    this.closeSessionPopup();
    this.getUIContext().animateTo(
      { duration: 190, curve: Curve.EaseIn, onFinish: (): void => { this.onClose(); } },
      (): void => { this.drawerTranslateX = -320; this.backdropAlpha = 0; }
    );
  }

  private filteredGroups(): SessionGroupSection[] { return groupSessionsByDate(this.storeRef.searchSessions(this.searchQuery)); }

  private formatRelativeTime(tsMs: number): string {
    const now: number = Date.now();
    if (Math.max(0, Math.floor((now - tsMs) / 1000)) < 60) return '刚刚';
    const d: Date = new Date(tsMs); const t: Date = new Date(now);
    const hh: string = d.getHours() < 10 ? `0${d.getHours()}` : `${d.getHours()}`;
    const mm: string = d.getMinutes() < 10 ? `0${d.getMinutes()}` : `${d.getMinutes()}`;
    if (d.getFullYear() === t.getFullYear() && d.getMonth() === t.getMonth() && d.getDate() === t.getDate()) return `${hh}:${mm}`;
    return `${d.getMonth() + 1}月${d.getDate()}日 ${hh}:${mm}`;
  }

  private formatMetaSubtitle(s: InterpretationSessionMeta): string {
    const parts: string[] = [this.formatRelativeTime(s.updatedAtMs), `${s.itemCount} 条`];
    const dur: string = formatSessionDuration(s.durationSec);
    if (dur.length > 0) parts.push(dur);
    return parts.join(' · ');
  }

  private confirmIfRecording(actionLabel: string, onProceed: () => void): void {
    if (!this.storeRef.isRunning) { onProceed(); return; }
    this.getUIContext().showAlertDialog({
      title: '结束当前听译？', message: '当前正在听译，操作后将自动保存并结束本次听译。', autoCancel: true, alignment: DialogAlignment.Center,
      primaryButton: { value: '取消', action: (): void => {} },
      secondaryButton: { value: actionLabel, fontColor: $r('app.color.accent'), action: onProceed },
    });
  }

  private handleNewSession(): void {
    this.closeSessionPopup();
    this.confirmIfRecording('保存并新建', (): void => {
      this.storeRef.triggerHaptic(12);
      void this.storeRef.createNewSession().then((ok: boolean): void => { if (ok) { this.onSessionOpened(false); this.requestClose(); } });
    });
  }

  private handleSelectSession(session: InterpretationSessionMeta): void {
    if (this.popupSessionId.length > 0) { this.closeSessionPopup(); return; }
    if (session.id === this.storeRef.currentSessionId) { this.onSessionOpened(true); this.requestClose(); return; }
    this.confirmIfRecording('保存并切换', (): void => {
      this.storeRef.triggerHaptic(10);
      void this.storeRef.switchSession(session.id).then((ok: boolean): void => { if (ok) { this.onSessionOpened(true); this.requestClose(); } });
    });
  }

  private openSessionPopup(s: InterpretationSessionMeta): void { this.storeRef.triggerHaptic(12); this.popupMode = 'ACTIONS'; this.renameDraft = ''; this.popupSessionId = s.id; }
  private toggleSessionPopup(s: InterpretationSessionMeta): void { if (this.popupSessionId === s.id) this.closeSessionPopup(); else this.openSessionPopup(s); }
  private closeSessionPopup(): void { this.popupSessionId = ''; this.popupMode = 'ACTIONS'; this.renameDraft = ''; }

  private confirmPopupRename(session: InterpretationSessionMeta): void {
    const clean: string = this.renameDraft.trim();
    if (clean.length === 0 || !this.storeRef.renameSession(session.id, clean)) return;
    this.storeRef.triggerHaptic(12);
    this.storeRef.showTransientNotice('已重命名对话', 'ok', 1400);
    this.closeSessionPopup();
  }

  @Builder
  private buildPopupOptionRow(icon: Resource, label: string, danger: boolean, hasSub: boolean, onTap: () => void): void {
    Row({ space: 10 }) {
      SymbolGlyph(icon).fontSize(16).fontColor([danger ? $r('sys.color.warning') : $r('sys.color.icon_primary')])
      Text(label).fontSize(14).fontWeight(FontWeight.Medium).fontColor(danger ? $r('sys.color.warning') : $r('sys.color.font_primary')).layoutWeight(1)
      if (hasSub) Text('›').fontSize(16).fontColor($r('sys.color.font_tertiary'))
    }.width('100%').height(40).padding({ left: 10, right: 10 }).borderRadius(10).alignItems(VerticalAlign.Center).onClick(onTap)
  }

  @Builder
  private buildPopupSubHeader(title: string): void {
    Row({ space: 4 }) {
      Button() { SymbolGlyph($r('sys.symbol.chevron_left')).fontSize(14).fontColor([$r('sys.color.icon_secondary')]) }
        .width(26).height(26).type(ButtonType.Circle).backgroundColor(Color.Transparent).onClick((): void => { this.popupMode = 'ACTIONS'; })
      Text(title).fontSize(13).fontWeight(FontWeight.Medium).fontColor($r('sys.color.font_secondary')).layoutWeight(1)
    }.width('100%').height(34).padding({ left: 2, right: 8 }).alignItems(VerticalAlign.Center)
    Divider().color($r('app.color.hairline_divider')).strokeWidth(0.5).margin({ left: 8, right: 8, top: 1, bottom: 2 })
  }

  @Builder
  private buildPopupSubOptionRow(label: string, hint: string, onTap: () => void): void {
    Row({ space: 8 }) {
      Text(label).fontSize(14).fontWeight(FontWeight.Medium).fontColor($r('sys.color.font_primary')).layoutWeight(1)
      if (hint.length > 0) Text(hint).fontSize(11).fontColor($r('sys.color.font_tertiary'))
    }.width('100%').height(42).padding({ left: 10, right: 10 }).borderRadius(10).alignItems(VerticalAlign.Center).onClick(onTap)
  }

  @Builder
  private buildSessionActionPopup(session: InterpretationSessionMeta): void {
    Column({ space: 2 }) {
      if (this.popupMode === 'ACTIONS') {
        this.buildPopupOptionRow($r('sys.symbol.square_and_pencil'), '重命名', false, false, (): void => { this.renameDraft = session.title; this.popupMode = 'RENAME'; })
        this.buildPopupOptionRow($r('sys.symbol.doc_text'), '复制', false, true, (): void => { this.popupMode = 'COPY'; })
        this.buildPopupOptionRow($r('sys.symbol.share'), '导出', false, true, (): void => { this.popupMode = 'EXPORT'; })
        Divider().color($r('app.color.hairline_divider')).strokeWidth(0.5).margin({ left: 8, right: 8, top: 2, bottom: 2 })
        this.buildPopupOptionRow($r('sys.symbol.trash'), '删除', true, false, (): void => { this.closeSessionPopup(); this.storeRef.triggerHaptic(14); void this.storeRef.deleteSession(session.id); })
      } else if (this.popupMode === 'COPY') {
        this.buildPopupSubHeader('复制到剪贴板')
        this.buildPopupSubOptionRow('仅译文', '纯文本', (): void => { this.closeSessionPopup(); void this.storeRef.copySessionToClipboard(session.id, 'TRANSLATION_ONLY'); })
        this.buildPopupSubOptionRow('双语对照', '原文+译文', (): void => { this.closeSessionPopup(); void this.storeRef.copySessionToClipboard(session.id, 'BILINGUAL'); })
        this.buildPopupSubOptionRow('Markdown', '完整纪要', (): void => { this.closeSessionPopup(); void this.storeRef.copySessionToClipboard(session.id, 'MARKDOWN_FULL'); })
      } else if (this.popupMode === 'EXPORT') {
        this.buildPopupSubHeader('导出为文件')
        this.buildPopupSubOptionRow('Markdown', '.md', (): void => { this.closeSessionPopup(); void this.storeRef.exportSessionToFile(session.id, 'MARKDOWN_FULL', 'md'); })
        this.buildPopupSubOptionRow('双语文本', '.txt', (): void => { this.closeSessionPopup(); void this.storeRef.exportSessionToFile(session.id, 'BILINGUAL', 'txt'); })
        this.buildPopupSubOptionRow('仅译文', '.txt', (): void => { this.closeSessionPopup(); void this.storeRef.exportSessionToFile(session.id, 'TRANSLATION_ONLY', 'txt'); })
      } else {
        this.buildPopupSubHeader('重命名对话')
        Column({ space: 12 }) {
          TextInput({ text: this.renameDraft, placeholder: '输入新标题' }).width('100%').height(42).padding({ left: 10, right: 10 })
            .borderRadius(10).backgroundColor($r('app.color.surface_elevated')).border({ width: 0.6, color: $r('app.color.hairline_divider') })
            .fontSize(14).fontColor($r('sys.color.font_primary')).placeholderColor($r('sys.color.font_tertiary'))
            .maxLength(40).enterKeyType(EnterKeyType.Done)
            .onChange((val: string): void => { this.renameDraft = val; }).onSubmit((): void => { this.confirmPopupRename(session); })
          Row({ space: 8 }) {
            Button('取消').layoutWeight(1).height(44).fontSize(14).fontColor($r('sys.color.font_secondary'))
              .backgroundColor($r('app.color.surface_elevated')).borderRadius(9).onClick((): void => { this.closeSessionPopup(); })
            Button('保存').layoutWeight(1).height(44).fontSize(14).fontWeight(FontWeight.Medium).fontColor($r('app.color.canvas_bg'))
              .backgroundColor($r('app.color.accent')).borderRadius(9)
              .enabled(this.renameDraft.trim().length > 0).opacity(this.renameDraft.trim().length > 0 ? 1 : 0.45)
              .onClick((): void => { this.confirmPopupRename(session); })
          }.width('100%')
        }.width('100%').layoutWeight(1).justifyContent(FlexAlign.SpaceBetween).padding({ left: 6, right: 6, top: 10, bottom: 6 })
      }
    }.width(196).height(186).padding(6)
  }

  @Builder
  private buildEmptyList(title: string, subtitle: string): void {
    Column({ space: 8 }) {
      Text(title).fontSize(14).fontWeight(FontWeight.Medium).fontColor($r('sys.color.font_secondary'))
      Text(subtitle).fontSize(12).fontColor($r('sys.color.font_tertiary')).textAlign(TextAlign.Center)
    }.width('100%').layoutWeight(1).justifyContent(FlexAlign.Center).alignItems(HorizontalAlign.Center)
  }

  @Builder
  private buildSessionCard(session: InterpretationSessionMeta): void {
    Row({ space: 8 }) {
      Column({ space: 4 }) {
        Row({ space: 6 }) {
          Text(findLanguageOption(session.targetLangCode).shortLabel).fontSize(12)
            .fontColor($r('app.color.ink_muted')).width(24).height(24).textAlign(TextAlign.Center)
            .borderRadius(12).backgroundColor($r('app.color.surface_card'))
          Text(session.title).fontSize(14).fontWeight(FontWeight.Medium)
            .fontColor(session.id === this.storeRef.currentSessionId ? $r('app.color.accent') : $r('sys.color.font_primary'))
            .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis }).layoutWeight(1)
        }.width('100%').alignItems(VerticalAlign.Center)

        Row({ space: 6 }) {
          Text(this.formatMetaSubtitle(session)).fontSize(11).fontColor($r('sys.color.font_tertiary'))
            .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis }).layoutWeight(1)
          if (this.storeRef.isRunning) {
            Row({ space: 4 }) {
              if (!this.storeRef.isPaused) Column().width(6).height(6).borderRadius(3).backgroundColor($r('app.color.live_indicator'))
              Text(this.storeRef.isPaused ? '已暂停' : '听译中')
                .fontSize(10).fontWeight(FontWeight.Medium).fontColor($r('app.color.accent'))
            }.padding({ left: 6, right: 6, top: 2, bottom: 2 }).borderRadius(8).backgroundColor($r('app.color.playing_highlight_bg'))
              .visibility(session.id === this.storeRef.currentSessionId ? Visibility.Visible : Visibility.Hidden)
          }
        }.width('100%').constraintSize({ minHeight: 17 }).alignItems(VerticalAlign.Center)
        if (session.previewText.length > 0) {
          Text(session.previewText).fontSize(12).fontColor($r('sys.color.font_secondary')).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis }).width('100%')
        }
      }.layoutWeight(1).alignItems(HorizontalAlign.Start)

      Button() {
        SymbolGlyph($r('sys.symbol.dot_grid_1x2')).fontSize(16)
          .fontColor([this.popupSessionId === session.id ? $r('app.color.accent') : $r('sys.color.icon_secondary')])
      }.width(44).height(44).type(ButtonType.Circle)
        .backgroundColor(this.popupSessionId === session.id ? $r('app.color.playing_highlight_bg') : Color.Transparent)
        .hitTestBehavior(HitTestMode.Block).onClick((): void => { this.toggleSessionPopup(session); })
        .bindPopup(this.popupSessionId === session.id, {
          builder: (): void => { this.buildSessionActionPopup(session); },
          placement: Placement.BottomRight, enableArrow: false, targetSpace: 6, radius: 16,
          popupColor: $r('app.color.surface_card'), backgroundBlurStyle: BlurStyle.COMPONENT_ULTRA_THICK,
          shadow: ShadowStyle.OUTER_DEFAULT_MD, autoCancel: true, focusable: true, mask: { color: '#14000000' },
          onStateChange: (event): void => { if (!event.isVisible && this.popupSessionId === session.id) this.closeSessionPopup(); },
        })
    }.width('100%').padding({ left: 12, right: 8, top: 11, bottom: 11 }).borderRadius(14)
      .backgroundColor(session.id === this.storeRef.currentSessionId ? $r('app.color.playing_highlight_bg') : $r('app.color.surface_elevated'))
      .border({
        width: 0.5,
        color: session.id === this.storeRef.currentSessionId || this.popupSessionId === session.id ? $r('app.color.accent') : $r('app.color.hairline_divider'),
      })
      .alignItems(VerticalAlign.Center).onClick((): void => { this.handleSelectSession(session); })
      .gesture(LongPressGesture({ duration: 420 }).onAction((_e: GestureEvent): void => { this.openSessionPopup(session); }))
  }

  build() {
    Stack({ alignContent: Alignment.TopStart }) {
      Column().width('100%').height('100%').backgroundColor('#52000000').opacity(this.effectiveBackdropAlpha())
        .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM]).onClick((): void => { this.requestClose(); })

      Column({ space: 12 }) {
        Row() {
          Text('对话记录').fontSize(20).fontWeight(FontWeight.Bold).fontColor($r('sys.color.font_primary'))
          Blank()
          Button() { SymbolGlyph($r('sys.symbol.xmark')).fontSize(18).fontColor([$r('sys.color.icon_secondary')]) }
            .width(44).height(44).type(ButtonType.Circle).accessibilityText('关闭对话记录').backgroundColor($r('app.color.surface_elevated')).onClick((): void => { this.requestClose(); })
        }.width('100%').alignItems(VerticalAlign.Center)

        if (this.storeRef.transientNotice.length > 0) {
          Text(this.storeRef.transientNotice).fontSize(12).maxLines(2)
            .fontColor(this.storeRef.transientNoticeKind === 'warn' ? $r('sys.color.warning') : $r('sys.color.font_secondary'))
        }

        Button() {
          Row({ space: 8 }) {
            SymbolGlyph($r('sys.symbol.plus')).fontSize(17).fontColor([$r('app.color.canvas_bg')])
            Text('新建对话').fontSize(15).fontWeight(FontWeight.Medium).fontColor($r('app.color.canvas_bg'))
          }
        }.width('100%').height(44).type(ButtonType.Capsule).backgroundColor($r('app.color.action_fill')).onClick((): void => { this.handleNewSession(); })

        if (this.storeRef.sessions.length > 0) {
          Row({ space: 8 }) {
            SymbolGlyph($r('sys.symbol.magnifyingglass')).fontSize(15).fontColor([$r('sys.color.icon_tertiary')])
            TextInput({ text: this.searchQuery, placeholder: '搜索标题或对话内容' }).layoutWeight(1).height(36).padding(0)
              .backgroundColor(Color.Transparent).fontSize(13).fontColor($r('sys.color.font_primary'))
              .placeholderColor($r('sys.color.font_tertiary')).onChange((val: string): void => { this.searchQuery = val; })
            if (this.searchQuery.length > 0) {
              Button() { SymbolGlyph($r('sys.symbol.xmark_circle_fill')).fontSize(15).fontColor([$r('sys.color.icon_tertiary')]) }
                .width(24).height(24).type(ButtonType.Circle).backgroundColor(Color.Transparent).onClick((): void => { this.searchQuery = ''; })
            }
          }.width('100%').height(38).padding({ left: 12, right: 10 }).borderRadius(19).backgroundColor($r('app.color.surface_elevated'))
            .border({ width: 0.5, color: $r('app.color.hairline_divider') }).alignItems(VerticalAlign.Center)
        }

        if (this.storeRef.sessions.length === 0) {
          this.buildEmptyList('暂无历史对话', '开始听译后，对话会自动保存在这里')
        } else if (this.filteredGroups().length === 0) {
          this.buildEmptyList('未找到匹配对话', '换个关键词试试')
        } else {
          List({ space: 12 }) {
            ForEach(this.filteredGroups(), (section: SessionGroupSection) => {
              ListItemGroup({ space: 8 }) {
                ListItem() { Text(section.label).fontSize(11).fontWeight(FontWeight.Medium).fontColor($r('sys.color.font_tertiary')).padding({ left: 4, top: 2 }).width('100%') }
                ForEach(section.items, (session: InterpretationSessionMeta) => {
                  ListItem() { this.buildSessionCard(session) }
                }, (s: InterpretationSessionMeta): string => `${s.id}_${s.updatedAtMs}_${s.title}_${s.itemCount}_${s.durationSec}`)
              }
            }, (sec: SessionGroupSection): string => sec.label + sec.items.map((it: InterpretationSessionMeta): string => `|${it.id}:${it.updatedAtMs}:${it.title}:${it.itemCount}:${it.durationSec}`).join(''))
          }.width('100%').layoutWeight(1).scrollBar(BarState.Off).edgeEffect(EdgeEffect.Spring)
        }

        Text('所有对话仅保存于本机，不上传云端').fontSize(11).fontColor($r('sys.color.font_tertiary')).width('100%').textAlign(TextAlign.Center)
      }.width('82%').constraintSize({ maxWidth: 312 }).height('100%').padding({ left: 16, right: 16, top: 14, bottom: 24 })
        .backgroundColor($r('app.color.surface_card')).expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM])
        .border({ width: { right: 0.6 }, color: { right: $r('app.color.hairline_divider') } })
        .shadow({ radius: 28, color: '#33000000', offsetX: 8 }).translate({ x: this.effectiveTranslateX() }).onClick((): void => {})
        .parallelGesture(
          PanGesture({ direction: PanDirection.Horizontal, distance: 12 })
            .onActionUpdate((e: GestureEvent): void => {
              if (this.isClosing || this.externalDragging || this.popupSessionId.length > 0 || e.offsetX >= 0) return;
              const clamped: number = Math.max(-320, e.offsetX);
              this.drawerTranslateX = clamped; this.backdropAlpha = Math.max(0, 1 + clamped / 300);
            })
            .onActionEnd((e: GestureEvent): void => {
              if (this.isClosing || this.externalDragging || this.popupSessionId.length > 0) return;
              if (this.drawerTranslateX < -72 || e.velocityX < -600) this.requestClose();
              else this.getUIContext().animateTo({ duration: 180, curve: Curve.EaseOut }, (): void => { this.drawerTranslateX = 0; this.backdropAlpha = 1; });
            })
        )
    }.width('100%').height('100%').onAppear((): void => { if (!this.externalDragging) this.animateOpen(); })
  }
}
