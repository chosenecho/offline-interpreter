import { HdsNavDestination, HdsNavigation } from '@kit.UIDesignKit';
import { interpreterStore } from '../viewmodel/InterpreterState';
import { ConversationPreviewPage } from '../ui/ConversationPreviewPage';
import { InterpreterWorkspace } from '../ui/InterpreterWorkspace';
import { ModelManagerPageView } from '../ui/ModelManagerPageView';
import { SettingsPageView } from '../ui/SettingsPageView';

const ROUTE_PREVIEW: string = 'preview';
const ROUTE_SETTINGS: string = 'settings';
const ROUTE_MODELS: string = 'models';

@Entry
@ComponentV2
struct Index {
  private navStack: NavPathStack = new NavPathStack();

  private openRoute(name: string): void {
    const allNames: string[] = this.navStack.getAllPathName();
    if (allNames.length === 0 || allNames[allNames.length - 1] !== name) this.navStack.pushPath({ name: name });
  }

  @Builder
  private buildNavDestination(name: string): void {
    if (name === ROUTE_SETTINGS) {
      HdsNavDestination() {
        SettingsPageView({
          onPreview: (): void => { this.openRoute(ROUTE_PREVIEW); },
          onOpenModels: (): void => { this.openRoute(ROUTE_MODELS); },
        })
      }.titleBar({ content: { title: { mainTitle: '设置' } } }).backgroundColor($r('app.color.canvas_bg'))
    } else if (name === ROUTE_PREVIEW) {
      HdsNavDestination() {
        ConversationPreviewPage({
          largeSubtitleFont: interpreterStore.largeSubtitleFont,
          showLatencyDebug: interpreterStore.showLatencyDebug,
        })
      }.titleBar({ content: { title: { mainTitle: '示例对话' } } })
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
        onPreview: (): void => { this.openRoute(ROUTE_PREVIEW); },
        onOpenSettings: (): void => { this.openRoute(ROUTE_SETTINGS); },
        onOpenModels: (): void => { this.openRoute(ROUTE_MODELS); },
      })
    }.mode(NavigationMode.Auto).hideTitleBar(true).navDestination(this.buildNavDestination)
      .width('100%').height('100%').backgroundColor($r('app.color.canvas_bg'))
  }
}
