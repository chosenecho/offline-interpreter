import { SessionSidebarDrawer } from '../ui/SessionSidebarDrawer';
import { ProductInfoPage, infoTitle } from '../ui/ProductInfoPage';
import { SessionControl } from '../model/SessionControl';
import { PauseConfirmation } from '../model/PauseConfirmation';
import { HdsNavDestination, HdsNavigation } from '@kit.UIDesignKit';
import { interpreterStore } from '../viewmodel/InterpreterState';
import { ConversationPreviewPage } from '../ui/ConversationPreviewPage';
import { InterpreterWorkspace } from '../ui/InterpreterWorkspace';
import { ModelManagerPageView } from '../ui/ModelManagerPageView';
import { AdvancedSettingsPage, HotwordsPage } from '../ui/SettingsDetails';
import { SettingsPageView } from '../ui/SettingsPageView';

const ROUTE_ADVANCED: string = 'advanced';
const ROUTE_HOTWORDS: string = 'hotwords';
const ROUTE_DIAGNOSTICS: string = 'diagnostics';
const ROUTE_PREVIEW: string = 'preview';
const ROUTE_SETTINGS: string = 'settings';
const ROUTE_DOWNLOAD: string = 'download';
const ROUTE_MODELS: string = 'models';

@Entry
@ComponentV2
struct Index {
  @Local libraryVisible: boolean = false;
  @Local storageRevision: number = 0;
  private startInTrash: boolean = false;
  private navStack: NavPathStack = new NavPathStack();

  private controlState: SessionControl = new SessionControl();
  private gate: PauseConfirmation = new PauseConfirmation();

  onPageHide(): void { this.controlState.hideProgress(); this.gate.cancel(); }
  onBackPress(): boolean {
    if (this.controlState.historyBack !== null) { this.controlState.historyBack(); return true; }
    return this.gate.cancel();
  }

  private openRoute(name: string): void {
    this.gate.cancel();
    const allNames: string[] = this.navStack.getAllPathName();
    if (allNames.length === 0 || allNames[allNames.length - 1] !== name) this.navStack.pushPath({ name: name });
  }

  @Builder
  private buildNavDestination(name: string): void {
    if (name === ROUTE_SETTINGS) {
      HdsNavDestination() {
        SettingsPageView({
          openInfo: (route: string): void => { this.openRoute(route); },
          onAdvanced: (): void => { this.openRoute(ROUTE_ADVANCED); },
          onHotwords: (): void => { this.openRoute(ROUTE_HOTWORDS); },
          onPreview: (): void => { this.openRoute(ROUTE_PREVIEW); },
          onOpenModels: (): void => { this.openRoute(ROUTE_MODELS); },
        })
      }.titleBar({ enableComponentSafeArea: true, content: { title: { mainTitle: '设置' } } }).backgroundColor($r('app.color.settings_bg'))
    } else if (name === ROUTE_ADVANCED) {
      HdsNavDestination() {
        AdvancedSettingsPage({ onDiagnostics: (): void => { this.openRoute(ROUTE_DIAGNOSTICS); } })
      }.titleBar({ enableComponentSafeArea: true, content: { title: { mainTitle: '高级设置' } } }).backgroundColor($r('app.color.settings_bg'))
    } else if (name === ROUTE_HOTWORDS) {
      HdsNavDestination() {
        HotwordsPage({ onDone: (): void => { this.navStack.pop(); } })
      }.titleBar({ enableComponentSafeArea: true, content: { title: { mainTitle: '专有名词' } } }).backgroundColor($r('app.color.settings_bg'))
    } else if (name === ROUTE_DIAGNOSTICS) {
      HdsNavDestination() { AdvancedSettingsPage({ diagnostics: true }) }
        .titleBar({ enableComponentSafeArea: true, content: { title: { mainTitle: '运行与诊断' } } }).backgroundColor($r('app.color.settings_bg'))
    } else if (name === ROUTE_PREVIEW) {
      HdsNavDestination() {
        ConversationPreviewPage({
          gate: this.gate, bilingualDefault: interpreterStore.showOriginal,
          onClose: (): void => { this.navStack.pop(); },
          largeSubtitleFont: interpreterStore.largeSubtitleFont,
          showLatencyDebug: interpreterStore.showLatencyDebug,
        })
      }.titleBar({ enableComponentSafeArea: true, content: { title: { mainTitle: '示例对话', subTitle: '本地演示，不录音、不保存' } } })
        .onBackPressed((): boolean => this.gate.cancel())
        .backgroundColor($r('app.color.canvas_bg'))
    } else if (name === ROUTE_MODELS || name === ROUTE_DOWNLOAD) {
      HdsNavDestination() { ModelManagerPageView({ startDownload: name === ROUTE_DOWNLOAD }) }
        .titleBar({ enableComponentSafeArea: true, content: { title: { mainTitle: '离线资源' } } })
        .backgroundColor($r('app.color.settings_bg'))
    } else {
      HdsNavDestination() {
        ProductInfoPage({
          section: name,
          openInfo: (route: string): void => { this.openRoute(route); },
          storageRevision: this.storageRevision,
          onLibrary: (trash: boolean): void => { this.startInTrash = trash; this.libraryVisible = true; },
        })
      }.titleBar({ enableComponentSafeArea: true, content: { title: { mainTitle: infoTitle(name) } } }).backgroundColor($r('app.color.settings_bg'))
        .onBackPressed((): boolean => {
          if (!this.libraryVisible) return false;
          this.controlState.historyBack?.();
          return true;
        })
    }
  }

  build() {
    Stack() {
      HdsNavigation(this.navStack) {
        InterpreterWorkspace({
          onDownload: (): void => { this.openRoute(ROUTE_DOWNLOAD); },
          onCheck: (): void => { this.openRoute('check'); },
          controlState: this.controlState,
          gate: this.gate,
          onOpenSettings: (): void => { this.openRoute(ROUTE_SETTINGS); },
          onOpenModels: (): void => { this.openRoute(ROUTE_MODELS); },
        })
      }.mode(NavigationMode.Stack).hideTitleBar(true).navDestination(this.buildNavDestination)
        .width('100%').height('100%').backgroundColor($r('app.color.canvas_bg'))
      if (this.libraryVisible) {
        SessionSidebarDrawer({
          controlState: this.controlState, directEntry: true, startInTrash: this.startInTrash,
          onReturnLive: (): void => { this.libraryVisible = false; this.navStack.clear(); },
          onChangeSession: (id: string, listen: boolean): void => {
            this.libraryVisible = false;
            this.navStack.clear();
            this.controlState.requestSession?.(id, listen);
          },
          onClose: (): void => { this.libraryVisible = false; this.storageRevision++; },
        })
      }
    }.width('100%').height('100%')
  }
}
