import { thermal } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { ThermalTier } from '../model/InterpreterModels';

const DOMAIN: number = 0x3203;
const TAG: string = 'ThermalMonitor';

export type ThermalChangeCallback = (tier: ThermalTier) => void;

/**
 * 两级机身温控自适应监听器（@kit.BasicServicesKit thermal）：
 * - NORMAL: NNRt PERFORMANCE_HIGH (3)，llama.cpp 全线程运行；
 * - WARM:   NNRt 降至 PERFORMANCE_MEDIUM (2)，llama.cpp 减 2 核，语音播报照常；
 * - HOT:    自动暂停 TTS 切入「高温仅字幕保护」，降温后自动恢复。
 */
export class ThermalMonitor {
  private currentTier: ThermalTier = 'NORMAL';
  private started: boolean = false;
  private callback: ThermalChangeCallback | null = null;

  static mapThermalLevel(level: thermal.ThermalLevel): ThermalTier {
    if (level === thermal.ThermalLevel.COOL || level === thermal.ThermalLevel.NORMAL) {
      return 'NORMAL';
    }
    if (level === thermal.ThermalLevel.WARM) {
      return 'WARM';
    }
    return 'HOT';
  }

  getTier(): ThermalTier {
    return this.currentTier;
  }

  start(onChange: ThermalChangeCallback): void {
    this.callback = onChange;
    if (this.started) {
      onChange(this.currentTier);
      return;
    }
    this.started = true;
    try {
      const initLevel: thermal.ThermalLevel = thermal.getLevel();
      this.currentTier = ThermalMonitor.mapThermalLevel(initLevel);
      onChange(this.currentTier);
      thermal.registerThermalLevelCallback((level: thermal.ThermalLevel) => {
        const next: ThermalTier = ThermalMonitor.mapThermalLevel(level);
        if (next !== this.currentTier) {
          this.currentTier = next;
          hilog.info(DOMAIN, TAG, 'Thermal tier changed -> %{public}s', next);
          if (this.callback !== null) {
            this.callback(next);
          }
        }
      });
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'Thermal monitor unavailable on device: %{public}s', JSON.stringify(err));
      this.currentTier = 'NORMAL';
      onChange('NORMAL');
    }
  }

  stop(): void {
    if (!this.started) {
      return;
    }
    this.started = false;
    this.callback = null;
    try {
      thermal.unregisterThermalLevelCallback();
    } catch (_err) {
      // ignore
    }
  }
}
