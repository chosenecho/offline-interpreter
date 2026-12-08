import { common, wantAgent, WantAgent } from '@kit.AbilityKit';
import { window } from '@kit.ArkUI';
import { avSession } from '@kit.AVSessionKit';
import { backgroundTaskManager } from '@kit.BackgroundTasksKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { vibrator } from '@kit.SensorServiceKit';

const DOMAIN: number = 0x3202;
const TAG: string = 'BgSessionCtrl';

export interface MediaControlHooks {
  onPlayRequested: () => void;
  onPauseRequested: () => void;
}

/**
 * 鸿蒙原生后台保活 + 锁屏播控 + 常亮 + 线性马达触感管理器：
 * - @kit.BackgroundTasksKit: AUDIO_RECORDING + AUDIO_PLAYBACK 长时任务；
 * - @kit.AVSessionKit: 锁屏/控制中心一键暂停与恢复；
 * - window.setWindowKeepScreenOn: 听译中屏幕常亮；
 * - @kit.SensorServiceKit: 0.65s 长按停止触感震动反馈。
 */
export class BackgroundSessionController {
  private context: common.UIAbilityContext | null = null;
  private mainWindow: window.Window | null = null;
  private session: avSession.AVSession | null = null;
  private bgRunning: boolean = false;

  attach(context: common.UIAbilityContext, mainWin: window.Window | null): void {
    this.context = context;
    this.mainWindow = mainWin;
  }

  setMainWindow(mainWin: window.Window): void {
    this.mainWindow = mainWin;
  }

  async setKeepScreenOn(enabled: boolean): Promise<void> {
    if (this.mainWindow === null) {
      return;
    }
    try {
      await this.mainWindow.setWindowKeepScreenOn(enabled);
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'setWindowKeepScreenOn failed: %{public}s', JSON.stringify(err));
    }
  }

  async startSession(hooks: MediaControlHooks, statusSubtitle: string): Promise<void> {
    await this.setKeepScreenOn(true);
    await this.startBackgroundTask();
    await this.startAvSession(hooks, statusSubtitle);
  }

  async updatePlaybackState(isPlaying: boolean, subtitle: string): Promise<void> {
    if (this.session === null) {
      return;
    }
    try {
      await this.session.setAVMetadata({
        assetId: 'offline_interpreter_live',
        title: '离线同传',
        artist: subtitle,
      });
      await this.session.setAVPlaybackState({
        state: isPlaying
          ? avSession.PlaybackState.PLAYBACK_STATE_PLAY
          : avSession.PlaybackState.PLAYBACK_STATE_PAUSE,
      });
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'updatePlaybackState error: %{public}s', JSON.stringify(err));
    }
  }

  async stopSession(): Promise<void> {
    await this.setKeepScreenOn(false);
    await this.stopAvSession();
    await this.stopBackgroundTask();
  }

  triggerHaptic(durationMs: number = 35): void {
    try {
      vibrator.startVibration(
        { type: 'time', duration: durationMs },
        { id: 0, usage: 'touch' }
      ).catch(() => {});
    } catch (_err) {
      // ignore on devices without vibrator
    }
  }

  private async startBackgroundTask(): Promise<void> {
    if (this.bgRunning || this.context === null) {
      return;
    }
    try {
      const wantAgentInfo: wantAgent.WantAgentInfo = {
        wants: [
          {
            bundleName: this.context.abilityInfo.bundleName,
            abilityName: this.context.abilityInfo.name,
          },
        ],
        actionType: wantAgent.OperationType.START_ABILITY,
        requestCode: 0,
        actionFlags: [wantAgent.WantAgentFlags.UPDATE_PRESENT_FLAG],
      };
      const agent: WantAgent = await wantAgent.getWantAgent(wantAgentInfo);
      await backgroundTaskManager.startBackgroundRunning(
        this.context,
        ['audioRecording', 'audioPlayback'],
        agent
      );
      this.bgRunning = true;
      hilog.info(DOMAIN, TAG, 'Background continuous task started (audioRecording + audioPlayback)');
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'startBackgroundRunning fallback: %{public}s', JSON.stringify(err));
    }
  }

  private async stopBackgroundTask(): Promise<void> {
    if (!this.bgRunning || this.context === null) {
      return;
    }
    try {
      await backgroundTaskManager.stopBackgroundRunning(this.context);
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'stopBackgroundRunning error: %{public}s', JSON.stringify(err));
    } finally {
      this.bgRunning = false;
    }
  }

  private async startAvSession(hooks: MediaControlHooks, statusSubtitle: string): Promise<void> {
    if (this.context === null) {
      return;
    }
    try {
      if (this.session === null) {
        this.session = await avSession.createAVSession(this.context, 'OfflineInterpreterSession', 'audio');
      }
      this.session.on('play', () => {
        hooks.onPlayRequested();
      });
      this.session.on('pause', () => {
        hooks.onPauseRequested();
      });
      await this.session.activate();
      await this.updatePlaybackState(true, statusSubtitle);
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'AVSession start error: %{public}s', JSON.stringify(err));
    }
  }

  private async stopAvSession(): Promise<void> {
    if (this.session === null) {
      return;
    }
    try {
      this.session.off('play');
      this.session.off('pause');
      await this.session.deactivate();
      await this.session.destroy();
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'AVSession stop error: %{public}s', JSON.stringify(err));
    } finally {
      this.session = null;
    }
  }
}
