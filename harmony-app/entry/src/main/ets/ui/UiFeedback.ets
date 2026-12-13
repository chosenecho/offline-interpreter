import { hilog } from '@kit.PerformanceAnalysisKit';

export function showInterpreterToast(context: UIContext, message: string): void {
  try {
    context.getPromptAction().showToast({ message: message });
  } catch (_error) {
    hilog.warn(0x0000, 'InterpreterUI', 'Toast unavailable');
  }
}
