import { thermal } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { ThermalTier } from '../model/InterpreterModels';

const DOMAIN: number = 0x3203;
const TAG: string = 'ThermalMonitor';
export type ThermalChangeCallback = (tier: ThermalTier) => void;

export class ThermalMonitor {
  private currentTier: ThermalTier = 'NORMAL';
  private started: boolean = false;
  private callback: ThermalChangeCallback | null = null;

  static mapThermalLevel(level: thermal.ThermalLevel): ThermalTier {
    if (level === thermal.ThermalLevel.COOL || level === thermal.ThermalLevel.NORMAL) return 'NORMAL';
    return level === thermal.ThermalLevel.WARM ? 'WARM' : 'HOT';
  }

  getTier(): ThermalTier { return this.currentTier; }

  start(onChange: ThermalChangeCallback): void {
    this.callback = onChange;
    if (this.started) { onChange(this.currentTier); return; }
    this.started = true;
    try {
      this.currentTier = ThermalMonitor.mapThermalLevel(thermal.getLevel());
      onChange(this.currentTier);
      thermal.registerThermalLevelCallback((level: thermal.ThermalLevel) => {
        const next: ThermalTier = ThermalMonitor.mapThermalLevel(level);
        if (next !== this.currentTier) {
          this.currentTier = next;
          hilog.info(DOMAIN, TAG, 'Thermal tier changed -> %{public}s', next);
          if (this.callback !== null) this.callback(next);
        }
      });
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'Thermal monitor unavailable: %{public}s', JSON.stringify(err));
      this.currentTier = 'NORMAL';
      onChange('NORMAL');
    }
  }

  stop(): void {
    if (!this.started) return;
    this.started = false; this.callback = null;
    try { thermal.unregisterThermalLevelCallback(); } catch (_err) { /* ignore */ }
  }
}
