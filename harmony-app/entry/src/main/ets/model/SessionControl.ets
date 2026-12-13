export enum SessionAction { Idle, Start, Pause, Resume, End, RetryStop }

// Only a pending user decision can open the choices. Capture callbacks
// may arrive several frames after the decision has already been consumed.
export function showPauseChoices(pausable: boolean, pending: boolean, action: SessionAction): boolean {
  return pausable && pending && action === SessionAction.Idle;
}

// The main button previews the next action while input is locked.
// The status line and elapsed clock still follow confirmed capture state.
export function showResumeControl(paused: boolean, action: SessionAction): boolean {
  return paused || action === SessionAction.Pause;
}

@ObservedV2
export class SessionControl {
  requestSession: ((id: string, listen: boolean) => void) | null = null;
  historyBack: (() => void) | null = null;
  @Trace reviewId: string = '';

  // Only the conversation explicitly opened in history may be continued.
  resumeId(currentId: string): string {
    return this.reviewId === currentId ? currentId : '';
  }

  @Trace action: SessionAction = SessionAction.Idle;
  @Trace progress: string = '';
  private timer: number = -1;
  private generation: number = 0;

  get busy(): boolean { return this.action !== SessionAction.Idle; }
  get changingPause(): boolean {
    return this.action === SessionAction.Resume || this.action === SessionAction.Pause;
  }

  begin(action: SessionAction, schedule: (task: () => void, delay: number) => number = setTimeout): boolean {
    if (this.busy) return false;
    this.action = action;
    if (this.changingPause) {
      const token = ++this.generation;
      this.timer = schedule((): void => {
        if (token !== this.generation) return;
        this.timer = -1;
        this.progress = action === SessionAction.Resume ? '正在恢复收音…' : '正在暂停…';
      }, 250);
    }
    return true;
  }

  // A capture transition may finish before the background controls have synced.
  hideProgress(): void {
    this.generation++;
    if (this.timer >= 0) clearTimeout(this.timer);
    this.timer = -1;
    this.progress = '';
  }

  finish(): void {
    this.hideProgress();
    this.action = SessionAction.Idle;
  }
}
