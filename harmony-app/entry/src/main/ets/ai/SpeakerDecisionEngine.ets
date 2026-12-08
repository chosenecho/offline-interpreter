import {
  SensitivityConfig,
  SpeakerDecisionResult,
} from '../model/InterpreterModels';

const MIN_DURATION_FOR_SV_S: number = 0.80;

export class SpeakerDecisionEngine {
  static cosineSimilarity(a: Float32Array, b: Float32Array): number {
    if (a.length !== b.length || a.length === 0) {
      return 0;
    }
    let dot: number = 0;
    let normA: number = 0;
    let normB: number = 0;
    for (let i = 0; i < a.length; i++) {
      const va: number = a[i];
      const vb: number = b[i];
      dot += va * vb;
      normA += va * va;
      normB += vb * vb;
    }
    const denom: number = Math.sqrt(normA) * Math.sqrt(normB);
    return denom <= 1e-8 ? 0 : dot / denom;
  }

  static decide(
    detectedLang: string,
    targetLangCode: string,
    durationSeconds: number,
    similarity: number | null,
    voiceprintEnabled: boolean,
    sensitivity: SensitivityConfig
  ): SpeakerDecisionResult {
    const sameLang: boolean = detectedLang.trim().toLowerCase() === targetLangCode.trim().toLowerCase();

    // 1. 未注册声纹或关闭过滤 -> 降级为 LID 判定
    if (!voiceprintEnabled || similarity === null) {
      if (sameLang) {
        return {
          role: 'SELF',
          similarity: similarity,
          reason: 'LID降级: 语种与目标语一致',
          shouldTranslate: false,
        };
      }
      return {
        role: 'OTHER',
        similarity: similarity,
        reason: `LID降级: 检测到外语(${detectedLang})`,
        shouldTranslate: true,
      };
    }

    // 2. 极短填充词防误触发
    if (durationSeconds < MIN_DURATION_FOR_SV_S && sameLang) {
      return {
        role: 'SELF',
        similarity: similarity,
        reason: '短句+目标语一致防误播',
        shouldTranslate: false,
      };
    }

    // 3. 高置信本人声纹
    if (similarity >= sensitivity.highThreshold) {
      return {
        role: 'SELF',
        similarity: similarity,
        reason: `CAM++高置信本人(sim=${similarity.toFixed(2)})`,
        shouldTranslate: false,
      };
    }

    // 4. 灰区 [low, high)：联合 LID 裁决
    if (similarity >= sensitivity.lowThreshold) {
      if (sameLang) {
        return {
          role: 'SELF',
          similarity: similarity,
          reason: '灰区+LID一致判本人',
          shouldTranslate: false,
        };
      }
      return {
        role: 'OTHER',
        similarity: similarity,
        reason: `灰区+外语(${detectedLang})判对方`,
        shouldTranslate: true,
      };
    }

    // 5. 低相似度：对方发言
    if (sameLang) {
      return {
        role: 'OTHER',
        similarity: similarity,
        reason: '对方发言已为目标语，无需翻译',
        shouldTranslate: false,
      };
    }
    return {
      role: 'OTHER',
      similarity: similarity,
      reason: `CAM++判定对方(sim=${similarity.toFixed(2)})`,
      shouldTranslate: true,
    };
  }
}
