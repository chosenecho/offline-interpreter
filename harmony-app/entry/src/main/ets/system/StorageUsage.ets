import { fileIo } from '@kit.CoreFileKit';

export class StorageUsage {
  models: number = 0;
  history: number = 0;
  trash: number = 0;
  voice: number = 0;

  get total(): number {
    if (this.models < 0 || this.history < 0 || this.trash < 0 || this.voice < 0) return -1;
    return this.models + this.history + this.trash + this.voice;
  }
}

async function directoryBytes(path: string): Promise<number> {
  let sum: number = 0;
  const children = await fileIo.listFile(path);
  for (const name of children) {
    const child: string = path + '/' + name;
    const stat = await fileIo.stat(child);
    if (stat.isDirectory()) sum += await directoryBytes(child);
    else if (stat.isFile()) sum += stat.size;
  }
  return sum;
}

export async function storageUsage(root: string, trashIds: Set<string>): Promise<StorageUsage> {
  const usage: StorageUsage = new StorageUsage();
  try { usage.models = await directoryBytes(root + '/models'); }
  catch (_err) { usage.models = -1; }
  try {
    const names = await fileIo.listFile(root + '/sessions');
    for (const name of names) {
      const bytes = (await fileIo.stat(root + '/sessions/' + name)).size;
      if (name.endsWith('.json') && trashIds.has(name.slice(0, -5))) usage.trash += bytes;
      else usage.history += bytes;
    }
  } catch (_err) { usage.history = -1; usage.trash = -1; }
  try {
    for (const name of ['self_voiceprint.bin', 'self_voiceprint_alt.bin']) {
      const path = root + '/' + name;
      if (fileIo.accessSync(path)) usage.voice += (await fileIo.stat(path)).size;
    }
  } catch (_err) { usage.voice = -1; }
  return usage;
}
