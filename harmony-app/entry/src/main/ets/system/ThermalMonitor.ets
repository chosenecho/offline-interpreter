import { thermal } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { ThermalTier } from '../model/InterpreterModels';

const DOMAIN: number = 0x3203;
const TAG: string = 'ThermalMonitor';

export type ThermalChangeCallback = (tier: ThermalTier) => void;

/**
 * 三级机身温控保护（@kit.BasicServicesKit thermal）：
 * - NORMAL: 常规流式步长（1.0s 空闲 / 1.5s 忙时），10s 软重置流；
 * - WARM:   自动进入节能降耗（1.5s 空闲 / 2.0s 忙时，8s 软重置流），大幅降低持续 CPU 占空比；
 * - HOT:    暂停 TTS 播报并关闭句中流式预览，切入「高温仅字幕保护」，降温自动恢复。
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
      hilog.warn(DOMAIN, TAG, 'Thermal monitor unavailable: %{public}s', JSON.stringify(err));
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
