"""
Hy-MT3-1.8B 端侧量化横向对比评测脚手架（对齐 PRD 3.4 节 & Phase 0 验收）：
用于对比同一批多语种测试句在：
  1. BF16 原版（transformers）
  2. INT4 / Q4_K_M（llama.cpp GGUF）
  3. AngelSlim 1.25-bit 超低比特量化权重
之间的单句延迟（TTFT / 总耗时 / 吐字速度 TPS）并导出 JSONL 供官方 TransRubric 打分。
"""

from __future__ import annotations

import argparse
import json
from pathlib import Path
import statistics
import time

from config import HyMt3Config
from engines.translator import HyMt3Translator

# 默认内置多语种口语/演讲抽样测试集（中/英/日/韩/粤）
SAMPLE_EVAL_CASES = [
    {"id": "en_01", "src_lang": "en", "tgt_lang": "zh", "source": "Before we kick off the architecture review, let's align on the latency budget for edge deployment."},
    {"id": "en_02", "src_lang": "en", "tgt_lang": "zh", "source": "Wait, I think we should keep the audio pipeline completely offline so users never have to worry about meeting privacy."},
    {"id": "en_03", "src_lang": "en", "tgt_lang": "zh", "source": "If the speaker doesn't pause for more than fifteen seconds, the VAD module will force a clean split."},
    {"id": "ja_01", "src_lang": "ja", "tgt_lang": "zh", "source": "本日の定例会議では、来月のリリーススケジュールと端末側のメモリ最適化について議論します。"},
    {"id": "ko_01", "src_lang": "ko", "tgt_lang": "zh", "source": "오프라인 번역 모델의 지연 시간을 2.5초 이내로 줄이는 것이 이번 분기의 핵심 목표입니다."},
    {"id": "yue_01", "src_lang": "yue", "tgt_lang": "zh", "source": "唔好意思，可唔可以讲慢少少，我哋想确认一下呢个方案嘅最终报价。"},
    {"id": "zh_01", "src_lang": "zh", "tgt_lang": "en", "source": "这套方案不需要自制耳机硬件，直接用手机内置麦克风收音配合夹耳式耳机播放译文即可。"},
]


def main() -> None:
    parser = argparse.ArgumentParser(description="Hy-MT3-1.8B 量化性能与质量评测脚本")
    parser.add_argument("--tag", required=True, help="本次评测标签，例如 bf16 / q4_k_m / angelslim_1.25bit")
    parser.add_argument("--backend", default="llama_server", choices=["llama_server", "llama_cpp", "transformers", "mock"])
    parser.add_argument("--server-url", default="http://127.0.0.1:8080/v1/chat/completions")
    parser.add_argument("--gguf", type=Path, default=None, help="GGUF 权重路径")
    parser.add_argument("--hf-dir", type=Path, default=None, help="HF/ModelScope 权重目录")
    parser.add_argument("--temp", type=float, default=0.2, help="采样温度（可对比 0.2 与官方 0.7）")
    parser.add_argument("--out", type=Path, default=Path("data/benchmark_results.jsonl"))
    args = parser.parse_args()

    cfg = HyMt3Config(backend=args.backend, server_url=args.server_url, temperature=args.temp)
    if args.gguf:
        cfg.gguf_path = args.gguf
    if args.hf_dir:
        cfg.hf_model_dir = args.hf_dir

    translator = HyMt3Translator(cfg)
    latencies: list[float] = []
    args.out.parent.mkdir(parents=True, exist_ok=True)

    print(f"[BENCH] tag={args.tag} backend={args.backend} temp={args.temp}")
    records = []
    for item in SAMPLE_EVAL_CASES:
        translated, ms = translator.translate(item["source"], item["tgt_lang"], use_context=False)
        latencies.append(ms)
        rec = {
            "tag": args.tag,
            "id": item["id"],
            "src_lang": item["src_lang"],
            "tgt_lang": item["tgt_lang"],
            "source": item["source"],
            "translation": translated,
            "latency_ms": round(ms, 1),
            "timestamp": int(time.time()),
        }
        records.append(rec)
        print(f"  [{item['id']}] {ms:6.1f} ms | {translated}")

    with open(args.out, "a", encoding="utf-8") as f:
        for r in records:
            f.write(json.dumps(r, ensure_ascii=False) + "\n")

    p50 = statistics.median(latencies)
    avg = statistics.mean(latencies)
    print(f"\n[SUMMARY] tag={args.tag} | count={len(latencies)} | avg={avg:.1f}ms | p50={p50:.1f}ms")
    print(f"[SAVED  ] 已追加写入 {args.out}（可直接送入 Hy-MT3 官方 TransRubric 进行自动评分）")


if __name__ == "__main__":
    main()
