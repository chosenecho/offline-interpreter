#!/usr/bin/env python3
"""
Export Fun-ASR-MLT-Nano-2512 into HarmonyOS Kirin 9030 Pro hybrid deployment artifacts:
  1. encoder_adaptor.onnx  (FP32, opset 14, CANN ATC & ORT 1.16.3 friendly)
     Inputs:  speech [1, T, 560] (float32), speech_lengths [1] (int32)
     Outputs: audio_embd [1, T, 1024] (float32)
  2. funasr-qwen3-0.6b-q8_0.gguf  (default high-accuracy Q8_0 GGUF for llama.cpp KleidiAI)
  3. funasr-qwen3-0.6b-q4_0.gguf  (optional Q4_0 GGUF if llama-quantize is available)
  4. example_wavs/{zh,en,ja,ko,yue}.wav (16kHz mono PCM for on-device Mate 80 Pro accuracy tests)
"""

from __future__ import annotations

import argparse
import gc
import os
import shutil
import subprocess
import sys
import time
from pathlib import Path

import numpy as np
import onnx
import onnxruntime as ort
import soundfile as sf
import torch
import torch.nn as nn
import yaml
from safetensors.torch import save_file as save_safetensors


class EncoderAdaptorExportWrapper(nn.Module):
    def __init__(self, audio_encoder: nn.Module, audio_adaptor: nn.Module):
        super().__init__()
        self.audio_encoder = audio_encoder
        self.audio_adaptor = audio_adaptor

    def forward(self, speech: torch.Tensor, speech_lengths: torch.Tensor) -> torch.Tensor:
        # Avoid SenseVoiceEncoderSmall's in-place `xs_pad *= sqrt(512)` mutating caller input
        x, enc_lens = self.audio_encoder(speech + 0.0, speech_lengths)
        # Replicate TransformerAdaptor.forward with explicit maxlen=seq_len so bucket padding
        # (t_valid < t_bucket) preserves exact attention masks for CANN NPU static buckets!
        x = self.audio_adaptor.linear1(x)
        x = self.audio_adaptor.relu(x)
        x = self.audio_adaptor.linear2(x)
        seq_len = x.size(1)
        pos = torch.arange(0, seq_len, device=x.device, dtype=enc_lens.dtype).unsqueeze(0)
        masks = (pos < enc_lens.unsqueeze(1)).unsqueeze(1)  # [B, 1, T] bool
        if self.audio_adaptor.blocks is not None:
            for block in self.audio_adaptor.blocks:
                x, masks = block(x, masks)
        return x


def load_raw_state_dict(ckpt_path: Path) -> dict[str, torch.Tensor]:
    raw = torch.load(str(ckpt_path), map_location="cpu", weights_only=False)
    while isinstance(raw, dict):
        wrapped = next(
            (raw[k] for k in ("state_dict", "model_state_dict", "model") if isinstance(raw.get(k), dict)),
            None,
        )
        if wrapped is None or wrapped is raw:
            break
        raw = wrapped
    return {
        (k[len("module.") :] if k.startswith("module.") else k): v
        for k, v in raw.items()
    }


def export_encoder_adaptor(
    model_dir: Path,
    funasr_repo_dir: Path,
    state_dict: dict[str, torch.Tensor],
    out_onnx: Path,
) -> tuple[nn.Module, object]:
    sys.path.insert(0, str(funasr_repo_dir))
    import funasr  # noqa: F401
    from funasr.register import tables
    import model as funasr_nano_model  # noqa: F401  (registers FunASRNano)

    with open(model_dir / "config.yaml", "r", encoding="utf-8") as f:
        cfg = yaml.safe_load(f)

    # Build WavFrontend matching config.yaml
    frontend_cls = tables.frontend_classes.get(cfg["frontend"])
    frontend = frontend_cls(**cfg["frontend_conf"])

    # Build audio_encoder (SenseVoiceEncoderSmall) & audio_adaptor (Transformer)
    enc_cls = tables.encoder_classes.get(cfg["audio_encoder"])
    enc_conf = dict(cfg["audio_encoder_conf"])
    audio_encoder = enc_cls(input_size=80 * cfg["frontend_conf"]["lfr_m"], **enc_conf)

    adaptor_cls = tables.adaptor_classes.get(cfg["audio_adaptor"])
    adaptor_conf = dict(cfg["audio_adaptor_conf"])
    adaptor_conf["encoder_dim"] = audio_encoder.output_size()
    audio_adaptor = adaptor_cls(**adaptor_conf)

    enc_sd = {k[len("audio_encoder.") :]: v for k, v in state_dict.items() if k.startswith("audio_encoder.")}
    adp_sd = {k[len("audio_adaptor.") :]: v for k, v in state_dict.items() if k.startswith("audio_adaptor.")}

    m1 = audio_encoder.load_state_dict(enc_sd, strict=True)
    m2 = audio_adaptor.load_state_dict(adp_sd, strict=True)
    print(f"[Encoder] loaded {len(enc_sd)} tensors: {m1}")
    print(f"[Adaptor] loaded {len(adp_sd)} tensors: {m2}")

    wrapper = EncoderAdaptorExportWrapper(audio_encoder, audio_adaptor).float().eval()

    # Trace & export with opset 14 (compatible with both ORT 1.16.3 and Huawei CANN ATC 9.2)
    dummy_t = 100
    dummy_speech = torch.randn(1, dummy_t, 560, dtype=torch.float32)
    dummy_lens = torch.tensor([80], dtype=torch.int32)

    with torch.no_grad():
        ref_out = wrapper(dummy_speech, dummy_lens)
        print(f"[PyTorch] dummy output shape={tuple(ref_out.shape)}, dtype={ref_out.dtype}")

    out_onnx.parent.mkdir(parents=True, exist_ok=True)
    print(f"[ONNX] Exporting to {out_onnx} (opset 14, legacy TorchScript exporter)...")
    t0 = time.perf_counter()
    export_kwargs = dict(
        input_names=["speech", "speech_lengths"],
        output_names=["audio_embd"],
        dynamic_axes={
            "speech": {1: "num_frames"},
            "audio_embd": {1: "num_frames"},
        },
        opset_version=14,
        do_constant_folding=True,
    )
    # PyTorch 2.9+ defaults dynamo=True which can emit opset 18+ or fail on custom FunASR layers.
    # Force legacy TorchScript ONNX exporter for clean opset 14 CANN/ORT1.16 compatibility.
    try:
        torch.onnx.export(wrapper, (dummy_speech, dummy_lens), str(out_onnx), dynamo=False, **export_kwargs)
    except TypeError:
        torch.onnx.export(wrapper, (dummy_speech, dummy_lens), str(out_onnx), **export_kwargs)
    print(f"[ONNX] Export finished in {time.perf_counter() - t0:.1f}s ({out_onnx.stat().st_size / 1e6:.1f} MB)")

    # Validate ONNX graph & numerical parity on multiple bucket lengths
    onnx_model = onnx.load(str(out_onnx))
    onnx.checker.check_model(onnx_model)
    opsets = [(o.domain or "ai.onnx", o.version) for o in onnx_model.opset_import]
    print(f"[ONNX] Checker OK, opsets={opsets}")

    sess = ort.InferenceSession(str(out_onnx), providers=["CPUExecutionProvider"])
    for test_t, valid_t in [(50, 37), (100, 80), (167, 140)]:
        sp = torch.randn(1, test_t, 560, dtype=torch.float32)
        ln = torch.tensor([valid_t], dtype=torch.int32)
        with torch.no_grad():
            pt_y = wrapper(sp.clone(), ln).numpy()
        ort_y = sess.run(None, {"speech": sp.numpy(), "speech_lengths": ln.numpy()})[0]
        max_diff = float(np.max(np.abs(pt_y[:, :valid_t, :] - ort_y[:, :valid_t, :])))
        print(f"  Parity T={test_t} (valid={valid_t}): out={ort_y.shape}, max_abs_diff={max_diff:.6e}")
        assert max_diff < 1e-3, f"ONNX parity mismatch: {max_diff}"

    # Also test bucket padding vs unpadded real frames parity!
    sp_short = torch.randn(1, 37, 560, dtype=torch.float32)
    sp_padded = torch.zeros(1, 50, 560, dtype=torch.float32)
    sp_padded[:, :37, :] = sp_short
    y_unpad = sess.run(None, {"speech": sp_short.numpy(), "speech_lengths": np.array([37], dtype=np.int32)})[0]
    y_pad = sess.run(None, {"speech": sp_padded.numpy(), "speech_lengths": np.array([37], dtype=np.int32)})[0]
    pad_diff = float(np.max(np.abs(y_unpad[:, :37, :] - y_pad[:, :37, :])))
    print(f"  Bucket-padding parity (37 vs padded-50 with mask): max_abs_diff={pad_diff:.6e}")

    # Quantize an INT8 copy for ultra-fast ORT CPU fallback (keep FP32 encoder_adaptor.onnx for CANN ATC)
    del sess, onnx_model, wrapper, audio_encoder, audio_adaptor
    gc.collect()
    return frontend


def export_qwen3_gguf(
    model_dir: Path,
    state_dict: dict[str, torch.Tensor],
    out_dir: Path,
    llama_cpp_dir: Path,
    llama_quantize_bin: Path | None,
) -> None:
    hf_dir = out_dir / "hf_qwen3_0.6b"
    hf_dir.mkdir(parents=True, exist_ok=True)

    # Copy tokenizer & config files from Fun-ASR-MLT-Nano-2512/Qwen3-0.6B/
    src_qwen = model_dir / "Qwen3-0.6B"
    for fname in ("config.json", "generation_config.json", "merges.txt", "tokenizer.json", "tokenizer_config.json", "vocab.json"):
        src = src_qwen / fname
        if src.exists():
            shutil.copy2(src, hf_dir / fname)

    llm_sd: dict[str, torch.Tensor] = {}
    for k, v in state_dict.items():
        if k.startswith("llm."):
            sub = k[len("llm.") :]
            # Convert bf16/fp32 tensors cleanly to contiguous fp16/bf16 for safetensors
            llm_sd[sub] = v.detach().cpu().contiguous()

    print(f"[LLM] Extracted {len(llm_sd)} tensors from model.pt (has lm_head.weight={'lm_head.weight' in llm_sd})")
    # If tie_word_embeddings is true and both exist with identical data, safetensors prefers single key or distinct clones
    if "lm_head.weight" in llm_sd and "model.embed_tokens.weight" in llm_sd:
        if llm_sd["lm_head.weight"].data_ptr() == llm_sd["model.embed_tokens.weight"].data_ptr():
            del llm_sd["lm_head.weight"]
            print("[LLM] Dropped shared alias lm_head.weight (tie_word_embeddings=true)")

    st_path = hf_dir / "model.safetensors"
    save_safetensors(llm_sd, str(st_path))
    print(f"[LLM] Saved HF safetensors: {st_path} ({st_path.stat().st_size / 1e6:.1f} MB)")

    convert_py = llama_cpp_dir / "convert_hf_to_gguf.py"
    if not convert_py.exists():
        raise FileNotFoundError(f"convert_hf_to_gguf.py not found at {convert_py}")

    q8_path = out_dir / "funasr-qwen3-0.6b-q8_0.gguf"
    print(f"[GGUF] Converting HF Qwen3-0.6B -> {q8_path} (q8_0)...")
    subprocess.run(
        [sys.executable, str(convert_py), str(hf_dir), "--outfile", str(q8_path), "--outtype", "q8_0"],
        check=True,
    )
    print(f"[GGUF] Ready: {q8_path} ({q8_path.stat().st_size / 1e6:.1f} MB)")

    if llama_quantize_bin is not None and llama_quantize_bin.exists():
        f16_path = out_dir / "funasr-qwen3-0.6b-f16.gguf"
        q4_path = out_dir / "funasr-qwen3-0.6b-q4_0.gguf"
        print(f"[GGUF] Converting HF Qwen3-0.6B -> F16 -> {q4_path} (Q4_0)...")
        subprocess.run(
            [sys.executable, str(convert_py), str(hf_dir), "--outfile", str(f16_path), "--outtype", "f16"],
            check=True,
        )
        subprocess.run(
            [str(llama_quantize_bin), str(f16_path), str(q4_path), "Q4_0"],
            check=True,
        )
        f16_path.unlink(missing_ok=True)
        print(f"[GGUF] Ready: {q4_path} ({q4_path.stat().st_size / 1e6:.1f} MB)")
    else:
        print("[GGUF] llama-quantize not provided; skipped Q4_0 (Q8_0 is ready).")


def export_sample_wavs_and_check_frontend(model_dir: Path, frontend: object, out_dir: Path) -> None:
    import librosa

    wav_dir = out_dir / "example_wavs"
    wav_dir.mkdir(parents=True, exist_ok=True)
    for lang in ("zh", "en", "ja", "ko", "yue"):
        mp3 = model_dir / "example" / f"{lang}.mp3"
        if not mp3.exists():
            continue
        audio, sr = librosa.load(str(mp3), sr=16000, mono=True)
        wav_path = wav_dir / f"{lang}.wav"
        sf.write(str(wav_path), audio, 16000, subtype="PCM_16")
        feats, feat_len = frontend(
            torch.from_numpy(audio).unsqueeze(0).float(),
            torch.tensor([len(audio)], dtype=torch.int64),
        )
        print(
            f"[Sample {lang}] {len(audio)/16000:.2f}s -> wav={wav_path.name}, "
            f"WavFrontend LFR shape={tuple(feats.shape)}, mean={feats.mean().item():.4f}, std={feats.std().item():.4f}"
        )


def quantize_encoder_int8(fp32_onnx: Path, int8_onnx: Path) -> None:
    from onnxruntime.quantization import QuantType, quantize_dynamic

    print(f"[ONNX] Quantizing FP32 -> INT8 CPU fallback: {int8_onnx}...", flush=True)
    t0 = time.perf_counter()
    quantize_dynamic(
        model_input=str(fp32_onnx),
        model_output=str(int8_onnx),
        weight_type=QuantType.QUInt8,
        op_types_to_quantize=["MatMul", "Gemm"],
        extra_options={"MatMulConstBOnly": True, "DefaultTensorType": onnx.TensorProto.FLOAT},
    )
    print(f"[ONNX] INT8 ready in {time.perf_counter() - t0:.1f}s ({int8_onnx.stat().st_size / 1e6:.1f} MB)", flush=True)
    sp = np.random.randn(1, 37, 560).astype(np.float32)
    ln = np.array([37], dtype=np.int32)
    sess_f = ort.InferenceSession(str(fp32_onnx), providers=["CPUExecutionProvider"])
    y_f = sess_f.run(None, {"speech": sp, "speech_lengths": ln})[0]
    del sess_f
    gc.collect()
    sess_i = ort.InferenceSession(str(int8_onnx), providers=["CPUExecutionProvider"])
    y_i = sess_i.run(None, {"speech": sp, "speech_lengths": ln})[0]
    cos_i8 = float(np.sum(y_f * y_i) / (np.linalg.norm(y_f) * np.linalg.norm(y_i) + 1e-8))
    print(f"  INT8 vs FP32 cosine similarity: {cos_i8:.6f}", flush=True)


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--model-dir", type=Path, required=True)
    parser.add_argument("--funasr-repo", type=Path, required=True)
    parser.add_argument("--llama-cpp-dir", type=Path, required=True)
    parser.add_argument("--out-dir", type=Path, required=True)
    parser.add_argument("--llama-quantize", type=Path, default=None)
    parser.add_argument("--skip-onnx-export", action="store_true")
    parser.add_argument("--skip-int8", action="store_true")
    args = parser.parse_args()

    args.out_dir.mkdir(parents=True, exist_ok=True)
    fp32_onnx = args.out_dir / "encoder_adaptor.onnx"
    int8_onnx = args.out_dir / "encoder_adaptor.int8.onnx"

    print(f"[Load] Reading {args.model_dir / 'model.pt'}...", flush=True)
    sd = load_raw_state_dict(args.model_dir / "model.pt")
    print(f"[Load] Total checkpoint tensors: {len(sd)}", flush=True)

    if not args.skip_onnx_export or not fp32_onnx.exists():
        frontend = export_encoder_adaptor(args.model_dir, args.funasr_repo, sd, fp32_onnx)
    else:
        print(f"[ONNX] Reusing existing {fp32_onnx} ({fp32_onnx.stat().st_size / 1e6:.1f} MB)", flush=True)
        sys.path.insert(0, str(args.funasr_repo))
        import funasr  # noqa: F401
        from funasr.register import tables
        with open(args.model_dir / "config.yaml", "r", encoding="utf-8") as f:
            cfg = yaml.safe_load(f)
        frontend = tables.frontend_classes.get(cfg["frontend"])(**cfg["frontend_conf"])

    export_qwen3_gguf(args.model_dir, sd, args.out_dir, args.llama_cpp_dir, args.llama_quantize)
    export_sample_wavs_and_check_frontend(args.model_dir, frontend, args.out_dir)

    # Free 3+ GB PyTorch checkpoint BEFORE INT8 ONNX quantization so WSL2 never swaps!
    del sd, frontend
    gc.collect()

    if not args.skip_int8 and fp32_onnx.exists():
        quantize_encoder_int8(fp32_onnx, int8_onnx)

    print("[ALL DONE] Export artifacts in:", args.out_dir, flush=True)


if __name__ == "__main__":
    main()
