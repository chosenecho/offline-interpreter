"""
PC 端全离线同声传译主程序（默认内置 Hy-MT3-1.8B-imatrix-IQ2_M.gguf + Vulkan 自动拉起）：
- 输入：电脑/外置麦克风（或 --wav 离线音频文件回放）
- 输出：蓝牙夹耳式耳机 A2DP 立体声（--output-device 指定播放设备，绝不切 HFP）
- 链路：Silero-VAD (≥800ms整句) -> SenseVoice-Small + CAM++ 本人声纹过滤 ->
        Hy-MT3-1.8B-imatrix-IQ2_M (Vulkan) -> MeloTTS (44.1kHz 子句流式播报)
"""

from __future__ import annotations

import argparse
from pathlib import Path
import queue
import shutil
import subprocess
import threading
import time
from typing import Optional
import numpy as np
import requests
import sounddevice as sd
import soundfile as sf

from config import AppConfig, VOICEPRINT_PATH
from engines.translator import HyMt3Translator
from engines.tts import SherpaTtsEngine
from engines.vad_asr_diar import SherpaFrontend, SpeakerRole, load_voiceprint


def list_audio_devices() -> None:
    print("=== 可用音频设备列表 ===")
    for idx, dev in enumerate(sd.query_devices()):
        io_tag = []
        if dev["max_input_channels"] > 0:
            io_tag.append(f"IN:{dev['max_input_channels']}")
        if dev["max_output_channels"] > 0:
            io_tag.append(f"OUT:{dev['max_output_channels']}")
        print(f"  [{idx:2d}] {'/'.join(io_tag):12s} | {dev['name']}")


def find_llama_server() -> Optional[str]:
    found = shutil.which("llama-server")
    if found:
        return found
    local_app = Path.home() / "AppData" / "Local" / "Microsoft" / "WinGet" / "Packages"
    if local_app.exists():
        for pkg in local_app.glob("ggml.llamacpp*"):
            exe = pkg / "llama-server.exe"
            if exe.exists():
                return str(exe)
    return None


def start_managed_llama_server(gguf_path: Path, port: int = 18080) -> subprocess.Popen:
    exe = find_llama_server()
    if not exe:
        raise FileNotFoundError(
            "未找到 llama-server.exe，请先安装: winget install ggml.llamacpp"
        )
    if not gguf_path.exists():
        raise FileNotFoundError(
            f"未找到模型权重: {gguf_path}\n请先运行: python download_models.py --only hymt3_iq2m"
        )
    rel_gguf = str(gguf_path)
    try:
        rel_gguf = str(gguf_path.relative_to(Path.cwd())).replace("\\", "/")
    except ValueError:
        pass

    print(f"[SERVER] 正在启动本地 Vulkan 加速推理服务 ({gguf_path.name}, port={port})...")
    proc = subprocess.Popen(
        [exe, "-m", rel_gguf, "--port", str(port), "-c", "2048", "-ngl", "99"],
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    )
    health_url = f"http://127.0.0.1:{port}/health"
    for _ in range(60):
        if proc.poll() is not None:
            raise RuntimeError(f"llama-server 意外退出 (code={proc.returncode})")
        try:
            r = requests.get(health_url, timeout=1.5)
            if r.status_code == 200 and r.json().get("status") == "ok":
                print(f"[SERVER] 就绪: http://127.0.0.1:{port}")
                return proc
        except Exception:
            pass
        time.sleep(0.5)
    proc.terminate()
    raise TimeoutError("等待 llama-server 启动超时")


def process_segment(
    seg: np.ndarray,
    frontend: SherpaFrontend,
    translator: HyMt3Translator,
    tts: Optional[SherpaTtsEngine],
    play_queue: "queue.Queue[Optional[tuple[np.ndarray, int]]]",
    target_lang: str,
) -> None:
    # 1. ASR + CAM++ 声纹联合判定
    t_asr0 = time.perf_counter()
    asr, decision = frontend.recognize_and_verify(seg)
    asr_ms = (time.perf_counter() - t_asr0) * 1000.0

    if not asr.text:
        return

    sim_str = "N/A" if decision.similarity is None else f"{decision.similarity:.3f}"
    role_label = "我" if decision.role == SpeakerRole.SELF else f"对方({asr.lang})"

    # 2. 单向听译过滤：本人发言或无需翻译 -> 仅打印原文气泡，不翻译不播报
    if not decision.should_translate:
        print(
            f"\n[{role_label}] {asr.text}\n"
            f"   └─ 跳过播报 | {decision.reason} | sim={sim_str} | ASR={asr_ms:.0f}ms"
        )
        return

    # 3. Hy-MT3-1.8B-imatrix-IQ2_M 整句翻译
    translated, mt_ms = translator.translate(asr.text, target_lang=target_lang, use_context=True)

    # 4. MeloTTS 子句流式合成（首短句出音即刻推入耳机播放队列）
    tts_first_ms = 0.0
    if tts is not None and translated:
        for idx, (wav, sr, chunk_ms, _clause) in enumerate(
            tts.synthesize_stream(translated, lang=target_lang)
        ):
            if idx == 0:
                tts_first_ms = chunk_ms
            play_queue.put((wav, sr))

    ttfa_ms = asr_ms + mt_ms + tts_first_ms
    print(
        f"\n[{role_label}] 原文：{asr.text}\n"
        f"   ├─ 译文：{translated}\n"
        f"   └─ 首音延迟(TTFA)={ttfa_ms:.0f}ms (ASR={asr_ms:.0f}ms, MT={mt_ms:.0f}ms, TTS首块={tts_first_ms:.0f}ms)"
        f" | {decision.reason}"
    )


def playback_worker(
    play_queue: "queue.Queue[Optional[tuple[np.ndarray, int]]]",
    output_device: Optional[int],
) -> None:
    while True:
        item = play_queue.get()
        if item is None:
            break
        wav, sr = item
        try:
            sd.play(wav, samplerate=sr, device=output_device, blocking=True)
        except Exception as exc:
            print(f"[WARN] 音频播放失败: {exc}")


def run_wav_file(
    wav_path: Path,
    frontend: SherpaFrontend,
    translator: HyMt3Translator,
    tts: Optional[SherpaTtsEngine],
    play_queue: "queue.Queue[Optional[tuple[np.ndarray, int]]]",
    target_lang: str,
) -> None:
    data, sr = sf.read(str(wav_path), dtype="float32")
    if data.ndim > 1:
        data = data[:, 0]
    if sr != 16000:
        raise ValueError(f"测试音频采样率需为 16000Hz，当前为 {sr}Hz")

    chunk_size = 512
    print(f"[WAV] 开始回放离线测试文件: {wav_path} ({len(data)/sr:.1f}s)")
    for i in range(0, len(data), chunk_size):
        chunk = data[i : i + chunk_size]
        for seg in frontend.accept_waveform(chunk):
            process_segment(seg, frontend, translator, tts, play_queue, target_lang)
    for seg in frontend.flush():
        process_segment(seg, frontend, translator, tts, play_queue, target_lang)


def main() -> None:
    parser = argparse.ArgumentParser(description="PC 端全离线同声传译（Hy-MT3-1.8B IQ2_M + MeloTTS）")
    parser.add_argument("--list-devices", action="store_true", help="列出本机音频输入/输出设备")
    parser.add_argument("--input-device", type=int, default=None, help="麦克风输入设备 ID")
    parser.add_argument("--output-device", type=int, default=None, help="蓝牙耳机播放设备 ID")
    parser.add_argument("--target-lang", default="zh", choices=["zh", "en", "ja", "ko", "yue"])
    parser.add_argument("--backend", default="llama_server", choices=["llama_server", "llama_cpp", "transformers", "mock"])
    parser.add_argument("--server-url", default="", help="已有外部 llama-server 地址（留空则自动托管拉起）")
    parser.add_argument("--port", type=int, default=18080, help="自动拉起 llama-server 的本地端口")
    parser.add_argument("--gguf", type=Path, default=None, help="自定义 Hy-MT3 GGUF 权重路径")
    parser.add_argument("--wav", type=Path, default=None, help="使用 16kHz WAV 文件代替实时麦克风")
    parser.add_argument("--no-tts", action="store_true", help="仅打印字幕，禁用 TTS 语音播报")
    parser.add_argument("--disable-sv", action="store_true", help="禁用 CAM++ 声纹过滤（强制降级为 LID）")
    args = parser.parse_args()

    if args.list_devices:
        list_audio_devices()
        return

    cfg = AppConfig(target_lang=args.target_lang)
    cfg.translator.backend = args.backend
    if args.gguf is not None:
        cfg.translator.gguf_path = args.gguf

    managed_server: Optional[subprocess.Popen] = None
    if cfg.translator.backend == "llama_server":
        if args.server_url:
            cfg.translator.server_url = args.server_url
        else:
            managed_server = start_managed_llama_server(cfg.translator.gguf_path, port=args.port)
            cfg.translator.server_url = f"http://127.0.0.1:{args.port}/v1/chat/completions"

    if args.disable_sv:
        cfg.speaker.enabled = False

    play_queue: queue.Queue[Optional[tuple[np.ndarray, int]]] = queue.Queue()
    player = threading.Thread(target=playback_worker, args=(play_queue, args.output_device), daemon=True)
    player.start()

    try:
        vp = load_voiceprint(VOICEPRINT_PATH)
        print(f"[INIT] 声纹状态: {'已加载本人声纹' if vp is not None else '未注册(自动降级LID模式)'}")

        frontend = SherpaFrontend(cfg, user_voiceprint=vp)
        translator = HyMt3Translator(cfg.translator)
        tts = None if args.no_tts else SherpaTtsEngine(cfg)

        if args.wav is not None:
            run_wav_file(args.wav, frontend, translator, tts, play_queue, cfg.target_lang)
            play_queue.put(None)
            player.join()
            return

        audio_queue: queue.Queue[np.ndarray] = queue.Queue()

        def audio_cb(indata, frames, time_info, status):
            if status:
                print(f"[AUDIO] {status}")
            audio_queue.put(indata[:, 0].copy())

        print(f"[LIVE] 开始实时离线听译（目标语：{cfg.target_lang}，模型：{cfg.translator.gguf_path.name}），按 Ctrl+C 结束...")
        with sd.InputStream(
            samplerate=cfg.vad.sample_rate,
            channels=1,
            dtype="float32",
            blocksize=512,
            device=args.input_device,
            callback=audio_cb,
        ):
            while True:
                chunk = audio_queue.get()
                for seg in frontend.accept_waveform(chunk):
                    process_segment(seg, frontend, translator, tts, play_queue, cfg.target_lang)
    except KeyboardInterrupt:
        print("\n[EXIT] 正在停止听译...")
    finally:
        play_queue.put(None)
        player.join(timeout=2.0)
        if managed_server is not None and managed_server.poll() is None:
            managed_server.terminate()
            try:
                managed_server.wait(timeout=3)
            except Exception:
                managed_server.kill()
            print("[SERVER] 已关闭本地 llama-server")


if __name__ == "__main__":
    main()
