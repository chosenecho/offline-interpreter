import { describe, expect, it } from '@ohos/hypium';
import { detectTextLanguage } from '../main/ets/ai/AiEngines';
import { ClauseSplitter } from '../main/ets/ai/ClauseSplitter';
import { HyMtPromptBuilder } from '../main/ets/ai/HyMtPromptBuilder';
import { SpeakerAssignOutcome, SpeakerTracker } from '../main/ets/ai/SpeakerTracker';
import {
  findKokoroEnVoice,
  findKokoroZhVoice,
  findLanguageOption,
  findSensitivityConfig,
  InterpretationSessionMeta,
  KOKORO_EN_VOICES,
  KOKORO_ZH_VOICES,
  normalizeSourceLangLock,
  SessionGroupSection,
  StoredSessionPayload,
  SubtitleRecord,
} from '../main/ets/model/InterpreterModels';
import {
  buildExportFilename,
  deriveSmartSessionTitle,
  formatSessionDuration,
  formatSessionExport,
  groupSessionsByDate,
} from '../main/ets/model/SessionUtils';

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

    it('promptBuilderUsesDirectStaticPrefixForLcpKvCache', 0, () => {
      const builder: HyMtPromptBuilder = new HyMtPromptBuilder();
      const zh = findLanguageOption('zh');
      const fr = findLanguageOption('fr');
      const p1: string = builder.buildPrompt('Hello world.', zh);
      const p2: string = builder.buildPrompt('I agree with him.', zh);
      const pFr: string = builder.buildPrompt('Hello world.', fr);

      const expectedPrefix: string = '将以下文本翻译为中文，注意只需要输出翻译后的结果，不要额外解释：';
      expect(p1.indexOf(expectedPrefix)).assertEqual(0);
      expect(p2.indexOf(expectedPrefix)).assertEqual(0);
      expect(p1.indexOf('【背景信息】') < 0).assertTrue();
      expect(pFr.indexOf('将以下文本翻译为法语') === 0).assertTrue();

      expect(builder.sanitizeOutput('[说话人 B]：我同意他的看法。')).assertEqual('我同意他的看法。');
      expect(builder.sanitizeOutput('译文：我也同意。')).assertEqual('我也同意。');
    });

    it('textLidAndClauseSplitterWorkCorrectly', 0, () => {
      expect(detectTextLanguage('你好，今天开会吗？', 'auto')).assertEqual('zh');
      expect(detectTextLanguage('Hello everyone, let us begin.', 'auto')).assertEqual('en');
      expect(detectTextLanguage('おはようございます', 'auto')).assertEqual('ja');
      expect(detectTextLanguage('안녕하세요 반갑습니다', 'auto')).assertEqual('ko');
      expect(detectTextLanguage('Hello', 'ja')).assertEqual('ja');
      expect(normalizeSourceLangLock('FR')).assertEqual('fr');
      expect(normalizeSourceLangLock('DE')).assertEqual('de');
      expect(normalizeSourceLangLock('unknown')).assertEqual('auto');

      const clauses: string[] = ClauseSplitter.splitForStreaming(
        '大家好，欢迎来到今天的鸿蒙原生架构评审会议。我们先看一下端侧延迟数据。'
      );
      expect(clauses.length).assertEqual(2);
      expect(ClauseSplitter.findReadyClauseEnd('你好世界，今天天气不错。', 0, 'zh') > 0).assertTrue();
    });

    it('sessionSmartTitleGroupingAndExportWorkCorrectly', 0, () => {
      // 1. Smart title skips filler utterances
      const subs: SubtitleRecord[] = [
        new SubtitleRecord(1, 'OTHER', 'en', 'Um...', '嗯', false, 'A'),
        new SubtitleRecord(2, 'OTHER', 'en', 'Okay.', '好的。', false, 'A'),
        new SubtitleRecord(3, 'OTHER', 'en', 'Let us review Q4 budget.', '我们来评审第四季度预算方案。', false, 'A'),
      ];
      expect(deriveSmartSessionTitle(subs, 1700000000000)).assertEqual('我们来评审第四季度预算方案。');

      // 2. Duration formatting
      expect(formatSessionDuration(0)).assertEqual('');
      expect(formatSessionDuration(45)).assertEqual('45秒');
      expect(formatSessionDuration(125)).assertEqual('02:05');
      expect(formatSessionDuration(3661)).assertEqual('1:01:01');

      // 3. Date grouping (今天 / 昨天 / 近 7 天 / 更早)
      const nowMs: number = new Date(2026, 4, 15, 14, 0, 0).getTime();
      const dayMs: number = 24 * 60 * 60 * 1000;
      const sampleSessions: InterpretationSessionMeta[] = [
        {
          id: 's1', title: '今天会议', createdAtMs: nowMs - 1000, updatedAtMs: nowMs - 1000,
          targetLangCode: 'zh', itemCount: 5, previewText: 'a', durationSec: 60,
        },
        {
          id: 's2', title: '昨天会议', createdAtMs: nowMs - dayMs, updatedAtMs: nowMs - dayMs,
          targetLangCode: 'en', itemCount: 3, previewText: 'b', durationSec: 30,
        },
        {
          id: 's3', title: '三天前', createdAtMs: nowMs - 3 * dayMs, updatedAtMs: nowMs - 3 * dayMs,
          targetLangCode: 'ja', itemCount: 2, previewText: 'c', durationSec: 20,
        },
        {
          id: 's4', title: '上个月', createdAtMs: nowMs - 20 * dayMs, updatedAtMs: nowMs - 20 * dayMs,
          targetLangCode: 'zh', itemCount: 8, previewText: 'd', durationSec: 200,
        },
      ];
      const groups: SessionGroupSection[] = groupSessionsByDate(sampleSessions, nowMs);
      expect(groups.length).assertEqual(4);
      expect(groups[0].label).assertEqual('今天');
      expect(groups[1].label).assertEqual('昨天');
      expect(groups[2].label).assertEqual('近 7 天');
      expect(groups[3].label).assertEqual('更早');

      // 4. Export formatting & filename sanitization
      const payload: StoredSessionPayload = {
        meta: sampleSessions[0],
        subtitles: [
          {
            id: 1, role: 'OTHER', detectedLang: 'en',
            originalText: 'Good morning.', translatedText: '早上好。',
            speakerId: 'A', timestampMs: nowMs,
          },
          {
            id: 2, role: 'SELF', detectedLang: 'zh',
            originalText: '我们开始吧。', translatedText: null,
            speakerId: null, timestampMs: nowMs + 5000,
          },
        ],
        speakers: [
          { id: 'A', defaultLabel: '说话人 A', customName: 'Alex', colorIndex: 0, sampleCount: 1 },
        ],
      };
      expect(formatSessionExport(payload, 'TRANSLATION_ONLY')).assertEqual('早上好。\n\n我们开始吧。');
      const bi: string = formatSessionExport(payload, 'BILINGUAL');
      expect(bi.indexOf('Alex：Good morning.\n译文：早上好。') >= 0).assertTrue();
      const md: string = formatSessionExport(payload, 'MARKDOWN_FULL');
      expect(md.indexOf('# 今天会议') === 0).assertTrue();
      expect(md.indexOf('时长：01:00') > 0).assertTrue();
      expect(buildExportFilename('Q4/预算:评审?', 'md')).assertEqual('Q4_预算_评审_.md');
    });

    it('kokoroVoiceCatalogAndLanguageTtsFlagsAreConsistent', 0, () => {
      expect(KOKORO_ZH_VOICES.length).assertEqual(8);
      expect(KOKORO_EN_VOICES.length).assertEqual(3);
      expect(findKokoroZhVoice('zf_001').sid).assertEqual(3);
      expect(findKokoroZhVoice('zm_010').sid).assertEqual(59);
      expect(findKokoroZhVoice('invalid_id').id).assertEqual('zf_001');
      expect(findKokoroEnVoice('af_maple').sid).assertEqual(0);
      expect(findKokoroEnVoice('bf_vale').sid).assertEqual(2);
      expect(findKokoroEnVoice('invalid_id').id).assertEqual('af_maple');

      expect(findLanguageOption('zh').supportsTts).assertTrue();
      expect(findLanguageOption('en').supportsTts).assertTrue();
      expect(findLanguageOption('ja').supportsTts).assertFalse();
    });
  });
}
