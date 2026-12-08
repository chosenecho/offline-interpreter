"""
一键从 ModelScope 高速下载 Phase 0 所需全部离线模型（国内直连高速）：
- vad:        manyeyes/silero-vad-v5-onnx (2.2 MB)
- sensevoice: pengzhendong/sherpa-onnx-sense-voice-zh-en-ja-ko-yue (仅下 model.int8.onnx + tokens.txt, ~228 MB)
- campp:      fengge2024/3dspeaker_speech_campplus_sv_zh_en_16k-common_advanced.onnx (27 MB)
- kokoro:     liaowenbin/kokoro-int8-multi-lang-v1_1 (INT8 多语种 ~170 MB)
- hymt3_gguf: Tencent-Hunyuan/Hy-MT3-1.8B-GGUF (官方 Q4_K_M ~1.28 GB)
- hymt3_bf16: Tencent-Hunyuan/Hy-MT3-1.8B (原始权重，用于 AngelSlim 1.25-bit 量化评测)
"""

from __future__ import annotations

import argparse
from pathlib import Path

from config import MODELS_DIR

MODELSCOPE_SPECS = {
    "vad": {
        "repo_id": "manyeyes/silero-vad-v5-onnx",
        "local_dir": MODELS_DIR / "silero-vad-v5",
        "allow_patterns": ["silero_vad.onnx"],
    },
    "sensevoice": {
        "repo_id": "pengzhendong/sherpa-onnx-sense-voice-zh-en-ja-ko-yue",
        "local_dir": MODELS_DIR / "sensevoice-small",
        "allow_patterns": ["model.int8.onnx", "tokens.txt"],
    },
    "campp": {
        "repo_id": "fengge2024/3dspeaker_speech_campplus_sv_zh_en_16k-common_advanced.onnx",
        "local_dir": MODELS_DIR / "campp",
        "allow_patterns": ["3dspeaker_speech_campplus_sv_zh_en_16k-common_advanced.onnx"],
    },
    "melotts": {
        "repo_id": "liaowenbin/vits-melo-tts-zh_en",
        "local_dir": MODELS_DIR / "vits-melo-tts-zh_en",
        "allow_patterns": None,
    },
    "matcha": {
        "repo_id": "bujidc/matcha-icefall-zh-baker",
        "local_dir": MODELS_DIR / "matcha-icefall-zh-baker",
        "allow_patterns": None,
    },
    "hymt3_iq2m": {
        "repo_id": "chosenecho/Hy-MT3-1.8B-GGUF",
        "local_dir": MODELS_DIR / "hy-mt3-1.8b",
        "allow_patterns": ["Hy-MT3-1.8B-imatrix-IQ2_M.gguf"],
    },
    "hymt3_q3ks": {
        "repo_id": "chosenecho/Hy-MT3-1.8B-GGUF",
        "local_dir": MODELS_DIR / "hy-mt3-1.8b",
        "allow_patterns": ["Hy-MT3-1.8B-imatrix-Q3_K_S.gguf"],
    },
    "hymt3_gguf": {
        "repo_id": "Tencent-Hunyuan/Hy-MT3-1.8B-GGUF",
        "local_dir": MODELS_DIR / "hy-mt3-1.8b",
        "allow_patterns": ["Hy-MT3-1.8B-Q4_K_M.gguf"],
    },
    "hymt3_bf16": {
        "repo_id": "Tencent-Hunyuan/Hy-MT3-1.8B",
        "local_dir": MODELS_DIR / "hy-mt3-1.8b-bf16",
        "allow_patterns": None,
    },
}


def download_one(key: str) -> None:
    from modelscope.hub.snapshot_download import snapshot_download

    spec = MODELSCOPE_SPECS[key]
    local_dir: Path = spec["local_dir"]
    local_dir.mkdir(parents=True, exist_ok=True)
    print(f"[ModelScope] 开始下载 {key}: {spec['repo_id']} -> {local_dir}")
    snapshot_download(
        spec["repo_id"],
        local_dir=str(local_dir),
        allow_patterns=spec["allow_patterns"],
    )
    print(f"[DONE      ] {key} 就绪")


def main() -> None:
    parser = argparse.ArgumentParser(description="从 ModelScope 下载 Phase 0 离线模型")
    parser.add_argument(
        "--only",
        nargs="+",
        choices=list(MODELSCOPE_SPECS.keys()) + ["voice", "all"],
        default=["voice"],
        help="voice=vad+sensevoice+campp+kokoro; all=含官方 Hy-MT3-1.8B-Q4_K_M GGUF",
    )
    args = parser.parse_args()

    keys: list[str] = []
    for item in args.only:
        if item == "voice":
            keys.extend(["vad", "sensevoice", "campp", "melotts", "matcha"])
        elif item == "all":
            keys.extend(["vad", "sensevoice", "campp", "melotts", "matcha", "hymt3_iq2m"])
        else:
            keys.append(item)

    seen = set()
    for k in keys:
        if k not in seen:
            seen.add(k)
            download_one(k)


if __name__ == "__main__":
    main()
