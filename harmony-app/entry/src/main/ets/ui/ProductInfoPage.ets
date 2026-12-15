import { pasteboard } from '@kit.BasicServicesKit';
import { UiTokens } from './theme/UiTokens';
import { SettingsRow } from './components/SettingsRow';
import { util } from '@kit.ArkTS';
import { byteLabel, noticeSections, readiness } from '../model/ProductStatus';
import { StorageUsage, storageUsage } from '../system/StorageUsage';
import { InterpretationSessionMeta } from '../model/InterpreterModels';
import { interpreterStore } from '../viewmodel/InterpreterState';
import { VoiceprintEnrollSheet } from './VoiceprintEnrollSheet';
import { showInterpreterToast } from './UiFeedback';

export function infoTitle(section: string): string {
  if (section === 'storage') return '存储与隐私';
  if (section === 'guide') return '使用指南';
  if (section === 'about') return '关于耳边译';
  if (section === 'licenses') return '第三方开源声明';
  return '听译环境检查';
}

@ComponentV2
export struct ProductInfoPage {
  @Require @Param section: string;
  @Require @Param openInfo: (route: string) => void;
  @Require @Param onLibrary: (trash: boolean) => void;
  @Param storageRevision: number = 0;
  @Monitor('storageRevision')
  refreshStorage(): void { if (this.section === 'storage') void this.scan(); }
  @Local usage: StorageUsage = new StorageUsage();
  @Local scanning: boolean = false;
  @Local checking: boolean = false;
  @Local denied: boolean = false;
  @Local showVoice: boolean = false;
  @Local notices: string[] = [];
  @Computed
  get readyForSpeech(): boolean {
    return this.storeRef.interpretationModelsInstalled && this.storeRef.hasMicPermission && !this.storeRef.captureStopPending;
  }
  private readonly storeRef = interpreterStore;

  aboutToAppear(): void {
    if (this.section === 'check') void this.check(false);
    if (this.section === 'storage') void this.scan();
    if (this.section === 'licenses') void this.loadNotices();
  }

  @Computed
  get trash(): InterpretationSessionMeta[] {
    return this.storeRef.sessions.filter((m: InterpretationSessionMeta): boolean => m.trashed === true);
  }

  private async scan(): Promise<void> {
    const context = this.getUIContext().getHostContext();
    if (!context || this.scanning) return;
    this.scanning = true;
    try {
      const ids = new Set<string>(this.trash.map((m: InterpretationSessionMeta): string => m.id));
      this.usage = await storageUsage(context.filesDir, ids);
    } finally { this.scanning = false; }
  }

  private async loadNotices(): Promise<void> {
    try {
      const context = this.getUIContext().getHostContext();
      if (!context) throw new Error('No resource context');
      const bytes = await context.resourceManager.getRawFileContent('offline_interpreter_notices.txt');
      const text = util.TextDecoder.create('utf-8').decodeToString(bytes);
      if (!text.length) throw new Error('Empty notices');
      this.notices = noticeSections(text);
    } catch (_err) { this.notices = ['暂时无法读取声明，请重新打开页面。']; }
  }

  private async check(feedback: boolean): Promise<void> {
    if (this.checking) return;
    this.checking = true;
    try {
      await this.storeRef.checkMicPermission();
      this.storeRef.refreshRouteInfo();
      if (!this.storeRef.isDownloadingAny) this.storeRef.modelManager.refreshStates();
      if (feedback) showInterpreterToast(this.getUIContext(), '已更新检查结果');
    } catch (_err) {
      showInterpreterToast(this.getUIContext(), '检查未完成，请重试');
    } finally { this.checking = false; }
  }

  @Builder
  private sectionText(title: string, body: string): void {
    Column({ space: 7 }) {
      Text(title).fontSize(UiTokens.body).fontWeight(FontWeight.Medium)
        .fontColor($r('sys.color.font_primary'))
      Text(body).fontSize(UiTokens.caption)
        .fontColor($r('sys.color.font_secondary')).copyOption(CopyOptions.LocalDevice)
    }.alignItems(HorizontalAlign.Start).padding(16).width('100%').backgroundColor($r('app.color.surface_card')).borderRadius(18)
  }

  @Builder
  private checks(): void {
    Column({ space: 8 }) {
      SymbolGlyph(this.readyForSpeech ? $r('sys.symbol.checkmark_circle_fill') : $r('sys.symbol.mic_fill'))
        .fontSize(28).fontColor([this.readyForSpeech ? $r('app.color.success') : $r('app.color.accent')])
      Text(readiness(this.storeRef.interpretationModelsInstalled, this.storeRef.hasMicPermission, this.storeRef.captureStopPending))
        .fontSize(21).fontWeight(FontWeight.Medium).fontColor($r('sys.color.font_primary'))
      Text('仅检查权限和资源状态，不会开始录音').fontSize(13).fontColor($r('app.color.ink_muted'))
    }.padding(20).width('100%').borderRadius(UiTokens.radius).backgroundColor(this.readyForSpeech ? $r('app.color.success_soft') : $r('app.color.playing_highlight_bg'))
    Column() {
      if (this.storeRef.hasMicPermission) {
        SettingsRow({ label: '麦克风权限', detail: '已允许' })
      } else {
        SettingsRow({ label: '麦克风权限', detail: '去授权', open: async (): Promise<void> => {
          this.denied = !(await this.storeRef.requestMicPermission());
        } })
      }
      SettingsRow({ label: '离线听写与翻译', detail: this.storeRef.interpretationModelsInstalled ? '已安装' : '去准备',
        open: (): void => this.openInfo('models') })
      SettingsRow({ label: '当前目标语言', detail: this.storeRef.targetLang.displayName })
      SettingsRow({ label: '听译引擎', detail: this.storeRef.enginesReady ? '已加载' :
        (this.storeRef.loadingEngines ? '加载中' : (this.storeRef.enginesSleepingForIdle ? '休眠中' : '未加载')) })
    }.width('100%').backgroundColor($r('app.color.surface_card')).borderRadius(UiTokens.radius).clip(true)
    if (this.denied && !this.storeRef.hasMicPermission) {
      this.sectionText('麦克风未授权', '请在系统设置的应用权限中找到耳边译，允许使用麦克风，再返回检查。')
    }
    Column() {
      SettingsRow({ label: '我的声纹', detail: this.storeRef.voiceprintDeletePending ? '待删除' : this.storeRef.hasVoiceprint ? '已录入' : '未录入 · 可选',
        open: (): void => { this.showVoice = true; } })
      SettingsRow({ label: '多人区分', detail: this.storeRef.multiSpeakerEnabled ? '已开启' : '已关闭' })
      SettingsRow({ label: '译文播报', detail: !this.storeRef.targetLang.supportsTts ? '当前语言仅字幕' :
        (!this.storeRef.modelVersionTick || !this.storeRef.modelManager.isKindReady('QWEN3_TTS_0_6B') ? '未安装语音包' :
          (this.storeRef.isMuted ? '已关闭自动播报' : '已开启自动播报')) })
    }.width('100%').backgroundColor($r('app.color.surface_card')).borderRadius(UiTokens.radius).clip(true)
    Button(this.checking ? '检查中…' : '重新检查').constraintSize({ minHeight: 48 }).width('100%').backgroundColor($r('app.color.action_fill'))
      .fontColor($r('app.color.canvas_bg')).enabled(!this.checking)
      .onClick((): void => { void this.check(true); })
  }

  @Builder
  private storagePanel(): void {
    Column({ space: 6 }) {
      Text('本机资源与记录').fontSize(UiTokens.caption).fontColor($r('app.color.ink_muted'))
      Text(this.scanning ? '统计中…' : byteLabel(this.usage.total))
        .fontSize(30).fontWeight(FontWeight.Bold).fontColor($r('app.color.action_fill'))
      Button('重新统计').constraintSize({ minHeight: UiTokens.touch }).backgroundColor($r('app.color.playing_highlight_bg')).fontColor($r('app.color.accent'))
        .fontSize(13).onClick((): void => { void this.scan(); })
    }.width('100%').padding(18).backgroundColor($r('app.color.surface_card')).borderRadius(UiTokens.radius).clip(true)
    Column() {
      SettingsRow({ label: '离线资源与缓存', detail: this.scanning ? '…' : byteLabel(this.usage.models), open: (): void => this.openInfo('models') })
      SettingsRow({ label: '对话记录 · ' + (this.storeRef.sessions.length - this.trash.length), detail: this.scanning ? '…' : byteLabel(this.usage.history), open: (): void => this.onLibrary(false) })
      SettingsRow({ label: '回收站 · ' + this.trash.length, detail: this.scanning ? '…' : byteLabel(this.usage.trash), open: (): void => this.onLibrary(true) })
      SettingsRow({ label: '我的声纹', detail: this.scanning ? '…' : byteLabel(this.usage.voice), open: (): void => { this.showVoice = true; } })
    }.width('100%').backgroundColor($r('app.color.surface_card')).borderRadius(UiTokens.radius).clip(true)
    this.sectionText('语音与网络', '听写、翻译和播报在本机完成。下载离线资源需要联网。仅在你主动录入时保存本人的声纹特征，可在「我的声纹」中删除。')
    this.sectionText('记录与删除', '对话保存在应用内。移入回收站后仍占用空间，永久删除后无法恢复。已导出的文件和剪贴板内容需单独管理。本应用已关闭系统备份与恢复，换机前请自行保存需要的对话。旧备份需在系统中单独管理。')
  }

  @Builder
  private guide(): void {
    this.sectionText('第一次听译', '在首页顶部选择对方说的语言和译文语言。轻点麦克风，按提示授权并准备资源。想先看效果，可在「设置」中选择「体验示例对话」。')
    SettingsRow({ label: '检查我的设备', open: (): void => this.openInfo('check') })
      .backgroundColor($r('app.color.surface_card')).borderRadius(16)
    this.sectionText('怎样提高听写准确率？', '靠近发言人，在语言选择中指定对方的语言。人名和专业词可在设置的「专有名词」中添加，多个词用逗号分开。')
    this.sectionText('为什么只看到字幕？', '只有中文和英语译文支持朗读。请检查播报包、自动播报开关和耳机连接。需要确保私密时请关闭自动播报。')
    this.sectionText('如何区分发言人？', '在「声纹与多人区分」中开启多人区分。轻点字幕上的说话人即可改名或合并。想过滤本人发言，请先在安静环境录入声纹。')
    this.sectionText('如何整理对话？', '从首页左上角打开记录，进入「管理」。长按一条记录上下拖动可连续选择，拖到边缘可滚动。删除后可在回收站恢复。')
  }

  private copyProjectUrl(): void {
    try {
      pasteboard.getSystemPasteboard().setDataSync(pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN,
        'https://github.com/chosenecho/offline-interpreter'));
      showInterpreterToast(this.getUIContext(), '已复制项目地址');
    } catch (_err) {
      showInterpreterToast(this.getUIContext(), '复制失败，请长按地址复制');
    }
  }

  @Builder
  private about(): void {
    Column({ space: 10 }) {
      Image($r('app.media.layered_image')).width(76).height(76).borderRadius(20).clip(true)
      Text('耳边译').fontSize(26).fontWeight(FontWeight.Medium).fontColor($r('app.color.action_fill'))
      Text('0.9.0 · 开发预览').fontSize(UiTokens.caption).fontColor($r('app.color.ink_muted'))
    }.width('100%').padding(24)
    Column() {
      SettingsRow({ label: '使用指南', open: (): void => this.openInfo('guide') })
      SettingsRow({ label: '存储与隐私', open: (): void => this.openInfo('storage') })
      SettingsRow({ label: '第三方开源声明', open: (): void => this.openInfo('licenses') })
    }.width('100%').backgroundColor($r('app.color.surface_card')).borderRadius(UiTokens.radius).clip(true)
    this.sectionText('开源项目与反馈', 'github.com/chosenecho/offline-interpreter\n可在 Issues 中反馈问题。请勿附上录音、字幕、声纹或其他私人信息。')
    Button('复制项目地址').constraintSize({ minHeight: UiTokens.touch }).fontColor($r('app.color.accent'))
      .backgroundColor($r('app.color.playing_highlight_bg')).onClick((): void => { this.copyProjectUrl(); })
  }

  @Builder
  private licenses(): void {
    List() {
      if (this.notices.length === 0) {
        ListItem() { Text('读取中…').fontColor($r('app.color.ink_muted')) }
      }
      ForEach(this.notices, (part: string) => {
        ListItem() {
          Text(part).fontSize(UiTokens.caption).width('100%').fontColor($r('sys.color.font_primary'))
            .copyOption(CopyOptions.LocalDevice)
        }
      }, (_part: string, index: number): string => 'notice_' + index)
    }.width('100%').constraintSize({ maxWidth: UiTokens.pageWidth }).layoutWeight(1)
      .padding({ left: UiTokens.gutter, right: UiTokens.gutter })
      .contentStartOffset(UiTokens.gutter).contentEndOffset(UiTokens.bottom)
  }

  @Builder private voiceSheet(): void { VoiceprintEnrollSheet() }

  build() {
    Column() {
      if (this.section === 'licenses') {
        this.licenses()
      } else {
        Scroll() {
          Column({ space: 14 }) {
            if (this.section === 'check') { this.checks() }
            else if (this.section === 'storage') { this.storagePanel() }
            else if (this.section === 'guide') { this.guide() }
            else { this.about() }
          }.width('100%').constraintSize({ maxWidth: UiTokens.pageWidth })
            .padding({ left: UiTokens.gutter, right: UiTokens.gutter, top: UiTokens.gutter, bottom: UiTokens.bottom })
        }.width('100%').layoutWeight(1).align(Alignment.Top)
      }
    }.width('100%').height('100%').backgroundColor($r('app.color.settings_bg'))
      .bindSheet(this.showVoice, this.voiceSheet(), {
        detents: [SheetSize.FIT_CONTENT, SheetSize.LARGE], dragBar: true, title: { title: '我的声音与多人区分' },
        backgroundColor: $r('app.color.surface_card'), onDisappear: (): void => { this.showVoice = false; if (this.section === 'storage') void this.scan(); },
      })
  }
}
