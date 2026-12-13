import { common } from '@kit.AbilityKit';
import { preferences } from '@kit.ArkData';
import { fileIo } from '@kit.CoreFileKit';
import { hilog } from '@kit.PerformanceAnalysisKit';

const DOMAIN: number = 0x3204;
const TAG: string = 'VoiceprintStore';
const PREF_NAME: string = 'offline_interpreter_prefs';

export interface PersistedUiSettings {
  preferHuggingFace: boolean;
  muted: boolean; showOriginal: boolean; largeSubtitleFont: boolean; showLatencyDebug: boolean; speechSpeedId: string; multiSpeakerEnabled: boolean;
  targetLangCode: string; sensitivityId: string; voiceprintEnabled: boolean; lockedSourceLang: string;
  asrHotwords: string; vadSegmentationId: string; ttsVoiceId: string;
}

export class VoiceprintStorage {
  private filesDir: string = '';
  private pref: preferences.Preferences | null = null;

  async init(context: common.UIAbilityContext): Promise<void> {
    this.filesDir = context.filesDir;
    try { this.pref = await preferences.getPreferences(context, PREF_NAME); }
    catch (err) { hilog.error(DOMAIN, TAG, 'Failed to open preferences: %{public}s', JSON.stringify(err)); }
  }

  private vpPath(alt: boolean): string { return `${this.filesDir}/${alt ? 'self_voiceprint_alt.bin' : 'self_voiceprint.bin'}`; }

  hasVoiceprint(): boolean {
    if (this.filesDir.length === 0) return false;
    try { return fileIo.accessSync(this.vpPath(false)); } catch (_e) { return false; }
  }

  saveVoiceprints(anchors: Float32Array[]): void {
    if (this.filesDir.length === 0 || anchors.length === 0) return;
    this.writeFloat32File(this.vpPath(false), anchors[0]);
    if (anchors.length >= 2 && anchors[1].length > 0) this.writeFloat32File(this.vpPath(true), anchors[1]);
    else this.unlinkQuietly(this.vpPath(true));
  }

  loadVoiceprints(): Float32Array[] {
    const out: Float32Array[] = [];
    const p1: Float32Array | null = this.readFloat32File(this.vpPath(false));
    const p2: Float32Array | null = this.readFloat32File(this.vpPath(true));
    if (p1 !== null && p1.length > 0) out.push(p1);
    if (p2 !== null && p2.length > 0) out.push(p2);
    return out;
  }

  deleteVoiceprint(): void { this.unlinkQuietly(this.vpPath(false)); this.unlinkQuietly(this.vpPath(true)); }

  loadSettings(): PersistedUiSettings {
    const d: PersistedUiSettings = {
      preferHuggingFace: false,
      muted: false, showOriginal: true, largeSubtitleFont: false, showLatencyDebug: false, speechSpeedId: 'NORMAL', multiSpeakerEnabled: true,
      targetLangCode: 'zh', sensitivityId: 'STANDARD', voiceprintEnabled: true, lockedSourceLang: 'auto',
      asrHotwords: '', vadSegmentationId: 'BALANCED', ttsVoiceId: 'vivian',
    };
    if (this.pref === null) return d;
    try {
      const p: preferences.Preferences = this.pref;
      return {
        preferHuggingFace: p.getSync('preferHuggingFace', false) as boolean,
        muted: p.getSync('muted', d.muted) as boolean,
        showOriginal: p.getSync('showOriginal', d.showOriginal) as boolean,
        largeSubtitleFont: p.getSync('largeSubtitleFont', d.largeSubtitleFont) as boolean,
        showLatencyDebug: p.getSync('showLatencyDebug', d.showLatencyDebug) as boolean,
        speechSpeedId: p.getSync('speechSpeedId', d.speechSpeedId) as string,
        multiSpeakerEnabled: p.getSync('multiSpeakerEnabled', d.multiSpeakerEnabled) as boolean,
        targetLangCode: p.getSync('targetLangCode', d.targetLangCode) as string,
        sensitivityId: p.getSync('sensitivityId', d.sensitivityId) as string,
        voiceprintEnabled: p.getSync('voiceprintEnabled', d.voiceprintEnabled) as boolean,
        lockedSourceLang: p.getSync('lockedSourceLang', d.lockedSourceLang) as string,
        asrHotwords: p.getSync('asrHotwords', d.asrHotwords) as string,
        vadSegmentationId: p.getSync('vadSegmentationId', d.vadSegmentationId) as string,
        ttsVoiceId: p.getSync('ttsVoiceId', d.ttsVoiceId) as string,
      };
    } catch (_e) { return d; }
  }

  async saveBool(key: string, val: boolean): Promise<void> {
    if (this.pref === null) return;
    try { this.pref.putSync(key, val); await this.pref.flush(); } catch (_e) { /* ignore */ }
  }

  async saveString(key: string, val: string): Promise<void> {
    if (this.pref === null) return;
    try { this.pref.putSync(key, val); await this.pref.flush(); } catch (_e) { /* ignore */ }
  }

  private writeFloat32File(path: string, vec: Float32Array): void {
    if (vec.length === 0) return;
    try {
      const f: fileIo.File = fileIo.openSync(path, fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC | fileIo.OpenMode.WRITE_ONLY);
      fileIo.writeSync(f.fd, vec.buffer.slice(vec.byteOffset, vec.byteOffset + vec.byteLength));
      fileIo.closeSync(f);
    } catch (err) { hilog.error(DOMAIN, TAG, 'writeFloat32File failed: %{public}s', JSON.stringify(err)); }
  }

  private readFloat32File(path: string): Float32Array | null {
    try {
      if (!fileIo.accessSync(path)) return null;
      const sz: number = fileIo.statSync(path).size;
      if (sz <= 0 || sz % 4 !== 0) return null;
      const f: fileIo.File = fileIo.openSync(path, fileIo.OpenMode.READ_ONLY);
      const buf: ArrayBuffer = new ArrayBuffer(sz);
      fileIo.readSync(f.fd, buf);
      fileIo.closeSync(f);
      return new Float32Array(buf);
    } catch (_e) { return null; }
  }

  private unlinkQuietly(path: string): void {
    try { if (fileIo.accessSync(path)) fileIo.unlinkSync(path); } catch (_e) { /* ignore */ }
  }
}
