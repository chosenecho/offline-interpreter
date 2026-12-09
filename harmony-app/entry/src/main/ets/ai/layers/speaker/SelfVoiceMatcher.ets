/**
 * 纯声学向量相似度计算（仅关注声纹向量，不读取文本或语种）。
 */
export class SelfVoiceMatcher {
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

  static maxAnchorSimilarity(emb: Float32Array | null, anchors: Float32Array[]): number | null {
    if (emb === null || emb.length === 0 || anchors.length === 0) {
      return null;
    }
    let best: number = -1;
    for (let i = 0; i < anchors.length; i++) {
      const sim: number = SelfVoiceMatcher.cosineSimilarity(emb, anchors[i]);
      if (sim > best) {
        best = sim;
      }
    }
    return best > -1 ? best : null;
  }
}
