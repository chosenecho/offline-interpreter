import { describe, expect, it } from '@ohos/hypium';
import { NativeTranslateResult } from 'liboffline_ai_napi.so';
import { RunStamp, SpeakerAnalysis, SpeakerClusterOutcome, SpeechSegment, Transcript, TranslationChunk } from '../main/ets/ai/contracts/PipelineTypes';
import { detectTextLanguage } from '../main/ets/ai/layers/asr/TextLanguage';
import { NeuralSegmenterLike, SegmenterOutput } from '../main/ets/ai/layers/segmentation/NeuralSegmenter';
import { SegmentationLayer } from '../main/ets/ai/layers/segmentation/SegmentationLayer';
import { VadWatchdog, WatchdogTickResult } from '../main/ets/ai/layers/segmentation/VadWatchdog';
import { SelfVoiceMatcher } from '../main/ets/ai/layers/speaker/SelfVoiceMatcher';
import { SpeakerClusterer } from '../main/ets/ai/layers/speaker/SpeakerClusterer';
import { HyMtPromptBuilder } from '../main/ets/ai/layers/translation/HyMtPromptBuilder';
import { TranslationBackendLike, TranslationLayer } from '../main/ets/ai/layers/translation/TranslationLayer';
import { ClauseSplitter } from '../main/ets/ai/layers/tts/ClauseSplitter';
import { TtsSynthesisBackend } from '../main/ets/ai/layers/tts/TtsEngine';
import { TtsLayer } from '../main/ets/ai/layers/tts/TtsLayer';
import { RoutingPolicy } from '../main/ets/ai/orchestration/RoutingPolicy';
import { CommitTurnResult, TranscriptAssembler } from '../main/ets/ai/orchestration/TranscriptAssembler';
import { OfflineModelManager } from '../main/ets/download/OfflineModelManager';
import {
  findForeignVoice,
  findLanguageOption,
  findSensitivityConfig,
  findZhVoice,
  InterpretationSessionMeta,
  isSupertonicSupportedLang,
  LanguageOption,
  normalizeSourceLangLock,
  SessionGroupSection,
  StoredSessionPayload,
  SubtitleRecord,
  SUPERTONIC_VOICES,
  TtsVoiceOption,
  ZH_CORE_VOICES,
} from '../main/ets/model/InterpreterModels';
import {
  buildExportFilename,
  deriveSmartSessionTitle,
  formatSessionDuration,
  formatSessionExport,
  groupSessionsByDate,
} from '../main/ets/model/SessionUtils';
import { AudioRouteController } from '../main/ets/system/AudioRouteController';

class FakeNeuralSegmenter implements NeuralSegmenterLike {
  private readonly ready: boolean;

  constructor(ready: boolean) {
    this.ready = ready;
  }

  isReady(): boolean {
    return this.ready;
  }

  getBackendLabel(): string {
    return this.ready ? 'FakeNeuralSegmenter' : '未加载（纯 VAD 回退）';
  }

  async init(_modelManager: OfflineModelManager): Promise<void> {}

  async segment(samples: Float32Array, _streamingProbe: boolean): Promise<SegmenterOutput | null> {
    return {
      turns: [{
        samples: samples.slice(),
        cleanMask: new Uint8Array(Math.max(1, Math.floor(samples.length / 270))).fill(1),
        frameHopSamples: 270,
        cleanDurationSec: samples.length / 16000.0,
        overlapRatio: 0,
        capturedAtMs: Date.now(),
      }],
      cutSample: samples.length,
    };
  }

  release(): void {}
}

class FakeTtsBackend implements TtsSynthesisBackend {
  public spokenClauses: string[] = [];

  setOnPlaybackModelPending(_listener: () => void): void {}
  getBackendLabel(): string { return 'FakeTts'; }
  isReady(): boolean { return true; }
  isSupertonicLoaded(): boolean { return true; }
  isReadyForLang(_langCode: string): boolean { return true; }
  setVoices(_zhPerson: number, _foreignSid: number): void {}
  async initialize(_modelManager: OfflineModelManager): Promise<void> {}

  async streamSynthesizeAndPlay(
    text: string,
    _targetLang: LanguageOption,
    _speed: number,
    _routeCtrl: AudioRouteController | null,
    _onFirstAudioByte?: () => void,
    _manual: boolean = false
  ): Promise<boolean> {
    this.spokenClauses.push(text);
    return true;
  }

  async previewVoice(
    _voice: TtsVoiceOption,
    _speed: number,
    _routeCtrl: AudioRouteController | null
  ): Promise<boolean> {
    return true;
  }

  release(): void {}
}

class FakeTranslationBackend implements TranslationBackendLike {
  public seenPrompts: string[] = [];
  private callCount: number = 0;

  isReady(): boolean { return true; }
  getBackendLabel(): string { return 'FakeMT'; }
  async init(_modelManager: OfflineModelManager): Promise<void> {}

  async translatePrompt(prompt: string, onPiece: (piece: string) => void): Promise<NativeTranslateResult> {
    this.seenPrompts.push(prompt);
    this.callCount++;
    let reply: string = '英伟达五月销售额。';
    if (this.callCount === 2) {
      // Simulate context echo explosion to exercise direct fallback retry
      reply = '前文参考：Nvidia sales in May.';
    } else if (this.callCount === 3) {
      reply = '还有超高速公司。';
    }
    onPiece(reply);
    return {
      text: reply,
      prefillMs: 12,
      decodeMs: 40,
      promptTokens: 24,
      cachedTokens: 16,
      genTokens: 8,
      totalMs: 52,
      backend: 'FakeMT',
      errorMessage: '',
    };
  }

  release(): void {}
}

function makeTestStamp(capture: number = 1): RunStamp {
  return {
    run: { sessionId: 'test_session', epoch: 1 },
    records: 0,
    capture: capture,
    playback: 0,
  };
}

export default function coreLogicTest(): void {
  describe('OfflineInterpreterCoreLogic', () => {
    it('selfMultiAnchorAndGrayZoneResolution', 0, () => {
      const sens = findSensitivityConfig('STANDARD');
      const zhAnchor: Float32Array = new Float32Array([1, 0, 0, 0]);
      const enAnchor: Float32Array = new Float32Array([0, 1, 0, 0]);
      const probeEn: Float32Array = new Float32Array([0.1, 0.99, 0, 0]);

      const maxSim: number | null = SelfVoiceMatcher.maxAnchorSimilarity(probeEn, [zhAnchor, enAnchor]);
      expect(maxSim !== null && maxSim > 0.95).assertTrue();

      const decSelf = RoutingPolicy.decideFromFields('en', 'zh', 2.4, maxSim, true, sens);
      expect(decSelf.role).assertEqual('SELF');
      expect(decSelf.shouldTranslate).assertFalse();

      const graySelf = RoutingPolicy.decideFromFields('zh', 'zh', 2.0, 0.46, true, sens);
      expect(graySelf.role).assertEqual('SELF');
      expect(graySelf.shouldTranslate).assertFalse();

      const grayOther = RoutingPolicy.decideFromFields('en', 'zh', 2.0, 0.46, true, sens);
      expect(grayOther.role).assertEqual('OTHER');
      expect(grayOther.shouldTranslate).assertTrue();
    });

    it('speakerTrackerFastTrackGatingAndSlowTrackAhcMerge', 0, () => {
      const tracker: SpeakerClusterer = new SpeakerClusterer(6, 1.2, 0.58, 0.44);
      const embA: Float32Array = new Float32Array([1, 0, 0, 0, 0, 0, 0, 0]);
      const embB: Float32Array = new Float32Array([0, 1, 0, 0, 0, 0, 0, 0]);
      const embC: Float32Array = new Float32Array([0, 0, 1, 0, 0, 0, 0, 0]);

      const r1: SpeakerClusterOutcome = tracker.assignOtherSpeaker(1, embA, 2.2, 0.0, false);
      expect(r1.speakerId).assertEqual('A');

      const rShort: SpeakerClusterOutcome = tracker.assignOtherSpeaker(2, embC, 0.6, 0.0, true);
      expect(rShort.speakerId).assertEqual('A');
      expect(tracker.speakerCount()).assertEqual(1);

      const rOverlap: SpeakerClusterOutcome = tracker.assignOtherSpeaker(3, embC, 2.5, 0.45, false);
      expect(rOverlap.speakerId).assertEqual('A');
      expect(tracker.speakerCount()).assertEqual(1);

      const r2: SpeakerClusterOutcome = tracker.assignOtherSpeaker(4, embB, 2.2, 0.0, false);
      expect(r2.speakerId).assertEqual('B');
      expect(tracker.speakerCount()).assertEqual(2);

      // Two distinct speakers with cosine 0.52 (< 0.58 matchThreshold, < 0.66 AHC) stay distinct A and B
      const distinctTracker: SpeakerClusterer = new SpeakerClusterer(6, 1.2, 0.58, 0.44);
      distinctTracker.assignOtherSpeaker(20, new Float32Array([1, 0, 0, 0]), 2.2, 0.0, false);
      const dRes: SpeakerClusterOutcome = distinctTracker.assignOtherSpeaker(
        21,
        new Float32Array([0.52, Math.sqrt(1 - 0.52 * 0.52), 0, 0]),
        2.2,
        0.0,
        false
      );
      expect(dRes.speakerId).assertEqual('B');
      expect(distinctTracker.speakerCount()).assertEqual(2);

      expect(tracker.renameSpeaker('A', 'Alex')).assertTrue();
      expect(tracker.displayNameFor('A')).assertEqual('Alex');

      const snap = tracker.snapshot();
      expect(tracker.mergeSpeakers('B', 'A')).assertTrue();
      expect(tracker.speakerCount()).assertEqual(1);

      tracker.restore(snap);
      expect(tracker.speakerCount()).assertEqual(2);
      expect(tracker.displayNameFor('A')).assertEqual('Alex');

      const trackerAhc: SpeakerClusterer = new SpeakerClusterer(6, 1.2, 0.78, 0.44);
      trackerAhc.assignOtherSpeaker(10, new Float32Array([1.0, 0.0, 0, 0]), 2.5, 0.0, false);
      const splitRes: SpeakerClusterOutcome = trackerAhc.assignOtherSpeaker(
        11,
        new Float32Array([0.68, Math.sqrt(1 - 0.68 * 0.68), 0, 0]),
        2.5,
        0.0,
        false
      );
      expect(splitRes.revisions.length).assertEqual(1);
      expect(splitRes.speakerId).assertEqual('A');
      expect(trackerAhc.speakerCount()).assertEqual(1);
    });

    it('sameSpeakerFragmentContinuationMergesUnclosedTurn', 0, () => {
      const unclosed: SubtitleRecord = new SubtitleRecord(1, 'OTHER', 'zh', '我觉得这个方案其实', 'I think this plan', false, 'A');
      const closed: SubtitleRecord = new SubtitleRecord(2, 'OTHER', 'zh', '我觉得这个方案可以。', 'I think it works.', false, 'A');

      expect(TranscriptAssembler.shouldMergeWithPrevious(unclosed, 'OTHER', 'A', 600)).assertTrue();
      expect(TranscriptAssembler.shouldMergeWithPrevious(unclosed, 'OTHER', 'B', 600)).assertFalse();
      expect(TranscriptAssembler.shouldMergeWithPrevious(unclosed, 'OTHER', 'A', 1500)).assertFalse();
      expect(TranscriptAssembler.shouldMergeWithPrevious(closed, 'OTHER', 'A', 400)).assertFalse();
    });

    it('promptBuilderUsesDirectStaticPrefixForLcpKvCache', 0, () => {
      const builder: HyMtPromptBuilder = new HyMtPromptBuilder();
      const zh = findLanguageOption('zh');
      const fr = findLanguageOption('fr');
      const p1: string = builder.buildPrompt('Hello world.', zh, 1000);
      builder.recordSourceOnly('Hello world.', 1000);
      const p2: string = builder.buildPrompt('I agree with him.', zh, 2000);
      const pFr: string = builder.buildDirectPrompt('Hello world.', fr);

      const expectedPrefix: string = '将以下文本翻译为中文，注意只需要输出翻译后的结果，不要额外解释';
      expect(p1.indexOf(`${expectedPrefix}：`)).assertEqual(0);
      expect(p1.indexOf('前文参考') < 0).assertTrue();
      expect(p2.indexOf(`${expectedPrefix}。`)).assertEqual(0);
      expect(p2.indexOf('前文参考（仅作语境，勿译）：\nHello world.') > 0).assertTrue();
      expect(p2.indexOf('待翻译文本：\nI agree with him.') > 0).assertTrue();
      expect(pFr.indexOf('将以下文本翻译为法语') === 0).assertTrue();

      builder.clear();
      const pAfterClear: string = builder.buildPrompt('Fresh topic.', zh, 3000);
      expect(pAfterClear.indexOf(`${expectedPrefix}：`)).assertEqual(0);
      expect(pAfterClear.indexOf('前文参考') < 0).assertTrue();

      expect(builder.sanitizeOutput('[说话人 B]：我同意他的看法。')).assertEqual('我同意他的看法。');
      expect(builder.sanitizeOutput('待翻译文本：我也同意。')).assertEqual('我也同意。');
      expect(builder.sanitizeOutput('译文：我也同意。')).assertEqual('我也同意。');
    });

    it('textLidAndClauseSplitterWorkCorrectly', 0, () => {
      expect(detectTextLanguage('你好，今天开会吗？', 'auto')).assertEqual('zh');
      expect(detectTextLanguage('今天下午三点开会', 'auto')).assertEqual('zh');
      expect(detectTextLanguage('Hello everyone, let us begin.', 'auto')).assertEqual('en');
      expect(detectTextLanguage('Nvidia sales records in May', 'auto')).assertEqual('en');
      expect(detectTextLanguage('おはようございます', 'auto')).assertEqual('ja');
      expect(detectTextLanguage('안녕하세요 반갑습니다', 'auto')).assertEqual('ko');
      expect(detectTextLanguage('Hello', 'ja')).assertEqual('ja');
      expect(normalizeSourceLangLock('FR')).assertEqual('fr');
      expect(normalizeSourceLangLock('DE')).assertEqual('de');
      expect(normalizeSourceLangLock('unknown')).assertEqual('auto');
      expect(TranscriptAssembler.joinOriginalText('put them on the.', 'sell list')).assertEqual('put them on the. sell list');
      expect(TranscriptAssembler.joinOriginalText('今天下午', '三点开会')).assertEqual('今天下午三点开会');

      const clauses: string[] = ClauseSplitter.splitForStreaming(
        '大家好，欢迎来到今天的鸿蒙原生架构评审会议。我们先看一下端侧延迟数据。'
      );
      expect(clauses.length).assertEqual(2);
      expect(ClauseSplitter.splitForStreaming('苹果、香蕉、橘子，还有西瓜、葡萄。').length).assertEqual(1);
      expect(ClauseSplitter.findReadyClauseEnd('苹果、香蕉、橘子，很好吃', 0, 'zh')).assertEqual(-1);
      expect(ClauseSplitter.findReadyClauseEnd('你好世界，今天天气不错。', 0, 'zh') > 0).assertTrue();
    });

    it('sessionSmartTitleGroupingAndExportWorkCorrectly', 0, () => {
      const subs: SubtitleRecord[] = [
        new SubtitleRecord(1, 'OTHER', 'en', 'Um...', '嗯', false, 'A'),
        new SubtitleRecord(2, 'OTHER', 'en', 'Okay.', '好的。', false, 'A'),
        new SubtitleRecord(3, 'OTHER', 'en', 'Let us review Q4 budget.', '我们来评审第四季度预算方案。', false, 'A'),
      ];
      expect(deriveSmartSessionTitle(subs, 1700000000000)).assertEqual('我们来评审第四季度预算方案。');

      expect(formatSessionDuration(0)).assertEqual('');
      expect(formatSessionDuration(45)).assertEqual('45秒');
      expect(formatSessionDuration(125)).assertEqual('02:05');
      expect(formatSessionDuration(3661)).assertEqual('1:01:01');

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

    it('supertonicAndCoreSpeechVoiceCatalogAndLanguageTtsFlagsAreConsistent', 0, () => {
      expect(ZH_CORE_VOICES.length).assertEqual(2);
      expect(SUPERTONIC_VOICES.length).assertEqual(10);
      expect(findZhVoice('zh_xiaoshan').sid).assertEqual(13);
      expect(findZhVoice('zh_feizhe').sid).assertEqual(21);
      expect(findZhVoice('invalid_id').id).assertEqual('zh_xiaoshan');
      expect(findForeignVoice('st_f1').sid).assertEqual(0);
      expect(findForeignVoice('st_m1').sid).assertEqual(5);
      expect(findForeignVoice('invalid_id').id).assertEqual('st_f1');

      expect(findLanguageOption('zh').supportsTts).assertTrue();
      expect(findLanguageOption('en').supportsTts).assertTrue();
      expect(findLanguageOption('ja').supportsTts).assertTrue();
      expect(findLanguageOption('ko').supportsTts).assertTrue();
      expect(findLanguageOption('vi').supportsTts).assertTrue();
      expect(findLanguageOption('th').supportsTts).assertFalse();
      expect(isSupertonicSupportedLang('ja')).assertTrue();
      expect(isSupertonicSupportedLang('zh')).assertFalse();
      expect(isSupertonicSupportedLang('th')).assertFalse();
    });

    it('segmentationLayerSyntheticPcmAndPauseTail', 0, async () => {
      const stamp: RunStamp = makeTestStamp(1);
      const voiceFrame: Float32Array = new Float32Array(3200).fill(0.2);
      const silenceFrame: Float32Array = new Float32Array(3200).fill(0);

      // 1. Fallback mode (neural segmenter not ready)
      const fallbackLayer: SegmentationLayer = new SegmentationLayer(new VadWatchdog(), new FakeNeuralSegmenter(false));
      const fallbackEmitted: SpeechSegment[] = [];
      for (let i = 0; i < 3; i++) {
        fallbackLayer.acceptFrame(voiceFrame, stamp, false, (): boolean => true, (): boolean => true, (seg: SpeechSegment): void => {
          fallbackEmitted.push(seg);
        });
      }
      for (let i = 0; i < 4; i++) {
        fallbackLayer.acceptFrame(silenceFrame, stamp, false, (): boolean => true, (): boolean => true, (seg: SpeechSegment): void => {
          fallbackEmitted.push(seg);
        });
      }
      expect(fallbackEmitted.length).assertEqual(1);
      expect(fallbackEmitted[0].cause).assertEqual('silence');
      expect(fallbackEmitted[0].pauseTail).assertFalse();

      // Pause tail in fallback mode
      fallbackLayer.acceptFrame(voiceFrame, stamp, false, (): boolean => true, (): boolean => true, (seg: SpeechSegment): void => {
        fallbackEmitted.push(seg);
      });
      fallbackLayer.acceptFrame(voiceFrame, stamp, false, (): boolean => true, (): boolean => true, (seg: SpeechSegment): void => {
        fallbackEmitted.push(seg);
      });
      fallbackLayer.drainPauseTail(stamp, (): boolean => true, (): boolean => true, (seg: SpeechSegment): void => {
        fallbackEmitted.push(seg);
      });
      expect(fallbackEmitted.length).assertEqual(2);
      expect(fallbackEmitted[1].cause).assertEqual('pause');
      expect(fallbackEmitted[1].pauseTail).assertTrue();

      // 2. Neural mode with FakeNeuralSegmenter
      const neuralLayer: SegmentationLayer = new SegmentationLayer(new VadWatchdog(), new FakeNeuralSegmenter(true));
      const neuralEmitted: SpeechSegment[] = [];
      for (let i = 0; i < 3; i++) {
        neuralLayer.acceptFrame(voiceFrame, stamp, true, (): boolean => true, (): boolean => true, (seg: SpeechSegment): void => {
          neuralEmitted.push(seg);
        });
      }
      for (let i = 0; i < 4; i++) {
        neuralLayer.acceptFrame(silenceFrame, stamp, true, (): boolean => true, (): boolean => true, (seg: SpeechSegment): void => {
          neuralEmitted.push(seg);
        });
      }
      await neuralLayer.waitIdle();
      expect(neuralEmitted.length).assertEqual(1);
      expect(neuralEmitted[0].cause).assertEqual('silence');
      expect(neuralEmitted[0].cleanMask.length > 0).assertTrue();

      // 3. 10s valley split avoids mid-speech chop
      const watchdog: VadWatchdog = new VadWatchdog();
      let maxLenTick: WatchdogTickResult = { flushAudio: null, probeAudio: null };
      // 8.0s voiced (40 * 3200 = 128000 samples)
      for (let i = 0; i < 40; i++) {
        watchdog.acceptWatchdogFrame(voiceFrame, false);
      }
      // 0.4s silence valley (2 * 3200 = 6400 samples, < 0.65s minSilence so no silence flush yet)
      watchdog.acceptWatchdogFrame(silenceFrame, false);
      watchdog.acceptWatchdogFrame(silenceFrame, false);
      // 2.0s voiced -> crosses MAX_RING_SAMPLES (160000) -> splits at valley!
      for (let i = 0; i < 10; i++) {
        const t: WatchdogTickResult = watchdog.acceptWatchdogFrame(voiceFrame, false);
        if (t.flushAudio !== null) {
          maxLenTick = t;
          break;
        }
      }
      expect(maxLenTick.flushAudio !== null).assertTrue();
      expect(maxLenTick.flushCause).assertEqual('maxLength');
      expect((maxLenTick.flushAudio !== null ? maxLenTick.flushAudio.length : 0) < 160000).assertTrue();
    });

    it('transcriptAssemblerHoldMergeAndSpeakerSwitchFlush', 0, () => {
      const zh = findLanguageOption('zh');
      const sens = findSensitivityConfig('STANDARD');
      const stamp: RunStamp = makeTestStamp(1);
      const assembler: TranscriptAssembler = new TranscriptAssembler(500);

      // 1. Unclosed fragment from Speaker A is held instead of translated prematurely
      const decOther = RoutingPolicy.decideFromFields('en', 'zh', 1.5, 0.1, true, sens, false);
      const t1: Transcript = {
        segmentId: 1, text: 'put them on the', partial: false,
        lang: 'en', langBasis: 'tentative', backend: 'test', asrMs: 120,
      };
      const c1: CommitTurnResult = assembler.commitTurn({
        itemId: 1, transcript: t1, decision: decOther, speakerId: 'A',
        stamp: stamp, targetLang: zh, turnDurMs: 1200, turnCapturedAtMs: 10000, speakerMs: 30, pauseTail: false,
      });
      expect(c1.emitted === null).assertTrue();
      expect(c1.flushedHeld === null).assertTrue();

      // 2. Same-speaker closed follow-up merges into 1 bubble and emits 1 full Utterance
      const t2: Transcript = {
        segmentId: 2, text: 'sell list in June.', partial: false,
        lang: 'en', langBasis: 'tentative', backend: 'test', asrMs: 140,
      };
      const c2: CommitTurnResult = assembler.commitTurn({
        itemId: 2, transcript: t2, decision: decOther, speakerId: 'A',
        stamp: stamp, targetLang: zh, turnDurMs: 1000, turnCapturedAtMs: 11200, speakerMs: 25, pauseTail: false,
      });
      expect(c2.emitted !== null).assertTrue();
      expect(c2.emitted !== null ? c2.emitted.text : '').assertEqual('put them on the sell list in June.');
      expect(c2.emitted !== null ? c2.emitted.asrMs : 0).assertEqual(260);
      expect(assembler.getSubtitles().length).assertEqual(1);

      // 3. Unclosed turn from A followed by B flushes A immediately before B
      const t3: Transcript = {
        segmentId: 3, text: 'We investigated', partial: false,
        lang: 'en', langBasis: 'tentative', backend: 'test', asrMs: 100,
      };
      const c3: CommitTurnResult = assembler.commitTurn({
        itemId: 3, transcript: t3, decision: decOther, speakerId: 'A',
        stamp: stamp, targetLang: zh, turnDurMs: 900, turnCapturedAtMs: 13000, speakerMs: 20, pauseTail: false,
      });
      expect(c3.emitted === null).assertTrue();

      const t4: Transcript = {
        segmentId: 4, text: 'Yes sir.', partial: false,
        lang: 'en', langBasis: 'tentative', backend: 'test', asrMs: 80,
      };
      const c4: CommitTurnResult = assembler.commitTurn({
        itemId: 4, transcript: t4, decision: decOther, speakerId: 'B',
        stamp: stamp, targetLang: zh, turnDurMs: 700, turnCapturedAtMs: 13900, speakerMs: 20, pauseTail: false,
      });
      expect(c4.flushedHeld !== null).assertTrue();
      expect(c4.flushedHeld !== null ? c4.flushedHeld.text : '').assertEqual('We investigated');
      expect(c4.emitted !== null).assertTrue();
      expect(c4.emitted !== null ? c4.emitted.text : '').assertEqual('Yes sir.');

      // 4. Pause tail flushes without holding
      const t5: Transcript = {
        segmentId: 5, text: 'Tail fragment', partial: false,
        lang: 'en', langBasis: 'tentative', backend: 'test', asrMs: 70,
      };
      const c5: CommitTurnResult = assembler.commitTurn({
        itemId: 5, transcript: t5, decision: decOther, speakerId: 'B',
        stamp: stamp, targetLang: zh, turnDurMs: 700, turnCapturedAtMs: 17000, speakerMs: 20, pauseTail: true,
      });
      expect(c5.emitted !== null).assertTrue();
      assembler.cancelHeld();
    });

    it('ttsLayerConsumesTranslationChunksAndSplitsClauses', 0, async () => {
      const fakeTts: FakeTtsBackend = new FakeTtsBackend();
      const ttsLayer: TtsLayer = new TtsLayer(null, fakeTts);
      const zh = findLanguageOption('zh');
      const stamp: RunStamp = makeTestStamp(1);

      ttsLayer.onTranslationChunk(
        { utteranceId: 1, recordId: 1, text: '你好', final: false },
        zh, stamp, (): boolean => true
      );
      ttsLayer.onTranslationChunk(
        { utteranceId: 1, recordId: 1, text: '你好，大家今天辛苦了。我们开始', final: false },
        zh, stamp, (): boolean => true
      );
      ttsLayer.onTranslationChunk(
        { utteranceId: 1, recordId: 1, text: '你好，大家今天辛苦了。我们开始讨论下一项。', final: true },
        zh, stamp, (): boolean => true
      );

      await ttsLayer.waitIdle();
      expect(fakeTts.spokenClauses.length).assertEqual(2);
      expect(fakeTts.spokenClauses[0]).assertEqual('你好，大家今天辛苦了。');
      expect(fakeTts.spokenClauses[1]).assertEqual('我们开始讨论下一项。');

      // Cancel drops subsequent playback
      ttsLayer.cancelPlayback();
      ttsLayer.onTranslationChunk(
        { utteranceId: 2, recordId: 2, text: '不会播放', final: true },
        zh, stamp, (): boolean => false
      );
      await ttsLayer.waitIdle();
      expect(fakeTts.spokenClauses.length).assertEqual(2);
    });

    it('routingPolicyAndDecoupledTranslationLayer', 0, async () => {
      const sens = findSensitivityConfig('STANDARD');
      const zh = findLanguageOption('zh');
      const stamp: RunStamp = makeTestStamp(1);

      const enTranscript: Transcript = {
        segmentId: 1, text: 'Nvidia sales in May.', partial: false,
        lang: 'en', langBasis: 'tentative', backend: 'test', asrMs: 90,
      };
      const otherAnalysis: SpeakerAnalysis = {
        segmentId: 1, embedding: null, selfSimilarity: 0.22,
        cleanSec: 2.0, overlapRatio: 0, lowQuality: false, speakerMs: 30,
      };
      const decision = RoutingPolicy.decide(enTranscript, otherAnalysis, 'en', true, sens);
      // Tentative 'en' never vetoes translation even when target is 'en' unless SELF
      expect(decision.role).assertEqual('OTHER');
      expect(decision.shouldTranslate).assertTrue();

      const fakeMt: FakeTranslationBackend = new FakeTranslationBackend();
      const mtLayer: TranslationLayer = new TranslationLayer(fakeMt);
      const chunks1: TranslationChunk[] = [];
      const chunks2: TranslationChunk[] = [];

      mtLayer.enqueue(
        {
          utteranceId: 1, recordId: 1, stamp: stamp, text: 'Nvidia sales in May.',
          sourceLang: 'en', targetLang: zh, capturedAtMs: 1000, asrMs: 90, speakerMs: 30, basePrevTranslation: '',
        },
        (): boolean => true,
        (c: TranslationChunk): void => { chunks1.push(c); },
        (): void => {}
      );
      mtLayer.enqueue(
        {
          utteranceId: 2, recordId: 2, stamp: stamp, text: 'And Megaspeed too.',
          sourceLang: 'en', targetLang: zh, capturedAtMs: 2000, asrMs: 90, speakerMs: 30, basePrevTranslation: '',
        },
        (): boolean => true,
        (c: TranslationChunk): void => { chunks2.push(c); },
        (): void => {}
      );
      await mtLayer.waitIdle();

      expect(chunks1[chunks1.length - 1].final).assertTrue();
      expect(chunks1[chunks1.length - 1].text).assertEqual('英伟达五月销售额。');
      // Utterance 2 should first receive context prompt, detect echo '前文参考', clear context & fallback cleanly
      expect(fakeMt.seenPrompts.length).assertEqual(3);
      expect(fakeMt.seenPrompts[1].indexOf('Nvidia sales in May.') > 0).assertTrue();
      expect(chunks2[chunks2.length - 1].final).assertTrue();
      expect(chunks2[chunks2.length - 1].text).assertEqual('还有超高速公司。');
    });
  });
}
