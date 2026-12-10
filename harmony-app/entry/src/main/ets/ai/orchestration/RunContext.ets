import { ThermalTier } from '../../model/InterpreterModels';
import { RunIdentity, RunStamp } from '../contracts/PipelineTypes';

/**
 * 编排层生命周期与取消令牌状态：
 * 管理 run epoch、capture/playback/records 代际戳，确保异步回调不跨会话、不越权写状态。
 */
export class RunContext {
  private runSerial: number = 0;
  private run: RunIdentity | null = null;
  private recordSerial: number = 0;
  private captureSerial: number = 0;
  private playbackSerial: number = 0;
  private running: boolean = false;
  private paused: boolean = false;
  private muted: boolean = false;
  private thermalTier: ThermalTier = 'NORMAL';

  isRunning(): boolean {
    return this.running;
  }

  isPaused(): boolean {
    return this.paused;
  }

  isMuted(): boolean {
    return this.muted;
  }

  isThermalWarm(): boolean {
    return this.thermalTier === 'WARM';
  }

  isThermalHot(): boolean {
    return this.thermalTier === 'HOT';
  }

  getThermalTier(): ThermalTier {
    return this.thermalTier;
  }

  getCurrentRun(): RunIdentity | null {
    return this.run;
  }

  setPaused(paused: boolean): void {
    this.paused = paused;
  }

  setMuted(muted: boolean): void {
    this.muted = muted;
  }

  setThermalTier(tier: ThermalTier): void {
    this.thermalTier = tier;
  }

  beginRun(sessionId: string): RunIdentity {
    const identity: RunIdentity = { sessionId: sessionId, epoch: ++this.runSerial };
    this.run = identity;
    this.paused = false;
    return identity;
  }

  markRunning(ok: boolean, run: RunIdentity): boolean {
    if (this.run !== run) {
      return false;
    }
    this.running = ok;
    if (!ok) {
      this.run = null;
    }
    return ok;
  }

  clearRunIf(run: RunIdentity): void {
    if (this.run === run) {
      this.run = null;
    }
  }

  bumpCapture(): number {
    return ++this.captureSerial;
  }

  bumpPlayback(): number {
    return ++this.playbackSerial;
  }

  bumpRecords(): number {
    return ++this.recordSerial;
  }

  getCaptureSerial(): number {
    return this.captureSerial;
  }

  getPlaybackSerial(): number {
    return this.playbackSerial;
  }

  stamp(run: RunIdentity): RunStamp {
    return {
      run: run,
      records: this.recordSerial,
      capture: this.captureSerial,
      playback: this.playbackSerial,
    };
  }

  owns(stamp: RunStamp): boolean {
    return this.running && this.run === stamp.run && this.recordSerial === stamp.records;
  }

  matchesCapture(stamp: RunStamp): boolean {
    return stamp.capture === this.captureSerial;
  }

  canSpeak(stamp: RunStamp): boolean {
    return (
      this.owns(stamp) &&
      !this.paused &&
      !this.muted &&
      !this.isThermalHot() &&
      stamp.capture === this.captureSerial &&
      stamp.playback === this.playbackSerial
    );
  }

  invalidateRun(): void {
    this.run = null;
    this.running = false;
    this.paused = false;
    this.captureSerial++;
    this.recordSerial++;
    this.playbackSerial++;
  }
}
