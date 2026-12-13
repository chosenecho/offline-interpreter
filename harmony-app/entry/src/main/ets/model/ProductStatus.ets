export function byteLabel(bytes: number): string {
  if (bytes < 0) return '未能统计';
  if (bytes === 0) return '0 B';
  if (bytes < 1024) return bytes + ' B';
  if (bytes < 1048576) return (bytes / 1024).toFixed(1) + ' KB';
  if (bytes < 1073741824) return (bytes / 1048576).toFixed(1) + ' MB';
  return (bytes / 1073741824).toFixed(2) + ' GB';
}

export function readiness(installed: boolean, permission: boolean, blocked: boolean): string {
  if (blocked) return '请先确认麦克风已停止';
  if (!installed) return '先准备离线资源';
  if (!permission) return '需要麦克风权限';
  return '基础条件已具备';
}

export function noticePage(text: string, index: number): string {
  let start: number = index * 3600;
  let end: number = start + 3600;
  if (start > 0 && text.charCodeAt(start) >= 0xdc00 && text.charCodeAt(start) <= 0xdfff) start++;
  if (text.charCodeAt(end) >= 0xdc00 && text.charCodeAt(end) <= 0xdfff) end++;
  return text.slice(start, end);
}
