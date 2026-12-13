import { ModelRemoteFile } from '../model/InterpreterModels';

export function validModelFile(file: ModelRemoteFile, size: number, digest: string): boolean {
  return file.bytes === size && file.sha256 === digest.toLowerCase();
}

export function modelDownloadUrls(file: ModelRemoteFile, preferHuggingFace: boolean): string[] {
  const urls: string[] = [];
  if (preferHuggingFace && file.huggingFaceUrl) urls.push(file.huggingFaceUrl);
  urls.push(file.url);
  if (file.fallbackUrl) urls.push(file.fallbackUrl);
  return urls;
}
