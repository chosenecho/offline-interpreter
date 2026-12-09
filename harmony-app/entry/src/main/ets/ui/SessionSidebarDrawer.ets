import {
  findLanguageOption,
  InterpretationSessionMeta,
  SessionExportFormat,
  SessionGroupSection,
} from '../model/InterpreterModels';
import { formatSessionDuration, groupSessionsByDate } from '../system/SessionStorage';
import { interpreterStore } from '../viewmodel/InterpreterState';

type SessionPopupMode = 'ACTIONS' | 'COPY' | 'EXPORT' | 'RENAME';

/**
 * 左侧滑出多会话管理侧边栏（SessionSidebarDrawer）：
 * - 丝滑滑入/滑出动效 + 抽屉左滑关闭手势；
 * - 顶部新建对话 + 全文关键词搜索（标题/预览/正文）；
 * - 按「今天 / 昨天 / 近 7 天 / 更早」分组展示，含时长、条数、语言与当前状态标签；
 * - 卡片点击「⋯」或长按弹出独立的紧凑悬浮选项单（重命名 / 复制 / 导出 / 直接删除）；
 * - 正在听译时新建或切换会话前弹出安全确认，防止误打断当前同传。
 */
@ComponentV2
export struct SessionSidebarDrawer {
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
      const clamped: number = Math.max(0, Math.min(1, this.externalDragProgress));
      this.drawerTranslateX = -312 * (1 - clamped);
      this.backdropAlpha = clamped;
      this.animateOpen();
    }
  }

  private effectiveTranslateX(): number {
    if (this.externalDragging) {
      const clamped: number = Math.max(0, Math.min(1, this.externalDragProgress));
      return -312 * (1 - clamped);
    }
    return this.drawerTranslateX;
  }

  private effectiveBackdropAlpha(): number {
    if (this.externalDragging) {
      return Math.max(0, Math.min(1, this.externalDragProgress));
    }
    return this.backdropAlpha;
  }

  private animateOpen(): void {
    this.getUIContext().animateTo(
      { duration: 220, curve: Curve.FastOutSlowIn },
      (): void => {
        this.drawerTranslateX = 0;
        this.backdropAlpha = 1;
      }
    );
  }

  private requestClose(): void {
    if (this.isClosing) {
      return;
    }
    this.isClosing = true;
    this.closeSessionPopup();
    this.getUIContext().animateTo(
      {
        duration: 190,
        curve: Curve.EaseIn,
        onFinish: (): void => {
          this.onClose();
        },
      },
      (): void => {
        this.drawerTranslateX = -320;
        this.backdropAlpha = 0;
      }
    );
  }

  private filteredGroups(): SessionGroupSection[] {
    const matched: InterpretationSessionMeta[] = this.storeRef.searchSessions(this.searchQuery);
    return groupSessionsByDate(matched);
  }

  private formatRelativeTime(tsMs: number): string {
    const now: number = Date.now();
    const diffSec: number = Math.max(0, Math.floor((now - tsMs) / 1000));
    if (diffSec < 60) {
      return '刚刚';
    }
    const d: Date = new Date(tsMs);
    const today: Date = new Date(now);
    const hh: string = d.getHours() < 10 ? `0${d.getHours()}` : `${d.getHours()}`;
    const mm: string = d.getMinutes() < 10 ? `0${d.getMinutes()}` : `${d.getMinutes()}`;
    if (
      d.getFullYear() === today.getFullYear() &&
      d.getMonth() === today.getMonth() &&
      d.getDate() === today.getDate()
    ) {
      return `${hh}:${mm}`;
    }
    return `${d.getMonth() + 1}月${d.getDate()}日 ${hh}:${mm}`;
  }

  private formatMetaSubtitle(session: InterpretationSessionMeta): string {
    const parts: string[] = [
      this.formatRelativeTime(session.updatedAtMs),
      `${session.itemCount} 条`,
    ];
    const dur: string = formatSessionDuration(session.durationSec);
    if (dur.length > 0) {
      parts.push(dur);
    }
    return parts.join(' · ');
  }

  private confirmIfRecording(actionLabel: string, onProceed: () => void): void {
    if (!this.storeRef.isRunning) {
      onProceed();
      return;
    }
    this.getUIContext().showAlertDialog({
      title: '结束当前听译？',
      message: '当前正在听译，操作后将自动保存并结束本次听译。',
      autoCancel: true,
      alignment: DialogAlignment.Center,
      primaryButton: {
        value: '取消',
        action: (): void => {},
      },
      secondaryButton: {
        value: actionLabel,
        fontColor: $r('app.color.fluid_blue'),
        action: (): void => {
          onProceed();
        },
      },
    });
  }

  private handleNewSession(): void {
    this.closeSessionPopup();
    this.confirmIfRecording('保存并新建', (): void => {
      this.storeRef.triggerHaptic(12);
      this.storeRef.createNewSession().then((ok: boolean): void => {
        if (ok) {
          this.requestClose();
        }
      });
    });
  }

  private handleSelectSession(session: InterpretationSessionMeta): void {
    if (this.popupSessionId.length > 0) {
      this.closeSessionPopup();
      return;
    }
    if (session.id === this.storeRef.currentSessionId) {
      this.requestClose();
      return;
    }
    this.confirmIfRecording('保存并切换', (): void => {
      this.storeRef.triggerHaptic(10);
      this.storeRef.switchSession(session.id).then((ok: boolean): void => {
        if (ok) {
          this.requestClose();
        }
      });
    });
  }

  private openSessionPopup(session: InterpretationSessionMeta): void {
    this.storeRef.triggerHaptic(12);
    this.popupMode = 'ACTIONS';
    this.renameDraft = '';
    this.popupSessionId = session.id;
  }

  private toggleSessionPopup(session: InterpretationSessionMeta): void {
    if (this.popupSessionId === session.id) {
      this.closeSessionPopup();
    } else {
      this.openSessionPopup(session);
    }
  }

  private closeSessionPopup(): void {
    this.popupSessionId = '';
    this.popupMode = 'ACTIONS';
    this.renameDraft = '';
  }

  private enterPopupRename(session: InterpretationSessionMeta): void {
    this.renameDraft = session.title;
    this.popupMode = 'RENAME';
  }

  private confirmPopupRename(session: InterpretationSessionMeta): void {
    const clean: string = this.renameDraft.trim();
    if (clean.length === 0) {
      return;
    }
    if (!this.storeRef.renameSession(session.id, clean)) {
      return;
    }
    this.storeRef.triggerHaptic(12);
    this.storeRef.showTransientNotice('已重命名对话', 'ok', 1400);
    this.closeSessionPopup();
  }

  private handleExecuteCopy(session: InterpretationSessionMeta, format: SessionExportFormat): void {
    this.closeSessionPopup();
    void this.storeRef.copySessionToClipboard(session.id, format);
  }

  private handleExecuteExportFile(
    session: InterpretationSessionMeta,
    format: SessionExportFormat,
    ext: 'txt' | 'md'
  ): void {
    this.closeSessionPopup();
    void this.storeRef.exportSessionToFile(session.id, format, ext);
  }

  private handleDirectDelete(session: InterpretationSessionMeta): void {
    this.closeSessionPopup();
    this.storeRef.triggerHaptic(14);
    void this.storeRef.deleteSession(session.id);
  }

  @Builder
  private buildPopupOptionRow(
    icon: Resource,
    label: string,
    danger: boolean,
    hasSubmenu: boolean,
    onTap: () => void
  ): void {
    Row({ space: 10 }) {
      SymbolGlyph(icon)
        .fontSize(16)
        .fontColor([danger ? $r('sys.color.warning') : $r('sys.color.icon_primary')])

      Text(label)
        .fontSize(14)
        .fontWeight(FontWeight.Medium)
        .fontColor(danger ? $r('sys.color.warning') : $r('sys.color.font_primary'))
        .layoutWeight(1)

      if (hasSubmenu) {
        Text('›')
          .fontSize(16)
          .fontColor($r('sys.color.font_tertiary'))
      }
    }
    .width('100%')
    .height(40)
    .padding({ left: 10, right: 10 })
    .borderRadius(10)
    .alignItems(VerticalAlign.Center)
    .onClick(() => {
      onTap();
    })
  }

  @Builder
  private buildPopupSubHeader(title: string): void {
    Row({ space: 4 }) {
      Button() {
        SymbolGlyph($r('sys.symbol.chevron_left'))
          .fontSize(14)
          .fontColor([$r('sys.color.icon_secondary')])
      }
      .width(26)
      .height(26)
      .type(ButtonType.Circle)
      .backgroundColor(Color.Transparent)
      .onClick(() => {
        this.popupMode = 'ACTIONS';
      })

      Text(title)
        .fontSize(13)
        .fontWeight(FontWeight.Medium)
        .fontColor($r('sys.color.font_secondary'))
        .layoutWeight(1)
    }
    .width('100%')
    .height(34)
    .padding({ left: 2, right: 8 })
    .alignItems(VerticalAlign.Center)
  }

  @Builder
  private buildPopupSubOptionRow(label: string, hint: string, onTap: () => void): void {
    Row({ space: 8 }) {
      Text(label)
        .fontSize(14)
        .fontWeight(FontWeight.Medium)
        .fontColor($r('sys.color.font_primary'))
        .layoutWeight(1)

      if (hint.length > 0) {
        Text(hint)
          .fontSize(11)
          .fontColor($r('sys.color.font_tertiary'))
      }
    }
    .width('100%')
    .height(42)
    .padding({ left: 10, right: 10 })
    .borderRadius(10)
    .alignItems(VerticalAlign.Center)
    .onClick(() => {
      onTap();
    })
  }

  @Builder
  private buildSessionActionPopup(session: InterpretationSessionMeta): void {
    Column({ space: 2 }) {
      if (this.popupMode === 'ACTIONS') {
        this.buildPopupOptionRow(
          $r('sys.symbol.square_and_pencil'),
          '重命名',
          false,
          false,
          (): void => {
            this.enterPopupRename(session);
          }
        )

        this.buildPopupOptionRow(
          $r('sys.symbol.doc_text'),
          '复制',
          false,
          true,
          (): void => {
            this.popupMode = 'COPY';
          }
        )

        this.buildPopupOptionRow(
          $r('sys.symbol.share'),
          '导出',
          false,
          true,
          (): void => {
            this.popupMode = 'EXPORT';
          }
        )

        Divider()
          .color($r('app.color.hairline_divider'))
          .strokeWidth(0.5)
          .margin({ left: 8, right: 8, top: 2, bottom: 2 })

        this.buildPopupOptionRow(
          $r('sys.symbol.trash'),
          '删除',
          true,
          false,
          (): void => {
            this.handleDirectDelete(session);
          }
        )
      } else if (this.popupMode === 'COPY') {
        this.buildPopupSubHeader('复制到剪贴板')

        Divider()
          .color($r('app.color.hairline_divider'))
          .strokeWidth(0.5)
          .margin({ left: 8, right: 8, top: 1, bottom: 2 })

        this.buildPopupSubOptionRow('仅译文', '纯文本', (): void => {
          this.handleExecuteCopy(session, 'TRANSLATION_ONLY');
        })

        this.buildPopupSubOptionRow('双语对照', '原文+译文', (): void => {
          this.handleExecuteCopy(session, 'BILINGUAL');
        })

        this.buildPopupSubOptionRow('Markdown', '完整纪要', (): void => {
          this.handleExecuteCopy(session, 'MARKDOWN_FULL');
        })
      } else if (this.popupMode === 'EXPORT') {
        this.buildPopupSubHeader('导出为文件')

        Divider()
          .color($r('app.color.hairline_divider'))
          .strokeWidth(0.5)
          .margin({ left: 8, right: 8, top: 1, bottom: 2 })

        this.buildPopupSubOptionRow('Markdown', '.md', (): void => {
          this.handleExecuteExportFile(session, 'MARKDOWN_FULL', 'md');
        })

        this.buildPopupSubOptionRow('双语文本', '.txt', (): void => {
          this.handleExecuteExportFile(session, 'BILINGUAL', 'txt');
        })

        this.buildPopupSubOptionRow('仅译文', '.txt', (): void => {
          this.handleExecuteExportFile(session, 'TRANSLATION_ONLY', 'txt');
        })
      } else {
        this.buildPopupSubHeader('重命名对话')

        Divider()
          .color($r('app.color.hairline_divider'))
          .strokeWidth(0.5)
          .margin({ left: 8, right: 8, top: 1, bottom: 2 })

        Column({ space: 12 }) {
          TextInput({ text: this.renameDraft, placeholder: '输入新标题' })
            .width('100%')
            .height(42)
            .padding({ left: 10, right: 10 })
            .borderRadius(10)
            .backgroundColor($r('app.color.surface_elevated'))
            .border({ width: 0.6, color: $r('app.color.hairline_divider') })
            .fontSize(14)
            .fontColor($r('sys.color.font_primary'))
            .placeholderColor($r('sys.color.font_tertiary'))
            .maxLength(40)
            .enterKeyType(EnterKeyType.Done)
            .onChange((val: string): void => {
              this.renameDraft = val;
            })
            .onSubmit((): void => {
              this.confirmPopupRename(session);
            })

          Row({ space: 8 }) {
            Button('取消')
              .layoutWeight(1)
              .height(36)
              .fontSize(13)
              .fontColor($r('sys.color.font_secondary'))
              .backgroundColor($r('app.color.surface_elevated'))
              .borderRadius(9)
              .onClick(() => {
                this.closeSessionPopup();
              })

            Button('保存')
              .layoutWeight(1)
              .height(36)
              .fontSize(13)
              .fontWeight(FontWeight.Medium)
              .fontColor(Color.White)
              .backgroundColor($r('app.color.fluid_blue'))
              .borderRadius(9)
              .enabled(this.renameDraft.trim().length > 0)
              .opacity(this.renameDraft.trim().length > 0 ? 1 : 0.45)
              .onClick(() => {
                this.confirmPopupRename(session);
              })
          }
          .width('100%')
        }
        .width('100%')
        .layoutWeight(1)
        .justifyContent(FlexAlign.SpaceBetween)
        .padding({ left: 6, right: 6, top: 10, bottom: 6 })
      }
    }
    .width(196)
    .height(186)
    .padding({ left: 6, right: 6, top: 6, bottom: 6 })
  }

  @Builder
  private buildSessionCard(session: InterpretationSessionMeta): void {
    Row({ space: 8 }) {
      Column({ space: 4 }) {
        Row({ space: 6 }) {
          Text(findLanguageOption(session.targetLangCode).flag)
            .fontSize(14)
          Text(session.title)
            .fontSize(14)
            .fontWeight(
              session.id === this.storeRef.currentSessionId
                ? FontWeight.Bold
                : FontWeight.Medium
            )
            .fontColor(
              session.id === this.storeRef.currentSessionId
                ? $r('app.color.fluid_blue')
                : $r('sys.color.font_primary')
            )
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .layoutWeight(1)

          if (session.id === this.storeRef.currentSessionId) {
            Row({ space: 4 }) {
              if (this.storeRef.isRunning && !this.storeRef.isPaused) {
                Column()
                  .width(6)
                  .height(6)
                  .borderRadius(3)
                  .backgroundColor($r('app.color.fluid_cyan'))
              }
              Text(
                this.storeRef.isRunning
                  ? (this.storeRef.isPaused ? '已暂停' : '听译中')
                  : '当前'
              )
                .fontSize(10)
                .fontWeight(FontWeight.Medium)
                .fontColor($r('app.color.fluid_blue'))
            }
            .padding({ left: 6, right: 6, top: 2, bottom: 2 })
            .borderRadius(8)
            .backgroundColor($r('app.color.playing_highlight_bg'))
            .alignItems(VerticalAlign.Center)
          }
        }
        .width('100%')
        .alignItems(VerticalAlign.Center)

        Text(this.formatMetaSubtitle(session))
          .fontSize(11)
          .fontColor($r('sys.color.font_tertiary'))
          .width('100%')

        if (session.previewText.length > 0) {
          Text(session.previewText)
            .fontSize(12)
            .fontColor($r('sys.color.font_secondary'))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .width('100%')
        }
      }
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Start)

      // 更多按钮「⋯」：锚定弹出独立紧凑选项单
      Button() {
        SymbolGlyph($r('sys.symbol.dot_grid_1x2'))
          .fontSize(16)
          .fontColor([
            this.popupSessionId === session.id
              ? $r('app.color.fluid_blue')
              : $r('sys.color.icon_secondary'),
          ])
      }
      .width(30)
      .height(30)
      .type(ButtonType.Circle)
      .backgroundColor(
        this.popupSessionId === session.id
          ? $r('app.color.playing_highlight_bg')
          : Color.Transparent
      )
      .hitTestBehavior(HitTestMode.Block)
      .onClick(() => {
        this.toggleSessionPopup(session);
      })
      .bindPopup(this.popupSessionId === session.id, {
        builder: (): void => {
          this.buildSessionActionPopup(session);
        },
        placement: Placement.BottomRight,
        enableArrow: false,
        targetSpace: 6,
        radius: 16,
        popupColor: $r('app.color.surface_card'),
        backgroundBlurStyle: BlurStyle.COMPONENT_ULTRA_THICK,
        shadow: ShadowStyle.OUTER_DEFAULT_MD,
        autoCancel: true,
        focusable: true,
        mask: { color: '#14000000' },
        onStateChange: (event): void => {
          if (!event.isVisible && this.popupSessionId === session.id) {
            this.closeSessionPopup();
          }
        },
      })
    }
    .width('100%')
    .padding({ left: 12, right: 8, top: 11, bottom: 11 })
    .borderRadius(14)
    .backgroundColor(
      session.id === this.storeRef.currentSessionId
        ? $r('app.color.playing_highlight_bg')
        : $r('app.color.surface_elevated')
    )
    .border({
      width: session.id === this.storeRef.currentSessionId || this.popupSessionId === session.id
        ? 1.0
        : 0.5,
      color: session.id === this.storeRef.currentSessionId || this.popupSessionId === session.id
        ? $r('app.color.fluid_blue')
        : $r('app.color.hairline_divider'),
    })
    .alignItems(VerticalAlign.Center)
    .onClick(() => {
      this.handleSelectSession(session);
    })
    .gesture(
      LongPressGesture({ duration: 420 })
        .onAction((_event: GestureEvent): void => {
          this.openSessionPopup(session);
        })
    )
  }

  build() {
    Stack({ alignContent: Alignment.TopStart }) {
      // 半透明背景遮罩：轻点关闭侧边栏
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor('#52000000')
        .opacity(this.effectiveBackdropAlpha())
        .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM])
        .onClick(() => {
          this.requestClose();
        })

      // 左侧抽屉主体（带滑入/滑出位移与左滑关闭手势）
      Column({ space: 12 }) {
        // 顶栏：标题 + 关闭钮
        Row() {
          Text('对话记录')
            .fontSize(20)
            .fontWeight(FontWeight.Bold)
            .fontColor($r('sys.color.font_primary'))
          Blank()
          Button() {
            SymbolGlyph($r('sys.symbol.xmark'))
              .fontSize(18)
              .fontColor([$r('sys.color.icon_secondary')])
          }
          .width(36)
          .height(36)
          .type(ButtonType.Circle)
          .backgroundColor($r('app.color.surface_elevated'))
          .onClick(() => {
            this.requestClose();
          })
        }
        .width('100%')
        .alignItems(VerticalAlign.Center)

        if (this.storeRef.transientNotice.length > 0) {
          Text(this.storeRef.transientNotice)
            .fontSize(12)
            .fontColor(this.storeRef.transientNoticeKind === 'warn' ? $r('sys.color.warning') : $r('sys.color.font_secondary'))
            .maxLines(2)
        }

        // 新建对话主按钮
        Button() {
          Row({ space: 8 }) {
            SymbolGlyph($r('sys.symbol.plus'))
              .fontSize(17)
              .fontColor([Color.White])
            Text('新建对话')
              .fontSize(15)
              .fontWeight(FontWeight.Medium)
              .fontColor(Color.White)
          }
        }
        .width('100%')
        .height(42)
        .type(ButtonType.Capsule)
        .backgroundColor($r('app.color.fluid_blue'))
        .onClick(() => {
          this.handleNewSession();
        })

        // 搜索框：关键词全文检索历史对话
        if (this.storeRef.sessions.length > 0) {
          Row({ space: 8 }) {
            SymbolGlyph($r('sys.symbol.magnifyingglass'))
              .fontSize(15)
              .fontColor([$r('sys.color.icon_tertiary')])

            TextInput({ text: this.searchQuery, placeholder: '搜索标题或对话内容' })
              .layoutWeight(1)
              .height(36)
              .padding({ left: 0, right: 0 })
              .backgroundColor(Color.Transparent)
              .fontSize(13)
              .fontColor($r('sys.color.font_primary'))
              .placeholderColor($r('sys.color.font_tertiary'))
              .onChange((val: string): void => {
                this.searchQuery = val;
              })

            if (this.searchQuery.length > 0) {
              Button() {
                SymbolGlyph($r('sys.symbol.xmark_circle_fill'))
                  .fontSize(15)
                  .fontColor([$r('sys.color.icon_tertiary')])
              }
              .width(24)
              .height(24)
              .type(ButtonType.Circle)
              .backgroundColor(Color.Transparent)
              .onClick(() => {
                this.searchQuery = '';
              })
            }
          }
          .width('100%')
          .height(38)
          .padding({ left: 12, right: 10 })
          .borderRadius(19)
          .backgroundColor($r('app.color.surface_elevated'))
          .border({ width: 0.5, color: $r('app.color.hairline_divider') })
          .alignItems(VerticalAlign.Center)
        }

        // 按日期分组的历史会话列表
        if (this.storeRef.sessions.length === 0) {
          Column({ space: 8 }) {
            Text('暂无历史对话')
              .fontSize(14)
              .fontWeight(FontWeight.Medium)
              .fontColor($r('sys.color.font_secondary'))
            Text('开始听译后，对话会自动保存在这里')
              .fontSize(12)
              .fontColor($r('sys.color.font_tertiary'))
              .textAlign(TextAlign.Center)
          }
          .width('100%')
          .layoutWeight(1)
          .justifyContent(FlexAlign.Center)
          .alignItems(HorizontalAlign.Center)
        } else if (this.filteredGroups().length === 0) {
          Column({ space: 8 }) {
            Text('未找到匹配对话')
              .fontSize(14)
              .fontWeight(FontWeight.Medium)
              .fontColor($r('sys.color.font_secondary'))
            Text('换个关键词试试')
              .fontSize(12)
              .fontColor($r('sys.color.font_tertiary'))
          }
          .width('100%')
          .layoutWeight(1)
          .justifyContent(FlexAlign.Center)
          .alignItems(HorizontalAlign.Center)
        } else {
          List({ space: 12 }) {
            ForEach(
              this.filteredGroups(),
              (section: SessionGroupSection) => {
                ListItemGroup({ space: 8 }) {
                  ListItem() {
                    Text(section.label)
                      .fontSize(11)
                      .fontWeight(FontWeight.Medium)
                      .fontColor($r('sys.color.font_tertiary'))
                      .padding({ left: 4, top: 2 })
                      .width('100%')
                  }

                  ForEach(
                    section.items,
                    (session: InterpretationSessionMeta) => {
                      ListItem() {
                        this.buildSessionCard(session)
                      }
                    },
                    (session: InterpretationSessionMeta): string =>
                      `${session.id}_${session.updatedAtMs}_${session.title}_${session.itemCount}_${session.durationSec}`
                  )
                }
              },
              (section: SessionGroupSection): string => {
                let sig: string = section.label;
                for (let i = 0; i < section.items.length; i++) {
                  const it: InterpretationSessionMeta = section.items[i];
                  sig += `|${it.id}:${it.updatedAtMs}:${it.title}:${it.itemCount}:${it.durationSec}`;
                }
                return sig;
              }
            )
          }
          .width('100%')
          .layoutWeight(1)
          .scrollBar(BarState.Off)
          .edgeEffect(EdgeEffect.Spring)
        }

        // 底部隐私说明
        Text('所有对话仅保存于本机，不上传云端')
          .fontSize(11)
          .fontColor($r('sys.color.font_tertiary'))
          .width('100%')
          .textAlign(TextAlign.Center)
      }
      .width('82%')
      .constraintSize({ maxWidth: 312 })
      .height('100%')
      .padding({ left: 16, right: 16, top: 14, bottom: 24 })
      .backgroundColor($r('app.color.surface_card'))
      .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM])
      .border({ width: { right: 0.6 }, color: { right: $r('app.color.hairline_divider') } })
      .shadow({ radius: 28, color: '#33000000', offsetX: 8 })
      .translate({ x: this.effectiveTranslateX() })
      .onClick(() => {
        // 阻止抽屉内部点击冒泡关闭
      })
      .parallelGesture(
        PanGesture({ direction: PanDirection.Horizontal, distance: 12 })
          .onActionUpdate((event: GestureEvent): void => {
            if (this.isClosing || this.externalDragging || this.popupSessionId.length > 0) {
              return;
            }
            if (event.offsetX < 0) {
              const clamped: number = Math.max(-320, event.offsetX);
              this.drawerTranslateX = clamped;
              this.backdropAlpha = Math.max(0, 1 + clamped / 300);
            }
          })
          .onActionEnd((event: GestureEvent): void => {
            if (this.isClosing || this.externalDragging || this.popupSessionId.length > 0) {
              return;
            }
            if (this.drawerTranslateX < -72 || event.velocityX < -600) {
              this.requestClose();
            } else {
              this.getUIContext().animateTo(
                { duration: 180, curve: Curve.EaseOut },
                (): void => {
                  this.drawerTranslateX = 0;
                  this.backdropAlpha = 1;
                }
              );
            }
          })
      )
    }
    .width('100%')
    .height('100%')
    .onAppear(() => {
      if (!this.externalDragging) {
        this.animateOpen();
      }
    })
  }
}
