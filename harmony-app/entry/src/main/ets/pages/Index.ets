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
const ROUTE_MODELS: string = 'models';

@Entry
@ComponentV2
struct Index {
  private navStack: NavPathStack = new NavPathStack();

  private controlState: SessionControl = new SessionControl();
  private gate: PauseConfirmation = new PauseConfirmation();

  onPageHide(): void { this.controlState.hideProgress(); this.gate.cancel(); }
  onBackPress(): boolean { return this.gate.cancel(); }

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
          onAdvanced: (): void => { this.openRoute(ROUTE_ADVANCED); },
          onHotwords: (): void => { this.openRoute(ROUTE_HOTWORDS); },
          onPreview: (): void => { this.openRoute(ROUTE_PREVIEW); },
          onOpenModels: (): void => { this.openRoute(ROUTE_MODELS); },
        })
      }.titleBar({ content: { title: { mainTitle: '设置' } } }).backgroundColor($r('app.color.canvas_bg'))
    } else if (name === ROUTE_ADVANCED) {
      HdsNavDestination() {
        AdvancedSettingsPage({ onDiagnostics: (): void => { this.openRoute(ROUTE_DIAGNOSTICS); } })
      }.titleBar({ content: { title: { mainTitle: '高级设置' } } }).backgroundColor($r('app.color.settings_bg'))
    } else if (name === ROUTE_HOTWORDS) {
      HdsNavDestination() {
        HotwordsPage({ onDone: (): void => { this.navStack.pop(); } })
      }.titleBar({ content: { title: { mainTitle: '专有名词' } } }).backgroundColor($r('app.color.settings_bg'))
    } else if (name === ROUTE_DIAGNOSTICS) {
      HdsNavDestination() { AdvancedSettingsPage({ diagnostics: true }) }
        .titleBar({ content: { title: { mainTitle: '运行与诊断' } } }).backgroundColor($r('app.color.settings_bg'))
    } else if (name === ROUTE_PREVIEW) {
      HdsNavDestination() {
        ConversationPreviewPage({
          gate: this.gate, bilingualDefault: interpreterStore.showOriginal,
          onClose: (): void => { this.navStack.pop(); },
          largeSubtitleFont: interpreterStore.largeSubtitleFont,
          showLatencyDebug: interpreterStore.showLatencyDebug,
        })
      }.titleBar({ content: { title: { mainTitle: '示例对话', subTitle: '本地演示，不录音、不保存' } } })
        .backgroundColor($r('app.color.canvas_bg'))
    } else if (name === ROUTE_MODELS) {
      HdsNavDestination() { ModelManagerPageView() }
        .titleBar({ content: { title: { mainTitle: '离线语音与翻译包' } } })
        .backgroundColor($r('app.color.canvas_bg'))
    }
  }

  build() {
    HdsNavigation(this.navStack) {
      InterpreterWorkspace({
        controlState: this.controlState,
        gate: this.gate,
        onPreview: (): void => { this.openRoute(ROUTE_PREVIEW); },
        onOpenSettings: (): void => { this.openRoute(ROUTE_SETTINGS); },
        onOpenModels: (): void => { this.openRoute(ROUTE_MODELS); },
      })
    }.mode(NavigationMode.Auto).hideTitleBar(true).navDestination(this.buildNavDestination)
      .width('100%').height('100%').backgroundColor($r('app.color.canvas_bg'))
  }
}
