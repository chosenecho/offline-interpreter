export function hotwordSummary(csv: string): string {
  return csv.trim().length > 0 ? '已设置' : '未设置';
}

export function changedHotwords(draft: string, saved: string): string | undefined {
  const value = draft.trim();
  return value === saved ? undefined : value;
}

export function needsMuteToggle(checked: boolean, muted: boolean): boolean {
  return checked === muted;
}
