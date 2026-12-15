import { UiTokens } from './theme/UiTokens';
import { LengthMetrics } from '@kit.ArkUI';
import { SessionControl } from '../model/SessionControl';
import { SessionRange, libraryPreview, libraryDuration, LibraryFilter, sessionMatch } from '../model/SessionLibrary';
import { SessionChange } from '../system/SessionStorage';
import { LiveSessionLink, SessionExcerpt, SessionReader } from './SessionReader';
import { findLanguageOption, InterpretationSessionMeta, StoredSessionPayload, SessionGroupSection } from '../model/InterpreterModels';
import { groupSessionsByDate } from '../system/SessionStorage';
import { interpreterStore } from '../viewmodel/InterpreterState';

type SessionPopupMode = 'ACTIONS' | 'COPY' | 'EXPORT' | 'RENAME' | 'FOLDER' | 'FILTER';

@ComponentV2
export struct SessionSidebarDrawer {
  @Require @Param controlState: SessionControl;
  @Require @Param onChangeSession: (id: string, listen: boolean) => void;
  @Local managing: boolean = false;
  @Local selecting: boolean = false;
  @Local selected: string[] = [];
  @Local reading: StoredSessionPayload | null = null;
  @Local filter: LibraryFilter = new LibraryFilter();
  @Local matches: Map<string, string> = new Map<string, string>();
  @Local searching: boolean = false;
  @Local working: boolean = false;
  private savedFilter: LibraryFilter = new LibraryFilter();
  private readonly quickList: Scroller = new Scroller();
  private readonly fullList: ListScroller = new ListScroller();
  private dragRange: SessionRange | null = null;
  private lastHit: string = '';
  private listHeight: number = 0;
  private fingerY: number = 0;
  private scrollTimer: number = -1;

  private beginRange(id: string): void {
    this.endRange();
    this.dragRange = new SessionRange(this.visibleItems.map((m: InterpretationSessionMeta): string => m.id), this.selected, id);
    this.lastHit = id;
    this.selecting = true;
    this.selected = this.dragRange.through(id);
    this.storeRef.triggerHaptic(14);
  }

  private endRange(): void {
    this.dragRange = null;
    clearInterval(this.scrollTimer);
    this.scrollTimer = -1;
  }

  private extendRange(scroll: boolean = false): boolean {
    if (!this.dragRange) return false;
    if (!this.managing || !Number.isFinite(this.listHeight) || this.listHeight < 4 || !Number.isFinite(this.fingerY)) {
      this.endRange();
      return false;
    }
    const y: number = Math.min(this.listHeight - 2, Math.max(2, this.fingerY));
    let hit: VisibleListContentInfo;
    try {
      if (scroll) this.fullList.scrollBy(0, this.fingerY < 34 ? -9 : 9);
      hit = this.fullList.getVisibleListContentInfo(24, y);
    } catch (_err) {
      // The scroller can detach before the last touch or timer callback.
      this.endRange();
      return false;
    }
    const section: SessionGroupSection | undefined = this.filteredGroups()[hit.index];
    // Each group starts with a date label.
    const row: InterpretationSessionMeta | undefined = section?.items[(hit.itemIndexInGroup ?? 0) - 1];
    if (!row || row.id === this.lastHit) return true;
    this.lastHit = row.id;
    this.selected = this.dragRange.through(row.id);
    return true;
  }

  private trackRange(event: TouchEvent): void {
    if (!this.dragRange) return;
    if (event.type !== TouchType.Move || event.touches.length !== 1) {
      this.endRange();
      return;
    }
    this.fingerY = event.touches[0].y;
    if (!this.extendRange()) return;
    if (this.fingerY >= 34 && this.fingerY <= this.listHeight - 34) {
      clearInterval(this.scrollTimer);
      this.scrollTimer = -1;
    } else if (this.scrollTimer < 0) {
      this.scrollTimer = setInterval((): void => {
        this.extendRange(true);
      }, 32);
    }
  }
  private quickOffset: number = 0;

  @Computed
  get selectedHere(): number {
    return this.visibleItems.filter((m: InterpretationSessionMeta): boolean => this.selected.includes(m.id)).length;
  }

  private selectVisible(): void {
    const visible: string[] = this.visibleItems.map((m: InterpretationSessionMeta): string => m.id);
    if (this.selectedHere === visible.length) {
      this.selected = this.selected.filter((id: string): boolean => !visible.includes(id));
    } else {
      this.selected = Array.from(new Set<string>(this.selected.concat(visible)));
    }
  }

  private generation: number = 0;
  private searchTimer: number = -1;

  @Param onReturnLive: (() => void) | undefined = undefined;
  private returnToLive(): void {
    if (this.onReturnLive) this.onReturnLive();
    else this.requestClose();
  }

  @Param directEntry: boolean = false;
  @Param startInTrash: boolean = false;
  aboutToAppear(): void {
    this.managing = this.directEntry;
    if (this.startInTrash) this.setFilter('回收站', '', '', 0, 0);
    this.controlState.historyBack = (): void => { this.back(); }; }
  aboutToDisappear(): void {
    this.endRange();
    this.controlState.historyBack = null;
    this.generation++;
    clearTimeout(this.searchTimer);
  }

  private back(): void {
    if (this.working || this.controlState.busy) return;
    if (this.popupSessionId) {
      if (this.popupSessionId.startsWith(':') || this.popupMode === 'ACTIONS') this.closeSessionPopup();
      else this.popupMode = 'ACTIONS';
      return;
    }
    if (this.reading) { this.reading = null; return; }
    if (this.selecting) { this.cancelSelection(); return; }
    if (this.managing && this.directEntry) { this.requestClose(); return; }
    if (this.managing) { this.managing = false; this.savedFilter = this.filter; this.filter = new LibraryFilter(); return; }
    this.requestClose();
  }

  private cancelSelection(): void { this.endRange(); this.selecting = false; this.selected = []; }

  private toggle(id: string): void {
    this.storeRef.triggerHaptic(8);
    this.selected = this.selected.includes(id) ? this.selected.filter((key: string): boolean => key !== id) : this.selected.concat([id]);
  }

  private search(input: string): void {
    this.searchQuery = input;
    const token: number = ++this.generation;
    clearTimeout(this.searchTimer);
    this.matches = new Map<string, string>();
    const term: string = input.trim().toLowerCase();
    this.searching = term.length > 0;
    if (!term) return;
    const snapshot: InterpretationSessionMeta[] = this.storeRef.sessions.slice();
    const found: Map<string, string> = new Map<string, string>();
    let next: number = 0;
    const scan = (): void => {
      if (token !== this.generation) return;
      const until: number = Date.now() + 8;
      do {
        if (next >= snapshot.length) break;
        const meta: InterpretationSessionMeta = snapshot[next++];
        const data = this.storeRef.readSessionSnapshot(meta.id);
        const hit = sessionMatch(meta.title, data?.subtitles ?? [], term);
        if (hit !== undefined) found.set(meta.id, hit);
      } while (Date.now() < until);
      if (next < snapshot.length) this.searchTimer = setTimeout(scan, 8);
      else { this.matches = found; this.searching = false; }
    };
    this.searchTimer = setTimeout(scan, 220);
  }

  // Keep live edits independent of the asynchronous history scan, including
  // the first save of a session that was absent from its original snapshot.
  @Computed
  get currentMatch(): string | undefined {
    if (!this.searchQuery.trim() || this.searching) return undefined;
    return this.storeRef.currentSessionMatch(this.searchQuery);
  }

  private matchFor(id: string): string | undefined {
    return id === this.storeRef.currentSessionId ? this.currentMatch : this.matches.get(id);
  }

  @Computed
  get visibleItems(): InterpretationSessionMeta[] {
    return this.storeRef.sessions.filter((m: InterpretationSessionMeta): boolean =>
      this.filter.accepts(m) && (!this.searchQuery.trim() || this.matchFor(m.id) !== undefined));
  }

  @Computed
  get folders(): string[] {
    const names: Set<string> = new Set<string>();
    for (const m of this.storeRef.sessions) if (m.folder && !m.trashed) names.add(m.folder);
    return Array.from(names);
  }

  @Computed
  get languages(): string[] {
    return Array.from(new Set<string>(this.storeRef.sessions.map((m: InterpretationSessionMeta): string => m.targetLangCode)));
  }

  private setFilter(tab: string, folder: string, language: string, days: number, duration: number): void {
    const next: LibraryFilter = new LibraryFilter();
    next.tab = tab;
    next.folder = folder;
    next.language = language;
    next.days = days;
    next.duration = duration;
    this.filter = next;
  }

  private async update(ids: string[], change: SessionChange): Promise<void> {
    if (this.working || !ids.length) return;
    this.working = true;
    try {
      const ok: boolean = await this.storeRef.organizeSessions(ids, change);
      if (this.reading && change.trashed && this.storeRef.sessions.some((m: InterpretationSessionMeta): boolean =>
        m.id === this.reading?.meta.id && m.trashed === true)) this.reading = null;
      if (ok && change.trashed !== undefined) this.storeRef.showTransientNotice(change.trashed ? '已移入回收站，可在管理页恢复' : '已恢复对话', 'ok');
      if (this.filter.folder && !this.folders.includes(this.filter.folder)) {
        this.setFilter(this.filter.tab, '', this.filter.language, this.filter.days, this.filter.duration);
      }
      if (ok) { this.storeRef.triggerHaptic(10); this.cancelSelection(); }
      this.closeSessionPopup();
    } finally { this.working = false; }
  }

  private remove(ids: string[]): void {
    const permanent: boolean = this.filter.tab === '回收站';
    if (!ids.length) return;
    if (ids.includes(this.storeRef.currentSessionId) && (this.storeRef.isRunning || this.storeRef.captureStopPending)) {
      this.closeSessionPopup();
      this.storeRef.showTransientNotice('请先结束听译，或取消选择当前对话', 'warn');
      return;
    }
    this.getUIContext().showAlertDialog({
      title: (permanent ? '永久删除 ' : '移入回收站 · ') + ids.length + ' 条对话？',
      message: (this.selecting && ids.length > this.selectedHere ? '包含当前列表以外的 ' + (ids.length - this.selectedHere) + ' 条。' : '') +
        (permanent ? '此操作无法撤销。' : '可在「管理对话」的回收站中恢复。'),
      primaryButton: { value: '取消', action: (): void => {} },
      secondaryButton: { value: permanent ? '永久删除' : '移入回收站', fontColor: $r('sys.color.warning'), action: (): void => {
        if (permanent) void this.purge(ids);
        else void this.update(ids, { trashed: true });
      } },
    });
  }

  private async exportSelected(): Promise<void> {
    if (this.working || !this.selected.length) return;
    this.working = true;
    try {
      if (await this.storeRef.exportSelection(this.selected.slice())) this.cancelSelection();
    } finally { this.working = false; }
  }

  private async purge(ids: string[]): Promise<void> {
    this.working = true;
    try {
      for (const id of ids) {
        if (!this.storeRef.sessions.some((m: InterpretationSessionMeta): boolean => m.id === id && m.trashed === true)) continue;
        if (!(await this.storeRef.deleteSession(id))) break;
        if (ids.length > 1) await new Promise<void>((resolve): void => { setTimeout(resolve, 1); });
      }
      this.closeSessionPopup();
      this.cancelSelection();
    } finally { this.working = false; }
  }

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
    if (this.isClosing || this.working || this.controlState.busy) return;
    if (this.managing || this.reading) { this.onClose(); return; }
    this.isClosing = true;
    this.closeSessionPopup();
    this.getUIContext().animateTo(
      { duration: 190, curve: Curve.EaseIn, onFinish: (): void => { this.onClose(); } },
      (): void => { this.drawerTranslateX = -320; this.backdropAlpha = 0; }
    );
  }

  private filteredGroups(): SessionGroupSection[] { return groupSessionsByDate(this.visibleItems); }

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
    const parts: string[] = [];
    if (this.managing || s.itemCount > 1) parts.push(s.itemCount + ' 条');
    const dur: string = libraryDuration(s.durationSec);
    if (dur.length > 0) parts.push(dur);
    return parts.length ? ' · ' + parts.join(' · ') : '';
  }

  private handleSelectSession(session: InterpretationSessionMeta): void {
    if (this.popupSessionId) return;
    if (this.selecting) { this.toggle(session.id); return; }
    if (session.trashed) { this.openSessionPopup(session); return; }
    if (session.id === this.storeRef.currentSessionId && this.storeRef.isRunning && !this.searchQuery.trim()) {
      this.requestClose();
      return;
    }
    this.reading = this.storeRef.readSessionSnapshot(session.id);
    if (!this.reading) this.storeRef.showTransientNotice('无法读取该对话', 'warn');
  }

  private openSessionPopup(s: InterpretationSessionMeta): void { this.storeRef.triggerHaptic(12); this.popupMode = 'ACTIONS'; this.renameDraft = ''; this.popupSessionId = s.id; }
  private closeSessionPopup(): void { this.popupSessionId = ''; this.popupMode = 'ACTIONS'; this.renameDraft = ''; }

  private confirmPopupRename(session: InterpretationSessionMeta): void {
    const clean: string = this.renameDraft.trim();
    if (clean.length === 0 || !this.storeRef.renameSession(session.id, clean)) return;
    this.storeRef.triggerHaptic(12);
    if (this.reading?.meta.id === session.id) this.reading = this.storeRef.readSessionSnapshot(session.id);
    this.search(this.searchQuery);
    this.storeRef.showTransientNotice('已重命名对话', 'ok', 1400);
    this.closeSessionPopup();
  }

  @Builder
  private buildPopupOptionRow(icon: Resource, label: string, danger: boolean, hasSub: boolean, onTap: () => void): void {
    Row({ space: 10 }) {
      SymbolGlyph(icon).fontSize(16).fontColor([danger ? $r('sys.color.warning') : $r('sys.color.icon_primary')])
      Text(label).fontSize(14).fontWeight(FontWeight.Medium).fontColor(danger ? $r('sys.color.warning') : $r('sys.color.font_primary')).layoutWeight(1)
      if (hasSub) SymbolGlyph($r('sys.symbol.chevron_right')).fontSize(14).fontColor([$r('app.color.ink_muted')])
    }.width('100%').constraintSize({ minHeight: UiTokens.row }).padding({ left: 10, right: 10, top: 8, bottom: 8 }).borderRadius(10).alignItems(VerticalAlign.Center).onClick(onTap)
  }

  private panelTitle(): string {
    if (this.popupMode === 'FILTER') return '筛选对话';
    if (this.popupMode === 'FOLDER') return '移至分组';
    if (this.popupMode === 'RENAME') return '重命名对话';
    if (this.popupMode === 'COPY') return '复制到剪贴板';
    if (this.popupMode === 'EXPORT') return '导出为文件';
    return '对话操作';
  }

  @Builder
  private panelHeader(): void {
    Row({ space: 6 }) {
      if (!this.popupSessionId.startsWith(':') && this.popupMode !== 'ACTIONS') {
        Button() { SymbolGlyph($r('sys.symbol.chevron_left')).fontSize(18).fontColor([$r('app.color.action_fill')]) }
          .width(UiTokens.touch).height(UiTokens.touch).type(ButtonType.Circle).accessibilityText('返回对话操作')
          .backgroundColor(Color.Transparent).onClick((): void => { this.back(); })
      }
      Text(this.panelTitle()).fontSize(18).fontWeight(FontWeight.Bold).fontColor($r('app.color.action_fill')).layoutWeight(1)
      Button() { SymbolGlyph($r('sys.symbol.xmark')).fontSize(18).fontColor([$r('app.color.action_fill')]) }
        .width(UiTokens.touch).height(UiTokens.touch).type(ButtonType.Circle).accessibilityText('关闭' + this.panelTitle())
        .backgroundColor($r('app.color.surface_elevated')).onClick((): void => { this.closeSessionPopup(); })
    }.width('100%').padding({ left: 6, bottom: 8 })
    Divider().color($r('app.color.hairline_divider')).strokeWidth(0.6)
  }

  @Builder
  private buildPopupSubOptionRow(label: string, hint: string, onTap: () => void): void {
    Row({ space: 8 }) {
      Text(label).fontSize(14).fontWeight(FontWeight.Medium).fontColor($r('sys.color.font_primary')).layoutWeight(1)
      if (hint.length > 0) Text(hint).fontSize(11).fontColor($r('sys.color.font_tertiary'))
    }.width('100%').constraintSize({ minHeight: UiTokens.touch }).padding({ left: 10, right: 10, top: 8, bottom: 8 }).borderRadius(10).alignItems(VerticalAlign.Center).onClick(onTap)
  }

  @Builder
  private buildSessionActionPopup(session: InterpretationSessionMeta): void {
    Column({ space: 2 }) {
      Text(session.title).fontSize(16).fontWeight(FontWeight.Bold).fontColor($r('sys.color.font_primary'))
        .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis }).width('100%').padding(10)
      if (session.trashed) {
        this.buildPopupOptionRow($r('sys.symbol.arrowshape_turn_up_left'), '恢复对话', false, false, (): void => { void this.update([session.id], { trashed: false }); })
        this.buildPopupOptionRow($r('sys.symbol.trash'), '永久删除', true, false, (): void => { this.remove([session.id]); })
      } else if (this.popupMode === 'ACTIONS') {
        if (this.reading && (!this.storeRef.isRunning || session.id !== this.storeRef.currentSessionId)) {
          this.buildPopupOptionRow($r('sys.symbol.doc_text'), '打开完整字幕与说话人设置', false, false, (): void => {
            this.closeSessionPopup();
            this.onChangeSession(session.id, false);
          })
        }
        this.buildPopupOptionRow($r('sys.symbol.star'), session.favorite ? '取消收藏' : '收藏', false, false, (): void => {
          void this.update([session.id], { favorite: !session.favorite });
        })
        this.buildPopupOptionRow($r('sys.symbol.folder'), '移至分组', false, true, (): void => { this.renameDraft = session.folder ?? ''; this.popupMode = 'FOLDER'; })
        this.buildPopupOptionRow($r('sys.symbol.square_and_pencil'), '重命名', false, false, (): void => { this.renameDraft = session.title; this.popupMode = 'RENAME'; })
        this.buildPopupOptionRow($r('sys.symbol.doc_text'), '复制', false, true, (): void => { this.popupMode = 'COPY'; })
        this.buildPopupOptionRow($r('sys.symbol.share'), '导出', false, true, (): void => { this.popupMode = 'EXPORT'; })
        Divider().color($r('app.color.hairline_divider')).strokeWidth(0.5).margin({ left: 8, right: 8, top: 2, bottom: 2 })
        this.buildPopupOptionRow($r('sys.symbol.trash'), '移入回收站', true, false, (): void => { this.remove([session.id]); })
      } else if (this.popupMode === 'COPY') {
        this.buildPopupSubOptionRow('仅译文', '纯文本', (): void => { this.closeSessionPopup(); void this.storeRef.copySessionToClipboard(session.id, 'TRANSLATION_ONLY'); })
        this.buildPopupSubOptionRow('双语对照', '原文 + 译文', (): void => { this.closeSessionPopup(); void this.storeRef.copySessionToClipboard(session.id, 'BILINGUAL'); })
        this.buildPopupSubOptionRow('Markdown', '完整纪要', (): void => { this.closeSessionPopup(); void this.storeRef.copySessionToClipboard(session.id, 'MARKDOWN_FULL'); })
      } else if (this.popupMode === 'EXPORT') {
        this.buildPopupSubOptionRow('Markdown', '.md', (): void => { this.closeSessionPopup(); void this.storeRef.exportSessionToFile(session.id, 'MARKDOWN_FULL', 'md'); })
        this.buildPopupSubOptionRow('双语文本', '.txt', (): void => { this.closeSessionPopup(); void this.storeRef.exportSessionToFile(session.id, 'BILINGUAL', 'txt'); })
        this.buildPopupSubOptionRow('仅译文', '.txt', (): void => { this.closeSessionPopup(); void this.storeRef.exportSessionToFile(session.id, 'TRANSLATION_ONLY', 'txt'); })
      } else {
        Column({ space: 12 }) {
          TextInput({ text: this.renameDraft, placeholder: '输入新标题' }).width('100%').constraintSize({ minHeight: UiTokens.touch }).padding({ left: 10, right: 10, top: 8, bottom: 8 })
            .borderRadius(10).backgroundColor($r('app.color.surface_elevated')).border({ width: 0.6, color: $r('app.color.hairline_divider') })
            .fontSize(14).fontColor($r('sys.color.font_primary')).placeholderColor($r('sys.color.font_tertiary'))
            .maxLength(40).enterKeyType(EnterKeyType.Done)
            .onChange((val: string): void => { this.renameDraft = val; }).onSubmit((): void => { this.confirmPopupRename(session); })
          Row({ space: 8 }) {
            Button('取消').layoutWeight(1).height(44).fontSize(14).fontColor($r('sys.color.font_secondary'))
              .backgroundColor($r('app.color.surface_elevated')).type(ButtonType.Capsule).onClick((): void => { this.closeSessionPopup(); })
            Button('保存').layoutWeight(1).height(44).fontSize(14).fontWeight(FontWeight.Medium).fontColor($r('app.color.canvas_bg'))
              .backgroundColor($r('app.color.accent')).type(ButtonType.Capsule)
              .enabled(this.renameDraft.trim().length > 0).opacity(this.renameDraft.trim().length > 0 ? 1 : 0.45)
              .onClick((): void => { this.confirmPopupRename(session); })
          }.width('100%')
        }.width('100%').justifyContent(FlexAlign.SpaceBetween).padding({ left: 6, right: 6, top: 10, bottom: 6 })
      }
    }.width('100%').padding(6)
  }

  @Builder
  private buildEmptyList(title: string, subtitle: string): void {
    Column({ space: 8 }) {
      SymbolGlyph(this.filter.tab === '回收站' ? $r('sys.symbol.trash') :
        (this.filter.tab === '收藏' ? $r('sys.symbol.star') : $r('sys.symbol.doc_text')))
        .fontSize(32).fontColor([$r('app.color.ink_muted')]).margin({ bottom: 6 })
      Text(title).fontSize(16).fontWeight(FontWeight.Medium).fontColor($r('sys.color.font_secondary'))
      Text(subtitle).fontSize(12).fontColor($r('sys.color.font_tertiary')).textAlign(TextAlign.Center)
    }.width('100%').layoutWeight(1).justifyContent(FlexAlign.Center).alignItems(HorizontalAlign.Center)
  }

  @Builder
  private chip(label: () => string, chosen: () => boolean, tap: () => void): void {
    Button(label()).fontSize(13).maxFontScale(1.5).constraintSize({ minWidth: UiTokens.touch, minHeight: UiTokens.touch }).padding({ left: 10, right: 10 })
      .backgroundColor(chosen() ? $r('app.color.playing_highlight_bg') : $r('app.color.surface_elevated'))
      .fontColor(chosen() ? $r('app.color.accent') : $r('sys.color.font_secondary')).onClick(tap)
  }

  @Builder
  private sectionLabel(label: string): void {
    Text(label).fontSize(13).fontWeight(FontWeight.Medium).fontColor($r('app.color.ink_muted')).width('100%')
      .padding({ left: 4, top: 8, bottom: 4 })
  }

  @Builder
  private filters(): void {
    Column({ space: 8 }) {
      this.sectionLabel('目标语言')
      Flex({ wrap: FlexWrap.Wrap, space: { main: LengthMetrics.vp(6), cross: LengthMetrics.vp(6) } }) {
        ForEach(this.languages, (code: string) => {
          this.chip((): string => findLanguageOption(code).displayName, (): boolean => this.filter.language === code, (): void => {
            this.setFilter(this.filter.tab, this.filter.folder, this.filter.language === code ? '' : code, this.filter.days, this.filter.duration);
          })
        }, (code: string): string => code)
      }.width('100%')
      this.sectionLabel('最近更新')
      Flex({ wrap: FlexWrap.Wrap, space: { main: LengthMetrics.vp(6), cross: LengthMetrics.vp(6) } }) {
        ForEach([1, 7, 30], (days: number) => {
          this.chip((): string => days === 1 ? '今天' : '近 ' + days + ' 天', (): boolean => this.filter.days === days, (): void => {
            this.setFilter(this.filter.tab, this.filter.folder, this.filter.language, this.filter.days === days ? 0 : days, this.filter.duration);
          })
        }, (days: number): string => days.toString())
      }.width('100%')
      this.sectionLabel('听译时长（分钟）')
      Flex({ wrap: FlexWrap.Wrap, space: { main: LengthMetrics.vp(6), cross: LengthMetrics.vp(6) } }) {
        ForEach(['不足 5', '5–30', '30 以上'], (label: string, i: number) => {
          this.chip((): string => label, (): boolean => this.filter.duration === i + 1, (): void => {
            this.setFilter(this.filter.tab, this.filter.folder, this.filter.language, this.filter.days, this.filter.duration === i + 1 ? 0 : i + 1);
          })
        }, (label: string): string => label)
      }.width('100%')
      if (this.folders.length) {
        this.sectionLabel('分组')
        Flex({ wrap: FlexWrap.Wrap, space: { main: LengthMetrics.vp(6), cross: LengthMetrics.vp(6) } }) {
          ForEach(this.folders, (folder: string) => {
            this.chip((): string => folder, (): boolean => this.filter.folder === folder, (): void => {
              this.setFilter(this.filter.tab, this.filter.folder === folder ? '' : folder, this.filter.language, this.filter.days, this.filter.duration);
            })
          }, (folder: string): string => folder)
        }.width('100%')
      }
      Row({ space: 10 }) {
        this.chip((): string => '重置', (): boolean => false, (): void => { this.setFilter(this.filter.tab, '', '', 0, 0); })
        Button('查看 ' + this.visibleItems.length + ' 条').layoutWeight(1).constraintSize({ minHeight: UiTokens.touch }).backgroundColor($r('app.color.action_fill'))
          .fontColor($r('app.color.canvas_bg')).onClick((): void => { this.closeSessionPopup(); })
      }.width('100%').margin({ top: 10 })
    }.width('100%')
  }

  @Builder
  private folderPicker(): void {
    Column({ space: 8 }) {
      TextInput({ text: this.renameDraft, placeholder: '输入新分组名称' }).maxLength(24).constraintSize({ minHeight: UiTokens.touch })
        .margin({ top: 12 }).backgroundColor($r('app.color.surface_elevated'))
        .onChange((v: string): void => { this.renameDraft = v; })
      Button('移入分组').constraintSize({ minHeight: UiTokens.touch }).enabled(!!this.renameDraft.trim()).width('100%').backgroundColor($r('app.color.action_fill'))
        .fontColor($r('app.color.canvas_bg')).onClick((): void => { this.moveTo(this.renameDraft); })
      ForEach(this.folders, (folder: string) => {
        this.buildPopupSubOptionRow(folder, '移入', (): void => { this.moveTo(folder); })
      }, (folder: string): string => folder)
      this.buildPopupSubOptionRow('移出分组', '', (): void => { this.moveTo(''); })
    }.width('100%')
  }

  private moveTo(folder: string): void {
    void this.update(this.selecting ? this.selected : [this.popupSessionId], { folder: folder });
  }

  @Builder
  private buildSessionCard(session: InterpretationSessionMeta): void {
    Row({ space: 8 }) {
      Column({ space: 5 }) {
        Row({ space: 5 }) {
          if (session.favorite) {
            SymbolGlyph($r('sys.symbol.star_fill')).fontSize(14).fontColor([$r('app.color.accent')])
          }
          SessionExcerpt({ line: session.title, term: this.searchQuery.trim(), lines: 1, fontPt: 16, prominent: true }).layoutWeight(1)
          Text(this.formatRelativeTime(session.updatedAtMs)).fontSize(12).fontColor($r('app.color.ink_muted')).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
        }.width('100%')
        if (libraryPreview(session, this.matchFor(session.id) ?? '')) {
          SessionExcerpt({ line: libraryPreview(session, this.matchFor(session.id) ?? ''), term: this.searchQuery.trim(), lines: this.managing ? 2 : 1, fontPt: 13 })
        }
        Text(findLanguageOption(session.targetLangCode).displayName + this.formatMetaSubtitle(session))
          .fontSize(12).fontColor($r('app.color.ink_muted')).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
        if (session.folder) {
          Text('# ' + session.folder).fontSize(12).fontColor($r('app.color.action_fill')).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
        }
      }.layoutWeight(1).alignItems(HorizontalAlign.Start)
      if (this.selecting) {
        Stack() {
          if (this.selected.includes(session.id)) {
            SymbolGlyph($r('sys.symbol.checkmark_circle_fill')).fontSize(22).fontColor([$r('app.color.accent')])
          } else {
            Column().width(19).height(19).borderRadius(10).border({ width: 1.3, color: $r('sys.color.icon_tertiary') })
          }
        }.width(UiTokens.touch).height(UiTokens.touch).accessibilityText(this.selected.includes(session.id) ? '已选中' : '未选中')
      } else {
        Button() {
          Row({ space: 3 }) {
            ForEach([1, 2, 3], (i: number) => {
              Column().width(3).height(3).borderRadius(2).backgroundColor($r('app.color.ink_muted'))
            }, (i: number): string => i.toString())
          }
        }.width(UiTokens.touch).height(UiTokens.touch).backgroundColor(Color.Transparent).accessibilityText('管理 ' + session.title)
          .hitTestBehavior(HitTestMode.Block).onClick((): void => { this.openSessionPopup(session); })
      }
    }.width('100%').padding({ left: 12, right: 6, top: this.managing ? 13 : 8, bottom: this.managing ? 13 : 8 }).borderRadius(16)
      .backgroundColor(this.selected.includes(session.id) || session.id === this.storeRef.currentSessionId ?
        $r('app.color.playing_highlight_bg') : (this.managing ? $r('app.color.surface_card') : Color.Transparent))
      .onClick((): void => { this.handleSelectSession(session); })
      .gesture(LongPressGesture({ duration: 420 }).onAction((): void => {
        if (!this.managing) this.openSessionPopup(session);
        else this.beginRange(session.id);
      }))
  }

  @Builder
  private buildLibraryHeader(): void {
    Row({ space: 8 }) {
      if (this.managing) {
        Button() { SymbolGlyph($r('sys.symbol.chevron_left')).fontSize(18).fontColor([$r('sys.color.icon_primary')]) }
          .width(UiTokens.touch).height(UiTokens.touch).backgroundColor($r('app.color.surface_card')).accessibilityText('返回').onClick((): void => { this.back(); })
      }
      Row({ space: 8 }) {
        Text(this.selecting ? '已选 ' + this.selected.length : (this.managing ? '管理对话' : '对话记录'))
        .fontSize(21).fontWeight(FontWeight.Bold).fontColor($r('sys.color.font_primary')).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis }).flexShrink(1)
        if (!this.selecting && !this.searching) {
          Text(String(this.visibleItems.length)).fontSize(14)
            .fontColor($r('app.color.ink_muted'))
        }
      }.layoutWeight(1)
      if (this.managing && (this.selecting || this.visibleItems.length > 0)) {
        if (this.selecting) {
          this.chip((): string => this.selectedHere && this.selectedHere === this.visibleItems.length ? '取消全选' : '全选', (): boolean => false, (): void => {
            this.selectVisible();
          })
        }
        this.chip((): string => this.selecting ? '完成' : '多选', (): boolean => false, (): void => {
          if (this.selecting) this.cancelSelection();
          else this.selecting = true;
        })
      } else if (!this.managing) {
        Button() { SymbolGlyph($r('sys.symbol.xmark')).fontSize(18).fontColor([$r('sys.color.icon_secondary')]) }
          .width(UiTokens.touch).height(UiTokens.touch).accessibilityText('关闭对话记录').backgroundColor($r('app.color.surface_elevated')).onClick((): void => { this.requestClose(); })
      }
    }.width('100%')
    if (this.storeRef.isRunning || this.storeRef.captureStopPending) {
      LiveSessionLink({ onReturn: (): void => { this.returnToLive(); } })
    }
    if (!this.managing) {
      Button() {
        Row({ space: 8 }) {
          SymbolGlyph($r('sys.symbol.plus')).fontSize(18).fontColor([$r('app.color.accent')])
          Text('新建对话').fontSize(16).fontWeight(FontWeight.Medium).fontColor($r('app.color.accent'))
        }
      }.height(44).width('100%').backgroundColor($r('app.color.playing_highlight_bg'))
        .onClick((): void => { this.onChangeSession('', false); })
    }
    Row({ space: 8 }) {
      SymbolGlyph($r('sys.symbol.magnifyingglass')).fontSize(16).fontColor([$r('app.color.ink_muted')])
      TextInput({ text: this.searchQuery, placeholder: '搜索标题、原文或译文' }).height(42).fontSize(14)
        .layoutWeight(1).padding(0).backgroundColor(Color.Transparent)
        .cancelButton({ style: CancelButtonStyle.INPUT }).onChange((v: string): void => { this.search(v); })
    }.width('100%').borderRadius(22).padding({ left: 14, right: 10 })
      .backgroundColor(this.managing ? $r('app.color.surface_card') : $r('app.color.surface_elevated'))
    Row({ space: 6 }) {
      ForEach(this.managing ? ['全部', '收藏', '回收站'] : ['全部', '收藏'], (tab: string) => {
        this.chip((): string => tab, (): boolean => this.filter.tab === tab, (): void => { if (this.filter.tab !== tab) {
            if ((this.filter.tab === '回收站') !== (tab === '回收站')) this.cancelSelection();
            this.setFilter(tab, '', '', 0, 0);
          } })
      }, (tab: string): string => tab)
      Blank()
      if (this.managing) {
        this.chip((): string => '筛选', (): boolean => !!(this.filter.folder || this.filter.days || this.filter.duration || this.filter.language), (): void => {
          this.popupMode = 'FILTER'; this.popupSessionId = ':filter';
        })
      } else {
        Button() {
          Row({ space: 5 }) {
            Text('管理').fontSize(14).fontColor($r('app.color.ink_muted'))
            SymbolGlyph($r('sys.symbol.chevron_left')).fontSize(11).rotate({ angle: 180 }).fontColor([$r('app.color.ink_muted')])
          }
        }.constraintSize({ minWidth: UiTokens.touch, minHeight: UiTokens.touch }).padding({ left: 8, right: 4 }).backgroundColor(Color.Transparent).onClick((): void => {
          this.quickOffset = this.visibleItems.length ? (this.quickList.currentOffset()?.yOffset ?? 0) : 0;
          this.filter = this.savedFilter;
          this.managing = true;
        })
      }
    }.width('100%')
    if (this.managing && this.filter.tab !== '回收站' && this.folders.length > 0) {
      Scroll() {
        Row({ space: 8 }) {
          ForEach(this.folders, (name: string) => {
            this.chip((): string => '# ' + name, (): boolean => this.filter.folder === name, (): void => {
              this.setFilter(this.filter.tab, this.filter.folder === name ? '' : name, this.filter.language, this.filter.days, this.filter.duration);
            })
          }, (name: string): string => name)
        }
      }.scrollable(ScrollDirection.Horizontal).scrollBar(BarState.Off).width('100%').align(Alignment.Start)
    }
  }

  @Builder
  private batchBar(): void {
    Flex({ wrap: FlexWrap.Wrap, justifyContent: FlexAlign.SpaceBetween,
      space: { main: LengthMetrics.vp(8), cross: LengthMetrics.vp(6) } }) {
      if (this.filter.tab === '回收站') {
        this.chip((): string => '恢复', (): boolean => true, (): void => { void this.update(this.selected, { trashed: false }); })
      } else {
        this.chip((): string => '分组', (): boolean => false, (): void => { this.popupMode = 'FOLDER'; this.popupSessionId = ':folder'; })
        this.chip((): string => '导出 MD', (): boolean => true, (): void => { void this.exportSelected(); })
      }
      Button(this.filter.tab === '回收站' ? '永久删除' : '移入回收站').fontSize(14).fontColor($r('sys.color.warning'))
        .constraintSize({ minHeight: UiTokens.touch, minWidth: UiTokens.touch })
        .backgroundColor(Color.Transparent).onClick((): void => { this.remove(this.selected); })
    }.enabled(this.selected.length > 0).opacity(this.selected.length ? 1 : 0.5).width('100%')
  }

  private cardKey(m: InterpretationSessionMeta): string {
    return m.id + '_' + m.updatedAtMs + '_' + m.title + '_' + (m.folder ?? '') + '_' + m.favorite + '_' + this.matchFor(m.id);
  }

  @Builder
  private library(): void {
    Column({ space: 10 }) {
      this.buildLibraryHeader()
        if (this.selecting && this.selected.length > this.selectedHere) {
          Text('含其他结果中的 ' + (this.selected.length - this.selectedHere) + ' 条 · 清空选择')
            .fontSize(13).fontColor($r('app.color.accent')).onClick((): void => { this.selected = []; })
        }

      if (this.working) {
        Text('正在处理 ' + (this.selected.length || 1) + ' 条记录…').fontSize(13).fontColor($r('app.color.ink_muted'))
      } else if (this.storeRef.transientNotice) {
        Text(this.storeRef.transientNotice).fontSize(13).fontColor($r('sys.color.font_secondary'))
      }
      if (this.searching) {
        this.buildEmptyList('正在搜索本机记录…', '')
      } else if (!this.visibleItems.length) {
        if (this.searchQuery.trim() || this.filter.folder || this.filter.language || this.filter.days || this.filter.duration) {
          Column({ space: 14 }) {
            Text('没有匹配的对话').fontSize(16).fontColor($r('sys.color.font_primary'))
            this.chip((): string => '清除搜索和筛选', (): boolean => false, (): void => {
              this.search(''); this.setFilter(this.filter.tab, '', '', 0, 0);
            })
          }.layoutWeight(1).width('100%').justifyContent(FlexAlign.Center)
        } else if (this.filter.tab === '收藏') {
          this.buildEmptyList('还没有收藏', '轻点对话右侧的更多按钮，选择「收藏」')
        } else if (this.filter.tab === '回收站') {
          this.buildEmptyList('回收站为空', '移入回收站的对话可以在这里恢复')
        } else {
          this.buildEmptyList('还没有对话', '开始听译后，记录会自动保存到本机')
        }
      } else {
        List({ space: 10, scroller: this.managing ? this.fullList : this.quickList }) {
          ForEach(this.filteredGroups(), (section: SessionGroupSection) => {
            ListItemGroup({ space: 6 }) {
              ListItem() { this.sectionLabel(section.label + '   ' + section.items.length) }
              ForEach(section.items, (session: InterpretationSessionMeta) => {
                ListItem() { this.buildSessionCard(session) }
              }, (m: InterpretationSessionMeta): string => this.cardKey(m))
            }
          }, (sec: SessionGroupSection): string => sec.label + sec.items.map((m: InterpretationSessionMeta): string => this.cardKey(m)).join('|'))
        }.width('100%').layoutWeight(1).scrollBar(BarState.Auto)
          .contentEndOffset(UiTokens.bottom)
          .onAreaChange((_prev: Area, area: Area): void => { this.listHeight = Number(area.height); })
          .onTouch((event: TouchEvent): void => { this.trackRange(event); })
          .onDisAppear((): void => { this.endRange(); })
          .onAppear((): void => {
            if (!this.managing && this.quickOffset > 0) {
              this.quickList.scrollTo({ xOffset: 0, yOffset: this.quickOffset });
              this.quickOffset = 0;
            }
          })
      }
      if (this.selecting) {
        this.batchBar()
      }
    }.height('100%').width('100%').padding({ left: 14, right: 14, top: 12, bottom: this.selecting ? 8 : 0 })
      .enabled(!this.working && !this.controlState.busy)
  }

  build() {
    Stack({ alignContent: Alignment.TopStart }) {
      Column().width('100%').height('100%').backgroundColor('#52000000').opacity(this.effectiveBackdropAlpha())
        .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM]).onClick((): void => { this.requestClose(); })
      if (this.managing) {
        Column() {
          Column() { this.library() }.width('100%').constraintSize({ maxWidth: 760 })
        }.width('100%').height('100%').backgroundColor($r('app.color.settings_bg'))
          .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM])
      } else {
        Column() { this.library() }.width('86%').constraintSize({ maxWidth: 312 }).height('100%')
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
      }
      if (this.reading !== null) {
        SessionReader({
          payload: this.reading, term: this.searchQuery.trim(),
          onBack: (): void => { this.back(); },
          onReturn: (): void => { this.returnToLive(); },
          onMore: (): void => {
            if (this.reading) this.openSessionPopup(this.reading.meta);
          },
          onContinue: (listen: boolean): void => {
            if (!this.reading) return;
            if (this.reading.meta.id === this.storeRef.currentSessionId && this.storeRef.isRunning) this.returnToLive();
            else this.onChangeSession(this.reading.meta.id, listen);
          },
        }).enabled(!this.controlState.busy).onClick((): void => {})
      }
      if (this.popupSessionId) {
        Stack({ alignContent: Alignment.Bottom }) {
          Column().width('100%').height('100%').backgroundColor('#66000000')
            .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM])
            .onClick((): void => { if (!this.working) this.closeSessionPopup(); })
          Scroll() {
            Column() {
              this.panelHeader()
              if (this.popupMode === 'FILTER') {
                this.filters()
              } else if (this.popupMode === 'FOLDER') {
                this.folderPicker()
              } else {
                ForEach(this.storeRef.sessions.filter((m: InterpretationSessionMeta): boolean => m.id === this.popupSessionId),
                  (m: InterpretationSessionMeta) => { this.buildSessionActionPopup(m) }, (m: InterpretationSessionMeta): string => m.id)
              }
            }.width('100%').padding({ left: 16, right: 16, top: 12, bottom: 24 }).enabled(!this.working)
          }.width('100%').constraintSize({ maxWidth: UiTokens.pageWidth, maxHeight: '88%' })
            .borderRadius({ topLeft: 24, topRight: 24 }).backgroundColor($r('app.color.surface_card'))
            .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.BOTTOM])
        }.width('100%').height('100%').onClick((): void => {})
      }
    }.width('100%').height('100%').onAppear((): void => { if (!this.externalDragging) this.animateOpen(); })
  }
}
