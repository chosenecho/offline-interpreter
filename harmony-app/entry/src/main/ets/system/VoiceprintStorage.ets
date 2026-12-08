import { common } from '@kit.AbilityKit';
import { preferences } from '@kit.ArkData';
import { fileIo } from '@kit.CoreFileKit';
import { hilog } from '@kit.PerformanceAnalysisKit';

const DOMAIN: number = 0x3204;
const TAG: string = 'VoiceprintStore';
const PREF_NAME: string = 'offline_interpreter_prefs';

export interface PersistedUiSettings {
  onboardingDone: boolean;
  largeSubtitleFont: boolean;
  showLatencyDebug: boolean;
  speechSpeedId: string;
  multiSpeakerEnabled: boolean;
  targetLangCode: string;
  sensitivityId: string;
  voiceprintEnabled: boolean;
  allowSpeakerPlayback: boolean;
}

export class VoiceprintStorage {
  private filesDir: string = '';
  private pref: preferences.Preferences | null = null;

  async init(context: common.UIAbilityContext): Promise<void> {
    this.filesDir = context.filesDir;
    try {
      this.pref = await preferences.getPreferences(context, PREF_NAME);
    } catch (err) {
      hilog.error(DOMAIN, TAG, 'Failed to open preferences: %{public}s', JSON.stringify(err));
    }
  }

  private voiceprintPath(): string {
    return `${this.filesDir}/self_voiceprint.bin`;
  }

  hasVoiceprint(): boolean {
    if (this.filesDir.length === 0) {
      return false;
    }
    try {
      return fileIo.accessSync(this.voiceprintPath());
    } catch (_e) {
      return false;
    }
  }

  saveVoiceprint(embedding: Float32Array): void {
    if (this.filesDir.length === 0 || embedding.length === 0) {
      return;
    }
    try {
      const file: fileIo.File = fileIo.openSync(
        this.voiceprintPath(),
        fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC | fileIo.OpenMode.WRITE_ONLY
      );
      const buf: ArrayBuffer = embedding.buffer.slice(embedding.byteOffset, embedding.byteOffset + embedding.byteLength);
      fileIo.writeSync(file.fd, buf);
      fileIo.closeSync(file);
    } catch (err) {
      hilog.error(DOMAIN, TAG, 'saveVoiceprint failed: %{public}s', JSON.stringify(err));
    }
  }

  loadVoiceprint(): Float32Array | null {
    if (!this.hasVoiceprint()) {
      return null;
    }
    try {
      const stat: fileIo.Stat = fileIo.statSync(this.voiceprintPath());
      if (stat.size <= 0 || stat.size % 4 !== 0) {
        return null;
      }
      const file: fileIo.File = fileIo.openSync(this.voiceprintPath(), fileIo.OpenMode.READ_ONLY);
      const buf: ArrayBuffer = new ArrayBuffer(stat.size);
      fileIo.readSync(file.fd, buf);
      fileIo.closeSync(file);
      return new Float32Array(buf);
    } catch (err) {
      hilog.error(DOMAIN, TAG, 'loadVoiceprint failed: %{public}s', JSON.stringify(err));
      return null;
    }
  }

  deleteVoiceprint(): void {
    if (!this.hasVoiceprint()) {
      return;
    }
    try {
      fileIo.unlinkSync(this.voiceprintPath());
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'deleteVoiceprint error: %{public}s', JSON.stringify(err));
    }
  }

  loadSettings(): PersistedUiSettings {
    const defaults: PersistedUiSettings = {
      onboardingDone: true,
      largeSubtitleFont: false,
      showLatencyDebug: false,
      speechSpeedId: 'NORMAL',
      multiSpeakerEnabled: true,
      targetLangCode: 'zh',
      sensitivityId: 'STANDARD',
      voiceprintEnabled: true,
      allowSpeakerPlayback: false,
    };
    if (this.pref === null) {
      return defaults;
    }
    try {
      return {
        onboardingDone: this.pref.getSync('onboardingDone', true) as boolean,
        largeSubtitleFont: this.pref.getSync('largeSubtitleFont', false) as boolean,
        showLatencyDebug: this.pref.getSync('showLatencyDebug', false) as boolean,
        speechSpeedId: this.pref.getSync('speechSpeedId', 'NORMAL') as string,
        multiSpeakerEnabled: this.pref.getSync('multiSpeakerEnabled', true) as boolean,
        targetLangCode: this.pref.getSync('targetLangCode', 'zh') as string,
        sensitivityId: this.pref.getSync('sensitivityId', 'STANDARD') as string,
        voiceprintEnabled: this.pref.getSync('voiceprintEnabled', true) as boolean,
        allowSpeakerPlayback: this.pref.getSync('allowSpeakerPlayback', false) as boolean,
      };
    } catch (_e) {
      return defaults;
    }
  }

  async saveBool(key: string, val: boolean): Promise<void> {
    if (this.pref === null) {
      return;
    }
    try {
      this.pref.putSync(key, val);
      await this.pref.flush();
    } catch (_e) {
      // ignore
    }
  }

  async saveString(key: string, val: string): Promise<void> {
    if (this.pref === null) {
      return;
    }
    try {
      this.pref.putSync(key, val);
      await this.pref.flush();
    } catch (_e) {
      // ignore
    }
  }
}
