import { describe, expect, it } from '@ohos/hypium';
import { detectTextLanguage } from '../main/ets/ai/AiEngines';
import { ClauseSplitter } from '../main/ets/ai/ClauseSplitter';
import { HyMtPromptBuilder } from '../main/ets/ai/HyMtPromptBuilder';
import { SpeakerAssignOutcome, SpeakerTracker } from '../main/ets/ai/SpeakerTracker';
import {
  findLanguageOption,
  findSensitivityConfig,
  normalizeSourceLangLock,
  SubtitleRecord,
} from '../main/ets/model/InterpreterModels';

export default function coreLogicTest(): void {
  describe('OfflineInterpreterCoreLogic', () => {
    it('selfMultiAnchorAndGrayZoneResolution', 0, () => {
      const sens = findSensitivityConfig('STANDARD');
      const zhAnchor: Float32Array = new Float32Array([1, 0, 0, 0]);
      const enAnchor: Float32Array = new Float32Array([0, 1, 0, 0]);
      const probeEn: Float32Array = new Float32Array([0.1, 0.99, 0, 0]);

      // Bilingual multi-anchor picks max similarity (English anchor matches!)
      const maxSim: number | null = SpeakerTracker.maxAnchorSimilarity(probeEn, [zhAnchor, enAnchor]);
      expect(maxSim !== null && maxSim > 0.95).assertTrue();

      const decSelf = SpeakerTracker.decideSelfOrOther('en', 'zh', 2.4, maxSim, true, sens);
      expect(decSelf.role).assertEqual('SELF');
      expect(decSelf.shouldTranslate).assertFalse();

      // Gray zone uses LID tie-breaker
      const graySelf = SpeakerTracker.decideSelfOrOther('zh', 'zh', 2.0, 0.46, true, sens);
      expect(graySelf.role).assertEqual('SELF');
      expect(graySelf.shouldTranslate).assertFalse();

      const grayOther = SpeakerTracker.decideSelfOrOther('en', 'zh', 2.0, 0.46, true, sens);
      expect(grayOther.role).assertEqual('OTHER');
      expect(grayOther.shouldTranslate).assertTrue();
    });

    it('speakerTrackerFastTrackGatingAndSlowTrackAhcMerge', 0, () => {
      const tracker: SpeakerTracker = new SpeakerTracker(6, 1.2, 0.50, 0.38);
      const embA: Float32Array = new Float32Array([1, 0, 0, 0, 0, 0, 0, 0]);
      const embB: Float32Array = new Float32Array([0, 1, 0, 0, 0, 0, 0, 0]);
      const embC: Float32Array = new Float32Array([0, 0, 1, 0, 0, 0, 0, 0]);

      const r1: SpeakerAssignOutcome = tracker.assignOtherSpeaker(1, embA, 2.2, 0.0, false);
      expect(r1.speakerId).assertEqual('A');

      // Short / low-quality / heavy-overlap utterance must not create a new speaker
      const rShort: SpeakerAssignOutcome = tracker.assignOtherSpeaker(2, embC, 0.6, 0.0, true);
      expect(rShort.speakerId).assertEqual('A');
      expect(tracker.speakerCount()).assertEqual(1);

      const rOverlap: SpeakerAssignOutcome = tracker.assignOtherSpeaker(3, embC, 2.5, 0.45, false);
      expect(rOverlap.speakerId).assertEqual('A');
      expect(tracker.speakerCount()).assertEqual(1);

      const r2: SpeakerAssignOutcome = tracker.assignOtherSpeaker(4, embB, 2.2, 0.0, false);
      expect(r2.speakerId).assertEqual('B');
      expect(tracker.speakerCount()).assertEqual(2);

      // Rename + snapshot + merge + restore
      expect(tracker.renameSpeaker('A', 'Alex')).assertTrue();
      expect(tracker.displayNameFor('A')).assertEqual('Alex');

      const snap = tracker.snapshot();
      expect(tracker.mergeSpeakers('B', 'A')).assertTrue();
      expect(tracker.speakerCount()).assertEqual(1);

      tracker.restore(snap);
      expect(tracker.speakerCount()).assertEqual(2);
      expect(tracker.displayNameFor('A')).assertEqual('Alex');

      // Slow-track AHC auto-merge: simulate a drifted cluster that converges near A
      const trackerAhc: SpeakerTracker = new SpeakerTracker(6, 1.2, 0.72, 0.38);
      trackerAhc.assignOtherSpeaker(10, new Float32Array([1.0, 0.0, 0, 0]), 2.5, 0.0, false);
      // Cosine similarity ~0.64 < matchThreshold(0.72) -> splits temporarily, then AHC (>= 0.58) auto-merges!
      const splitRes: SpeakerAssignOutcome = trackerAhc.assignOtherSpeaker(
        11,
        new Float32Array([0.64, 0.768, 0, 0]),
        2.5,
        0.0,
        false
      );
      expect(splitRes.merges.length).assertEqual(1);
      expect(splitRes.speakerId).assertEqual('A');
      expect(trackerAhc.speakerCount()).assertEqual(1);
    });

    it('sameSpeakerFragmentContinuationMergesUnclosedTurn', 0, () => {
      const unclosed: SubtitleRecord = new SubtitleRecord(1, 'OTHER', 'zh', '我觉得这个方案其实', 'I think this plan', false, 'A');
      const closed: SubtitleRecord = new SubtitleRecord(2, 'OTHER', 'zh', '我觉得这个方案可以。', 'I think it works.', false, 'A');

      expect(SpeakerTracker.shouldMergeWithPrevious(unclosed, 'OTHER', 'A', 600)).assertTrue();
      expect(SpeakerTracker.shouldMergeWithPrevious(unclosed, 'OTHER', 'B', 600)).assertFalse();
      expect(SpeakerTracker.shouldMergeWithPrevious(unclosed, 'OTHER', 'A', 1500)).assertFalse();
      expect(SpeakerTracker.shouldMergeWithPrevious(closed, 'OTHER', 'A', 400)).assertFalse();
    });

    it('promptBuilderKeepsStaticPrefixFirstForLcpKvCache', 0, () => {
      const builder: HyMtPromptBuilder = new HyMtPromptBuilder(2, 260, 60000);
      const zh = findLanguageOption('zh');
      const direct: string = builder.buildDirectPrompt('Hello world.', zh);
      builder.recordTurn('We should ship on Friday.', '我们应该周五发布。', 1000, '说话人 A');
      const multi: string = builder.buildPrompt('I agree with him.', zh, 5000, '说话人 B');

      // Both single-speaker and multi-speaker prompts must start with the exact same static instruction
      const expectedPrefix: string = '请将以下文本翻译为中文，注意只需要输出翻译后的结果，不要输出说话人标签或额外解释。';
      expect(direct.indexOf(expectedPrefix)).assertEqual(0);
      expect(multi.indexOf(expectedPrefix)).assertEqual(0);
      expect(multi.indexOf('[说话人 A]') >= 0).assertTrue();
      expect(multi.indexOf('（当前发言：说话人 B）') >= 0).assertTrue();

      expect(builder.sanitizeOutput('[说话人 B]：我同意他的看法。', '说话人 B')).assertEqual('我同意他的看法。');
      expect(builder.sanitizeOutput('[Alex]: 我也同意。', 'Alex')).assertEqual('我也同意。');

      const expiredPrompt: string = builder.buildPrompt('Hello again.', zh, 70000, '说话人 A');
      expect(expiredPrompt.indexOf('【背景信息】') < 0).assertTrue();
    });

    it('textLidAndClauseSplitterWorkCorrectly', 0, () => {
      expect(detectTextLanguage('你好，今天开会吗？', 'auto')).assertEqual('zh');
      expect(detectTextLanguage('Hello everyone, let us begin.', 'auto')).assertEqual('en');
      expect(detectTextLanguage('おはようございます', 'auto')).assertEqual('ja');
      expect(detectTextLanguage('안녕하세요 반갑습니다', 'auto')).assertEqual('ko');
      expect(detectTextLanguage('你今日食咗饭未呀？', 'auto')).assertEqual('yue');
      expect(detectTextLanguage('Hello', 'ja')).assertEqual('ja');
      expect(normalizeSourceLangLock('JA')).assertEqual('ja');
      expect(normalizeSourceLangLock('unknown')).assertEqual('auto');

      const clauses: string[] = ClauseSplitter.splitForStreaming(
        '大家好，欢迎来到今天的鸿蒙原生架构评审会议。我们先看一下端侧延迟数据。'
      );
      expect(clauses.length).assertEqual(2);
      expect(ClauseSplitter.findReadyClauseEnd('你好世界，今天天气不错。', 0, 'zh') > 0).assertTrue();
    });
  });
}
