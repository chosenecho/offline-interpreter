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

// Keep each text node bounded for long license bundles. The reader scrolls
// continuously across chunks and preserves the original line endings.
export function noticeSections(text: string): string[] {
  const sections: string[] = [];
  let start = 0;
  while (start < text.length) {
    let end = Math.min(start + 3200, text.length);
    if (end < text.length) {
      const chunk = text.slice(start, end);
      const paragraph = chunk.lastIndexOf('\n\n');
      const line = chunk.lastIndexOf('\n');
      if (paragraph >= 1600) end = start + paragraph + 2;
      else if (line >= 0) end = start + line + 1;
      else if (chunk.endsWith('\r') && text.charAt(end) === '\n') end--;
      else if (text.charCodeAt(end) >= 0xdc00 && text.charCodeAt(end) <= 0xdfff) end--;
    }
    sections.push(text.slice(start, end));
    start = end;
  }
  return sections;
}
