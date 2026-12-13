// UI only. The first tap never issues a media command.
@ObservedV2
export class PauseConfirmation {
  @Trace pending: boolean = false;
  private armedAt: number = 0;
  private timeout: number = -1;
  private generation: number = 0;
  private accessible: boolean = false;

  begin(reader: boolean = false): void {
    this.cancel();
    this.pending = true;
    this.armedAt = Date.now();
    this.accessible = reader;
    const attempt = this.generation;
    if (!reader) {
      this.timeout = setTimeout((): void => {
        if (this.generation === attempt) this.cancel();
      }, 3000);
    }
  }

  cancel(): boolean {
    const wasPending = this.pending;
    this.generation++;
    if (this.timeout >= 0) clearTimeout(this.timeout);
    this.timeout = -1;
    this.pending = false;
    return wasPending;
  }

  accept(now: number = Date.now()): boolean {
    const elapsed = now - this.armedAt;
    if (!this.pending || elapsed < 250) return false;
    if (!this.accessible && elapsed >= 3000) { this.cancel(); return false; }
    return this.cancel();
  }
}
