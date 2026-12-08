import { describe, expect, it } from '@ohos/hypium';
import { ClauseSplitter } from '../main/ets/ai/ClauseSplitter';
import { HyMtPromptBuilder } from '../main/ets/ai/HyMtPromptBuilder';
import { OnlineSpeakerClusterer } from '../main/ets/ai/OnlineSpeakerClusterer';
import { SpeakerDecisionEngine } from '../main/ets/ai/SpeakerDecisionEngine';
import { findLanguageOption, findSensitivityConfig } from '../main/ets/model/InterpreterModels';

export default function coreLogicTest(): void {
  describe('OfflineInterpreterCoreLogic', () => {
    it('selfHighSimilaritySkipsTranslation', 0, () => {
      const sens = findSensitivityConfig('STANDARD');
      const dec = SpeakerDecisionEngine.decide('en', 'zh', 2.4, 0.72, true, sens);
      expect(dec.role).assertEqual('SELF');
      expect(dec.shouldTranslate).assertFalse();
    });

    it('grayZoneUsesLidToResolve', 0, () => {
      const sens = findSensitivityConfig('STANDARD');
      const selfDec = SpeakerDecisionEngine.decide('zh', 'zh', 2.0, 0.46, true, sens);
      expect(selfDec.role).assertEqual('SELF');
      expect(selfDec.shouldTranslate).assertFalse();

      const otherDec = SpeakerDecisionEngine.decide('en', 'zh', 2.0, 0.46, true, sens);
      expect(otherDec.role).assertEqual('OTHER');
      expect(otherDec.shouldTranslate).assertTrue();
    });

    it('onlineSpeakerClustererEnforcesCapShortUtteranceRenameMergeUndo', 0, () => {
      const clusterer: OnlineSpeakerClusterer = new OnlineSpeakerClusterer(6, 1.2, 0.50, 0.38);
      const embA: Float32Array = new Float32Array([1, 0, 0, 0, 0, 0, 0, 0]);
      const embB: Float32Array = new Float32Array([0, 1, 0, 0, 0, 0, 0, 0]);
      const embC: Float32Array = new Float32Array([0, 0, 1, 0, 0, 0, 0, 0]);

      const idA: string | null = clusterer.assignSpeaker(embA, 2.0);
      expect(idA).assertEqual('A');

      // Short utterance (< 1.2s) with unrelated embedding must not create a new speaker
      const shortAssigned: string | null = clusterer.assignSpeaker(embC, 0.6);
      expect(shortAssigned).assertEqual('A');
      expect(clusterer.speakerCount()).assertEqual(1);

      const idB: string | null = clusterer.assignSpeaker(embB, 2.2);
      expect(idB).assertEqual('B');
      expect(clusterer.speakerCount()).assertEqual(2);

      // Rename + snapshot + merge + restore
      expect(clusterer.renameSpeaker('A', 'Alex')).assertTrue();
      expect(clusterer.displayNameFor('A')).assertEqual('Alex');

      const snap = clusterer.snapshot();
      expect(clusterer.mergeSpeakers('B', 'A')).assertTrue();
      expect(clusterer.speakerCount()).assertEqual(1);

      clusterer.restore(snap);
      expect(clusterer.speakerCount()).assertEqual(2);
      expect(clusterer.displayNameFor('A')).assertEqual('Alex');
    });

    it('promptBuilderInjectsSpeakerAndSanitizesEchoedPrefix', 0, () => {
      const builder: HyMtPromptBuilder = new HyMtPromptBuilder(2, 260, 60000);
      const zh = findLanguageOption('zh');
      builder.recordTurn('We should ship on Friday.', '我们应该周五发布。', 1000, '说话人 A');
      const prompt: string = builder.buildPrompt('I agree with him.', zh, 5000, '说话人 B');
      expect(prompt.indexOf('[说话人 A]') >= 0).assertTrue();
      expect(prompt.indexOf('（当前发言：说话人 B）') >= 0).assertTrue();

      const cleaned: string = builder.sanitizeOutput('[说话人 B]：我同意他的看法。', '说话人 B');
      expect(cleaned).assertEqual('我同意他的看法。');

      const customCleaned: string = builder.sanitizeOutput('[Alex]: 我也同意。', 'Alex');
      expect(customCleaned).assertEqual('我也同意。');

      // Context expires after 60s
      const expiredPrompt: string = builder.buildPrompt('Hello again.', zh, 70000, '说话人 A');
      expect(expiredPrompt.indexOf('【背景信息】') < 0).assertTrue();
    });

    it('clauseSplitterSplitsStreamingClauses', 0, () => {
      const clauses: string[] = ClauseSplitter.splitForStreaming(
        '大家好，欢迎来到今天的鸿蒙原生架构评审会议。我们先看一下端侧延迟数据。'
      );
      expect(clauses.length).assertEqual(2);
      expect(clauses[0].indexOf('评审会议') >= 0).assertTrue();
    });
  });
}
