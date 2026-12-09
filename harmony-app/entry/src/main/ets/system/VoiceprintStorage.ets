import { common } from '@kit.AbilityKit';
import { preferences } from '@kit.ArkData';
import { fileIo } from '@kit.CoreFileKit';
import { hilog } from '@kit.PerformanceAnalysisKit';

const DOMAIN: number = 0x3204;
const TAG: string = 'VoiceprintStore';
const PREF_NAME: string = 'offline_interpreter_prefs';

export interface PersistedUiSettings {
  largeSubtitleFont: boolean;
  showLatencyDebug: boolean;
  speechSpeedId: string;
  multiSpeakerEnabled: boolean;
  targetLangCode: string;
  sensitivityId: string;
  voiceprintEnabled: boolean;
  lockedSourceLang: string;
  asrHotwords: string;
  vadSegmentationId: string;
  lastSessionId: string;
  zhVoiceId: string;
  enVoiceId: string;
}

/**
 * 本地偏好与本人双语声纹存储：
 * - 支持保存 1 或 2 条 L2 归一化声纹锚点（如 7 秒双语录入分别提取中文/外语声纹，比对时取 max 相似度）。
 */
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

  private secondaryVoiceprintPath(): string {
    return `${this.filesDir}/self_voiceprint_alt.bin`;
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

  saveVoiceprints(anchors: Float32Array[]): void {
    if (this.filesDir.length === 0 || anchors.length === 0) {
      return;
    }
    this.writeFloat32File(this.voiceprintPath(), anchors[0]);
    if (anchors.length >= 2 && anchors[1].length > 0) {
      this.writeFloat32File(this.secondaryVoiceprintPath(), anchors[1]);
    } else {
      this.unlinkQuietly(this.secondaryVoiceprintPath());
    }
  }

  loadVoiceprints(): Float32Array[] {
    const out: Float32Array[] = [];
    const primary: Float32Array | null = this.readFloat32File(this.voiceprintPath());
    if (primary !== null && primary.length > 0) {
      out.push(primary);
    }
    const secondary: Float32Array | null = this.readFloat32File(this.secondaryVoiceprintPath());
    if (secondary !== null && secondary.length > 0) {
      out.push(secondary);
    }
    return out;
  }

  deleteVoiceprint(): void {
    this.unlinkQuietly(this.voiceprintPath());
    this.unlinkQuietly(this.secondaryVoiceprintPath());
  }

  loadSettings(): PersistedUiSettings {
    const defaults: PersistedUiSettings = {
      largeSubtitleFont: false,
      showLatencyDebug: false,
      speechSpeedId: 'NORMAL',
      multiSpeakerEnabled: true,
      targetLangCode: 'zh',
      sensitivityId: 'STANDARD',
      voiceprintEnabled: true,
      lockedSourceLang: 'auto',
      asrHotwords: '',
      vadSegmentationId: 'BALANCED',
      lastSessionId: '',
      zhVoiceId: 'zh_xiaoshan',
      enVoiceId: 'st_f1',
    };
    if (this.pref === null) {
      return defaults;
    }
    try {
      return {
        largeSubtitleFont: this.pref.getSync('largeSubtitleFont', false) as boolean,
        showLatencyDebug: this.pref.getSync('showLatencyDebug', false) as boolean,
        speechSpeedId: this.pref.getSync('speechSpeedId', 'NORMAL') as string,
        multiSpeakerEnabled: this.pref.getSync('multiSpeakerEnabled', true) as boolean,
        targetLangCode: this.pref.getSync('targetLangCode', 'zh') as string,
        sensitivityId: this.pref.getSync('sensitivityId', 'STANDARD') as string,
        voiceprintEnabled: this.pref.getSync('voiceprintEnabled', true) as boolean,
        lockedSourceLang: this.pref.getSync('lockedSourceLang', 'auto') as string,
        asrHotwords: this.pref.getSync('asrHotwords', '') as string,
        vadSegmentationId: this.pref.getSync('vadSegmentationId', 'BALANCED') as string,
        lastSessionId: this.pref.getSync('lastSessionId', '') as string,
        zhVoiceId: this.pref.getSync('zhVoiceId', 'zh_xiaoshan') as string,
        enVoiceId: this.pref.getSync('enVoiceId', 'st_f1') as string,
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

  private writeFloat32File(path: string, vec: Float32Array): void {
    if (vec.length === 0) {
      return;
    }
    try {
      const file: fileIo.File = fileIo.openSync(
        path,
        fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC | fileIo.OpenMode.WRITE_ONLY
      );
      const buf: ArrayBuffer = vec.buffer.slice(vec.byteOffset, vec.byteOffset + vec.byteLength);
      fileIo.writeSync(file.fd, buf);
      fileIo.closeSync(file);
    } catch (err) {
      hilog.error(DOMAIN, TAG, 'writeFloat32File failed: %{public}s', JSON.stringify(err));
    }
  }

  private readFloat32File(path: string): Float32Array | null {
    try {
      if (!fileIo.accessSync(path)) {
        return null;
      }
      const stat: fileIo.Stat = fileIo.statSync(path);
      if (stat.size <= 0 || stat.size % 4 !== 0) {
        return null;
      }
      const file: fileIo.File = fileIo.openSync(path, fileIo.OpenMode.READ_ONLY);
      const buf: ArrayBuffer = new ArrayBuffer(stat.size);
      fileIo.readSync(file.fd, buf);
      fileIo.closeSync(file);
      return new Float32Array(buf);
    } catch (_e) {
      return null;
    }
  }

  private unlinkQuietly(path: string): void {
    try {
      if (fileIo.accessSync(path)) {
        fileIo.unlinkSync(path);
      }
    } catch (_e) {
      // ignore
    }
  }
}
