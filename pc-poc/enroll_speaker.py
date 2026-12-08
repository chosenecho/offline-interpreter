"""
5 秒本人声纹注册工具（对齐 PRD Story 2）：
使用阿里 3D-Speaker CAM++ 提取本地声纹向量并保存为 data/user_voiceprint.npy，不保留原始录音。
"""

from __future__ import annotations

import argparse
import numpy as np
import sounddevice as sd

from config import AppConfig, DATA_DIR, VOICEPRINT_PATH
from engines.vad_asr_diar import SherpaFrontend

PROMPT_TEXT = "你好，我正在录入我的个人声纹，用来区分我自己和对方的声音，方便进行实时离线同声传译。"


def main() -> None:
    parser = argparse.ArgumentParser(description="5 秒本人声纹注册（CAM++）")
    parser.add_argument("--duration", type=float, default=5.0, help="录音时长（秒），默认 5 秒")
    parser.add_argument("--device", type=int, default=None, help="输入麦克风设备 ID（默认系统麦克风）")
    args = parser.parse_args()

    cfg = AppConfig()
    if not cfg.paths.campp_onnx.exists():
        raise FileNotFoundError(
            f"未找到 CAM++ 模型: {cfg.paths.campp_onnx}\n请先运行: python download_models.py --only campp"
        )

    print("============================================================")
    print("请在倒计时结束后，用正常语速清晰朗读以下句子：")
    print(f"  「{PROMPT_TEXT}」")
    print("============================================================")
    input("按 Enter 开始 5 秒录音...")

    sr = cfg.vad.sample_rate
    num_samples = int(sr * args.duration)
    print(f"[REC] 正在录音 ({args.duration:.1f}s)...")
    audio = sd.rec(num_samples, samplerate=sr, channels=1, dtype="float32", device=args.device)
    sd.wait()
    samples = audio[:, 0]

    rms = float(np.sqrt(np.mean(samples**2)))
    if rms < 0.005:
        print(f"[WARN] 录音音量过低 (rms={rms:.5f})，请靠近麦克风重试。")
        return

    frontend = SherpaFrontend(cfg)
    emb = frontend.extract_embedding(samples)
    if emb is None:
        print("[FAIL] 有效人声不足，未能提取声纹，请重录。")
        return

    DATA_DIR.mkdir(parents=True, exist_ok=True)
    np.save(str(VOICEPRINT_PATH), emb)
    print(f"[OK] 本人声纹向量已保存至: {VOICEPRINT_PATH} (dim={emb.shape[0]}, 原始录音已销毁)")


if __name__ == "__main__":
    main()
