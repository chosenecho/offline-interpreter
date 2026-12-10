import { batteryInfo, thermal } from '@kit.BasicServicesKit';
import { fileIo } from '@kit.CoreFileKit';
import { util } from '@kit.ArkTS';
import { hilog } from '@kit.PerformanceAnalysisKit';
import nativeAi, { NativePerfSnapshot } from 'liboffline_ai_napi.so';
import { SessionSpeakerItem, SubtitleRecord } from '../../model/InterpreterModels';
import {
  PipelineCommitTelemetry,
  PipelinePartialTelemetry,
  PipelineTelemetrySink,
  PipelineTranslationTelemetry,
} from '../contracts/PipelineTypes';
import { BufferAudioSource, decodePcm16LeToFloat32 } from './AudioSource';
import { PipelineCoordinator } from './PipelineCoordinator';

const DOMAIN: number = 0x3212;
const TAG: string = 'ReplayRunner';
const REPLAY_FRAME_SAMPLES: number = 640; // 40ms @ 16kHz
const REPLAY_TRAILING_SILENCE_SEC: number = 2.4;

export interface ReplayTurnMetric {
  recordId: number;
  segmentId: number;
  role: string;
  speakerId: string | null;
  source: string;
  translation: string;
  cause: string;
  audioStartMs: number;
  audioEndMs: number;
  asrCommittedRelMs: number;
  translationDoneRelMs: number;
  e2eLatencyMs: number;
  asrMs: number;
  speakerMs: number;
  translateMs: number;
  prefillMs: number;
  decodeMs: number;
  promptTokens: number;
  cachedTokens: number;
  genTokens: number;
  echoedPrompt: boolean;
}

export interface ReplayPerfSummary {
  procCpuMs: number;
  cpuRtf: number;
  rssStartMb: number;
  rssEndMb: number;
  asrEncoderMsTotal: number;
  asrPrefillMsTotal: number;
  asrDecodeMsTotal: number;
  asrLockWaitMsTotal: number;
  asrQueueWaitMsTotal: number;
  asrAvgCachedKvTokens: number;
  schedMaxWaitMs: number;
  batteryStartSoc: number;
  batteryEndSoc: number;
  batteryTempStartC: number;
  batteryTempEndC: number;
  thermalStartLevel: number;
  thermalEndLevel: number;
}

export interface ReplayFileMetrics {
  schemaVersion: number;
  fileName: string;
  targetLang: string;
  audioDurationMs: number;
  wallElapsedMs: number;
  turnCount: number;
  speakerCount: number;
  promptLeakCount: number;
  partialStepCount: number;
  skippedBusyPartialCount: number;
  maxPartialGapMs: number;
  p50LatencyMs: number;
  p90LatencyMs: number;
  avgLatencyMs: number;
  avgCachedTokens: number;
  perf?: ReplayPerfSummary;
  turns: ReplayTurnMetric[];
  speakers: SessionSpeakerItem[];
  subtitles: ReplaySubtitleSnapshot[];
}

export interface ReplaySubtitleSnapshot {
  id: number;
  role: string;
  speakerId: string | null;
  detectedLang: string;
  originalText: string;
  translatedText: string;
}

export interface ReplaySuiteItemSummary {
  fileName: string;
  turnCount: number;
  speakerCount: number;
  promptLeakCount: number;
  p50LatencyMs: number;
  p90LatencyMs: number;
  maxPartialGapMs: number;
  metricsPath: string;
}

export interface ReplaySuiteSummary {
  generatedAtMs: number;
  replayDir: string;
  files: ReplaySuiteItemSummary[];
}

class ReplayTelemetryCollector implements PipelineTelemetrySink {
  private readonly replayStartWallMs: number;
  private readonly lastPartialWallByItem: Map<number, number> = new Map<number, number>();
  public readonly commits: PipelineCommitTelemetry[] = [];
  public readonly translations: PipelineTranslationTelemetry[] = [];
  public partialStepCount: number = 0;
  public skippedBusyPartialCount: number = 0;
  public maxPartialGapMs: number = 0;
  public asrEncoderMsTotal: number = 0;
  public asrPrefillMsTotal: number = 0;
  public asrDecodeMsTotal: number = 0;
  public asrLockWaitMsTotal: number = 0;
  public asrQueueWaitMsTotal: number = 0;
  public asrCachedKvSum: number = 0;
  public asrCachedKvCount: number = 0;

  constructor(replayStartWallMs: number) {
    this.replayStartWallMs = replayStartWallMs;
  }

  onPartialStep(ev: PipelinePartialTelemetry): void {
    this.partialStepCount++;
    if (ev.encoderMs !== undefined && ev.encoderMs > 0) {
      this.asrEncoderMsTotal += ev.encoderMs;
    }
    if (ev.prefillMs !== undefined && ev.prefillMs > 0) {
      this.asrPrefillMsTotal += ev.prefillMs;
    }
    if (ev.decodeMs !== undefined && ev.decodeMs > 0) {
      this.asrDecodeMsTotal += ev.decodeMs;
    }
    if (ev.lockWaitMs !== undefined && ev.lockWaitMs > 0) {
      this.asrLockWaitMsTotal += ev.lockWaitMs;
    }
    if (ev.queueWaitMs !== undefined && ev.queueWaitMs > 0) {
      this.asrQueueWaitMsTotal += ev.queueWaitMs;
    }
    if (ev.cachedKvTokens !== undefined && ev.cachedKvTokens > 0) {
      this.asrCachedKvSum += ev.cachedKvTokens;
      this.asrCachedKvCount++;
    }
    if (ev.skippedBusy) {
      this.skippedBusyPartialCount++;
      return;
    }
    const prev: number | undefined = this.lastPartialWallByItem.get(ev.itemId);
    if (prev !== undefined) {
      const gap: number = Math.max(0, ev.wallMs - prev);
      if (gap > this.maxPartialGapMs) {
        this.maxPartialGapMs = gap;
      }
    }
    this.lastPartialWallByItem.set(ev.itemId, ev.wallMs);
  }

  onTurnCommitted(ev: PipelineCommitTelemetry): void {
    this.commits.push(ev);
  }

  onTranslationCompleted(ev: PipelineTranslationTelemetry): void {
    this.translations.push(ev);
  }

  getReplayStartWallMs(): number {
    return this.replayStartWallMs;
  }
}

function percentile(sortedAsc: number[], ratio: number): number {
  if (sortedAsc.length === 0) {
    return 0;
  }
  const idx: number = Math.min(
    sortedAsc.length - 1,
    Math.max(0, Math.ceil(sortedAsc.length * ratio) - 1)
  );
  return Math.round(sortedAsc[idx]);
}

function sleepMs(ms: number): Promise<void> {
  return new Promise<void>((resolve: () => void): void => {
    setTimeout((): void => {
      resolve();
    }, ms);
  });
}

function stripExtension(name: string): string {
  const dot: number = name.lastIndexOf('.');
  return dot > 0 ? name.slice(0, dot) : name;
}

/**
 * 端上离线回放评测执行器：
 * - 扫描 `<filesDir>/replay/*.pcm` 与 `*.wav`；
 * - 按实时 40ms 节拍经 BufferAudioSource 注入同一套 PipelineCoordinator；
 * - 输出 `<stem>.metrics.json` 与 `latest_summary.json`，供电脑端 eval_replay.py 计算 WER/DER/延迟基线。
 */
export class ReplayRunner {
  private readonly replayDir: string;

  constructor(filesDir: string) {
    this.replayDir = `${filesDir}/replay`;
    this.ensureReplayDir();
  }

  getReplayDir(): string {
    return this.replayDir;
  }

  ensureReplayDir(): void {
    try {
      if (!fileIo.accessSync(this.replayDir)) {
        fileIo.mkdirSync(this.replayDir);
      }
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'ensureReplayDir failed: %{public}s', JSON.stringify(err));
    }
  }

  listAudioFiles(filterName: string = 'all'): string[] {
    this.ensureReplayDir();
    const out: string[] = [];
    try {
      const entries: string[] = fileIo.listFileSync(this.replayDir);
      for (let i = 0; i < entries.length; i++) {
        const name: string = entries[i];
        if (name.startsWith('.')) {
          continue;
        }
        const lower: string = name.toLowerCase();
        if (!lower.endsWith('.pcm') && !lower.endsWith('.wav')) {
          continue;
        }
        if (filterName !== 'all' && filterName.length > 0) {
          const stem: string = stripExtension(name);
          if (name !== filterName && stem !== filterName) {
            continue;
          }
        }
        out.push(name);
      }
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'listAudioFiles failed: %{public}s', JSON.stringify(err));
    }
    out.sort();
    return out;
  }

  async runSuite(
    pipeline: PipelineCoordinator,
    targetLangCode: string,
    filterName: string = 'all',
    onProgress?: (status: string) => void
  ): Promise<ReplaySuiteSummary> {
    const files: string[] = this.listAudioFiles(filterName);
    const items: ReplaySuiteItemSummary[] = [];

    for (let i = 0; i < files.length; i++) {
      const fileName: string = files[i];
      if (onProgress !== undefined) {
        onProgress(`回放中 (${i + 1}/${files.length})：${fileName}`);
      }
      const metrics: ReplayFileMetrics = await this.runSingleFile(pipeline, fileName, targetLangCode);
      const metricsPath: string = `${this.replayDir}/${stripExtension(fileName)}.metrics.json`;
      this.writeUtf8File(metricsPath, JSON.stringify(metrics, null, 2));
      items.push({
        fileName: fileName,
        turnCount: metrics.turnCount,
        speakerCount: metrics.speakerCount,
        promptLeakCount: metrics.promptLeakCount,
        p50LatencyMs: metrics.p50LatencyMs,
        p90LatencyMs: metrics.p90LatencyMs,
        maxPartialGapMs: metrics.maxPartialGapMs,
        metricsPath: metricsPath,
      });
      hilog.info(
        DOMAIN,
        TAG,
        '[ReplayMetrics] file=%{public}s turns=%{public}d spk=%{public}d leaks=%{public}d p50=%{public}dms p90=%{public}dms maxGap=%{public}dms cachedTok=%{public}s cpuMs=%{public}d rssMb=%{public}d',
        fileName,
        metrics.turnCount,
        metrics.speakerCount,
        metrics.promptLeakCount,
        metrics.p50LatencyMs,
        metrics.p90LatencyMs,
        metrics.maxPartialGapMs,
        metrics.avgCachedTokens.toFixed(1),
        metrics.perf !== undefined ? metrics.perf.procCpuMs : 0,
        metrics.perf !== undefined ? metrics.perf.rssEndMb : 0
      );
    }

    const summary: ReplaySuiteSummary = {
      generatedAtMs: Date.now(),
      replayDir: this.replayDir,
      files: items,
    };
    this.writeUtf8File(`${this.replayDir}/latest_summary.json`, JSON.stringify(summary, null, 2));
    return summary;
  }

  private async runSingleFile(
    pipeline: PipelineCoordinator,
    fileName: string,
    targetLangCode: string
  ): Promise<ReplayFileMetrics> {
    const filePath: string = `${this.replayDir}/${fileName}`;
    const rawBuf: ArrayBuffer = this.readBinaryFile(filePath);
    const samples: Float32Array = decodePcm16LeToFloat32(rawBuf);

    await pipeline.stop();
    await pipeline.waitForInferenceIdle();
    pipeline.clearSubtitles();

    const source: BufferAudioSource = new BufferAudioSource(
      `file:${fileName}`,
      samples,
      REPLAY_FRAME_SAMPLES,
      true,
      REPLAY_TRAILING_SILENCE_SEC
    );

    const startWallMs: number = Date.now();
    const perfStart: NativePerfSnapshot | null = this.readNativePerfSafe();
    const battStartSoc: number = this.readBatterySocSafe();
    const battStartTempC: number = this.readBatteryTempCSafe();
    const thermStartLevel: number = this.readThermalLevelSafe();
    const collector: ReplayTelemetryCollector = new ReplayTelemetryCollector(startWallMs);
    pipeline.setAudioSource(source);
    pipeline.setTelemetrySink(collector);

    let subtitles: SubtitleRecord[] = [];
    let speakers: SessionSpeakerItem[] = [];
    try {
      const started: boolean = await pipeline.start(`replay_${stripExtension(fileName)}_${startWallMs}`);
      if (!started) {
        throw new Error(`Failed to start replay pipeline for ${fileName}`);
      }
      await source.waitUntilEnded();
      // 等待尾段切分、暂存续接计时器与异步推理/翻译队列全部落盘
      await sleepMs(350);
      pipeline.flushHeldForReplay();
      await pipeline.waitForInferenceIdle();
      await sleepMs(150);
      pipeline.flushHeldForReplay();
      await pipeline.waitForInferenceIdle();
      subtitles = pipeline.getCurrentSubtitles();
      speakers = pipeline.getCurrentSpeakers();
    } finally {
      await pipeline.stop();
      pipeline.setTelemetrySink(null);
      pipeline.setAudioSource(null);
    }
    const perfEnd: NativePerfSnapshot | null = this.readNativePerfSafe();
    const audioDurMs: number = source.getAudioDurationMs();
    const procCpuMs: number = (perfStart !== null && perfEnd !== null)
      ? Math.max(0, perfEnd.procCpuMs - perfStart.procCpuMs)
      : 0;
    const perfSummary: ReplayPerfSummary = {
      procCpuMs: procCpuMs,
      cpuRtf: audioDurMs > 0 ? Math.round((procCpuMs * 100) / audioDurMs) / 100 : 0,
      rssStartMb: perfStart !== null ? Math.round(perfStart.rssKb / 1024) : 0,
      rssEndMb: perfEnd !== null ? Math.round(perfEnd.rssKb / 1024) : 0,
      asrEncoderMsTotal: collector.asrEncoderMsTotal,
      asrPrefillMsTotal: collector.asrPrefillMsTotal,
      asrDecodeMsTotal: collector.asrDecodeMsTotal,
      asrLockWaitMsTotal: collector.asrLockWaitMsTotal,
      asrQueueWaitMsTotal: collector.asrQueueWaitMsTotal,
      asrAvgCachedKvTokens: collector.asrCachedKvCount > 0
        ? Math.round((collector.asrCachedKvSum * 10) / collector.asrCachedKvCount) / 10
        : 0,
      schedMaxWaitMs: perfEnd !== null ? perfEnd.schedMaxWaitMs : 0,
      batteryStartSoc: battStartSoc,
      batteryEndSoc: this.readBatterySocSafe(),
      batteryTempStartC: battStartTempC,
      batteryTempEndC: this.readBatteryTempCSafe(),
      thermalStartLevel: thermStartLevel,
      thermalEndLevel: this.readThermalLevelSafe(),
    };
    return this.buildFileMetrics(
      fileName,
      targetLangCode,
      audioDurMs,
      source.getStartWallMs() > 0 ? source.getStartWallMs() : startWallMs,
      Date.now() - startWallMs,
      collector,
      subtitles,
      speakers,
      perfSummary
    );
  }

  private readNativePerfSafe(): NativePerfSnapshot | null {
    try {
      return nativeAi.getPerfSnapshot();
    } catch (_e) {
      return null;
    }
  }

  private readBatterySocSafe(): number {
    try {
      return batteryInfo.batterySOC;
    } catch (_e) {
      return -1;
    }
  }

  private readBatteryTempCSafe(): number {
    try {
      return Math.round(batteryInfo.batteryTemperature) / 10.0;
    } catch (_e) {
      return -1;
    }
  }

  private readThermalLevelSafe(): number {
    try {
      return thermal.getLevel();
    } catch (_e) {
      return -1;
    }
  }

  private buildFileMetrics(
    fileName: string,
    targetLangCode: string,
    audioDurationMs: number,
    originWallMs: number,
    wallElapsedMs: number,
    collector: ReplayTelemetryCollector,
    subtitles: SubtitleRecord[],
    speakers: SessionSpeakerItem[],
    perfSummary?: ReplayPerfSummary
  ): ReplayFileMetrics {
    const transByUtt: Map<number, PipelineTranslationTelemetry> = new Map<number, PipelineTranslationTelemetry>();
    const transByRecord: Map<number, PipelineTranslationTelemetry[]> = new Map<number, PipelineTranslationTelemetry[]>();
    const consumedUttIds: Set<number> = new Set<number>();
    for (let i = 0; i < collector.translations.length; i++) {
      const tr: PipelineTranslationTelemetry = collector.translations[i];
      if (tr.utteranceId > 0) {
        transByUtt.set(tr.utteranceId, tr);
      }
      const existing: PipelineTranslationTelemetry[] | undefined = transByRecord.get(tr.recordId);
      if (existing !== undefined) {
        existing.push(tr);
      } else {
        transByRecord.set(tr.recordId, [tr]);
      }
    }

    const turns: ReplayTurnMetric[] = [];
    const latencies: number[] = [];
    let promptLeakCount: number = 0;
    let cachedSum: number = 0;
    let cachedCount: number = 0;

    const finalSpeakerByCard: Map<number, string | null> = new Map<number, string | null>();
    for (let i = 0; i < subtitles.length; i++) {
      finalSpeakerByCard.set(subtitles[i].id, subtitles[i].speakerId);
    }

    for (let i = 0; i < collector.commits.length; i++) {
      const c: PipelineCommitTelemetry = collector.commits[i];
      const resolvedSpeakerId: string | null = c.speakerId !== null
        ? c.speakerId
        : (finalSpeakerByCard.get(c.recordId) ?? null);
      let tr: PipelineTranslationTelemetry | null = null;
      if (c.utteranceId !== undefined && c.utteranceId > 0) {
        const byUtt: PipelineTranslationTelemetry | undefined = transByUtt.get(c.utteranceId);
        if (byUtt !== undefined) {
          tr = byUtt;
          consumedUttIds.add(byUtt.utteranceId);
        }
      }
      if (tr === null) {
        const trList: PipelineTranslationTelemetry[] | undefined = transByRecord.get(c.recordId);
        if (trList !== undefined) {
          while (trList.length > 0) {
            const cand: PipelineTranslationTelemetry = trList.shift()!;
            if (!consumedUttIds.has(cand.utteranceId)) {
              tr = cand;
              consumedUttIds.add(cand.utteranceId);
              break;
            }
          }
        }
      }

      const relStartMs: number = Math.max(0, Math.round(c.audioStartMs - originWallMs));
      const relEndMs: number = Math.max(relStartMs, Math.min(audioDurationMs, Math.round(c.audioEndMs - originWallMs)));
      const asrCommittedRelMs: number = Math.max(0, Math.round(c.wallMs - originWallMs));
      const translationDoneRelMs: number = tr !== null ? Math.max(0, Math.round(tr.wallMs - originWallMs)) : 0;
      const e2eLatencyMs: number = tr !== null ? Math.max(0, translationDoneRelMs - relEndMs) : 0;

      if (tr !== null) {
        latencies.push(e2eLatencyMs);
        if (tr.echoedPrompt) {
          promptLeakCount++;
        }
        cachedSum += tr.cachedTokens;
        cachedCount++;
      }

      turns.push({
        recordId: c.recordId,
        segmentId: c.segmentId,
        role: c.role,
        speakerId: resolvedSpeakerId,
        source: c.sourceText,
        translation: tr !== null ? tr.translatedText : '',
        cause: c.cause,
        audioStartMs: relStartMs,
        audioEndMs: relEndMs,
        asrCommittedRelMs: asrCommittedRelMs,
        translationDoneRelMs: translationDoneRelMs,
        e2eLatencyMs: e2eLatencyMs,
        asrMs: c.asrMs,
        speakerMs: c.speakerMs,
        translateMs: tr !== null ? tr.translateMs : 0,
        prefillMs: tr !== null ? tr.prefillMs : 0,
        decodeMs: tr !== null ? tr.decodeMs : 0,
        promptTokens: tr !== null ? tr.promptTokens : 0,
        cachedTokens: tr !== null ? tr.cachedTokens : 0,
        genTokens: tr !== null ? tr.genTokens : 0,
        echoedPrompt: tr !== null ? tr.echoedPrompt : false,
      });
    }

    // 统计未能按 utteranceId/recordId 匹配到的翻译，保证泄漏计数不遗漏
    for (let i = 0; i < collector.translations.length; i++) {
      const leftover: PipelineTranslationTelemetry = collector.translations[i];
      if (!consumedUttIds.has(leftover.utteranceId) && leftover.echoedPrompt) {
        promptLeakCount++;
      }
    }

    latencies.sort((a: number, b: number): number => a - b);
    let latSum: number = 0;
    for (let i = 0; i < latencies.length; i++) {
      latSum += latencies[i];
    }

    const subSnapshots: ReplaySubtitleSnapshot[] = subtitles.map((s: SubtitleRecord): ReplaySubtitleSnapshot => ({
      id: s.id,
      role: s.role,
      speakerId: s.speakerId,
      detectedLang: s.detectedLang,
      originalText: s.originalText,
      translatedText: s.translatedText !== null ? s.translatedText : '',
    }));

    return {
      schemaVersion: 2,
      fileName: fileName,
      targetLang: targetLangCode,
      audioDurationMs: audioDurationMs,
      wallElapsedMs: wallElapsedMs,
      turnCount: turns.length,
      speakerCount: speakers.length,
      promptLeakCount: promptLeakCount,
      partialStepCount: collector.partialStepCount,
      skippedBusyPartialCount: collector.skippedBusyPartialCount,
      maxPartialGapMs: collector.maxPartialGapMs,
      p50LatencyMs: percentile(latencies, 0.5),
      p90LatencyMs: percentile(latencies, 0.9),
      avgLatencyMs: latencies.length > 0 ? Math.round(latSum / latencies.length) : 0,
      avgCachedTokens: cachedCount > 0 ? Math.round((cachedSum * 10) / cachedCount) / 10 : 0,
      perf: perfSummary,
      turns: turns,
      speakers: speakers,
      subtitles: subSnapshots,
    };
  }

  private readBinaryFile(path: string): ArrayBuffer {
    const stat: fileIo.Stat = fileIo.statSync(path);
    const totalBytes: number = stat.size;
    const out: Uint8Array = new Uint8Array(totalBytes);
    const file: fileIo.File = fileIo.openSync(path, fileIo.OpenMode.READ_ONLY);
    try {
      const chunkSize: number = 65536;
      const tmp: ArrayBuffer = new ArrayBuffer(Math.min(chunkSize, Math.max(1, totalBytes)));
      let offset: number = 0;
      while (offset < totalBytes) {
        const toRead: number = Math.min(tmp.byteLength, totalBytes - offset);
        const readLen: number = fileIo.readSync(file.fd, tmp, { offset: offset, length: toRead });
        if (readLen <= 0) {
          break;
        }
        out.set(new Uint8Array(tmp, 0, readLen), offset);
        offset += readLen;
      }
    } finally {
      fileIo.closeSync(file);
    }
    return out.buffer;
  }

  private writeUtf8File(path: string, content: string): void {
    const bytes: Uint8Array = new util.TextEncoder().encodeInto(content);
    const file: fileIo.File = fileIo.openSync(
      path,
      fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC | fileIo.OpenMode.WRITE_ONLY
    );
    try {
      const data: ArrayBuffer = bytes.buffer.slice(bytes.byteOffset, bytes.byteOffset + bytes.byteLength) as ArrayBuffer;
      fileIo.writeSync(file.fd, data);
      fileIo.fsyncSync(file.fd);
    } finally {
      fileIo.closeSync(file);
    }
  }
}
