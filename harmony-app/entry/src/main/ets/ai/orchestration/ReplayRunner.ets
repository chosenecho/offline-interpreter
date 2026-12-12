import { batteryInfo, thermal } from '@kit.BasicServicesKit';
import { fileIo } from '@kit.CoreFileKit';
import { util } from '@kit.ArkTS';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { NativeReplayRunResult } from 'offline-interpreter-engine';
import { NativeCoreSessionBridge } from '../NativeCoreSessionBridge';

const DOMAIN: number = 0x3212;
const TAG: string = 'ReplayRunner';
const PERF_PLACEHOLDER: string =
  '"batteryStartSoc":-1,"batteryEndSoc":-1,"batteryTempStartC":-1,"batteryTempEndC":-1,"thermalStartLevel":-1,"thermalEndLevel":-1';

export interface ReplaySuiteItemSummary {
  fileName: string; turnCount: number; speakerCount: number; promptLeakCount: number;
  p50LatencyMs: number; p90LatencyMs: number; maxPartialGapMs: number; metricsPath: string;
}
export interface ReplaySuiteSummary { generatedAtMs: number; replayDir: string; files: ReplaySuiteItemSummary[]; }

function stripExt(name: string): string { const d: number = name.lastIndexOf('.'); return d > 0 ? name.slice(0, d) : name; }

export class ReplayRunner {
  private readonly replayDir: string;

  constructor(filesDir: string) { this.replayDir = `${filesDir}/replay`; this.ensureReplayDir(); }
  getReplayDir(): string { return this.replayDir; }

  ensureReplayDir(): void {
    try { if (!fileIo.accessSync(this.replayDir)) fileIo.mkdirSync(this.replayDir); }
    catch (err) { hilog.warn(DOMAIN, TAG, 'ensureReplayDir failed: %{public}s', JSON.stringify(err)); }
  }

  listAudioFiles(filterName: string = 'all'): string[] {
    this.ensureReplayDir();
    const out: string[] = [];
    try {
      const entries: string[] = fileIo.listFileSync(this.replayDir);
      for (let i = 0; i < entries.length; i++) {
        const name: string = entries[i];
        const lower: string = name.toLowerCase();
        if (name.startsWith('.') || (!lower.endsWith('.pcm') && !lower.endsWith('.wav'))) continue;
        if (filterName !== 'all' && filterName.length > 0 && name !== filterName && stripExt(name) !== filterName) continue;
        out.push(name);
      }
    } catch (err) { hilog.warn(DOMAIN, TAG, 'listAudioFiles failed: %{public}s', JSON.stringify(err)); }
    out.sort();
    return out;
  }

  async runSuite(
    core: NativeCoreSessionBridge, targetLangCode: string, filterName: string = 'all',
    onProgress?: (status: string) => void, enableTts: boolean = false
  ): Promise<ReplaySuiteSummary> {
    const files: string[] = this.listAudioFiles(filterName);
    const items: ReplaySuiteItemSummary[] = [];
    for (let i = 0; i < files.length; i++) {
      const fileName: string = files[i];
      if (onProgress !== undefined) onProgress(`回放中 (${i + 1}/${files.length})：${fileName}`);
      const sSoc: number = this.safeRead((): number => batteryInfo.batterySOC);
      const sTmp: number = this.safeRead((): number => Math.round(batteryInfo.batteryTemperature) / 10.0);
      const sThm: number = this.safeRead((): number => thermal.getLevel());
      const res: NativeReplayRunResult = await core.runReplayFile(`${this.replayDir}/${fileName}`, fileName, targetLangCode, true, enableTts);
      if (!res.ok) throw new Error(res.errorMessage.length > 0 ? res.errorMessage : `Replay failed for ${fileName}`);
      const eSoc: number = this.safeRead((): number => batteryInfo.batterySOC);
      const eTmp: number = this.safeRead((): number => Math.round(batteryInfo.batteryTemperature) / 10.0);
      const eThm: number = this.safeRead((): number => thermal.getLevel());
      const perf: string = `"batteryStartSoc":${sSoc},"batteryEndSoc":${eSoc},"batteryTempStartC":${sTmp},"batteryTempEndC":${eTmp},"thermalStartLevel":${sThm},"thermalEndLevel":${eThm}`;
      const metricsPath: string = `${this.replayDir}/${stripExt(fileName)}.metrics.json`;
      this.writeUtf8File(metricsPath, res.metricsJson.replace(PERF_PLACEHOLDER, perf));
      items.push({
        fileName: fileName, turnCount: res.turnCount, speakerCount: res.speakerCount, promptLeakCount: res.promptLeakCount,
        p50LatencyMs: res.p50LatencyMs, p90LatencyMs: res.p90LatencyMs, maxPartialGapMs: res.maxPartialGapMs, metricsPath: metricsPath,
      });
      hilog.info(DOMAIN, TAG,
        '[ReplayMetrics] file=%{public}s turns=%{public}d spk=%{public}d leaks=%{public}d p50=%{public}dms p90=%{public}dms maxGap=%{public}dms cachedTok=%{public}s cpuMs=%{public}d rssMb=%{public}d',
        fileName, res.turnCount, res.speakerCount, res.promptLeakCount, res.p50LatencyMs, res.p90LatencyMs,
        res.maxPartialGapMs, res.avgCachedTokens.toFixed(1), res.procCpuMs, res.rssEndMb);
    }
    const summary: ReplaySuiteSummary = { generatedAtMs: Date.now(), replayDir: this.replayDir, files: items };
    this.writeUtf8File(`${this.replayDir}/latest_summary.json`, JSON.stringify(summary, null, 2));
    return summary;
  }

  private safeRead(fn: () => number): number { try { return fn(); } catch (_e) { return -1; } }

  private writeUtf8File(path: string, content: string): void {
    const bytes: Uint8Array = new util.TextEncoder().encodeInto(content);
    const file: fileIo.File = fileIo.openSync(path, fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC | fileIo.OpenMode.WRITE_ONLY);
    try {
      fileIo.writeSync(file.fd, bytes.buffer.slice(bytes.byteOffset, bytes.byteOffset + bytes.byteLength) as ArrayBuffer);
      fileIo.fsyncSync(file.fd);
    } finally { fileIo.closeSync(file); }
  }
}
