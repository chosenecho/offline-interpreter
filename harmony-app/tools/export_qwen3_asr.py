#!/usr/bin/env python3
"""
Export Qwen/Qwen3-ASR-0.6B into HarmonyOS hybrid deployment artifacts (P0):
  1. qwen3_asr_encoder.onnx      (FP32, opset 14, input: mel [1, 128, T], output: audio_embd [1, T_out, 1024])
  2. qwen3_asr_encoder.int8.onnx (Dynamic QUInt8 MatMul/Gemm quantized ORT CPU encoder)
  3. qwen3-asr-0.6b-q8_0.gguf    (Standard Qwen3ForCausalLM Q8_0 GGUF for llama.cpp KleidiAI)

Uses native transformers (>= 5.x Qwen3ASR) or qwen_asr, and verifies:
  - Strict checkpoint loading
  - Wrapper vs reference Qwen3ASREncoder + projector parity across lengths (T = 60, 100, 350, 561, 800, 1200)
  - 8s (800-frame) block-diagonal encoder chunk-caching exactness:
      enc([0:1200]) == concat(enc([0:800]), enc([800:1200]))
  - ORT FP32 parity and INT8 vs FP32 cosine similarity
  - Optional Whisper 128-bin log-Mel stats & PyTorch reference transcription on WAV files
"""

from __future__ import annotations

import argparse
import gc
import json
import shutil
import subprocess
import sys
import time
from pathlib import Path

import numpy as np
import onnx
import onnxruntime as ort
import torch
import torch.nn as nn
import torch.nn.functional as F
from safetensors.torch import load_file as load_safetensors
from safetensors.torch import save_file as save_safetensors


def feat_extract_output_length(mel_len: int) -> int:
    leave = mel_len % 100
    if leave == 0:
        return (mel_len // 100) * 13
    f1 = (leave + 1) // 2
    f2 = (f1 + 1) // 2
    f3 = (f2 + 1) // 2
    return (mel_len // 100) * 13 + f3


class Qwen3AudioBlockOnnxWrapper(nn.Module):
    """
    ONNX-traceable wrapper combining Qwen3ASREncoder + Qwen3ASRMultiModalProjector.
    Pads mel to a multiple of 100 frames (matching Qwen3ASREncoder.forward exactly),
    runs batched 100-frame conv chunks, slices valid post-CNN tokens, applies 800-frame
    (104 post-CNN token) block-diagonal attention, and projects to 1024-dim LLM space.

    Input:
      mel: [1, 128, T] float32 (T >= 1, recommended per-block T <= 800)
    Output:
      audio_embd: [1, T_out, 1024] float32
    """

    def __init__(self, audio_tower: nn.Module, projector: nn.Module | None):
        super().__init__()
        self.conv2d1 = audio_tower.conv2d1
        self.conv2d2 = audio_tower.conv2d2
        self.conv2d3 = audio_tower.conv2d3
        self.conv_out = audio_tower.conv_out
        self.layers = audio_tower.layers
        self.ln_post = audio_tower.ln_post
        if projector is not None:
            self.proj1 = projector.linear_1
            self.act = projector.act
            self.proj2 = projector.linear_2
        else:
            self.proj1 = audio_tower.proj1
            self.act = audio_tower.act
            self.proj2 = audio_tower.proj2

        pe = audio_tower.positional_embedding.positional_embedding[:13, :].clone().detach().float()
        self.register_buffer("pos_emb_13", pe, persistent=True)

    def forward(self, mel: torch.Tensor) -> torch.Tensor:
        # mel: [1, 128, T]
        T = mel.shape[2]
        rem = T % 100
        pad_len = (100 - rem) % 100
        zeros = torch.zeros((1, 128, pad_len), dtype=mel.dtype, device=mel.device)
        mel_padded = torch.cat([mel, zeros], dim=2)  # [1, 128, n_chunks * 100]

        n_chunks = mel_padded.shape[2] // 100
        # [n_chunks, 1, 128, 100]
        chunks = mel_padded.view(1, 128, n_chunks, 100).permute(0, 2, 1, 3).reshape(n_chunks, 1, 128, 100)

        x = F.gelu(self.conv2d1(chunks))
        x = F.gelu(self.conv2d2(x))
        x = F.gelu(self.conv2d3(x))
        b, c, f, t = x.size()
        x = x.permute(0, 3, 1, 2).contiguous().reshape(b, t, c * f)
        x = self.conv_out(x) + self.pos_emb_13[:t, :].unsqueeze(0)

        n_full = T // 100
        if isinstance(rem, torch.Tensor):
            tail_valid = torch.where(rem > 0, (((rem + 1) // 2 + 1) // 2 + 1) // 2, torch.zeros_like(rem))
        else:
            tail_valid = (((rem + 1) // 2 + 1) // 2 + 1) // 2 if rem > 0 else 0
        seq_len = n_full * 13 + tail_valid
        hidden = x.reshape(-1, x.shape[-1])[:seq_len, :]  # [seq_len, d_model]

        # Explicit 4D block-diagonal mask with window_aftercnn = 104 (8 * 13)
        idx = torch.arange(seq_len, device=hidden.device)
        block_id = idx // 104
        same_block = block_id.unsqueeze(1) == block_id.unsqueeze(0)
        attn_mask = torch.where(
            same_block,
            torch.zeros((seq_len, seq_len), dtype=hidden.dtype, device=hidden.device),
            torch.full((seq_len, seq_len), -1e9, dtype=hidden.dtype, device=hidden.device),
        ).unsqueeze(0).unsqueeze(0)  # [1, 1, seq_len, seq_len]

        for layer in self.layers:
            residual = hidden
            nx = layer.self_attn_layer_norm(hidden)
            attn = layer.self_attn
            num_heads = getattr(attn, "num_heads", None) or attn.config.encoder_attention_heads
            head_dim = attn.head_dim
            scaling = attn.scaling
            q = attn.q_proj(nx).reshape(seq_len, num_heads, head_dim).transpose(0, 1).unsqueeze(0)
            k = attn.k_proj(nx).reshape(seq_len, num_heads, head_dim).transpose(0, 1).unsqueeze(0)
            v = attn.v_proj(nx).reshape(seq_len, num_heads, head_dim).transpose(0, 1).unsqueeze(0)
            scores = torch.matmul(q, k.transpose(-2, -1)) * scaling + attn_mask
            probs = F.softmax(scores, dim=-1, dtype=torch.float32).to(q.dtype)
            out = torch.matmul(probs, v).squeeze(0).transpose(0, 1).reshape(seq_len, -1)
            hidden = residual + attn.out_proj(out)

            residual = hidden
            hidden = layer.final_layer_norm(hidden)
            hidden = layer.fc2(layer.activation_fn(layer.fc1(hidden)))
            hidden = residual + hidden

        hidden = self.ln_post(hidden)
        hidden = self.proj2(self.act(self.proj1(hidden)))
        return hidden.unsqueeze(0)  # [1, seq_len, 1024]


class Qwen3AudioStatic2sNpuWrapper(nn.Module):
    """
    100% static-shape Kirin 9030 NPU-friendly wrapper for T_bucket=200 (2.0s -> S=26 tokens).
    Zero dynamic-shape / INT64 comparison ops; mathematically identical to dynamic T in [1..200]
    when right-padded mel [1, 128, 200] is paired with attn_mask [1, 1, 1, 26] (0.0 valid, -1e4 pad).
    """

    def __init__(self, audio_tower: nn.Module, projector: nn.Module | None, t_bucket: int = 200):
        super().__init__()
        assert t_bucket % 100 == 0 and t_bucket <= 800
        self.t_bucket = t_bucket
        self.n_chunks = t_bucket // 100
        self.seq_len = self.n_chunks * 13
        self.conv2d1 = audio_tower.conv2d1
        self.conv2d2 = audio_tower.conv2d2
        self.conv2d3 = audio_tower.conv2d3
        self.conv_out = audio_tower.conv_out
        self.layers = audio_tower.layers
        self.ln_post = audio_tower.ln_post
        if projector is not None:
            self.proj1 = projector.linear_1
            self.act = projector.act
            self.proj2 = projector.linear_2
        else:
            self.proj1 = audio_tower.proj1
            self.act = audio_tower.act
            self.proj2 = audio_tower.proj2

        pe = audio_tower.positional_embedding.positional_embedding[:13, :].clone().detach().float()
        self.register_buffer("pos_emb_tiled", pe.repeat(self.n_chunks, 1).unsqueeze(0), persistent=True)

    def forward(self, mel: torch.Tensor, attn_mask: torch.Tensor) -> torch.Tensor:
        chunks = mel.reshape(1, 128, self.n_chunks, 100).permute(0, 2, 1, 3).reshape(self.n_chunks, 1, 128, 100)
        x = F.gelu(self.conv2d1(chunks))
        x = F.gelu(self.conv2d2(x))
        x = F.gelu(self.conv2d3(x))
        x = x.permute(0, 3, 1, 2).reshape(self.n_chunks, 13, -1)
        hidden = self.conv_out(x).reshape(1, self.seq_len, -1) + self.pos_emb_tiled

        for layer in self.layers:
            residual = hidden
            nx = layer.self_attn_layer_norm(hidden)
            attn = layer.self_attn
            num_heads = getattr(attn, "num_heads", None) or attn.config.encoder_attention_heads
            head_dim = attn.head_dim
            scaling = attn.scaling
            q = attn.q_proj(nx).reshape(1, self.seq_len, num_heads, head_dim).permute(0, 2, 1, 3)
            k = attn.k_proj(nx).reshape(1, self.seq_len, num_heads, head_dim).permute(0, 2, 1, 3)
            v = attn.v_proj(nx).reshape(1, self.seq_len, num_heads, head_dim).permute(0, 2, 1, 3)
            scores = torch.matmul(q, k.transpose(-2, -1)) * scaling + attn_mask
            probs = F.softmax(scores, dim=-1)
            out = torch.matmul(probs, v).permute(0, 2, 1, 3).reshape(1, self.seq_len, -1)
            hidden = residual + attn.out_proj(out)

            residual = hidden
            h = layer.final_layer_norm(hidden)
            h = layer.fc2(layer.activation_fn(layer.fc1(h)))
            hidden = residual + h

        hidden = self.ln_post(hidden)
        hidden = self.proj2(self.act(self.proj1(hidden)))
        return hidden


def load_model_weights(model_dir: Path) -> dict[str, torch.Tensor]:
    single = model_dir / "model.safetensors"
    if single.exists():
        return dict(load_safetensors(str(single), device="cpu"))
    index_json = model_dir / "model.safetensors.index.json"
    if index_json.exists():
        with open(index_json, "r", encoding="utf-8") as f:
            idx = json.load(f)
        sd: dict[str, torch.Tensor] = {}
        for shard in sorted(set(idx["weight_map"].values())):
            sd.update(load_safetensors(str(model_dir / shard), device="cpu"))
        return sd
    raise FileNotFoundError(f"No model.safetensors(.index.json) in {model_dir}")


def load_transformers_qwen3_asr(model_dir: Path):
    from transformers import Qwen3ASRConfig, Qwen3ASRForConditionalGeneration
    from transformers.models.qwen3_asr.configuration_qwen3_asr import Qwen3ASREncoderConfig

    with open(model_dir / "config.json", "r", encoding="utf-8") as f:
        cfg_raw = json.load(f)

    if "thinker_config" in cfg_raw:
        tc = cfg_raw["thinker_config"]
        ac = dict(tc["audio_config"])
        ac["max_position_embeddings"] = ac.get("max_source_positions", 1500)
        ac["model_type"] = Qwen3ASREncoderConfig.model_type
        xc = dict(tc["text_config"])
        xc["rope_parameters"] = {"rope_type": "default", "rope_theta": xc.get("rope_theta", 1000000)}
        cfg = Qwen3ASRConfig(audio_config=ac, text_config=xc, audio_token_id=tc["audio_token_id"])
        cfg.audio_config._attn_implementation = "eager"
        model = Qwen3ASRForConditionalGeneration(cfg).float().eval()

        raw_sd = load_model_weights(model_dir)
        mapped: dict[str, torch.Tensor] = {}
        for k, v in raw_sd.items():
            if k.startswith("thinker.audio_tower.proj1."):
                mapped["model.multi_modal_projector.linear_1." + k.split(".")[-1]] = v.float()
            elif k.startswith("thinker.audio_tower.proj2."):
                mapped["model.multi_modal_projector.linear_2." + k.split(".")[-1]] = v.float()
            elif k.startswith("thinker.audio_tower."):
                mapped["model.audio_tower." + k[len("thinker.audio_tower.") :]] = v.float()
            elif k.startswith("thinker.model."):
                mapped["model.language_model." + k[len("thinker.model.") :]] = v.float()
            elif k == "thinker.lm_head.weight":
                mapped["lm_head.weight"] = v.float()
        if "lm_head.weight" not in mapped and "model.language_model.embed_tokens.weight" in mapped:
            mapped["lm_head.weight"] = mapped["model.language_model.embed_tokens.weight"]
        model.load_state_dict(mapped, strict=True)
        return model
    else:
        model = Qwen3ASRForConditionalGeneration.from_pretrained(
            str(model_dir), torch_dtype=torch.float32, device_map="cpu"
        )
        model.eval()
        return model


def export_encoder_onnx(model_dir: Path, out_dir: Path, skip_export: bool, skip_int8: bool) -> None:
    fp32_onnx = out_dir / "qwen3_asr_encoder.onnx"
    int8_onnx = out_dir / "qwen3_asr_encoder.int8.onnx"

    if not skip_export or not fp32_onnx.exists():
        print(f"[Encoder] Loading {model_dir} in FP32 on CPU...", flush=True)
        model = load_transformers_qwen3_asr(model_dir)
        audio_tower = model.model.audio_tower
        projector = model.model.multi_modal_projector
        wrapper = Qwen3AudioBlockOnnxWrapper(audio_tower, projector).float().eval()

        print("[Encoder] Verifying wrapper vs reference Qwen3ASREncoder+Projector parity...", flush=True)
        with torch.no_grad():
            for test_t in (60, 100, 350, 561, 800, 1200):
                mel = torch.randn(1, 128, test_t, dtype=torch.float32)
                pad_to = ((test_t + 99) // 100) * 100
                mel_pad = F.pad(mel, (0, pad_to - test_t))
                mask = torch.zeros((1, pad_to), dtype=torch.long)
                mask[:, :test_t] = 1
                ref_enc = audio_tower(mel_pad, mask).last_hidden_state
                ref = projector(ref_enc)
                got = wrapper(mel).squeeze(0)
                assert ref.shape == got.shape, f"Shape mismatch at T={test_t}: {ref.shape} vs {got.shape}"
                diff = float((ref - got).abs().max().item())
                print(f"  Wrapper parity T={test_t} -> out={tuple(got.shape)}, max_abs_diff={diff:.6e}", flush=True)
                assert diff < 1e-4, f"Wrapper parity mismatch at T={test_t}: {diff}"

            mel_1200 = torch.randn(1, 128, 1200, dtype=torch.float32)
            full_1200 = wrapper(mel_1200)
            blk0 = wrapper(mel_1200[:, :, :800])
            blk1 = wrapper(mel_1200[:, :, 800:1200])
            cat_1200 = torch.cat([blk0, blk1], dim=1)
            cache_diff = float((full_1200 - cat_1200).abs().max().item())
            print(f"  8s Block-cache exactness (1200 vs 800+400): max_abs_diff={cache_diff:.6e}", flush=True)
            assert cache_diff < 1e-5, f"Block-cache mismatch: {cache_diff}"

        dummy_mel = torch.randn(1, 128, 350, dtype=torch.float32)
        print(f"[ONNX] Exporting {fp32_onnx} (opset 14, legacy exporter)...", flush=True)
        t0 = time.perf_counter()
        export_kwargs = dict(
            input_names=["mel"],
            output_names=["audio_embd"],
            dynamic_axes={"mel": {2: "num_mel_frames"}, "audio_embd": {1: "num_audio_tokens"}},
            opset_version=14,
            do_constant_folding=True,
        )
        try:
            torch.onnx.export(wrapper, (dummy_mel,), str(fp32_onnx), dynamo=False, **export_kwargs)
        except TypeError:
            torch.onnx.export(wrapper, (dummy_mel,), str(fp32_onnx), **export_kwargs)
        print(f"[ONNX] Exported in {time.perf_counter() - t0:.1f}s ({fp32_onnx.stat().st_size / 1e6:.1f} MB)", flush=True)

        onnx_model = onnx.load(str(fp32_onnx))
        onnx.checker.check_model(onnx_model)
        sess = ort.InferenceSession(str(fp32_onnx), providers=["CPUExecutionProvider"])
        with torch.no_grad():
            for test_t in (60, 100, 350, 561, 800):
                mel = torch.randn(1, 128, test_t, dtype=torch.float32)
                pt_y = wrapper(mel).numpy()
                ort_y = sess.run(None, {"mel": mel.numpy()})[0]
                assert pt_y.shape == ort_y.shape, f"ORT shape mismatch at T={test_t}: {pt_y.shape} vs {ort_y.shape}"
                diff = float(np.max(np.abs(pt_y - ort_y)))
                print(f"  ORT FP32 parity T={test_t}: out={ort_y.shape}, max_abs_diff={diff:.6e}", flush=True)
                assert diff < 1e-3, f"ORT FP32 parity mismatch at T={test_t}: {diff}"

        del sess, onnx_model, wrapper, projector, audio_tower, model
        gc.collect()

    if not skip_int8 and fp32_onnx.exists():
        from onnxruntime.quantization import QuantType, quantize_dynamic

        print(f"[ONNX] Quantizing FP32 -> INT8: {int8_onnx}...", flush=True)
        t0 = time.perf_counter()
        quantize_dynamic(
            model_input=str(fp32_onnx),
            model_output=str(int8_onnx),
            weight_type=QuantType.QUInt8,
            op_types_to_quantize=["MatMul", "Gemm"],
            extra_options={"MatMulConstBOnly": True, "DefaultTensorType": onnx.TensorProto.FLOAT},
        )
        print(f"[ONNX] INT8 ready in {time.perf_counter() - t0:.1f}s ({int8_onnx.stat().st_size / 1e6:.1f} MB)", flush=True)

        sp = np.random.randn(1, 128, 350).astype(np.float32)
        sess_f = ort.InferenceSession(str(fp32_onnx), providers=["CPUExecutionProvider"])
        y_f = sess_f.run(None, {"mel": sp})[0]
        del sess_f
        gc.collect()
        sess_i = ort.InferenceSession(str(int8_onnx), providers=["CPUExecutionProvider"])
        y_i = sess_i.run(None, {"mel": sp})[0]
        cos_i8 = float(np.sum(y_f * y_i) / (np.linalg.norm(y_f) * np.linalg.norm(y_i) + 1e-8))
        print(f"  INT8 vs FP32 cosine similarity (T=350): {cos_i8:.6f}", flush=True)


def export_decoder_gguf(model_dir: Path, llama_cpp_dir: Path, out_dir: Path) -> None:
    hf_dir = out_dir / "hf_qwen3_asr_text"
    hf_dir.mkdir(parents=True, exist_ok=True)

    with open(model_dir / "config.json", "r", encoding="utf-8") as f:
        root_cfg = json.load(f)
    tc = root_cfg.get("thinker_config", root_cfg)
    text_cfg = dict(tc["text_config"])
    text_cfg["architectures"] = ["Qwen3ForCausalLM"]
    text_cfg["model_type"] = "qwen3"
    text_cfg.pop("rope_scaling", None)

    with open(hf_dir / "config.json", "w", encoding="utf-8") as f:
        json.dump(text_cfg, f, indent=2, ensure_ascii=False)

    for fname in ("generation_config.json", "merges.txt", "tokenizer.json", "tokenizer_config.json", "vocab.json", "chat_template.json"):
        src = model_dir / fname
        if src.exists():
            shutil.copy2(src, hf_dir / fname)

    raw_sd = load_model_weights(model_dir)
    llm_sd: dict[str, torch.Tensor] = {}
    for k, v in raw_sd.items():
        if k.startswith("thinker.model."):
            llm_sd[k[len("thinker.") :]] = v.detach().cpu().contiguous()
        elif k.startswith("model.language_model."):
            llm_sd["model." + k[len("model.language_model.") :]] = v.detach().cpu().contiguous()
        elif k in ("thinker.lm_head.weight", "lm_head.weight"):
            llm_sd["lm_head.weight"] = v.detach().cpu().contiguous()

    if "lm_head.weight" in llm_sd and "model.embed_tokens.weight" in llm_sd:
        if text_cfg.get("tie_word_embeddings", True):
            if torch.equal(llm_sd["lm_head.weight"], llm_sd["model.embed_tokens.weight"]):
                del llm_sd["lm_head.weight"]
                print("[LLM] Dropped tied lm_head.weight alias", flush=True)

    st_path = hf_dir / "model.safetensors"
    save_safetensors(llm_sd, str(st_path))
    print(f"[LLM] Saved HF Qwen3ForCausalLM safetensors ({len(llm_sd)} tensors, {st_path.stat().st_size / 1e6:.1f} MB)", flush=True)
    del raw_sd, llm_sd
    gc.collect()

    convert_py = llama_cpp_dir / "convert_hf_to_gguf.py"
    if not convert_py.exists():
        raise FileNotFoundError(f"convert_hf_to_gguf.py not found at {convert_py}")

    q8_path = out_dir / "qwen3-asr-0.6b-q8_0.gguf"
    print(f"[GGUF] Converting -> {q8_path} (q8_0)...", flush=True)
    subprocess.run(
        [sys.executable, str(convert_py), str(hf_dir), "--outfile", str(q8_path), "--outtype", "q8_0"],
        check=True,
    )
    print(f"[GGUF] Ready: {q8_path} ({q8_path.stat().st_size / 1e6:.1f} MB)", flush=True)


def verify_wav_reference(model_dir: Path, wav_paths: list[Path]) -> None:
    if not wav_paths:
        return
    import soundfile as sf
    from transformers import AutoTokenizer, WhisperFeatureExtractor

    print("[Verify] Loading PyTorch Qwen3-ASR for reference stats & transcripts...", flush=True)
    model = load_transformers_qwen3_asr(model_dir)
    fe = WhisperFeatureExtractor.from_pretrained(str(model_dir))
    tok = AutoTokenizer.from_pretrained(str(model_dir))

    for wp in wav_paths:
        wav, sr = sf.read(str(wp), dtype="float32")
        if wav.ndim > 1:
            wav = wav.mean(axis=-1)
        assert sr == 16000, f"Expected 16kHz WAV, got {sr}Hz: {wp}"
        feats = fe([wav], sampling_rate=16000, padding=False, return_attention_mask=True, truncation=False, return_tensors="pt")
        mel_raw = feats["input_features"]
        mel_len = mel_raw.shape[-1]
        pad_to = ((mel_len + 99) // 100) * 100
        mel_pad = F.pad(mel_raw, (0, pad_to - mel_len))
        mask = torch.zeros((1, pad_to), dtype=torch.long)
        mask[:, :mel_len] = 1
        n_aud = feat_extract_output_length(mel_len)
        prompt = "<|im_start|>system\n<|im_end|>\n<|im_start|>user\n<|audio_start|>" + "<|audio_pad|>" * n_aud + "<|audio_end|><|im_end|>\n<|im_start|>assistant\n"
        ids = tok(prompt, return_tensors="pt").input_ids
        with torch.no_grad():
            out = model.generate(input_ids=ids, input_features=mel_pad, input_features_mask=mask, max_new_tokens=128)
        raw_text = tok.decode(out[0, ids.shape[1] :], skip_special_tokens=True)
        print(
            f"[Verify {wp.name}] dur={len(wav)/16000:.2f}s mel_shape={tuple(mel_raw.shape[1:])} "
            f"mean={mel_raw.mean().item():.5f} std={mel_raw.std().item():.5f} min={mel_raw.min().item():.5f} max={mel_raw.max().item():.5f}\n"
            f"  ref_raw={raw_text!r}",
            flush=True,
        )


def export_encoder_npu_2s_onnx(model_dir: Path, out_dir: Path) -> None:
    npu_onnx = out_dir / "qwen3_asr_encoder_2s_npu.onnx"
    print(f"[NPU-ONNX] Loading {model_dir} for static 2.0s Kirin 9030 NPU export...", flush=True)
    model = load_transformers_qwen3_asr(model_dir)
    ref_wrap = Qwen3AudioBlockOnnxWrapper(model.model.audio_tower, model.model.multi_modal_projector).float().eval()
    npu_wrap = Qwen3AudioStatic2sNpuWrapper(model.model.audio_tower, model.model.multi_modal_projector, t_bucket=200).float().eval()

    with torch.no_grad():
        for test_t in (40, 80, 100, 137, 200):
            mel = torch.randn(1, 128, test_t, dtype=torch.float32)
            ref_y = ref_wrap(mel)
            seq_len = feat_extract_output_length(test_t)
            mel_pad = F.pad(mel, (0, 200 - test_t))
            mask = torch.zeros((1, 1, 1, 26), dtype=torch.float32)
            if seq_len < 26:
                mask[:, :, :, seq_len:] = -1e4
            got_y = npu_wrap(mel_pad, mask)[:, :seq_len, :]
            diff = float((ref_y - got_y).abs().max().item())
            print(f"  Static-2s parity T={test_t:3d} (S={seq_len:2d}): max_abs_diff={diff:.3e}", flush=True)
            assert diff < 1e-4, f"Static-2s parity mismatch at T={test_t}: {diff}"

    dummy_mel = torch.randn(1, 128, 200, dtype=torch.float32)
    dummy_mask = torch.zeros(1, 1, 1, 26, dtype=torch.float32)
    t0 = time.perf_counter()
    export_kwargs = dict(
        input_names=["mel", "attn_mask"],
        output_names=["audio_embd"],
        opset_version=14,
        do_constant_folding=True,
    )
    try:
        torch.onnx.export(npu_wrap, (dummy_mel, dummy_mask), str(npu_onnx), dynamo=False, **export_kwargs)
    except TypeError:
        torch.onnx.export(npu_wrap, (dummy_mel, dummy_mask), str(npu_onnx), **export_kwargs)
    print(f"[NPU-ONNX] Exported {npu_onnx} ({npu_onnx.stat().st_size / 1e6:.1f} MB) in {time.perf_counter() - t0:.1f}s", flush=True)


def main() -> None:
    parser = argparse.ArgumentParser(description="Export Qwen3-ASR-0.6B for HarmonyOS ORT+llama.cpp+Kirin NPU")
    parser.add_argument("--model-dir", type=Path, required=True, help="Local HF Qwen/Qwen3-ASR-0.6B directory")
    parser.add_argument("--llama-cpp-dir", type=Path, required=False, default=None, help="Pinned llama.cpp checkout directory")
    parser.add_argument("--out-dir", type=Path, required=True, help="Output directory for ONNX & GGUF")
    parser.add_argument("--skip-onnx-export", action="store_true")
    parser.add_argument("--skip-int8", action="store_true")
    parser.add_argument("--skip-gguf", action="store_true")
    parser.add_argument("--export-npu-2s", action="store_true", help="Also export static 2.0s Kirin 9030 NPU ONNX")
    parser.add_argument("--wav", type=Path, nargs="*", default=[], help="Optional 16kHz mono WAVs for reference check")
    args = parser.parse_args()

    args.out_dir.mkdir(parents=True, exist_ok=True)
    if not args.skip_onnx_export or not args.skip_int8:
        export_encoder_onnx(args.model_dir, args.out_dir, args.skip_onnx_export, args.skip_int8)
    if args.export_npu_2s:
        export_encoder_npu_2s_onnx(args.model_dir, args.out_dir)
    if not args.skip_gguf:
        if args.llama_cpp_dir is None:
            raise ValueError("--llama-cpp-dir is required unless --skip-gguf is set")
        export_decoder_gguf(args.model_dir, args.llama_cpp_dir, args.out_dir)
    if args.wav:
        verify_wav_reference(args.model_dir, args.wav)
    print("[ALL DONE] Artifacts ready in:", args.out_dir, flush=True)


if __name__ == "__main__":
    main()
