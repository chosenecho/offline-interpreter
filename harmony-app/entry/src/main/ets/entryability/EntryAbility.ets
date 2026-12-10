import { AbilityConstant, ConfigurationConstant, UIAbility, Want } from '@kit.AbilityKit';
import { window } from '@kit.ArkUI';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { interpreterStore } from '../viewmodel/InterpreterState';

const DOMAIN: number = 0x3200;
const TAG: string = 'EntryAbility';

export default class EntryAbility extends UIAbility {
  onCreate(want: Want, _launchParam: AbilityConstant.LaunchParam): void {
    try {
      this.context.getApplicationContext().setColorMode(ConfigurationConstant.ColorMode.COLOR_MODE_NOT_SET);
    } catch (err) {
      hilog.error(DOMAIN, TAG, 'Failed to set colorMode: %{public}s', JSON.stringify(err));
    }
    interpreterStore.handleLaunchWant(want);
  }

  onNewWant(want: Want, _launchParam: AbilityConstant.LaunchParam): void {
    interpreterStore.handleLaunchWant(want);
  }

  onDestroy(): void {
    interpreterStore.dispose();
  }

  onWindowStageCreate(windowStage: window.WindowStage): void {
    let mainWin: window.Window | null = null;
    try {
      mainWin = windowStage.getMainWindowSync();
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'getMainWindowSync warning: %{public}s', JSON.stringify(err));
    }
    interpreterStore.init(this.context, mainWin);

    windowStage.loadContent('pages/Index', (err) => {
      if (err.code) {
        hilog.error(DOMAIN, TAG, 'Failed to load pages/Index: %{public}s', JSON.stringify(err));
      }
    });
  }

  onForeground(): void {
    interpreterStore.onAppForeground();
    interpreterStore.checkMicPermission();
    interpreterStore.refreshRouteInfo();
  }

  onBackground(): void {
    interpreterStore.onAppBackground();
  }

  onMemoryLevel(level: AbilityConstant.MemoryLevel): void {
    interpreterStore.handleMemoryLevel(level);
  }
}
