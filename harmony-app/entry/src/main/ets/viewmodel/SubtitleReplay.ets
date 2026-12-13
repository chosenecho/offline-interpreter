import type { NativeManualPlaybackRequest, NativeManualPlaybackResult } from 'offline-interpreter-engine';

export const CHECK_VOICE_PACKAGE: string = '播报模型加载失败，请检查语音包';

export function playbackMessage(result: NativeManualPlaybackResult): string {
  switch (result.status) {
    case 'COMPLETED':
    case 'CANCELLED':
      return '';
    case 'BLOCKED':
      return result.reason === 'thermal_hot' ? '设备偏热，请稍后播放' : '听译已暂停';
    case 'INVALID_REQUEST':
      if (result.reason === 'empty_text') return '暂无可播放的译文';
      return result.reason === 'unsupported_language' ? '暂不支持朗读此语言' : '会话已结束';
    case 'MODEL_UNAVAILABLE':
      return result.reason === 'load_failed' ? CHECK_VOICE_PACKAGE : '播报模型尚未就绪，请稍后重试';
    case 'SYNTHESIS_FAILED':
      return '语音合成失败，请重试';
    case 'OUTPUT_UNAVAILABLE':
      return result.reason === 'no_private_route' ? '请连接耳机后再播放' : '无法播放，请检查音频输出';
    case 'OUTPUT_INTERRUPTED':
      return result.reason === 'route_changed' ? '音频设备已切换，播放已停止' : '声音已中断，请检查音频输出';
    default:
      return '本次播放异常，请重试';
  }
}

// The SDK shares one manual channel across subtitle replay and voice preview.
// Native request IDs own both the indicator and the right to report a failure.
@ObservedV2
export class SubtitleReplay {
  @Trace recordId: number | null = null;
  @Trace sentenceKey: string = '';
  @Trace voiceId: string = '';
  private requestId: string = '';

  get manual(): boolean { return this.requestId.length > 0; }

  automatic(id: number | null): void {
    if (!this.manual) this.recordId = id;
  }

  reset(): void {
    this.requestId = '';
    this.recordId = null;
    this.sentenceKey = '';
    this.voiceId = '';
  }

  run(request: NativeManualPlaybackRequest, recordId: number | null, key: string, voiceId: string): Promise<string> {
    this.reset();
    const owner = request.requestId;
    this.requestId = owner;
    this.recordId = recordId;
    this.sentenceKey = key;
    this.voiceId = voiceId;
    return request.result.then((result: NativeManualPlaybackResult): string => {
      if (this.requestId !== owner) return '';
      this.reset();
      return result.requestId === owner ? playbackMessage(result) : '';
    }, (): string => {
      if (this.requestId !== owner) return '';
      this.reset();
      return '本次播放异常，请重试';
    });
  }
}
