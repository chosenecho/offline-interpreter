import { HdsNavDestination, HdsNavigation, HdsNavigationTitleMode } from '@kit.UIDesignKit';
import { MainInterpreterContent } from '../ui/MainInterpreterContent';
import { OnboardingView } from '../ui/OnboardingView';
import {
  DiagnosticsPageView,
  ModelManagerPageView,
  SettingsHomeView,
  VoiceprintEnrollPageView,
} from '../ui/SettingsPanelViews';
import { interpreterStore } from '../viewmodel/InterpreterState';

const ROUTE_SETTINGS: string = 'settings';
const ROUTE_VOICEPRINT: string = 'voiceprint';
const ROUTE_MODELS: string = 'models';
const ROUTE_DIAGNOSTICS: string = 'diagnostics';

@Entry
@ComponentV2
struct Index {
  private navStack: NavPathStack = new NavPathStack();

  private openRoute(name: string): void {
    const allNames: string[] = this.navStack.getAllPathName();
    if (allNames.length > 0 && allNames[allNames.length - 1] === name) {
      return;
    }
    this.navStack.pushPath({ name: name });
  }

  @Builder
  private buildNavDestination(name: string): void {
    if (name === ROUTE_SETTINGS) {
      HdsNavDestination() {
        SettingsHomeView({
          onOpenVoiceprint: (): void => {
            this.openRoute(ROUTE_VOICEPRINT);
          },
          onOpenModels: (): void => {
            this.openRoute(ROUTE_MODELS);
          },
          onOpenDiagnostics: (): void => {
            this.openRoute(ROUTE_DIAGNOSTICS);
          },
        })
      }
      .titleBar({
        content: {
          title: { mainTitle: '设置' },
        },
      })
    } else if (name === ROUTE_VOICEPRINT) {
      HdsNavDestination() {
        VoiceprintEnrollPageView()
      }
      .titleBar({
        content: {
          title: { mainTitle: '本人声纹注册' },
        },
      })
    } else if (name === ROUTE_MODELS) {
      HdsNavDestination() {
        ModelManagerPageView()
      }
      .titleBar({
        content: {
          title: { mainTitle: '离线模型管理' },
        },
      })
    } else if (name === ROUTE_DIAGNOSTICS) {
      HdsNavDestination() {
        DiagnosticsPageView()
      }
      .titleBar({
        content: {
          title: { mainTitle: '麒麟 NPU 与性能测速' },
        },
      })
    }
  }

  build() {
    Column() {
      if (!interpreterStore.onboardingDone) {
        OnboardingView()
      } else {
        HdsNavigation(this.navStack) {
          MainInterpreterContent({
            onOpenSettings: (): void => {
              this.openRoute(ROUTE_SETTINGS);
            },
            onOpenModels: (): void => {
              this.openRoute(ROUTE_MODELS);
            },
          })
        }
        .mode(NavigationMode.Auto)
        .titleMode(HdsNavigationTitleMode.MINI)
        .titleBar({
          content: {
            title: {
              mainTitle: '离线同传',
              subTitle: interpreterStore.npuInfo.hasNnrtAccelerator ? '麒麟 NPU 优先' : '全离线端侧运行',
            },
          },
        })
        .navDestination(this.buildNavDestination)
        .width('100%')
        .height('100%')
      }
    }
    .width('100%')
    .height('100%')
    .backgroundColor($r('sys.color.background_secondary'))
  }
}
