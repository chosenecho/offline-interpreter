import { SensitivityConfig, SpeakerDecisionResult } from '../../model/InterpreterModels';
import { SpeakerAnalysis, Transcript } from '../contracts/PipelineTypes';
import { detectTextLanguage } from '../layers/asr/TextLanguage';

const MIN_DURATION_FOR_SV_S: number = 0.80;

/**
 * 跨层路由策略（汇聚 ASR 语种 + 说话人声纹相似度）：
 * 判定发言属于 SELF 还是 OTHER，以及是否需要送入翻译层。
 */
export class RoutingPolicy {
  static decide(
    transcript: Transcript,
    analysis: SpeakerAnalysis,
    targetLangCode: string,
    voiceprintActive: boolean,
    sensitivity: SensitivityConfig
  ): SpeakerDecisionResult {
    // Keep Qwen's language for display/metadata, not for deciding who spoke.
    // The prior ASR used script evidence and treated guessed English as tentative.
    const useLegacyEvidence: boolean = transcript.langBasis === 'model';
    const routingLang: string = useLegacyEvidence ? detectTextLanguage(transcript.text) : transcript.lang;
    const languageTrusted: boolean = useLegacyEvidence
      ? routingLang !== 'en' && routingLang !== 'und'
      : transcript.langBasis === 'manual' || transcript.langBasis === 'script';
    return RoutingPolicy.decideFromFields(
      routingLang,
      targetLangCode,
      analysis.cleanSec,
      analysis.selfSimilarity,
      voiceprintActive,
      sensitivity,
      languageTrusted
    );
  }

  static decideFromFields(
    detectedLang: string,
    targetLangCode: string,
    cleanDurationSec: number,
    similarity: number | null,
    voiceprintEnabled: boolean,
    sensitivity: SensitivityConfig,
    languageTrusted: boolean = true
  ): SpeakerDecisionResult {
    const sameLang: boolean =
      languageTrusted &&
      detectedLang !== 'und' &&
      detectedLang.trim().toLowerCase() === targetLangCode.trim().toLowerCase();

    if (!voiceprintEnabled || similarity === null) {
      if (sameLang) {
        return { role: 'SELF', similarity: similarity, reason: 'LID降级: 目标语一致', shouldTranslate: false };
      }
      return { role: 'OTHER', similarity: similarity, reason: `LID降级: 外语(${detectedLang})`, shouldTranslate: true };
    }

    if (cleanDurationSec < MIN_DURATION_FOR_SV_S && sameLang) {
      return { role: 'SELF', similarity: similarity, reason: '短句+目标语一致防误播', shouldTranslate: false };
    }

    if (similarity >= sensitivity.highThreshold) {
      return { role: 'SELF', similarity: similarity, reason: `CAM++高置信本人(${similarity.toFixed(2)})`, shouldTranslate: false };
    }

    if (similarity >= sensitivity.lowThreshold) {
      if (sameLang) {
        return { role: 'SELF', similarity: similarity, reason: '灰区+LID一致判本人', shouldTranslate: false };
      }
      return { role: 'OTHER', similarity: similarity, reason: `灰区+外语(${detectedLang})判对方`, shouldTranslate: true };
    }

    if (sameLang) {
      return { role: 'OTHER', similarity: similarity, reason: '对方已为目标语，仅记字幕', shouldTranslate: false };
    }
    return { role: 'OTHER', similarity: similarity, reason: `CAM++判定对方(${similarity.toFixed(2)})`, shouldTranslate: true };
  }
}
