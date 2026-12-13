import { describe, expect, it } from '@ohos/hypium';
import type { NativeManualPlaybackRequest, NativeManualPlaybackResult } from 'offline-interpreter-engine';
import { playbackMessage, SubtitleReplay } from '../main/ets/viewmodel/SubtitleReplay';

function request(result: NativeManualPlaybackResult): NativeManualPlaybackRequest {
  return { requestId: result.requestId, result: Promise.resolve<NativeManualPlaybackResult>(result) };
}

export default function subtitleReplayTest(): void {
  describe('SubtitleReplay', () => {
    it('completionAndCancellationAreSilent', 0, () => {
      expect(playbackMessage({ requestId: '1', status: 'COMPLETED', reason: 'drained' })).assertEqual('');
      expect(playbackMessage({ requestId: '2', status: 'CANCELLED', reason: 'replaced' })).assertEqual('');
      expect(playbackMessage({ requestId: '3', status: 'CANCELLED', reason: 'user_stop' })).assertEqual('');
    });

    it('distinguishesOutputFromModelAndSynthesisFailures', 0, () => {
      expect(playbackMessage({ requestId: '1', status: 'OUTPUT_UNAVAILABLE', reason: 'no_private_route' }))
        .assertEqual('请连接耳机后再播放');
      expect(playbackMessage({ requestId: '2', status: 'OUTPUT_INTERRUPTED', reason: 'route_changed' }))
        .assertEqual('音频设备已切换，播放已停止');
      expect(playbackMessage({ requestId: '3', status: 'MODEL_UNAVAILABLE', reason: 'load_failed' }))
        .assertEqual('播报模型加载失败，请检查语音包');
      expect(playbackMessage({ requestId: '4', status: 'SYNTHESIS_FAILED', reason: 'no_audio' }))
        .assertEqual('语音合成失败，请重试');
    });

    it('sameRecordCanHaveTwoOwnersAndOnlyTheLatestReportsErrors', 0, async (): Promise<void> => {
      const state = new SubtitleReplay();
      const first = state.run(request({ requestId: '10', status: 'OUTPUT_INTERRUPTED', reason: 'interrupted' }), 7, '7_0', '');
      const last = state.run(request({ requestId: '11', status: 'SYNTHESIS_FAILED', reason: 'engine_error' }), 7, '7_1', '');
      state.automatic(null);
      expect(state.recordId).assertEqual(7);
      expect(state.sentenceKey).assertEqual('7_1');
      expect(await first).assertEqual('');
      expect(await last).assertEqual('语音合成失败，请重试');
      expect(state.recordId === null).assertTrue();
    });

    it('stoppedPreviewCannotClearTheNextAutomaticRecord', 0, async (): Promise<void> => {
      const state = new SubtitleReplay();
      const preview = state.run(request({ requestId: '12', status: 'OUTPUT_INTERRUPTED', reason: 'interrupted' }), null, '', 'voice');
      expect(state.voiceId).assertEqual('voice');
      state.reset();
      state.automatic(42);
      expect(await preview).assertEqual('');
      expect(state.recordId).assertEqual(42);
      expect(state.voiceId).assertEqual('');
    });

    it('newPreviewSupersedesReplayAndIgnoresItsLateRejection', 0, async (): Promise<void> => {
      const state = new SubtitleReplay();
      const old = state.run({ requestId: '13', result: Promise.reject<NativeManualPlaybackResult>(new Error('late')) }, 1, '', '');
      const current = state.run(request({ requestId: '14', status: 'COMPLETED', reason: 'drained' }), null, '', 'second');
      expect(state.voiceId).assertEqual('second');
      expect(state.recordId === null).assertTrue();
      expect(await old).assertEqual('');
      expect(await current).assertEqual('');
    });

    it('exceptionDoesNotMisdiagnoseVoicePack', 0, async (): Promise<void> => {
      const state = new SubtitleReplay();
      const result = await state.run({ requestId: '15', result: Promise.reject<NativeManualPlaybackResult>(new Error('native')) }, 1, '', '');
      expect(result).assertEqual('本次播放异常，请重试');
      expect(state.manual).assertFalse();
    });
  });
}
