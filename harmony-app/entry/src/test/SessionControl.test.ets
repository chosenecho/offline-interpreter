import { describe, expect, it } from '@ohos/hypium';
import { SessionAction, SessionControl, showPauseChoices, showResumeControl } from '../main/ets/model/SessionControl';
import { PauseConfirmation } from '../main/ets/model/PauseConfirmation';
import { changedHotwords, hotwordSummary, needsMuteToggle } from '../main/ets/model/SettingsValues';

export default function sessionControlTest(): void {
  describe('SessionControl', () => {
    it('dismissesChoicesOnceEvenWhileCaptureIsStillPausing', 0, () => {
      const state = new SessionControl();
      const gate = new PauseConfirmation();
      gate.begin();
      expect(showPauseChoices(true, gate.pending, state.action)).assertTrue();
      expect(gate.accept(Date.now() + 500)).assertTrue();
      expect(showPauseChoices(true, gate.pending, state.action)).assertFalse();
      state.begin(SessionAction.Pause);
      expect(showResumeControl(false, state.action)).assertTrue();
      expect(showPauseChoices(true, gate.pending, state.action)).assertFalse();
      expect(showPauseChoices(true, true, state.action)).assertFalse();
      expect(state.begin(SessionAction.Pause)).assertFalse();
      expect(showPauseChoices(false, gate.pending, state.action)).assertFalse();
      state.finish();
      expect(showPauseChoices(false, gate.pending, state.action)).assertFalse();
      expect(showResumeControl(true, state.action)).assertTrue();
    });

    it('restoresMainButtonOnFailureAndNeverReopensChoicesOnResume', 0, () => {
      const state = new SessionControl();
      state.begin(SessionAction.Pause);
      state.finish();
      expect(showPauseChoices(true, false, state.action)).assertFalse();
      expect(showResumeControl(false, state.action)).assertFalse();
      expect(showPauseChoices(true, false, SessionAction.Resume)).assertFalse();
      expect(showPauseChoices(true, true, SessionAction.End)).assertFalse();
    });

    it('fastResumeNeverShowsProgress', 0, () => {
      const state = new SessionControl();
      let callback: () => void = (): void => {};
      const schedule = (task: () => void, delay: number): number => {
        expect(delay).assertEqual(250);
        callback = task;
        return -1;
      };
      expect(state.begin(SessionAction.Resume, schedule)).assertTrue();
      expect(state.changingPause).assertTrue();
      expect(state.begin(SessionAction.End)).assertFalse();
      expect(state.begin(SessionAction.Resume)).assertFalse();
      expect(state.progress).assertEqual('');
      state.hideProgress();
      callback();
      expect(state.progress).assertEqual('');
      expect(state.busy).assertTrue();
      state.finish();
      expect(state.busy).assertFalse();
    });

    it('slowResumeClearsWhenCaptureIsReady', 0, () => {
      const state = new SessionControl();
      state.begin(SessionAction.Resume, (task: () => void, _delay: number): number => { task(); return -1; });
      expect(state.progress).assertEqual('正在恢复收音…');
      state.hideProgress();
      expect(state.progress).assertEqual('');
      expect(state.begin(SessionAction.Pause)).assertFalse();
      state.finish();
      expect(state.begin(SessionAction.RetryStop)).assertTrue();
      expect(state.changingPause).assertFalse();
      state.finish();
    });

    it('staleProgressCannotOverwriteNextOperation', 0, () => {
      const state = new SessionControl();
      let old: () => void = (): void => {};
      state.begin(SessionAction.Resume, (task: () => void, _delay: number): number => { old = task; return -1; });
      state.finish();
      state.begin(SessionAction.Pause, (task: () => void, _delay: number): number => { task(); return -1; });
      old();
      expect(state.progress).assertEqual('正在暂停…');
      state.finish();
      expect(state.progress).assertEqual('');
    });

    it('savesChangedDraftOnceAndAllowsClear', 0, () => {
      expect(changedHotwords('  甲,乙 ', '')).assertEqual('甲,乙');
      expect(changedHotwords('  甲,乙 ', '甲,乙') === undefined).assertTrue();
      expect(changedHotwords(' ', '甲,乙')).assertEqual('');
      expect(hotwordSummary(' ')).assertEqual('未设置');
      expect(hotwordSummary('甲')).assertEqual('已设置');
    });

    it('mapsSpeechSwitchToMute', 0, () => {
      expect(needsMuteToggle(true, true)).assertTrue();
      expect(needsMuteToggle(false, false)).assertTrue();
      expect(needsMuteToggle(true, false)).assertFalse();
      expect(needsMuteToggle(false, true)).assertFalse();
    });
  });
}
