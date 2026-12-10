import { describe, expect, it } from '@ohos/hypium';
import { thermal } from '@kit.BasicServicesKit';
import { NativeTranslateResult } from 'liboffline_ai_napi.so';
import { RunStamp, SpeakerAnalysis, SpeakerClusterOutcome, SpeechSegment, Transcript, TranslationChunk } from '../main/ets/ai/contracts/PipelineTypes';
import { mapQwen3LanguageToCode } from '../main/ets/ai/layers/asr/AsrLayer';
import { detectTextLanguage } from '../main/ets/ai/layers/asr/TextLanguage';
import { NeuralSegmenterLike, SegmenterOutput } from '../main/ets/ai/layers/segmentation/NeuralSegmenter';
import { SegmentationLayer, StreamingEndpointHandlers } from '../main/ets/ai/layers/segmentation/SegmentationLayer';
import { VadWatchdog, WatchdogTickResult } from '../main/ets/ai/layers/segmentation/VadWatchdog';
import { SelfVoiceMatcher } from '../main/ets/ai/layers/speaker/SelfVoiceMatcher';
import { SpeakerClusterer } from '../main/ets/ai/layers/speaker/SpeakerClusterer';
import { SpeakerLayer } from '../main/ets/ai/layers/speaker/SpeakerLayer';
import { HyMtPromptBuilder } from '../main/ets/ai/layers/translation/HyMtPromptBuilder';
import { TranslationBackendLike, TranslationLayer } from '../main/ets/ai/layers/translation/TranslationLayer';
import { ClauseSplitter } from '../main/ets/ai/layers/tts/ClauseSplitter';
import { TtsSynthesisBackend } from '../main/ets/ai/layers/tts/TtsEngine';
import { TtsLayer } from '../main/ets/ai/layers/tts/TtsLayer';
import { TtsTextNormalizer } from '../main/ets/ai/layers/tts/TtsTextNormalizer';
import { RoutingPolicy } from '../main/ets/ai/orchestration/RoutingPolicy';
import { RunContext } from '../main/ets/ai/orchestration/RunContext';
import { BufferAudioSource, decodePcm16LeToFloat32 } from '../main/ets/ai/orchestration/AudioSource';
import { SentenceCommitter, SentenceCommitUpdate, SoftResetHint } from '../main/ets/ai/orchestration/SentenceCommitter';
import { CommitSentenceResult, CommitTurnResult, TranscriptAssembler } from '../main/ets/ai/orchestration/TranscriptAssembler';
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
  SpeakerExtractOutput,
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
import { ThermalMonitor } from '../main/ets/system/ThermalMonitor';

class MockCamppSpeakerLayer extends SpeakerLayer {
  isReady(): boolean {
    return true;
  }

  async extractMasked(samples: Float32Array): Promise<SpeakerExtractOutput | null> {
    let mean: number = 0;
    for (let i = 0; i < samples.length; i++) {
      mean += samples[i];
    }
    mean = samples.length > 0 ? mean / samples.length : 0;
    const emb: Float32Array = mean >= 0
      ? new Float32Array([1, 0, 0, 0])
      : new Float32Array([0, 1, 0, 0]);
    return {
      embedding: emb,
      cleanDurationSec: samples.length / 16000.0,
      lowQuality: false,
    };
  }
}

class FakeNeuralSegmenter implements NeuralSegmenterLike {
  private readonly ready: boolean;
  private readonly splitInTwo: boolean;

  constructor(ready: boolean, splitInTwo: boolean = false) {
    this.ready = ready;
    this.splitInTwo = splitInTwo;
  }

  isReady(): boolean {
    return this.ready;
  }

  getBackendLabel(): string {
    return this.ready ? 'FakeNeuralSegmenter' : '未加载（纯 VAD 回退）';
  }

  async init(_modelManager: OfflineModelManager): Promise<void> {}

  async segment(samples: Float32Array, _streamingProbe: boolean): Promise<SegmenterOutput | null> {
    if (this.splitInTwo && samples.length >= 32000) {
      const mid: number = Math.floor(samples.length / 2);
      return {
        turns: [
          {
            samples: samples.slice(0, mid),
            cleanMask: new Uint8Array(Math.max(1, Math.floor(mid / 270))).fill(1),
            frameHopSamples: 270,
            cleanDurationSec: mid / 16000.0,
            overlapRatio: 0.05,
            capturedAtMs: Date.now(),
          },
          {
            samples: samples.slice(mid),
            cleanMask: new Uint8Array(Math.max(1, Math.floor((samples.length - mid) / 270))).fill(1),
            frameHopSamples: 270,
            cleanDurationSec: (samples.length - mid) / 16000.0,
            overlapRatio: 0.0,
            capturedAtMs: Date.now(),
          },
        ],
        cutSample: samples.length,
      };
    }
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

class InitTrackingSegmenter implements NeuralSegmenterLike {
  public initCalled: boolean = false;
  isReady(): boolean { return false; }
  getBackendLabel(): string { return 'unused'; }
  async init(_m: OfflineModelManager): Promise<void> {
    this.initCalled = true;
  }
  async segment(_samples: Float32Array, _streamingProbe: boolean): Promise<SegmenterOutput | null> {
    return null;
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
      reply = '还有超高速公司。';
    }
    onPiece(reply);
    return {
      text: reply,
      prefillMs: 12,
      decodeMs: 40,
      promptTokens: 24,
      cachedTokens: 22,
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
      const p1: string = builder.buildPrompt('Hello world.', zh);
      const p2: string = builder.buildPrompt('I agree with him.', zh);
      const pFr: string = builder.buildDirectPrompt('Hello world.', fr);

      const expectedPrefix: string = '将以下文本翻译为中文，注意只需要输出翻译后的结果，不要额外解释';
      expect(p1.indexOf(`${expectedPrefix}：`)).assertEqual(0);
      expect(p1.indexOf('参考上面的信息') < 0).assertTrue();
      expect(p2.indexOf(`${expectedPrefix}：`)).assertEqual(0);
      expect(p2.indexOf('Hello world.') < 0).assertTrue();
      expect(p2.indexOf('参考上面的信息') < 0).assertTrue();
      expect(pFr.indexOf('将以下文本翻译为法语') === 0).assertTrue();

      expect(builder.hasEchoedPrompt('仅作语境，勿译：Hello')).assertTrue();
      expect(builder.hasEchoedPrompt('仅做语境：Hello')).assertTrue();
      expect(builder.hasEchoedPrompt('参考上面的信息，把下面的文本翻译成中文')).assertTrue();
      expect(builder.sanitizeOutput('[说话人 B]：我同意他的看法。')).assertEqual('我同意他的看法。');
      expect(builder.sanitizeOutput('前文译文\n待翻译文本：我也同意。')).assertEqual('我也同意。');
      expect(builder.sanitizeOutput('译文：我也同意。')).assertEqual('我也同意。');

      // Regression for real-device screenshot leak payload (ASCII colon + newline after marker)
      const screenshotLeak: string =
        '但哈佛大学刚刚发布了一项关于职场中人工智能的新研究，作为一名人工智能工程师，我真的感到震惊。\n\n' +
        '待翻译文本:\n我把我能找到的所有内容都浓缩进了这个视频里。所以我想看看人工智能是如何让工作变慢的。';
      expect(builder.hasEchoedPrompt(screenshotLeak)).assertTrue();
      expect(builder.sanitizeOutput(screenshotLeak)).assertEqual(
        '我把我能找到的所有内容都浓缩进了这个视频里。所以我想看看人工智能是如何让工作变慢的。'
      );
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

      // 小数点 / 千分位不得当作句末切分，流式停在 "1." 时必须等待小数位
      expect(ClauseSplitter.splitForStreaming('英伟达这个季度营收增长了1.6亿美元，超出预期。').length).assertEqual(1);
      expect(ClauseSplitter.splitForStreaming('Revenue grew by 1.6 billion dollars this quarter.').length).assertEqual(1);
      expect(ClauseSplitter.findReadyClauseEnd('英伟达这个季度营收增长了1.', 0, 'zh')).assertEqual(-1);
      expect(ClauseSplitter.findReadyClauseEnd('英伟达这个季度营收增长了1.6亿', 0, 'zh')).assertEqual(-1);
      expect(TtsTextNormalizer.normalize('营收增长了1.6亿美元。', 'zh')).assertEqual('营收增长了一点六亿美元。');
      expect(TtsTextNormalizer.normalize('增长3.5%，共计1,600万。', 'zh')).assertEqual('增长百分之三点五，共计1600万。');
      expect(TtsTextNormalizer.normalize('提升到12.05倍', 'zh')).assertEqual('提升到十二点零五倍');
      expect(TtsTextNormalizer.readIntegerZh('10005')).assertEqual('一万零五');
      expect(TtsTextNormalizer.readIntegerZh('1005')).assertEqual('一千零五');
      expect(TtsTextNormalizer.readIntegerZh('100000000')).assertEqual('一亿');
      expect(TtsTextNormalizer.readNumberZh('0.75')).assertEqual('零点七五');
      expect(TtsTextNormalizer.normalize('Revenue was $1,600,000.', 'en')).assertEqual('Revenue was $1600000.');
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
      for (let i = 0; i < 6; i++) {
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

      // 2. Neural mode with FakeNeuralSegmenter (explicit legacy neural mode)
      const neuralLayer: SegmentationLayer = new SegmentationLayer(new VadWatchdog(), new FakeNeuralSegmenter(true), false);
      const neuralEmitted: SpeechSegment[] = [];
      for (let i = 0; i < 3; i++) {
        neuralLayer.acceptFrame(voiceFrame, stamp, true, (): boolean => true, (): boolean => true, (seg: SpeechSegment): void => {
          neuralEmitted.push(seg);
        });
      }
      for (let i = 0; i < 6; i++) {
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
      // Pure single-sentence direct translation: 1 call per utterance, never injects previous sentence
      expect(fakeMt.seenPrompts.length).assertEqual(2);
      expect(fakeMt.seenPrompts[1].indexOf('Nvidia sales in May.') < 0).assertTrue();
      expect(fakeMt.seenPrompts[1].indexOf('将以下文本翻译为中文') === 0).assertTrue();
      expect(chunks2[chunks2.length - 1].final).assertTrue();
      expect(chunks2[chunks2.length - 1].text).assertEqual('还有超高速公司。');
    });

    it('qwen3LanguageMappingAndModelLidRouting', 0, () => {
      expect(mapQwen3LanguageToCode('Chinese')).assertEqual('zh');
      expect(mapQwen3LanguageToCode(' english ')).assertEqual('en');
      expect(mapQwen3LanguageToCode('Japanese')).assertEqual('ja');
      expect(mapQwen3LanguageToCode('Korean')).assertEqual('ko');
      expect(mapQwen3LanguageToCode('Cantonese')).assertEqual('yue');
      expect(mapQwen3LanguageToCode('French')).assertEqual('fr');
      expect(mapQwen3LanguageToCode('German')).assertEqual('de');
      expect(mapQwen3LanguageToCode('Spanish')).assertEqual('es');
      expect(mapQwen3LanguageToCode('Russian')).assertEqual('ru');
      expect(mapQwen3LanguageToCode('Portuguese')).assertEqual('pt');
      expect(mapQwen3LanguageToCode('Italian')).assertEqual('it');
      expect(mapQwen3LanguageToCode('Thai')).assertEqual('th');
      expect(mapQwen3LanguageToCode('Vietnamese')).assertEqual('vi');
      expect(mapQwen3LanguageToCode('')).assertEqual('');
      expect(mapQwen3LanguageToCode('Klingon')).assertEqual('');

      const sens = findSensitivityConfig('STANDARD');
      const otherAnalysis: SpeakerAnalysis = {
        segmentId: 2, embedding: null, selfSimilarity: 0.20,
        cleanSec: 2.0, overlapRatio: 0, lowQuality: false, speakerMs: 25,
      };
      const enModelTranscript: Transcript = {
        segmentId: 2, text: 'Hello team.', partial: false,
        lang: 'en', langBasis: 'model', backend: 'qwen3-asr', asrMs: 85,
      };
      // Model-reported LID is trusted: when target is already 'en', OTHER speaker skips translation
      const sameLangOther = RoutingPolicy.decide(enModelTranscript, otherAnalysis, 'en', true, sens);
      expect(sameLangOther.role).assertEqual('OTHER');
      expect(sameLangOther.shouldTranslate).assertFalse();

      // When target is 'zh', OTHER speaker triggers translation
      const diffLangOther = RoutingPolicy.decide(enModelTranscript, otherAnalysis, 'zh', true, sens);
      expect(diffLangOther.role).assertEqual('OTHER');
      expect(diffLangOther.shouldTranslate).assertTrue();

      // Without self voiceprint, trusted model LID matching target degrades to SELF
      const fallbackSelf = RoutingPolicy.decide(enModelTranscript, otherAnalysis, 'en', false, sens);
      expect(fallbackSelf.role).assertEqual('SELF');
      expect(fallbackSelf.shouldTranslate).assertFalse();
    });

    it('p2StreamingEndpointAndLivePartialAssembler', 0, () => {
      const stamp: RunStamp = makeTestStamp(1);
      const voiceFrame: Float32Array = new Float32Array(3200).fill(0.2);   // 200ms
      const silenceFrame: Float32Array = new Float32Array(3200).fill(0.0); // 200ms

      const layer: SegmentationLayer = new SegmentationLayer(new VadWatchdog(), new FakeNeuralSegmenter(false), true);
      expect(layer.isStreamingEndpointMode()).assertTrue();
      expect(layer.isNeuralReady()).assertFalse();

      let startedId: number = 0;
      let streamedSamples: number = 0;
      let endedSeg: SpeechSegment | null = null;
      let hadSplit: boolean = false;

      const handlers: StreamingEndpointHandlers = {
        onUtteranceStart: (segmentId: number, _s: RunStamp, preRollAudio: Float32Array): void => {
          startedId = segmentId;
          streamedSamples += preRollAudio.length;
        },
        onUtteranceAudio: (segmentId: number, _s: RunStamp, liveFrame: Float32Array): void => {
          expect(segmentId).assertEqual(startedId);
          streamedSamples += liveFrame.length;
        },
        onUtteranceEnd: (_segmentId: number, seg: SpeechSegment | null, hadValleySplit: boolean): void => {
          endedSeg = seg;
          hadSplit = hadValleySplit;
        },
      };

      // Leading silence (preRoll), 4 voice frames (800ms), then 6 silence frames (1200ms > 1150ms)
      layer.acceptStreamingFrame(silenceFrame, stamp, handlers);
      for (let i = 0; i < 4; i++) {
        layer.acceptStreamingFrame(voiceFrame, stamp, handlers);
      }
      for (let i = 0; i < 6; i++) {
        layer.acceptStreamingFrame(silenceFrame, stamp, handlers);
      }

      expect(startedId > 0).assertTrue();
      expect(endedSeg !== null).assertTrue();
      expect(hadSplit).assertFalse();
      // Lossless invariant: total streamed PCM == final endpoint segment PCM
      expect(streamedSamples).assertEqual(endedSeg!.samples.length);

      // Live partial assembler: step 0 (unstable only) -> step 2 (stable + unstable) -> final commit in-place
      const assembler: TranscriptAssembler = new TranscriptAssembler(0);
      const zh = findLanguageOption('zh');
      const itemId: number = assembler.allocateRecordId();
      expect(assembler.upsertLivePartial(itemId, '', 'en', 1000, 'Hello world', true)).assertTrue();
      expect(assembler.getSubtitles().length).assertEqual(1);
      expect(assembler.getSubtitles()[0].isStreamingAsr).assertTrue();
      expect(assembler.getSubtitles()[0].isTranslating).assertFalse();
      expect(assembler.getSubtitles()[0].originalText).assertEqual('');
      expect(assembler.getSubtitles()[0].unstableTail).assertEqual('Hello world');

      assembler.upsertLivePartial(itemId, 'Hello', 'en', 1200, ' world today', true);
      expect(assembler.getSubtitles()[0].originalText).assertEqual('Hello');
      expect(assembler.getSubtitles()[0].unstableTail).assertEqual(' world today');

      const commit: CommitTurnResult = assembler.commitTurn({
        itemId: itemId,
        transcript: {
          segmentId: startedId,
          text: 'Hello world today.',
          partial: false,
          lang: 'en',
          langBasis: 'model',
          backend: 'qwen3-asr',
          asrMs: 320,
        },
        decision: { role: 'OTHER', similarity: null, reason: 'model', shouldTranslate: true },
        speakerId: 'spk_a',
        stamp: stamp,
        targetLang: zh,
        turnDurMs: 1800,
        turnCapturedAtMs: 2000,
        speakerMs: 30,
        pauseTail: false,
      });
      expect(commit.emitted !== null).assertTrue();
      expect(assembler.getSubtitles().length).assertEqual(1);
      expect(assembler.getSubtitles()[0].id).assertEqual(itemId);
      expect(assembler.getSubtitles()[0].isStreamingAsr).assertFalse();
      expect(assembler.getSubtitles()[0].unstableTail).assertEqual('');
      expect(assembler.getSubtitles()[0].isTranslating).assertTrue();
      expect(assembler.getSubtitles()[0].originalText).assertEqual('Hello world today.');

      // Live translation preview updates in-place while streaming, and a rendered live card
      // never teleports/merges upward into an unclosed previous card when finalized.
      const unclosedId: number = assembler.allocateRecordId();
      assembler.commitTurn({
        itemId: unclosedId,
        transcript: {
          segmentId: 50, text: 'We are looking at', partial: false,
          lang: 'en', langBasis: 'model', backend: 'qwen3-asr', asrMs: 100,
        },
        decision: { role: 'OTHER', similarity: null, reason: 'model', shouldTranslate: true },
        speakerId: 'spk_a',
        stamp: stamp,
        targetLang: zh,
        turnDurMs: 1000,
        turnCapturedAtMs: 3000,
        speakerMs: 20,
        pauseTail: false,
        cause: 'maxLength',
      });
      const liveNextId: number = assembler.allocateRecordId();
      assembler.upsertLivePartial(liveNextId, 'the next generation', 'en', 3100, ' of models', true, true);
      expect(assembler.upsertLiveTranslationPreview(liveNextId, '下一代模型', 3150, true)).assertTrue();
      const liveCardIdx: number = assembler.getSubtitles().length - 1;
      expect(assembler.getSubtitles()[liveCardIdx].translatedText).assertEqual('下一代模型');
      assembler.commitTurn({
        itemId: liveNextId,
        transcript: {
          segmentId: 51, text: 'the next generation of models.', partial: false,
          lang: 'en', langBasis: 'model', backend: 'qwen3-asr', asrMs: 120,
        },
        decision: { role: 'OTHER', similarity: null, reason: 'model', shouldTranslate: true },
        speakerId: 'spk_a',
        stamp: stamp,
        targetLang: zh,
        turnDurMs: 1200,
        turnCapturedAtMs: 4200,
        speakerMs: 20,
        pauseTail: false,
        cause: 'silence',
      });
      // Must stay as its own card (3 cards total) and NOT disappear into unclosedId!
      expect(assembler.getSubtitles().length).assertEqual(3);
      expect(assembler.getSubtitles()[2].id).assertEqual(liveNextId);
      expect(assembler.getSubtitles()[2].isStreamingAsr).assertFalse();
      expect(assembler.getSubtitles()[2].originalText).assertEqual('the next generation of models.');

      // Back-to-back maxLength synthetic-period continuation should merge into one paragraph (for non-live fragments)
      const prevMaxLen = new SubtitleRecord(
        20, 'OTHER', 'en', 'We have deep expertise across the entire spectrum.', null, false, 'spk_a', null, null, 3000
      );
      expect(TranscriptAssembler.shouldMergeWithPrevious(
        prevMaxLen, 'OTHER', 'spk_a', 50, 'maxLength', 'Of technology and business that we need.'
      )).assertTrue();
      // Genuine silence pause after a closed sentence should still start a new paragraph
      expect(TranscriptAssembler.shouldMergeWithPrevious(
        prevMaxLen, 'OTHER', 'spk_a', 50, 'silence', 'Of course we should start a new topic.'
      )).assertFalse();
    });

    it('p2HybridReverbRefineSplitsGluedSpeakers', 0, async () => {
      const stamp: RunStamp = makeTestStamp(2);
      const audio4s: Float32Array = new Float32Array(64000).fill(0.1);
      const baseSeg: SpeechSegment = {
        segmentId: 7,
        stamp: stamp,
        startMs: 1000,
        endMs: 5000,
        capturedAtMs: 5000,
        samples: audio4s,
        cleanMask: new Uint8Array(0),
        frameHopSamples: 270,
        cleanDurationSec: 4.0,
        overlapRatio: 0,
        cause: 'silence',
        pauseTail: false,
      };

      // 1-speaker case: keeps segmentId & audio intact while attaching Reverb cleanMask
      const singleLayer: SegmentationLayer = new SegmentationLayer(new VadWatchdog(), new FakeNeuralSegmenter(true, false), true);
      expect(singleLayer.isNeuralReady()).assertTrue();
      const singleRefined: SpeechSegment[] = await singleLayer.refineEndedSegment(baseSeg);
      expect(singleRefined.length).assertEqual(1);
      expect(singleRefined[0].segmentId).assertEqual(7);
      expect(singleRefined[0].cleanMask.length > 0).assertTrue();

      // 2-speaker glued case: splits into 2 clean single-speaker SpeechSegments (Turn 0 keeps live segmentId)
      const splitLayer: SegmentationLayer = new SegmentationLayer(new VadWatchdog(), new FakeNeuralSegmenter(true, true), true);
      const splitRefined: SpeechSegment[] = await splitLayer.refineEndedSegment(baseSeg);
      expect(splitRefined.length).assertEqual(2);
      expect(splitRefined[0].segmentId).assertEqual(7);
      expect(splitRefined[0].cause).assertEqual('speakerSwitch');
      expect(splitRefined[0].cleanMask.length > 0).assertTrue();
      expect(splitRefined[1].segmentId !== 7).assertTrue();
      expect(splitRefined[1].cause).assertEqual('silence');
      expect(splitRefined[0].samples.length + splitRefined[1].samples.length).assertEqual(audio4s.length);
    });

    it('camppSlidingWindowSplitsMultiSpeakerUtterance', 0, async () => {
      const spkLayer: MockCamppSpeakerLayer = new MockCamppSpeakerLayer();
      const stamp: RunStamp = makeTestStamp(3);

      // 1) Pure single speaker (6.0s of +0.2): must stay 1 turn
      const pureA: Float32Array = new Float32Array(96000).fill(0.2);
      const pureSeg: SpeechSegment = {
        segmentId: 10,
        stamp: stamp,
        startMs: 0,
        endMs: 6000,
        capturedAtMs: 6000,
        samples: pureA,
        cleanMask: new Uint8Array(0),
        frameHopSamples: 270,
        cleanDurationSec: 6.0,
        overlapRatio: 0,
        cause: 'silence',
        pauseTail: false,
      };
      const pureOut: SpeechSegment[] = await spkLayer.splitBySpeakerChange(pureSeg);
      expect(pureOut.length).assertEqual(1);
      expect(pureOut[0].segmentId).assertEqual(10);

      // 2) Glued A (3.0s, +0.2) + 120ms silence valley + B (3.0s, -0.2): must split near 3.0s!
      const glued: Float32Array = new Float32Array(96000);
      glued.fill(0.2, 0, 47000);
      glued.fill(0.0, 47000, 49000);
      glued.fill(-0.2, 49000, 96000);
      const gluedSeg: SpeechSegment = {
        segmentId: 11,
        stamp: stamp,
        startMs: 1000,
        endMs: 7000,
        capturedAtMs: 7000,
        samples: glued,
        cleanMask: new Uint8Array(0),
        frameHopSamples: 270,
        cleanDurationSec: 6.0,
        overlapRatio: 0,
        cause: 'maxLength',
        pauseTail: false,
      };
      const splitOut: SpeechSegment[] = await spkLayer.splitBySpeakerChange(gluedSeg);
      expect(splitOut.length).assertEqual(2);
      expect(splitOut[0].segmentId).assertEqual(11);
      expect(splitOut[0].cause).assertEqual('speakerSwitch');
      expect(splitOut[1].cause).assertEqual('maxLength');
      expect(splitOut[0].samples.length + splitOut[1].samples.length).assertEqual(glued.length);
      expect(Math.abs(splitOut[0].samples.length - 48000) <= 6400).assertTrue();

      // 3) Lightweight mid-stream probe: pure single speaker => 0; glued A+B => cut near 3.0s
      const pureProbeCut: number = await spkLayer.probeMidStreamSpeakerSwitch(pureA);
      expect(pureProbeCut).assertEqual(0);
      const gluedProbeCut: number = await spkLayer.probeMidStreamSpeakerSwitch(glued);
      expect(gluedProbeCut > 0 && Math.abs(gluedProbeCut - 48000) <= 6400).assertTrue();
    });

    it('audioSourceDecodesPcmAndWavAndFeedsTrailingSilence', 0, async () => {
      // 1. Raw PCM16LE decode
      const rawPcm: ArrayBuffer = new ArrayBuffer(8);
      const pcmView: DataView = new DataView(rawPcm);
      pcmView.setInt16(0, 16384, true);
      pcmView.setInt16(2, -16384, true);
      pcmView.setInt16(4, 0, true);
      pcmView.setInt16(6, 32767, true);
      const decodedPcm: Float32Array = decodePcm16LeToFloat32(rawPcm);
      expect(decodedPcm.length).assertEqual(4);
      expect(Math.abs(decodedPcm[0] - 0.5) < 0.001).assertTrue();
      expect(Math.abs(decodedPcm[1] + 0.5) < 0.001).assertTrue();

      // 2. Standard 44-byte WAV header skip
      const wavBuf: ArrayBuffer = new ArrayBuffer(44 + 4);
      const wavBytes: Uint8Array = new Uint8Array(wavBuf);
      // 'RIFF' ... 'WAVE' ... 'data'
      wavBytes.set([0x52, 0x49, 0x46, 0x46], 0);
      wavBytes.set([0x57, 0x41, 0x56, 0x45], 8);
      wavBytes.set([0x66, 0x6d, 0x74, 0x20], 12);
      const wavView: DataView = new DataView(wavBuf);
      wavView.setUint32(16, 16, true); // fmt chunk size
      wavBytes.set([0x64, 0x61, 0x74, 0x61], 36);
      wavView.setUint32(40, 4, true);  // data chunk size
      wavView.setInt16(44, 16384, true);
      wavView.setInt16(46, -8192, true);
      const decodedWav: Float32Array = decodePcm16LeToFloat32(wavBuf);
      expect(decodedWav.length).assertEqual(2);
      expect(Math.abs(decodedWav[0] - 0.5) < 0.001).assertTrue();
      expect(Math.abs(decodedWav[1] + 0.25) < 0.001).assertTrue();

      // 3. BufferAudioSource fast mode appends trailing silence cleanly
      const clip: Float32Array = new Float32Array(1600).fill(0.15); // 0.1s @ 16kHz
      const src: BufferAudioSource = new BufferAudioSource('test', clip, 640, false, 0.2, 16000);
      let totalSamples: number = 0;
      let trailingZeroCount: number = 0;
      await src.start((frame: Float32Array): void => {
        for (let i = 0; i < frame.length; i++) {
          if (totalSamples >= 1600 && frame[i] === 0) {
            trailingZeroCount++;
          }
          totalSamples++;
        }
      });
      await src.waitUntilEnded();
      expect(src.getAudioDurationMs()).assertEqual(100);
      expect(totalSamples).assertEqual(1600 + 3200);
      expect(trailingZeroCount).assertEqual(3200);
    });

    it('sentenceCommitterLocalAgreementGuardsAndFinalAlignment', 0, () => {
      // 1. LocalAgreement-2 + following-word guard + first-seen audioSec + abbreviations/decimals/dangling guards
      const c: SentenceCommitter = new SentenceCommitter(1);
      // Chunk-end synthetic period WITHOUT following word MUST NOT prematurely commit (even across 2 partials!)
      expect(c.onPartial('I believe every model company does distillation, whether it\'s.', 3.0).committed.length).assertEqual(0);
      expect(c.onPartial('I believe every model company does distillation, whether it\'s.', 3.8).committed.length).assertEqual(0);

      // Fresh committer for full multi-sentence streaming flow
      const c1: SentenceCommitter = new SentenceCommitter(10);
      const u0: SentenceCommitUpdate = c1.onPartial(
        'Harvard just released a new study on artificial intelligence in the workplace. According to',
        4.5
      );
      expect(u0.committed.length).assertEqual(0);

      // Step 1: 2nd partial agrees on Sentence 1 AND following word "According" -> commits Sentence 1 with endSec=4.5
      const u1: SentenceCommitUpdate = c1.onPartial(
        'Harvard just released a new study on artificial intelligence in the workplace. According to Dr. Smith, productivity dropped by 3.5',
        5.8
      );
      expect(u1.committed.length).assertEqual(1);
      expect(u1.committed[0].text).assertEqual(
        'Harvard just released a new study on artificial intelligence in the workplace.'
      );
      expect(Math.abs(u1.committed[0].startSec - 0.0) < 0.01).assertTrue();
      expect(Math.abs(u1.committed[0].endSec - 4.5) < 0.01).assertTrue();
      expect(u1.uncommittedText.indexOf('According to Dr. Smith')).assertEqual(0);

      // Step 2: Dr. Smith, Mister. Peter, 3.5, U.S., and commas NEVER trigger premature commits
      const u2: SentenceCommitUpdate = c1.onPartial(
        'Harvard just released a new study on artificial intelligence in the workplace. According to Dr. Smith and Mister. Peter, productivity dropped by 3.5 percent across the U.S. market, and teams saw slower review cycles',
        9.2
      );
      expect(u2.committed.length).assertEqual(0);

      // Step 3 + 4: Period after market + following word agreed across 2 partials -> commits Sentence 2 with endSec=11.0
      const u3: SentenceCommitUpdate = c1.onPartial(
        'Harvard just released a new study on artificial intelligence in the workplace. According to Dr. Smith and Mister. Peter, productivity dropped by 3.5 percent across the U.S. market. So we checked',
        11.0
      );
      expect(u3.committed.length).assertEqual(0);
      const u4: SentenceCommitUpdate = c1.onPartial(
        'Harvard just released a new study on artificial intelligence in the workplace. According to Dr. Smith and Mister. Peter, productivity dropped by 3.5 percent across the U.S. market. So we checked the data closely.',
        12.0
      );
      expect(u4.committed.length).assertEqual(1);
      expect(u4.committed[0].text).assertEqual(
        'According to Dr. Smith and Mister. Peter, productivity dropped by 3.5 percent across the U.S. market.'
      );
      expect(Math.abs(u4.committed[0].startSec - 4.5) < 0.01).assertTrue();
      expect(Math.abs(u4.committed[0].endSec - 11.0) < 0.01).assertTrue();

      // Final flush with minor whitespace difference in frozen prefix -> commits ONLY remaining sentence
      const uf: SentenceCommitUpdate = c1.flushFinal(
        'Harvard just released a new study on artificial intelligence in the workplace.  According to Dr. Smith and Mister. Peter, productivity dropped by 3.5 percent across the U.S. market. So we checked the data closely.',
        13.5
      );
      expect(uf.committed.length).assertEqual(1);
      expect(uf.committed[0].text).assertEqual('So we checked the data closely.');
      expect(Math.abs(uf.committed[0].endSec - 13.5) < 0.01).assertTrue();

      // 2. Batch multi-sentence catchup distributes timestamps proportionally (never collapses to 0.10s!)
      const cBatch: SentenceCommitter = new SentenceCommitter(11);
      cBatch.onPartial('First full sentence here. Second longer sentence in the batch. Third', 9.0);
      const bOut: SentenceCommitUpdate = cBatch.onPartial(
        'First full sentence here. Second longer sentence in the batch. Third sentence starts',
        10.0
      );
      expect(bOut.committed.length).assertEqual(2);
      expect((bOut.committed[0].endSec - bOut.committed[0].startSec) > 2.5).assertTrue();
      expect((bOut.committed[1].endSec - bOut.committed[1].startSec) > 3.0).assertTrue();

      // 3. Min length guard merges short "Perfect." with following sentence; Chinese commits on '。'
      const c2: SentenceCommitter = new SentenceCommitter(2);
      c2.onPartial('Perfect. Let us run the benchmark now. Next', 2.0);
      const m2: SentenceCommitUpdate = c2.onPartial('Perfect. Let us run the benchmark now. Next step', 3.0);
      expect(m2.committed.length).assertEqual(1);
      expect(m2.committed[0].text).assertEqual('Perfect. Let us run the benchmark now.');

      const cZh: SentenceCommitter = new SentenceCommitter(3);
      cZh.onPartial('今天天气真不错。我们出去', 2.0);
      const mZh: SentenceCommitUpdate = cZh.onPartial('今天天气真不错。我们出去散步吧。', 3.2);
      expect(mZh.committed.length).assertEqual(1);
      expect(mZh.committed[0].text).assertEqual('今天天气真不错。');

      // 4. SpeakerClusterer margin-aware match prevents ghost Speaker C when k=2 (best=0.55 vs sec=0.35)
      const ghostGuard: SpeakerClusterer = new SpeakerClusterer(6, 1.4, 0.56, 0.45);
      ghostGuard.assignOtherSpeaker(1, new Float32Array([1, 0, 0, 0]), 2.5, 0, false);
      ghostGuard.assignOtherSpeaker(2, new Float32Array([0, 1, 0, 0]), 2.5, 0, false);
      // Vector with cosine 0.55 to A and 0.35 to B (margin 0.20 >= 0.15) -> stays A, never creates C!
      const excitedA: Float32Array = new Float32Array([0.55, 0.35, Math.sqrt(1 - 0.55 * 0.55 - 0.35 * 0.35), 0]);
      const gOut: SpeakerClusterOutcome = ghostGuard.assignOtherSpeaker(3, excitedA, 2.0, 0, false);
      expect(gOut.speakerId).assertEqual('A');
      expect(ghostGuard.speakerCount()).assertEqual(2);
    });

    it('sentenceLevelAssemblerAndSpeakerCardSplitWorkCorrectly', 0, async () => {
      const zh = findLanguageOption('zh');
      const stamp: RunStamp = makeTestStamp(5);
      const assembler: TranscriptAssembler = new TranscriptAssembler(0);

      // 1. Live tail -> Sentence 0 & 1 committed into Card 1 -> translated independently in-place
      const card1Id: number = assembler.allocateRecordId();
      expect(assembler.upsertLiveTail(card1Id, 'Harvard released', 'en', 1000, true)).assertTrue();
      expect(assembler.getSubtitles().length).assertEqual(1);
      expect(assembler.getSubtitles()[0].unstableTail).assertEqual('Harvard released');

      const r0: CommitSentenceResult = assembler.commitSentenceToCard({
        cardId: card1Id, isNewCard: false, prevCardId: 0,
        role: 'OTHER', speakerId: 'A', lang: 'en',
        sentenceText: 'Harvard released a new study.', sentenceIdx: 0, startSec: 0, endSec: 2.5,
        shouldTranslate: true, stamp: stamp, targetLang: zh, capturedAtMs: 2500, asrMs: 180, speakerMs: 35,
        remainingTail: 'It was surprising', isFinalTurnEnd: false,
      });
      expect(r0.utterance !== null).assertTrue();
      expect(assembler.getSubtitles()[0].sentences.length).assertEqual(1);
      expect(assembler.getSubtitles()[0].sentences[0].state).assertEqual('translating');
      expect(assembler.getSubtitles()[0].unstableTail).assertEqual('It was surprising');

      assembler.applyTranslationChunk({
        utteranceId: r0.utterance!.utteranceId,
        recordId: card1Id,
        sentenceIdx: 0,
        text: '哈佛发布了一项新研究。',
        final: true,
        translateMs: 850,
      }, 3400);
      expect(assembler.getSubtitles()[0].sentences[0].state).assertEqual('done');
      expect(assembler.getSubtitles()[0].sentences[0].translation).assertEqual('哈佛发布了一项新研究。');
      expect(assembler.getSubtitles()[0].translatedText).assertEqual('哈佛发布了一项新研究。');

      // 2. Speaker change at sentence boundary opens Card 2 and closes Card 1's live tail
      const card2Id: number = assembler.allocateRecordId();
      const r1: CommitSentenceResult = assembler.commitSentenceToCard({
        cardId: card2Id, isNewCard: true, prevCardId: card1Id,
        role: 'OTHER', speakerId: 'B', lang: 'en',
        sentenceText: 'Thanks for sharing that update.', sentenceIdx: 1, startSec: 2.6, endSec: 5.0,
        shouldTranslate: true, stamp: stamp, targetLang: zh, capturedAtMs: 5000, asrMs: 160, speakerMs: 30,
        remainingTail: '', isFinalTurnEnd: true,
      });
      expect(r1.utterance !== null).assertTrue();
      expect(assembler.getSubtitles().length).assertEqual(2);
      expect(assembler.getSubtitles()[0].isStreamingAsr).assertFalse();
      expect(assembler.getSubtitles()[0].unstableTail).assertEqual('');
      expect(assembler.getSubtitles()[1].speakerId).assertEqual('B');
      expect(assembler.getSubtitles()[1].sentences.length).assertEqual(1);

      // 3. SELF sentence skips translation and stays separate
      const selfId: number = assembler.allocateRecordId();
      const rSelf: CommitSentenceResult = assembler.commitSentenceToCard({
        cardId: selfId, isNewCard: true, prevCardId: card2Id,
        role: 'SELF', speakerId: null, lang: 'zh',
        sentenceText: '好的，我明白了。', sentenceIdx: 2, startSec: 5.2, endSec: 6.5,
        shouldTranslate: false, stamp: stamp, targetLang: zh, capturedAtMs: 6500, asrMs: 120, speakerMs: 25,
        remainingTail: '', isFinalTurnEnd: true,
      });
      expect(rSelf.utterance === null).assertTrue();
      expect(assembler.getSubtitles().length).assertEqual(3);
      expect(assembler.getSubtitles()[2].role).assertEqual('SELF');

      // 4. SpeakerLayer.shouldSplitSentenceCard: short sentence never splits; distinct voice >= 1.4s splits
      const spkLayer: MockCamppSpeakerLayer = new MockCamppSpeakerLayer();
      const analysisA: SpeakerAnalysis = await spkLayer.analyzeAudioSlice(1, new Float32Array(32000).fill(0.2));
      spkLayer.assignCluster(1, analysisA, true);
      const shortB: SpeakerAnalysis = await spkLayer.analyzeAudioSlice(1, new Float32Array(12800).fill(-0.2));
      expect(spkLayer.shouldSplitSentenceCard('A', shortB)).assertFalse();
      const longA: SpeakerAnalysis = await spkLayer.analyzeAudioSlice(1, new Float32Array(32000).fill(0.2));
      expect(spkLayer.shouldSplitSentenceCard('A', longA)).assertFalse();
      const longB: SpeakerAnalysis = await spkLayer.analyzeAudioSlice(1, new Float32Array(32000).fill(-0.2));
      expect(spkLayer.shouldSplitSentenceCard('A', longB)).assertTrue();
    });

    it('p3SoftResetRebaseEchoStripAndWarmThermalMapping', 0, () => {
      // 1. Soft reset hint pulls boundary back before already-spoken words of next sentence
      const comm: SentenceCommitter = new SentenceCommitter(99);
      comm.onPartial('We built the fastest AI computer in the', 8.0);
      comm.onPartial('We built the fastest AI computer in the world. Now let me', 9.4);
      const c1: SentenceCommitUpdate = comm.onPartial(
        'We built the fastest AI computer in the world. Now let me explain why.',
        10.6
      );
      expect(c1.committed.length).assertEqual(1);
      expect(c1.committed[0].sentenceIdx).assertEqual(0);
      const hint: SoftResetHint = comm.getSoftResetHint();
      expect(hint.estBoundarySec < 9.4 && hint.estBoundarySec >= 8.0).assertTrue();
      expect(hint.minSearchSec <= hint.estBoundarySec && hint.maxSearchSec >= hint.estBoundarySec).assertTrue();

      // 2. Rebase after soft reset keeps sentenceIdx & absolute timeline monotonic and strips English 2-word echo
      comm.rebaseAfterSoftReset(8.5, c1.committed[0].text);
      expect(comm.getSoftResetCount()).assertEqual(1);
      expect(Math.abs(comm.getBaseTimeSec() - 8.5) < 0.001).assertTrue();
      expect(comm.getCommittedText()).assertEqual('');

      // Live preview callback hides boundary echo "the world. " while native prefix preserves it
      expect(comm.extractLivePreviewTail('the world. Now let')).assertEqual('Now let');
      const r1: SentenceCommitUpdate = comm.onPartial('the world. Now let me explain why. Next', 2.2);
      expect(r1.committed.length).assertEqual(0);
      expect(r1.uncommittedText).assertEqual('Now let me explain why. Next');

      const r2: SentenceCommitUpdate = comm.onPartial('the world. Now let me explain why. Next we scale.', 3.4);
      expect(r2.committed.length).assertEqual(1);
      expect(r2.committed[0].sentenceIdx).assertEqual(1);
      expect(r2.committed[0].text).assertEqual('Now let me explain why.');
      expect(Math.abs(r2.committed[0].startSec - 8.5) < 0.01).assertTrue();
      expect(Math.abs(r2.committed[0].endSec - 10.7) < 0.01).assertTrue();
      expect(comm.getNativeCommittedPrefix()).assertEqual('the world. Now let me explain why.');
      expect(comm.extractLivePreviewTail('the world. Now let me explain why. Next we scale')).assertEqual('Next we scale');

      // Final flush after soft reset emits only remaining tail without duplicating echo or frozen sentence
      const rf: SentenceCommitUpdate = comm.flushFinal('the world. Now let me explain why. Next we scale up fast.', 13.0);
      expect(rf.committed.length).assertEqual(1);
      expect(rf.committed[0].sentenceIdx).assertEqual(2);
      expect(rf.committed[0].text).assertEqual('Next we scale up fast.');
      expect(Math.abs(rf.committed[0].endSec - 13.0) < 0.01).assertTrue();

      // 3. Chinese multi-char boundary echo strip after soft reset
      const zhComm: SentenceCommitter = new SentenceCommitter(100);
      zhComm.rebaseAfterSoftReset(9.0, '我们研发了全球最快的芯片。');
      expect(zhComm.extractLivePreviewTail('芯片。接下来介绍架构')).assertEqual('接下来介绍架构');
      const zhF: SentenceCommitUpdate = zhComm.flushFinal('芯片。接下来介绍端侧架构。', 12.0);
      expect(zhF.committed.length).assertEqual(1);
      expect(zhF.committed[0].text).assertEqual('接下来介绍端侧架构。');

      // 4. ThermalMonitor 3-tier mapping & RunContext warm/hot flags
      expect(ThermalMonitor.mapThermalLevel(thermal.ThermalLevel.COOL)).assertEqual('NORMAL');
      expect(ThermalMonitor.mapThermalLevel(thermal.ThermalLevel.NORMAL)).assertEqual('NORMAL');
      expect(ThermalMonitor.mapThermalLevel(thermal.ThermalLevel.WARM)).assertEqual('WARM');
      expect(ThermalMonitor.mapThermalLevel(thermal.ThermalLevel.HOT)).assertEqual('HOT');

      const ctx: RunContext = new RunContext();
      expect(ctx.isThermalWarm()).assertFalse();
      expect(ctx.isThermalHot()).assertFalse();
      ctx.setThermalTier('WARM');
      expect(ctx.isThermalWarm()).assertTrue();
      expect(ctx.isThermalHot()).assertFalse();
      ctx.setThermalTier('HOT');
      expect(ctx.isThermalWarm()).assertFalse();
      expect(ctx.isThermalHot()).assertTrue();
    });

    it('slice1LosslessTranslationQueueAndStreamingSkipsReverbInit', 0, async () => {
      // 1. Committed sentences > 8 must NEVER be dropped from TranslationLayer queue (lossless transcript guarantee)
      const backend: FakeTranslationBackend = new FakeTranslationBackend();
      const mt: TranslationLayer = new TranslationLayer(backend);
      const completedIds: number[] = [];
      const zhLang: LanguageOption = findLanguageOption('zh');
      const stamp: RunStamp = makeTestStamp(1);
      for (let i = 1; i <= 12; i++) {
        mt.enqueue(
          {
            utteranceId: i,
            recordId: i,
            sentenceIdx: 0,
            stamp: stamp,
            text: `Sentence number ${i}.`,
            sourceLang: 'en',
            targetLang: zhLang,
            capturedAtMs: 1000 + i * 100,
            asrMs: 50,
            speakerMs: 40,
            basePrevTranslation: '',
          },
          (): boolean => true,
          (chunk: TranslationChunk): void => {
            if (chunk.final) {
              completedIds.push(chunk.utteranceId);
            }
          },
          (): void => {}
        );
      }
      await mt.waitIdle();
      expect(completedIds.length).assertEqual(12);
      expect(completedIds[0]).assertEqual(1);
      expect(completedIds[11]).assertEqual(12);

      // 2. Streaming mode must skip dead Reverb NeuralSegmenter init
      const probeSeg: InitTrackingSegmenter = new InitTrackingSegmenter();
      const streamingSegLayer: SegmentationLayer = new SegmentationLayer(new VadWatchdog(), probeSeg, true);
      await streamingSegLayer.init(new OfflineModelManager());
      expect(probeSeg.initCalled).assertFalse();
    });
  });
}
