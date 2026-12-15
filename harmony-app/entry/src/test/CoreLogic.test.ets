import { selectReplayFiles } from '../main/ets/ai/orchestration/ReplayRunner';
import { ModelRemoteFile } from '../main/ets/model/InterpreterModels';
import { ModelFiles, OfflineModelManager } from '../main/ets/download/OfflineModelManager';
import { modelDownloadUrls, validModelFile } from '../main/ets/download/ModelIntegrity';
import { SPEECH_FILES } from '../main/ets/download/SpeechFiles';
import { byteLabel, noticeSections, readiness } from '../main/ets/model/ProductStatus';
import { describe, expect, it } from '@ohos/hypium';
import { thermal } from '@kit.BasicServicesKit';
import {
  NativeCoreEngineStatus,
  NativeSpeakerInput,
  NativeSubtitleInput,
} from 'offline-interpreter-engine';
import {
  prefillThreads,
  parseEngineStatusFromJson,
  parseSpeakersFromJson,
  reconcileSingleSubtitlePatch,
  reconcileSubtitlesFromJson,
  toAudioRouteInfo,
  toEngineStatusSummary,
  toNativeSpeakers,
  toNativeSubtitles,
} from '../main/ets/ai/NativeCoreSessionBridge';
import {
  findLanguageOption,
  findSensitivityConfig,
  findSpeechSpeedConfig,
  findTtsVoice,
  findVadSegmentationConfig,
  getSpeakerDisplayName,
  InterpretationSessionMeta,
  supportsOfflineSpeech, SUPPORTED_LANGUAGES,
  normalizeSourceLangLock,
  QWEN3_TTS_VOICES,
  SessionGroupSection,
  SessionSpeakerItem,
  StoredSessionPayload,
  SubtitleRecord,
  SubtitleSentenceItem,
} from '../main/ets/model/InterpreterModels';
import {
  buildExportFilename,
  deriveSmartSessionTitle,
  formatSessionDuration,
  formatSessionExport,
  groupSessionsByDate,
} from '../main/ets/model/SessionUtils';
import { ThermalMonitor } from '../main/ets/system/ThermalMonitor';

class FailingCacheManager extends OfflineModelManager {
  protected checkCache(item: ModelRemoteFile, stamp: string, force: boolean): boolean {
    throw new Error(force ? 'deleteSync failed' : 'getSync failed');
  }
}

class LocalModels extends ModelFiles {
  invalidVariant: string = '';
  legacy: boolean = false;
  migrated: boolean = false;
  migrate(source: string, dest: string): void {
    this.migrated = source.endsWith('q8_0.gguf') && dest.endsWith('q4_k_m.gguf');
  }
  stampValue: string = 'original';
  valid: boolean = true;
  changeDuringCheck: boolean = false;
  stamp(path: string): string { return this.stampValue; }
  async matches(item: ModelRemoteFile, path: string): Promise<boolean> {
    if (item.relativePath.endsWith('q4_k_m.gguf') && path.endsWith('q8_0.gguf')) return this.legacy;
    if (this.changeDuringCheck) this.stampValue += 'x';
    return this.valid && (!this.invalidVariant || !path.includes(this.invalidVariant));
  }
}

/**
 * ArkTS shell unit tests.
 * The offline-interpreter-engine repository tests the native speech pipeline.
 */
export default function coreLogicTest(): void {
  describe('OfflineInterpreterShellLogic', () => {
    it('selectsOnlyRegularReplayFilesAndPrefersExactExtensions', 0, () => {
      const files: string[] = ['nested.wav', 'a.pcm', 'a.pcm.wav', 'b.WAV', '.hide.wav', 'meta.json'];
      const regular = (name: string): boolean => name !== 'nested.wav';
      expect(selectReplayFiles(files, 'all', regular).join(',')).assertEqual('a.pcm,a.pcm.wav,b.WAV');
      expect(selectReplayFiles(files, 'a.pcm', regular).join(',')).assertEqual('a.pcm');
      expect(selectReplayFiles(files, 'b', regular).join(',')).assertEqual('b.WAV');
      expect(selectReplayFiles(files, '../b.WAV', regular).length).assertEqual(0);
      expect(selectReplayFiles(files, 'nested.wav', regular).length).assertEqual(0);
    });

    it('rejectsAmbiguousReplayStem', 0, () => {
      let rejected = false;
      try { selectReplayFiles(['a.pcm', 'a.wav'], 'a', (_name: string): boolean => true); }
      catch (_err) { rejected = true; }
      expect(rejected).assertTrue();
    });

    it('rejectsBatchMetricCollisionsBeforeStartingReplay', 0, () => {
      const entries = ['first.wav', 'same.PCM', 'same.wav'];
      for (const filter of ['all', '']) {
        let rejected = false;
        try { selectReplayFiles(entries, filter, (_name: string): boolean => true); }
        catch (_err) { rejected = true; }
        expect(rejected).assertTrue();
      }
      expect(selectReplayFiles(entries, 'same.wav', (_name: string): boolean => true).join(',')).assertEqual('same.wav');
      expect(selectReplayFiles(entries, 'all', (name: string): boolean => name !== 'same.wav').length).assertEqual(2);
    });

    it('keepsRequiredModelsUnavailableUntilTheyPassVerification', 0, async () => {
      const files = new LocalModels();
      const manager = new OfflineModelManager(files);
      expect(manager.areRequiredModelsReady()).assertFalse();
      files.valid = false;
      await manager.verifyInstalled(true);
      expect(manager.getStatus(manager.catalog[0].id).status).assertEqual('ERROR');
      manager.refreshStates();
      expect(manager.getStatus(manager.catalog[0].id).errorMessage).assertEqual('文件校验失败，请重新下载。');
      expect(await manager.downloadModel(manager.catalog[0], false)).assertFalse();
      files.valid = true;
      await manager.verifyInstalled(true);
      expect(manager.areRequiredModelsReady()).assertTrue();
    });

    it('selects six prefill threads only for the tested Q4 configuration', 0, () => {
      const q4 = '/models/qwen3-asr-0.6b-q4_k_m.gguf';
      expect(prefillThreads('SGT-AL00 ', q4)).assertEqual(6);
      expect(prefillThreads('SGT-AL00', '/models/qwen3-asr-0.6b-q8_0.gguf')).assertEqual(4);
      expect(prefillThreads('other', q4)).assertEqual(4);
      expect(prefillThreads('SGT-AL00', '')).assertEqual(4);
    });
    it('checksFilesWhenVerificationCacheFails', 0, async () => {
      const files = new LocalModels();
      const manager = new FailingCacheManager(files);
      await manager.verifyInstalled();
      expect(manager.areRequiredModelsReady()).assertTrue();
      await manager.verifyInstalled(true);
      expect(manager.areRequiredModelsReady()).assertTrue();
      files.valid = false;
      await manager.verifyInstalled();
      expect(manager.areRequiredModelsReady()).assertFalse();
      expect(manager.getTranslatorGgufPath() === null).assertTrue();
    });
    it('prefersVerifiedQ4AndFallsBackToVerifiedQ8', 0, async () => {
      const files = new LocalModels();
      const manager = new OfflineModelManager(files);
      await manager.verifyInstalled(true);
      expect(manager.getQwen3AsrLlmGgufPath()?.endsWith('q4_k_m.gguf')).assertTrue();
      const smallMb = manager.totalRequiredMb();
      files.invalidVariant = 'q4_k_m';
      await manager.verifyInstalled(true);
      expect(manager.getQwen3AsrLlmGgufPath()?.endsWith('q8_0.gguf')).assertTrue();
      expect(manager.totalRequiredMb() > smallMb).assertTrue();
      files.invalidVariant = 'q8_0';
      await manager.verifyInstalled(true);
      expect(manager.isKindReady('QWEN3_ASR_0_6B')).assertTrue();
      files.valid = false;
      await manager.verifyInstalled(true);
      expect(manager.getQwen3AsrLlmGgufPath() === null).assertTrue();
    });
    it('migratesOnlyTheKnownMisnamedQ4', 0, async () => {
      const files = new LocalModels();
      const manager = new OfflineModelManager(files);
      await manager.verifyInstalled(true);
      expect(files.migrated).assertFalse();
      files.legacy = true;
      await manager.verifyInstalled(true);
      expect(files.migrated).assertTrue();
    });
    it('onlyPassesVerifiedModelsToTheEngine', 0, async () => {
      const files = new LocalModels();
      const manager = new OfflineModelManager(files);
      expect(manager.getTranslatorGgufPath() === null).assertTrue();
      await manager.verifyInstalled(true);
      expect(manager.areRequiredModelsReady()).assertTrue();
      expect(manager.getTranslatorGgufPath() !== null).assertTrue();
      files.stampValue = 'replaced';
      expect(manager.getTranslatorGgufPath() === null).assertTrue();
      expect(manager.isKokoroTtsModelReady()).assertFalse();
      files.valid = false;
      await manager.verifyInstalled(true);
      expect(manager.areRequiredModelsReady()).assertFalse();
      expect(manager.getQwen3AsrEncoderOnnxPath() === null).assertTrue();
      expect(manager.getStatus('hy_mt3_1_8b_q4_k_m').status).assertEqual('ERROR');
      files.valid = true;
      files.changeDuringCheck = true;
      await manager.verifyInstalled(true);
      expect(manager.getTranslatorGgufPath() === null).assertTrue();
    });
    it('modelScopeIsIsolatedAndHuggingFaceKeepsBothVerifiedFallbacks', 0, () => {
      for (const file of SPEECH_FILES) {
        const defaults = modelDownloadUrls(file, false);
        expect(defaults.length).assertEqual(2);
        expect(defaults[0]).assertEqual(file.url);
        expect(defaults[1]).assertEqual(file.fallbackUrl);
        const alternate = modelDownloadUrls(file, true);
        expect(alternate.length).assertEqual(3);
        expect(alternate[0].startsWith('https://huggingface.co/')).assertTrue();
        expect(alternate[1]).assertEqual(defaults[0]);
        expect(alternate[2]).assertEqual(defaults[1]);
      }
    });

    it('modelScopeOnlyFilesStillDownloadWithHuggingFaceSelected', 0, () => {
      const urls = modelDownloadUrls({
        url: 'https://www.modelscope.cn/models/example', relativePath: 'encoder.onnx',
        bytes: 1, sha256: 'f'.repeat(64),
      }, true);
      expect(urls.length).assertEqual(1);
      expect(urls[0]).assertEqual('https://www.modelscope.cn/models/example');
    });

    it('speechDownloadManifestMatchesEngineAndRejectsInvalidData', 0, () => {
      expect(SPEECH_FILES.length).assertEqual(5);
      let total: number = 0;
      for (const file of SPEECH_FILES) {
        expect(file.url.startsWith('https://www.modelscope.cn/models/')).assertTrue();
        expect((file.fallbackUrl ?? '').startsWith('https://www.modelscope.cn/models/')).assertTrue();
        expect(file.fallbackUrl === file.url).assertFalse();
        const bytes = file.bytes;
        const digest = file.sha256;
        expect(digest.length).assertEqual(64);
        expect(validModelFile(file, bytes, digest.toUpperCase())).assertTrue();
        expect(validModelFile(file, bytes - 1, digest)).assertFalse();
        expect(validModelFile(file, bytes, '0'.repeat(64))).assertFalse();
        total += bytes;
      }
      expect(total).assertEqual(136978239);
    });

    it('storageShowsUnitsAndDistinguishesUnavailableFromEmpty', 0, () => {
      expect(byteLabel(-1)).assertEqual('未能统计');
      expect(byteLabel(0)).assertEqual('0 B');
      expect(byteLabel(1023)).assertEqual('1023 B');
      expect(byteLabel(1536)).assertEqual('1.5 KB');
      expect(byteLabel(1048576)).assertEqual('1.0 MB');
      expect(byteLabel(1073741824)).assertEqual('1.00 GB');
    });

    it('environmentPrioritizesPendingCaptureStop', 0, () => {
      expect(readiness(false, false, true)).assertEqual('请先确认麦克风已停止');
      expect(readiness(false, false, false)).assertEqual('先准备离线资源');
      expect(readiness(true, false, false)).assertEqual('需要麦克风权限');
      expect(readiness(true, true, false)).assertEqual('基础条件已具备');
    });

    it('noticeSectionsPreferParagraphsThenLines', 0, () => {
      const paragraph = '甲'.repeat(1800) + '\n\n';
      const line = '乙'.repeat(1000) + '\r\n';
      const text = paragraph + line + '丙'.repeat(2800) + '尾';
      const parts = noticeSections(text);
      expect(parts[0]).assertEqual(paragraph);
      expect(parts[1]).assertEqual(line);
      expect(parts.join('')).assertEqual(text);
      expect(noticeSections('').length).assertEqual(0);
    });

    it('noticeSectionsKeepLongLinesAndUnicodeIntact', 0, () => {
      const prefix = 'a'.repeat(3199);
      const text = prefix + '🎧' + 'b'.repeat(3200 * 80) + '尾';
      const parts = noticeSections(text);
      expect(parts[0]).assertEqual(prefix);
      expect(parts[1].startsWith('🎧')).assertTrue();
      expect(parts.every((part: string): boolean => part.length > 0 && part.length <= 3200)).assertTrue();
      expect(parts.join('') === text).assertTrue();
      const split = noticeSections(prefix + '\r\n尾');
      expect(split[1]).assertEqual('\r\n尾');
    });

    it('languageVoiceAndPresetCatalogsAreConsistent', 0, () => {
      expect(normalizeSourceLangLock('FR')).assertEqual('fr');
      expect(normalizeSourceLangLock('DE')).assertEqual('de');
      expect(normalizeSourceLangLock('unknown')).assertEqual('auto');

      expect(QWEN3_TTS_VOICES.length).assertEqual(8);
      expect(findTtsVoice('zf_001').speakerKey).assertEqual('zf_001');
      expect(findTtsVoice('zm_009').speakerKey).assertEqual('zm_009');
      expect(findTtsVoice('af_maple').speakerKey).assertEqual('af_maple');
      // Legacy Qwen3 voice IDs migrate seamlessly to Kokoro voices
      expect(findTtsVoice('vivian').speakerKey).assertEqual('zf_001');
      expect(findTtsVoice('ryan').speakerKey).assertEqual('af_maple');
      expect(findTtsVoice('uncle_fu').speakerKey).assertEqual('zm_009');
      expect(findTtsVoice('invalid_id').id).assertEqual('zf_001');

      expect(SUPPORTED_LANGUAGES.length).assertEqual(12);
      for (const lang of SUPPORTED_LANGUAGES) {
        const supported: boolean = lang.code === 'zh' || lang.code === 'en';
        expect(findLanguageOption(lang.code).supportsTts).assertEqual(supported);
        expect(supportsOfflineSpeech(lang.code)).assertEqual(supported);
      }
      expect(supportsOfflineSpeech(' EN ')).assertTrue();
      expect(supportsOfflineSpeech('unknown')).assertFalse();

      expect(findSensitivityConfig('LOOSE').highThreshold).assertEqual(0.62);
      expect(findSensitivityConfig('STANDARD').lowThreshold).assertEqual(0.40);
      expect(findSensitivityConfig('STRICT').highThreshold).assertEqual(0.48);
      expect(findSpeechSpeedConfig('SLOW').rate).assertEqual(0.9);
      expect(findSpeechSpeedConfig('NORMAL').rate).assertEqual(1.2);
      expect(findSpeechSpeedConfig('NORMAL').rateLabel).assertEqual('1.2x');
      expect(findSpeechSpeedConfig('FAST').rate).assertEqual(1.4);
      expect(findSpeechSpeedConfig('FAST').rateLabel).assertEqual('1.4x');
      expect(findVadSegmentationConfig('BALANCED').minSilenceSec).assertEqual(1.15);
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

    it('thermalMonitorThreeTierMappingIsConsistent', 0, () => {
      expect(ThermalMonitor.mapThermalLevel(thermal.ThermalLevel.COOL)).assertEqual('NORMAL');
      expect(ThermalMonitor.mapThermalLevel(thermal.ThermalLevel.NORMAL)).assertEqual('NORMAL');
      expect(ThermalMonitor.mapThermalLevel(thermal.ThermalLevel.WARM)).assertEqual('WARM');
      expect(ThermalMonitor.mapThermalLevel(thermal.ThermalLevel.HOT)).assertEqual('HOT');
    });

    it('nativeCoreBridgeReconcilesObservedV2RecordsInPlace', 0, () => {
      const snap1Json: string =
        '[{"id":101,"role":"OTHER","detectedLang":"en","originalText":"Hello team.","translatedText":null,' +
        '"isTranslating":true,"speakerId":"A","latencyMs":null,"stageLatency":null,"timestampMs":1700000001000,' +
        '"unstableTail":"Let us begin","isStreamingAsr":true,' +
        '"sentences":[{"idx":0,"source":"Hello team.","translation":"","state":"translating",' +
        '"speakerId":"A","startSec":0.0,"endSec":1.2,"utteranceId":1}]}]';

      const first: SubtitleRecord[] = reconcileSubtitlesFromJson([], snap1Json);
      expect(first.length).assertEqual(1);
      expect(first[0].id).assertEqual(101);
      expect(first[0].isStreamingAsr).assertTrue();
      expect(first[0].unstableTail).assertEqual('Let us begin');
      expect(first[0].sentences.length).assertEqual(1);
      expect(first[0].sentences[0].state).assertEqual('translating');

      const cardRef: SubtitleRecord = first[0];
      const sent0Ref: SubtitleSentenceItem = first[0].sentences[0];

      const snap2Json: string =
        '[{"id":101,"role":"OTHER","detectedLang":"en","originalText":"Hello team. Let us begin.",' +
        '"translatedText":"大家好。我们开始吧。","isTranslating":false,"speakerId":"A","latencyMs":640,' +
        '"stageLatency":{"asrMs":210,"speakerMs":30,"translateMs":400,"translateTokensPerSec":32.5,' +
        '"totalSubtitleMs":640,"totalAudioTtfaMs":null},"timestampMs":1700000001000,' +
        '"unstableTail":"","isStreamingAsr":false,"sentences":[' +
        '{"idx":0,"source":"Hello team.","translation":"大家好。","state":"done","speakerId":"A","startSec":0.0,"endSec":1.2,"utteranceId":1},' +
        '{"idx":1,"source":"Let us begin.","translation":"我们开始吧。","state":"done","speakerId":"A","startSec":1.2,"endSec":2.4,"utteranceId":2}' +
        ']}]';

      const second: SubtitleRecord[] = reconcileSubtitlesFromJson(first, snap2Json);
      expect(second.length).assertEqual(1);
      // Preserves exact @ObservedV2 object identity for ArkUI V2 ForEach keys
      expect(second[0] === cardRef).assertTrue();
      expect(second[0].sentences[0] === sent0Ref).assertTrue();
      expect(second[0].translatedText).assertEqual('大家好。我们开始吧。');
      expect(second[0].isTranslating).assertFalse();
      expect(second[0].isStreamingAsr).assertFalse();
      expect(second[0].sentences.length).assertEqual(2);
      expect(second[0].sentences[0].translation).assertEqual('大家好。');
      expect(second[0].sentences[0].state).assertEqual('done');
      expect(second[0].sentences[1].translation).assertEqual('我们开始吧。');
      expect(second[0].stageLatency !== null && second[0].stageLatency.translateMs === 400).assertTrue();

      const nativeSubs: NativeSubtitleInput[] = toNativeSubtitles(second);
      expect(nativeSubs.length).assertEqual(1);
      expect(nativeSubs[0].sentences.length).assertEqual(2);
      expect(nativeSubs[0].speakerId).assertEqual('A');

      // O(1) incremental single-card patch preserves exact card object identity and persist flag
      const patchJson: string =
        '{"persist":false,"card":{"id":101,"role":"OTHER","detectedLang":"en",' +
        '"originalText":"Hello team. Let us begin.","translatedText":"大家好。我们开始吧。",' +
        '"isTranslating":false,"speakerId":"A","latencyMs":640,"stageLatency":null,' +
        '"timestampMs":1700000001000,"unstableTail":"next clause","isStreamingAsr":true,"sentences":[]}}';
      const patched = reconcileSingleSubtitlePatch(second, patchJson);
      expect(patched.persist).assertFalse();
      expect(patched.structureChanged).assertFalse();
      expect(patched.items === second).assertTrue();
      expect(patched.items[0] === cardRef).assertTrue();
      expect(patched.items[0].unstableTail).assertEqual('next clause');

      const appendJson: string =
        '{"persist":true,"card":{"id":102,"role":"OTHER","detectedLang":"en",' +
        '"originalText":"Second card.","translatedText":"第二张卡片。",' +
        '"isTranslating":false,"speakerId":"B","latencyMs":320,"stageLatency":null,' +
        '"timestampMs":1700000005000,"unstableTail":"","isStreamingAsr":false,"sentences":[]}}';
      const appended = reconcileSingleSubtitlePatch(patched.items, appendJson);
      expect(appended.persist).assertTrue();
      expect(appended.structureChanged).assertTrue();
      expect(appended.items.length).assertEqual(2);
      expect(appended.items[1].id).assertEqual(102);
    });

    it('nativeCoreBridgeParsesSpeakersStatusAndRouteInfo', 0, () => {
      const spkJson: string =
        '[{"id":"A","defaultLabel":"说话人 A","customName":"Alex","colorIndex":0,"sampleCount":3},' +
        '{"id":"B","defaultLabel":"说话人 B","customName":null,"colorIndex":1,"sampleCount":2}]';
      const speakers: SessionSpeakerItem[] = parseSpeakersFromJson(spkJson);
      expect(speakers.length).assertEqual(2);
      expect(getSpeakerDisplayName(speakers[0])).assertEqual('Alex');
      expect(getSpeakerDisplayName(speakers[1])).assertEqual('说话人 B');

      const nativeSpks: NativeSpeakerInput[] = toNativeSpeakers(speakers);
      expect(nativeSpks[0].customName).assertEqual('Alex');
      expect(nativeSpks[1].customName).assertEqual('');

      const statusJson: string =
        '{"segmenterBackend":"Silero-VAD v5 C++ (1150ms) · CAM++ 声纹切分",' +
        '"asrBackend":"Qwen3-ASR (ORT INT8 + llama.cpp)","speakerBackend":"CAM++ NPU (HIAI_F)",' +
        '"translatorBackend":"Hy-MT3-1.8B Q4_K_M (llama.cpp)","ttsBackend":"Qwen3-TTS-12Hz-0.6B (FastSnakeBeta)",' +
        '"asrReady":true,"translatorReady":true,"speakerReady":true,"ttsReady":true}';
      const st: NativeCoreEngineStatus = parseEngineStatusFromJson(statusJson);
      expect(st.asrReady).assertTrue();
      expect(st.translatorReady).assertTrue();
      expect(st.ttsReady).assertTrue();
      expect(toEngineStatusSummary(st).speakerBackend).assertEqual('CAM++ NPU (HIAI_F)');

      const route = toAudioRouteInfo({
        builtInMicName: 'OHAudio Built-in Mic',
        isBuiltInMicAvailable: true,
        isMicLocked: true,
      });
      expect(route.builtInMicName).assertEqual('OHAudio Built-in Mic');
      expect(route.isMicLocked).assertTrue();

      const emptyRoute = toAudioRouteInfo({
        builtInMicName: '',
        isBuiltInMicAvailable: false,
        isMicLocked: false,
      });
      expect(emptyRoute.builtInMicName === null).assertTrue();
    });
  });
}
