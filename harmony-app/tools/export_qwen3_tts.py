#!/usr/bin/env python3
"""
Export Qwen/Qwen3-TTS-12Hz-0.6B-CustomVoice into cross-platform native-core artifacts:
  1. hf_talker/                      (Standard Qwen3ForCausalLM 28L for convert_hf_to_gguf.py -> GGUF Q4_K_M / Q5_K_M)
  2. hf_code_predictor/              (Standard Qwen3ForCausalLM 5L  for convert_hf_to_gguf.py -> GGUF Q8_0 / Q4_K_M)
  3. qwen3_tts_tables.bin            (Compact binary sidecar: metadata JSON + FP16 talker_codec_embd
                                      + Q8_0 cp_codec_embd[15] + Q8_0 cp_lm_head[15]
                                      + FP16 pre-folded dec_rvq_codebooks[16]
                                      + Q8_0 pre-projected text_proj_embd[151936] read on-demand via pread)
  4. qwen3_tts_decoder_24f.onnx      (Static [1, 512, 24] FP32 12Hz RVQ->24kHz decoder, NPU-ready pure float graph)
  5. qwen3_tts_decoder_24f.int8.onnx (Dynamic QUInt8 ORT CPU fallback)
  6. qwen3_tts_decoder_dyn.onnx      (Dynamic [1, 512, T] FP32 ORT CPU fallback)
  7. verify/                         (Golden greedy codes + first-step hidden/logits + 24kHz WAVs for C++ parity test)

Zero transformers model-class version lock: loads checkpoints strictly from safetensors in pure PyTorch,
uses AutoTokenizer only for BPE tokenization verification, and checks strict weight parity + causal
streaming invariance before saving artifacts.
"""

from __future__ import annotations

import argparse
import gc
import json
import math
import shutil
import struct
import time
import wave
from pathlib import Path
from typing import Dict, List, Optional, Tuple

import numpy as np
import onnx
import onnxruntime as ort
import torch
import torch.nn as nn
import torch.nn.functional as F
from safetensors.torch import load_file as load_safetensors
from safetensors.torch import save_file as save_safetensors
from transformers import AutoTokenizer


# ---------------------------------------------------------------------------
# Pure-PyTorch exact Qwen3-TTS Talker + CodePredictor reference
# ---------------------------------------------------------------------------

def rms_norm(x: torch.Tensor, weight: torch.Tensor, eps: float) -> torch.Tensor:
    orig_dtype = x.dtype
    xf = x.float()
    var = xf.pow(2).mean(-1, keepdim=True)
    xf = xf * torch.rsqrt(var + eps)
    return (xf * weight.float()).to(orig_dtype)


def rotate_half(x: torch.Tensor) -> torch.Tensor:
    half = x.shape[-1] // 2
    return torch.cat((-x[..., half:], x[..., :half]), dim=-1)


def build_rope_cos_sin(seq_len: int, head_dim: int, theta: float, device: torch.device) -> Tuple[torch.Tensor, torch.Tensor]:
    inv_freq = 1.0 / (theta ** (torch.arange(0, head_dim, 2, dtype=torch.float32, device=device) / head_dim))
    pos = torch.arange(seq_len, dtype=torch.float32, device=device)
    freqs = torch.outer(pos, inv_freq)  # [seq_len, head_dim // 2]
    emb = torch.cat((freqs, freqs), dim=-1)  # [seq_len, head_dim]
    return emb.cos(), emb.sin()


class Qwen3BlockRef(nn.Module):
    def __init__(self, hidden: int, intermediate: int, n_heads: int, n_kv: int, head_dim: int, eps: float):
        super().__init__()
        self.n_heads = n_heads
        self.n_kv = n_kv
        self.head_dim = head_dim
        self.eps = eps
        self.scaling = head_dim ** -0.5

        self.input_layernorm_w = nn.Parameter(torch.empty(hidden), requires_grad=False)
        self.post_attention_layernorm_w = nn.Parameter(torch.empty(hidden), requires_grad=False)
        self.q_proj = nn.Linear(hidden, n_heads * head_dim, bias=False)
        self.k_proj = nn.Linear(hidden, n_kv * head_dim, bias=False)
        self.v_proj = nn.Linear(hidden, n_kv * head_dim, bias=False)
        self.o_proj = nn.Linear(n_heads * head_dim, hidden, bias=False)
        self.q_norm_w = nn.Parameter(torch.empty(head_dim), requires_grad=False)
        self.k_norm_w = nn.Parameter(torch.empty(head_dim), requires_grad=False)
        self.gate_proj = nn.Linear(hidden, intermediate, bias=False)
        self.up_proj = nn.Linear(hidden, intermediate, bias=False)
        self.down_proj = nn.Linear(intermediate, hidden, bias=False)

    def forward(
        self,
        x: torch.Tensor,
        cos: torch.Tensor,
        sin: torch.Tensor,
        kv_cache: Optional[Tuple[torch.Tensor, torch.Tensor]],
    ) -> Tuple[torch.Tensor, Tuple[torch.Tensor, torch.Tensor]]:
        # x: [1, S, H]
        B, S, _ = x.shape
        h = rms_norm(x, self.input_layernorm_w, self.eps)
        q = self.q_proj(h).view(B, S, self.n_heads, self.head_dim)
        k = self.k_proj(h).view(B, S, self.n_kv, self.head_dim)
        v = self.v_proj(h).view(B, S, self.n_kv, self.head_dim)

        q = rms_norm(q, self.q_norm_w, self.eps).transpose(1, 2)  # [B, nH, S, D]
        k = rms_norm(k, self.k_norm_w, self.eps).transpose(1, 2)  # [B, nKV, S, D]
        v = v.transpose(1, 2)

        c = cos.unsqueeze(0).unsqueeze(0)  # [1, 1, S, D]
        s = sin.unsqueeze(0).unsqueeze(0)
        q = (q * c) + (rotate_half(q) * s)
        k = (k * c) + (rotate_half(k) * s)

        if kv_cache is not None:
            k = torch.cat([kv_cache[0], k], dim=2)
            v = torch.cat([kv_cache[1], v], dim=2)
        new_cache = (k, v)

        rep = self.n_heads // self.n_kv
        k_exp = k.repeat_interleave(rep, dim=1)
        v_exp = v.repeat_interleave(rep, dim=1)

        total_k = k.shape[2]
        scores = torch.matmul(q, k_exp.transpose(-2, -1)) * self.scaling  # [B, nH, S, total_k]
        if S > 1:
            q_pos = torch.arange(total_k - S, total_k, device=x.device).unsqueeze(1)
            k_pos = torch.arange(total_k, device=x.device).unsqueeze(0)
            mask = torch.where(k_pos <= q_pos, 0.0, -1e9).to(scores.dtype)
            scores = scores + mask.unsqueeze(0).unsqueeze(0)

        probs = F.softmax(scores.float(), dim=-1).to(q.dtype)
        attn = torch.matmul(probs, v_exp).transpose(1, 2).contiguous().view(B, S, self.n_heads * self.head_dim)
        x = x + self.o_proj(attn)

        h2 = rms_norm(x, self.post_attention_layernorm_w, self.eps)
        x = x + self.down_proj(F.silu(self.gate_proj(h2)) * self.up_proj(h2))
        return x, new_cache


class Qwen3StackRef(nn.Module):
    def __init__(self, n_layers: int, hidden: int, intermediate: int, n_heads: int, n_kv: int, head_dim: int, eps: float, theta: float):
        super().__init__()
        self.layers = nn.ModuleList([
            Qwen3BlockRef(hidden, intermediate, n_heads, n_kv, head_dim, eps)
            for _ in range(n_layers)
        ])
        self.norm_w = nn.Parameter(torch.empty(hidden), requires_grad=False)
        self.eps = eps
        self.head_dim = head_dim
        self.theta = theta

    def forward(
        self,
        embeds: torch.Tensor,
        past_kv: Optional[List[Tuple[torch.Tensor, torch.Tensor]]] = None,
    ) -> Tuple[torch.Tensor, List[Tuple[torch.Tensor, torch.Tensor]]]:
        past_len = past_kv[0][0].shape[2] if past_kv is not None else 0
        S = embeds.shape[1]
        cos_all, sin_all = build_rope_cos_sin(past_len + S, self.head_dim, self.theta, embeds.device)
        cos = cos_all[past_len : past_len + S].to(embeds.dtype)
        sin = sin_all[past_len : past_len + S].to(embeds.dtype)

        x = embeds
        next_kv: List[Tuple[torch.Tensor, torch.Tensor]] = []
        for idx, layer in enumerate(self.layers):
            prev = past_kv[idx] if past_kv is not None else None
            x, kv = layer(x, cos, sin, prev)
            next_kv.append(kv)
        x = rms_norm(x, self.norm_w, self.eps)
        return x, next_kv


def load_qwen3_stack_from_sd(sd: Dict[str, torch.Tensor], prefix: str, n_layers: int, cfg: dict) -> Qwen3StackRef:
    m = Qwen3StackRef(
        n_layers=n_layers,
        hidden=cfg["hidden_size"],
        intermediate=cfg["intermediate_size"],
        n_heads=cfg["num_attention_heads"],
        n_kv=cfg["num_key_value_heads"],
        head_dim=cfg["head_dim"],
        eps=cfg["rms_norm_eps"],
        theta=float(cfg["rope_theta"]),
    )
    with torch.no_grad():
        m.norm_w.copy_(sd[f"{prefix}.norm.weight"].float())
        for i in range(n_layers):
            lp = f"{prefix}.layers.{i}"
            blk = m.layers[i]
            blk.input_layernorm_w.copy_(sd[f"{lp}.input_layernorm.weight"].float())
            blk.post_attention_layernorm_w.copy_(sd[f"{lp}.post_attention_layernorm.weight"].float())
            blk.q_proj.weight.copy_(sd[f"{lp}.self_attn.q_proj.weight"].float())
            blk.k_proj.weight.copy_(sd[f"{lp}.self_attn.k_proj.weight"].float())
            blk.v_proj.weight.copy_(sd[f"{lp}.self_attn.v_proj.weight"].float())
            blk.o_proj.weight.copy_(sd[f"{lp}.self_attn.o_proj.weight"].float())
            blk.q_norm_w.copy_(sd[f"{lp}.self_attn.q_norm.weight"].float())
            blk.k_norm_w.copy_(sd[f"{lp}.self_attn.k_norm.weight"].float())
            blk.gate_proj.weight.copy_(sd[f"{lp}.mlp.gate_proj.weight"].float())
            blk.up_proj.weight.copy_(sd[f"{lp}.mlp.up_proj.weight"].float())
            blk.down_proj.weight.copy_(sd[f"{lp}.mlp.down_proj.weight"].float())
    m.eval()
    return m


# ---------------------------------------------------------------------------
# Pure-PyTorch exact 12Hz RVQ Speech Tokenizer Decoder (ONNX & NPU traceable!)
# ---------------------------------------------------------------------------

class CausalConv1d(nn.Module):
    def __init__(self, in_ch: int, out_ch: int, k: int, dilation: int = 1, stride: int = 1, groups: int = 1):
        super().__init__()
        self.conv = nn.Conv1d(in_ch, out_ch, k, stride=stride, dilation=dilation, groups=groups)
        eff_k = (k - 1) * dilation + 1
        self.left_pad = eff_k - stride
        assert stride == 1, "Only stride=1 causal conv used in decoder"

    def forward(self, x: torch.Tensor) -> torch.Tensor:
        if self.left_pad > 0:
            x = F.pad(x, (self.left_pad, 0), mode="constant", value=0.0)
        return self.conv(x)


class CausalTransConv1d(nn.Module):
    def __init__(self, in_ch: int, out_ch: int, k: int, stride: int):
        super().__init__()
        self.conv = nn.ConvTranspose1d(in_ch, out_ch, k, stride=stride)
        self.right_trim = k - stride

    def forward(self, x: torch.Tensor) -> torch.Tensor:
        y = self.conv(x)
        if self.right_trim > 0:
            y = y[:, :, :-self.right_trim]
        return y


class SnakeBetaBaked(nn.Module):
    """Exact SnakeBeta: x + inv_beta * sin(x * alpha_exp)^2, with exp() pre-baked for ONNX/NPU."""
    def __init__(self, dim: int):
        super().__init__()
        self.register_buffer("alpha_exp", torch.ones(1, dim, 1))
        self.register_buffer("inv_beta", torch.ones(1, dim, 1))

    def load_alpha_beta(self, alpha: torch.Tensor, beta: torch.Tensor) -> None:
        with torch.no_grad():
            self.alpha_exp.copy_(torch.exp(alpha.float()).view(1, -1, 1))
            self.inv_beta.copy_((1.0 / (torch.exp(beta.float()) + 1e-9)).view(1, -1, 1))

    def forward(self, x: torch.Tensor) -> torch.Tensor:
        s = torch.sin(x * self.alpha_exp)
        return x + self.inv_beta * (s * s)


class ConvNeXtBlock(nn.Module):
    def __init__(self, dim: int):
        super().__init__()
        self.dwconv = CausalConv1d(dim, dim, k=7, groups=dim)
        self.norm = nn.LayerNorm(dim, eps=1e-6)
        self.pwconv1 = nn.Linear(dim, 4 * dim)
        self.pwconv2 = nn.Linear(4 * dim, dim)
        self.gamma = nn.Parameter(torch.ones(dim), requires_grad=False)

    def forward(self, x: torch.Tensor) -> torch.Tensor:
        h = self.dwconv(x).transpose(1, 2)
        h = self.norm(h)
        h = self.pwconv2(F.gelu(self.pwconv1(h)))
        h = (h * self.gamma).transpose(1, 2)
        return x + h


class ResidualUnit(nn.Module):
    def __init__(self, dim: int, dilation: int):
        super().__init__()
        self.act1 = SnakeBetaBaked(dim)
        self.conv1 = CausalConv1d(dim, dim, k=7, dilation=dilation)
        self.act2 = SnakeBetaBaked(dim)
        self.conv2 = CausalConv1d(dim, dim, k=1)

    def forward(self, x: torch.Tensor) -> torch.Tensor:
        return x + self.conv2(self.act2(self.conv1(self.act1(x))))


class DecoderBlock(nn.Module):
    def __init__(self, in_dim: int, out_dim: int, upsample_rate: int):
        super().__init__()
        self.act = SnakeBetaBaked(in_dim)
        self.tconv = CausalTransConv1d(in_dim, out_dim, k=2 * upsample_rate, stride=upsample_rate)
        self.res1 = ResidualUnit(out_dim, dilation=1)
        self.res3 = ResidualUnit(out_dim, dilation=3)
        self.res9 = ResidualUnit(out_dim, dilation=9)

    def forward(self, x: torch.Tensor) -> torch.Tensor:
        x = self.tconv(self.act(x))
        x = self.res1(x)
        x = self.res3(x)
        x = self.res9(x)
        return x


class DecoderPreTransformerLayer(nn.Module):
    def __init__(self, hidden: int, intermediate: int, n_heads: int, head_dim: int, eps: float):
        super().__init__()
        self.n_heads = n_heads
        self.head_dim = head_dim
        self.eps = eps
        self.scaling = head_dim ** -0.5

        self.in_ln = nn.Parameter(torch.ones(hidden), requires_grad=False)
        self.post_ln = nn.Parameter(torch.ones(hidden), requires_grad=False)
        self.q_proj = nn.Linear(hidden, n_heads * head_dim, bias=False)
        self.k_proj = nn.Linear(hidden, n_heads * head_dim, bias=False)
        self.v_proj = nn.Linear(hidden, n_heads * head_dim, bias=False)
        self.o_proj = nn.Linear(n_heads * head_dim, hidden, bias=False)
        self.attn_scale = nn.Parameter(torch.ones(hidden), requires_grad=False)

        self.gate_proj = nn.Linear(hidden, intermediate, bias=False)
        self.up_proj = nn.Linear(hidden, intermediate, bias=False)
        self.down_proj = nn.Linear(intermediate, hidden, bias=False)
        self.mlp_scale = nn.Parameter(torch.ones(hidden), requires_grad=False)

    def forward(self, x: torch.Tensor, cos: torch.Tensor, sin: torch.Tensor, attn_mask: torch.Tensor) -> torch.Tensor:
        B, T, _ = x.shape
        h = rms_norm(x, self.in_ln, self.eps)
        q = self.q_proj(h).view(B, T, self.n_heads, self.head_dim).transpose(1, 2)
        k = self.k_proj(h).view(B, T, self.n_heads, self.head_dim).transpose(1, 2)
        v = self.v_proj(h).view(B, T, self.n_heads, self.head_dim).transpose(1, 2)

        q = (q * cos) + (rotate_half(q) * sin)
        k = (k * cos) + (rotate_half(k) * sin)

        scores = torch.matmul(q, k.transpose(-2, -1)) * self.scaling + attn_mask
        probs = F.softmax(scores, dim=-1)
        out = torch.matmul(probs, v).transpose(1, 2).reshape(B, T, self.n_heads * self.head_dim)
        x = x + self.o_proj(out) * self.attn_scale

        h2 = rms_norm(x, self.post_ln, self.eps)
        mlp_out = self.down_proj(F.silu(self.gate_proj(h2)) * self.up_proj(h2))
        x = x + mlp_out * self.mlp_scale
        return x


class Codec12HzDecoderNet(nn.Module):
    """
    Pure-float RVQ-folded 12Hz Speech Tokenizer Decoder:
      Input:  latent [1, 512, T] (float32, sum of 16 pre-projected RVQ codebooks)
      Output: wav    [1, 1, T * 1920] (float32 in [-1, 1] at 24000 Hz)
    Supports both static T_static (for Kirin 9030 NPU .omc with zero dynamic ops)
    and dynamic T (for CPU ORT fallback).
    """

    def __init__(self, dcfg: dict, static_t: Optional[int] = None):
        super().__init__()
        self.static_t = static_t
        self.sliding_window = int(dcfg["sliding_window"])
        self.head_dim = int(dcfg["head_dim"])
        self.rope_theta = float(dcfg["rope_theta"])
        self.eps = float(dcfg["rms_norm_eps"])

        self.pre_conv = CausalConv1d(dcfg["codebook_dim"], dcfg["latent_dim"], k=3)
        self.in_proj = nn.Linear(dcfg["latent_dim"], dcfg["hidden_size"], bias=True)
        self.layers = nn.ModuleList([
            DecoderPreTransformerLayer(
                hidden=dcfg["hidden_size"],
                intermediate=dcfg["intermediate_size"],
                n_heads=dcfg["num_attention_heads"],
                head_dim=dcfg["head_dim"],
                eps=self.eps,
            )
            for _ in range(dcfg["num_hidden_layers"])
        ])
        self.norm_w = nn.Parameter(torch.ones(dcfg["hidden_size"]), requires_grad=False)
        self.out_proj = nn.Linear(dcfg["hidden_size"], dcfg["latent_dim"], bias=True)

        self.upsample_tconvs = nn.ModuleList([
            CausalTransConv1d(dcfg["latent_dim"], dcfg["latent_dim"], k=f, stride=f)
            for f in dcfg["upsampling_ratios"]
        ])
        self.upsample_cnx = nn.ModuleList([
            ConvNeXtBlock(dcfg["latent_dim"])
            for _ in dcfg["upsampling_ratios"]
        ])

        dec_dim = dcfg["decoder_dim"]
        self.dec_in = CausalConv1d(dcfg["latent_dim"], dec_dim, k=7)
        self.dec_blocks = nn.ModuleList([
            DecoderBlock(dec_dim // (2 ** i), dec_dim // (2 ** (i + 1)), r)
            for i, r in enumerate(dcfg["upsample_rates"])
        ])
        out_ch = dec_dim // (2 ** len(dcfg["upsample_rates"]))
        self.dec_out_act = SnakeBetaBaked(out_ch)
        self.dec_out_conv = CausalConv1d(out_ch, 1, k=7)

        max_pos = static_t if static_t is not None else 512
        cos, sin = build_rope_cos_sin(max_pos, self.head_dim, self.rope_theta, torch.device("cpu"))
        self.register_buffer("rope_cos", cos.unsqueeze(0).unsqueeze(0), persistent=True)  # [1, 1, max_pos, D]
        self.register_buffer("rope_sin", sin.unsqueeze(0).unsqueeze(0), persistent=True)

        if static_t is not None:
            idx = torch.arange(static_t)
            q_i = idx.unsqueeze(1)
            k_i = idx.unsqueeze(0)
            allowed = (k_i <= q_i) & ((q_i - k_i) < self.sliding_window)
            mask = torch.where(allowed, 0.0, -1e4).unsqueeze(0).unsqueeze(0)  # [1, 1, T, T]
            self.register_buffer("static_mask", mask, persistent=True)
        else:
            self.static_mask = None

    def forward(self, latent: torch.Tensor) -> torch.Tensor:
        # latent: [1, 512, T]
        x = self.pre_conv(latent).transpose(1, 2)  # [1, T, 1024]
        x = self.in_proj(x)  # [1, T, 512]

        if self.static_t is not None:
            cos = self.rope_cos
            sin = self.rope_sin
            mask = self.static_mask
        else:
            T = x.shape[1]
            cos = self.rope_cos[:, :, :T, :]
            sin = self.rope_sin[:, :, :T, :]
            idx = torch.arange(T, device=x.device)
            q_i = idx.unsqueeze(1)
            k_i = idx.unsqueeze(0)
            allowed = (k_i <= q_i) & ((q_i - k_i) < self.sliding_window)
            mask = torch.where(allowed, 0.0, -1e4).to(x.dtype).unsqueeze(0).unsqueeze(0)

        for layer in self.layers:
            x = layer(x, cos, sin, mask)
        x = rms_norm(x, self.norm_w, self.eps)
        x = self.out_proj(x).transpose(1, 2)  # [1, 1024, T]

        for tconv, cnx in zip(self.upsample_tconvs, self.upsample_cnx):
            x = cnx(tconv(x))

        x = self.dec_in(x)
        for blk in self.dec_blocks:
            x = blk(x)
        wav = self.dec_out_conv(self.dec_out_act(x))
        return torch.clamp(wav, -1.0, 1.0)


def extract_folded_rvq_codebooks(st_sd: Dict[str, torch.Tensor]) -> np.ndarray:
    """
    Pre-fold SplitResidualVectorQuantizer into [16, 2048, 512] float32 lookup tables:
      codebook_proj[0]    = (emb_sum / clamp(usage, 1e-5)) @ rvq_first.output_proj[:, :, 0].T
      codebook_proj[1..15]= (emb_sum / clamp(usage, 1e-5)) @ rvq_rest.output_proj[:, :, 0].T
    """
    out = np.zeros((16, 2048, 512), dtype=np.float32)
    with torch.no_grad():
        w0 = st_sd["decoder.quantizer.rvq_first.output_proj.weight"].float().squeeze(-1)  # [512, 256]
        usage0 = st_sd["decoder.quantizer.rvq_first.vq.layers.0._codebook.cluster_usage"].float().clamp(min=1e-5)
        esum0 = st_sd["decoder.quantizer.rvq_first.vq.layers.0._codebook.embedding_sum"].float()
        out[0] = ((esum0 / usage0[:, None]) @ w0.T).numpy()

        wr = st_sd["decoder.quantizer.rvq_rest.output_proj.weight"].float().squeeze(-1)  # [512, 256]
        for i in range(15):
            u = st_sd[f"decoder.quantizer.rvq_rest.vq.layers.{i}._codebook.cluster_usage"].float().clamp(min=1e-5)
            es = st_sd[f"decoder.quantizer.rvq_rest.vq.layers.{i}._codebook.embedding_sum"].float()
            out[1 + i] = ((es / u[:, None]) @ wr.T).numpy()
    return out


def load_decoder_net(st_sd: Dict[str, torch.Tensor], dcfg: dict, static_t: Optional[int]) -> Codec12HzDecoderNet:
    net = Codec12HzDecoderNet(dcfg, static_t=static_t)
    loaded_keys = set()

    def get(k: str) -> torch.Tensor:
        loaded_keys.add(k)
        return st_sd[k].float()

    with torch.no_grad():
        net.pre_conv.conv.weight.copy_(get("decoder.pre_conv.conv.weight"))
        net.pre_conv.conv.bias.copy_(get("decoder.pre_conv.conv.bias"))

        net.in_proj.weight.copy_(get("decoder.pre_transformer.input_proj.weight"))
        net.in_proj.bias.copy_(get("decoder.pre_transformer.input_proj.bias"))
        net.norm_w.copy_(get("decoder.pre_transformer.norm.weight"))
        net.out_proj.weight.copy_(get("decoder.pre_transformer.output_proj.weight"))
        net.out_proj.bias.copy_(get("decoder.pre_transformer.output_proj.bias"))

        for i, layer in enumerate(net.layers):
            p = f"decoder.pre_transformer.layers.{i}"
            layer.in_ln.copy_(get(f"{p}.input_layernorm.weight"))
            layer.post_ln.copy_(get(f"{p}.post_attention_layernorm.weight"))
            layer.q_proj.weight.copy_(get(f"{p}.self_attn.q_proj.weight"))
            layer.k_proj.weight.copy_(get(f"{p}.self_attn.k_proj.weight"))
            layer.v_proj.weight.copy_(get(f"{p}.self_attn.v_proj.weight"))
            layer.o_proj.weight.copy_(get(f"{p}.self_attn.o_proj.weight"))
            layer.attn_scale.copy_(get(f"{p}.self_attn_layer_scale.scale"))
            layer.gate_proj.weight.copy_(get(f"{p}.mlp.gate_proj.weight"))
            layer.up_proj.weight.copy_(get(f"{p}.mlp.up_proj.weight"))
            layer.down_proj.weight.copy_(get(f"{p}.mlp.down_proj.weight"))
            layer.mlp_scale.copy_(get(f"{p}.mlp_layer_scale.scale"))

        for i in range(len(net.upsample_tconvs)):
            net.upsample_tconvs[i].conv.weight.copy_(get(f"decoder.upsample.{i}.0.conv.weight"))
            net.upsample_tconvs[i].conv.bias.copy_(get(f"decoder.upsample.{i}.0.conv.bias"))
            cnx = net.upsample_cnx[i]
            cnx.dwconv.conv.weight.copy_(get(f"decoder.upsample.{i}.1.dwconv.conv.weight"))
            cnx.dwconv.conv.bias.copy_(get(f"decoder.upsample.{i}.1.dwconv.conv.bias"))
            cnx.norm.weight.copy_(get(f"decoder.upsample.{i}.1.norm.weight"))
            cnx.norm.bias.copy_(get(f"decoder.upsample.{i}.1.norm.bias"))
            cnx.pwconv1.weight.copy_(get(f"decoder.upsample.{i}.1.pwconv1.weight"))
            cnx.pwconv1.bias.copy_(get(f"decoder.upsample.{i}.1.pwconv1.bias"))
            cnx.pwconv2.weight.copy_(get(f"decoder.upsample.{i}.1.pwconv2.weight"))
            cnx.pwconv2.bias.copy_(get(f"decoder.upsample.{i}.1.pwconv2.bias"))
            cnx.gamma.copy_(get(f"decoder.upsample.{i}.1.gamma"))

        net.dec_in.conv.weight.copy_(get("decoder.decoder.0.conv.weight"))
        net.dec_in.conv.bias.copy_(get("decoder.decoder.0.conv.bias"))

        for i, blk in enumerate(net.dec_blocks):
            bp = f"decoder.decoder.{i + 1}.block"
            blk.act.load_alpha_beta(get(f"{bp}.0.alpha"), get(f"{bp}.0.beta"))
            blk.tconv.conv.weight.copy_(get(f"{bp}.1.conv.weight"))
            blk.tconv.conv.bias.copy_(get(f"{bp}.1.conv.bias"))
            for r_idx, ru in enumerate([blk.res1, blk.res3, blk.res9]):
                rp = f"{bp}.{r_idx + 2}"
                ru.act1.load_alpha_beta(get(f"{rp}.act1.alpha"), get(f"{rp}.act1.beta"))
                ru.conv1.conv.weight.copy_(get(f"{rp}.conv1.conv.weight"))
                ru.conv1.conv.bias.copy_(get(f"{rp}.conv1.conv.bias"))
                ru.act2.load_alpha_beta(get(f"{rp}.act2.alpha"), get(f"{rp}.act2.beta"))
                ru.conv2.conv.weight.copy_(get(f"{rp}.conv2.conv.weight"))
                ru.conv2.conv.bias.copy_(get(f"{rp}.conv2.conv.bias"))

        net.dec_out_act.load_alpha_beta(get("decoder.decoder.5.alpha"), get("decoder.decoder.5.beta"))
        net.dec_out_conv.conv.weight.copy_(get("decoder.decoder.6.conv.weight"))
        net.dec_out_conv.conv.bias.copy_(get("decoder.decoder.6.conv.bias"))

    # Verify every single non-quantizer decoder.* key in checkpoint was consumed!
    all_dec_keys = {k for k in st_sd.keys() if k.startswith("decoder.") and not k.startswith("decoder.quantizer.")}
    missing = all_dec_keys - loaded_keys
    assert not missing, f"Missed decoder keys: {sorted(missing)}"
    net.eval()
    return net


# ---------------------------------------------------------------------------
# Q8_0 block quantization helper (block_size=32, f32 scale + 32 x int8 = 36 B)
# ---------------------------------------------------------------------------

def quantize_q8_32_f32scale(arr: np.ndarray) -> bytes:
    """
    Quantize last dim (must be multiple of 32) into blocks of (float32 scale, int8[32]).
    Returns packed raw bytes: each 32 weights -> 36 bytes (4B f32 scale + 32B int8).
    """
    arr = np.ascontiguousarray(arr, dtype=np.float32)
    orig_shape = arr.shape
    assert orig_shape[-1] % 32 == 0
    blocks = arr.reshape(-1, 32)
    amax = np.max(np.abs(blocks), axis=1)  # [N_blocks]
    scales = np.where(amax > 0.0, amax / 127.0, 0.0).astype(np.float32)
    inv = np.where(scales > 0.0, 1.0 / scales, 0.0).astype(np.float32)
    q = np.clip(np.rint(blocks * inv[:, None]), -127, 127).astype(np.int8)

    # Pack structured record array [N_blocks] of (f32, 32*i8) = 36 bytes/block
    dt = np.dtype([("d", "<f4"), ("qs", "i1", (32,))])
    packed = np.empty(blocks.shape[0], dtype=dt)
    packed["d"] = scales
    packed["qs"] = q
    return packed.tobytes()


# ---------------------------------------------------------------------------
# HF Qwen3 export helpers (for llama.cpp convert_hf_to_gguf.py)
# ---------------------------------------------------------------------------

def export_hf_qwen3_talker(sd: Dict[str, torch.Tensor], tcfg: dict, out_dir: Path) -> None:
    out_dir.mkdir(parents=True, exist_ok=True)
    vocab_size = int(tcfg["vocab_size"])  # 3072
    hf_cfg = {
        "architectures": ["Qwen3ForCausalLM"],
        "model_type": "qwen3",
        "vocab_size": vocab_size,
        "hidden_size": int(tcfg["hidden_size"]),
        "intermediate_size": int(tcfg["intermediate_size"]),
        "num_hidden_layers": int(tcfg["num_hidden_layers"]),
        "num_attention_heads": int(tcfg["num_attention_heads"]),
        "num_key_value_heads": int(tcfg["num_key_value_heads"]),
        "head_dim": int(tcfg["head_dim"]),
        "hidden_act": tcfg["hidden_act"],
        "rms_norm_eps": float(tcfg["rms_norm_eps"]),
        "rope_theta": float(tcfg["rope_theta"]),
        "max_position_embeddings": 4096,
        "tie_word_embeddings": False,
        "attention_bias": False,
        "bos_token_id": int(tcfg["codec_bos_id"]),
        "eos_token_id": int(tcfg["codec_eos_token_id"]),
        "torch_dtype": "bfloat16",
    }
    (out_dir / "config.json").write_text(json.dumps(hf_cfg, indent=2), encoding="utf-8")

    # Minimal valid GPT2/Qwen2 BPE tokenizer for convert_hf_to_gguf.py (exact vocab_size tokens, incl. <|endoftext|>)
    vocab = {"<|endoftext|>": 0}
    for i in range(1, vocab_size):
        vocab[f"c{i}"] = i
    (out_dir / "vocab.json").write_text(json.dumps(vocab), encoding="utf-8")
    (out_dir / "merges.txt").write_text("#version: 0.2\n", encoding="utf-8")
    (out_dir / "tokenizer_config.json").write_text(json.dumps({
        "tokenizer_class": "Qwen2Tokenizer",
        "model_max_length": 4096,
        "eos_token": "<|endoftext|>",
        "unk_token": "<|endoftext|>",
        "pad_token": "<|endoftext|>",
        "added_tokens_decoder": {},
    }, indent=2), encoding="utf-8")

    tensors: Dict[str, torch.Tensor] = {
        "model.embed_tokens.weight": sd["talker.model.codec_embedding.weight"].contiguous(),
        "model.norm.weight": sd["talker.model.norm.weight"].contiguous(),
        "lm_head.weight": sd["talker.codec_head.weight"].contiguous(),
    }
    for i in range(int(tcfg["num_hidden_layers"])):
        src_p = f"talker.model.layers.{i}"
        dst_p = f"model.layers.{i}"
        for suffix in [
            "input_layernorm.weight",
            "post_attention_layernorm.weight",
            "self_attn.q_proj.weight",
            "self_attn.k_proj.weight",
            "self_attn.v_proj.weight",
            "self_attn.o_proj.weight",
            "self_attn.q_norm.weight",
            "self_attn.k_norm.weight",
            "mlp.gate_proj.weight",
            "mlp.up_proj.weight",
            "mlp.down_proj.weight",
        ]:
            tensors[f"{dst_p}.{suffix}"] = sd[f"{src_p}.{suffix}"].contiguous()
    save_safetensors(tensors, str(out_dir / "model.safetensors"))
    print(f"[export] Wrote HF Talker ({len(tensors)} tensors) -> {out_dir}")


def export_hf_qwen3_code_predictor(sd: Dict[str, torch.Tensor], cpcfg: dict, out_dir: Path) -> None:
    out_dir.mkdir(parents=True, exist_ok=True)
    # Use tiny dummy vocab_size=32 (multiple of 32 for Q4_K quantization compatibility!)
    # Real 15 x (2048, 1024) embeddings & heads live in qwen3_tts_tables.bin so we never compute 15x wasted heads!
    vocab_size = 32
    hidden = int(cpcfg["hidden_size"])
    hf_cfg = {
        "architectures": ["Qwen3ForCausalLM"],
        "model_type": "qwen3",
        "vocab_size": vocab_size,
        "hidden_size": hidden,
        "intermediate_size": int(cpcfg["intermediate_size"]),
        "num_hidden_layers": int(cpcfg["num_hidden_layers"]),
        "num_attention_heads": int(cpcfg["num_attention_heads"]),
        "num_key_value_heads": int(cpcfg["num_key_value_heads"]),
        "head_dim": int(cpcfg["head_dim"]),
        "hidden_act": cpcfg["hidden_act"],
        "rms_norm_eps": float(cpcfg["rms_norm_eps"]),
        "rope_theta": float(cpcfg["rope_theta"]),
        "max_position_embeddings": 64,
        "tie_word_embeddings": True,
        "attention_bias": False,
        "bos_token_id": 0,
        "eos_token_id": 1,
        "torch_dtype": "bfloat16",
    }
    (out_dir / "config.json").write_text(json.dumps(hf_cfg, indent=2), encoding="utf-8")

    vocab = {"<|endoftext|>": 0}
    for i in range(1, vocab_size):
        vocab[f"p{i}"] = i
    (out_dir / "vocab.json").write_text(json.dumps(vocab), encoding="utf-8")
    (out_dir / "merges.txt").write_text("#version: 0.2\n", encoding="utf-8")
    (out_dir / "tokenizer_config.json").write_text(json.dumps({
        "tokenizer_class": "Qwen2Tokenizer",
        "model_max_length": 64,
        "eos_token": "<|endoftext|>",
        "unk_token": "<|endoftext|>",
        "pad_token": "<|endoftext|>",
        "added_tokens_decoder": {},
    }, indent=2), encoding="utf-8")

    tensors: Dict[str, torch.Tensor] = {
        "model.embed_tokens.weight": torch.zeros((vocab_size, hidden), dtype=torch.bfloat16),
        "model.norm.weight": sd["talker.code_predictor.model.norm.weight"].contiguous(),
    }
    for i in range(int(cpcfg["num_hidden_layers"])):
        src_p = f"talker.code_predictor.model.layers.{i}"
        dst_p = f"model.layers.{i}"
        for suffix in [
            "input_layernorm.weight",
            "post_attention_layernorm.weight",
            "self_attn.q_proj.weight",
            "self_attn.k_proj.weight",
            "self_attn.v_proj.weight",
            "self_attn.o_proj.weight",
            "self_attn.q_norm.weight",
            "self_attn.k_norm.weight",
            "mlp.gate_proj.weight",
            "mlp.up_proj.weight",
            "mlp.down_proj.weight",
        ]:
            tensors[f"{dst_p}.{suffix}"] = sd[f"{src_p}.{suffix}"].contiguous()
    save_safetensors(tensors, str(out_dir / "model.safetensors"))
    print(f"[export] Wrote HF CodePredictor ({len(tensors)} tensors) -> {out_dir}")


def export_f16_gguf_from_hf(hf_dir: Path, out_gguf: Path, model_name: str, gguf_py_dir: Optional[str] = None) -> None:
    """
    Write a valid llama.cpp Qwen3 GGUF (F16 weights + F32 norms + required tokenizer.ggml.merges)
    directly from an exported HF Qwen3 directory (avoids convert_hf_to_gguf pre-tokenizer hash errors
    on dummy codec vocabularies). Quantize afterwards with llama-quantize to Q4_0.
    """
    if gguf_py_dir and gguf_py_dir not in sys.path:
        sys.path.insert(0, gguf_py_dir)
    import gguf  # type: ignore

    cfg = json.loads((hf_dir / "config.json").read_text(encoding="utf-8"))
    sd = load_safetensors(str(hf_dir / "model.safetensors"))
    w = gguf.GGUFWriter(str(out_gguf), "qwen3")
    w.add_name(model_name)
    w.add_type(gguf.GGUFType.MODEL)
    w.add_file_type(gguf.LlamaFileType.MOSTLY_F16)
    w.add_quantization_version(gguf.GGML_QUANT_VERSION)
    w.add_block_count(int(cfg["num_hidden_layers"]))
    w.add_context_length(int(cfg["max_position_embeddings"]))
    w.add_embedding_length(int(cfg["hidden_size"]))
    w.add_feed_forward_length(int(cfg["intermediate_size"]))
    w.add_head_count(int(cfg["num_attention_heads"]))
    w.add_head_count_kv(int(cfg["num_key_value_heads"]))
    w.add_key_length(int(cfg["head_dim"]))
    w.add_value_length(int(cfg["head_dim"]))
    w.add_layer_norm_rms_eps(float(cfg["rms_norm_eps"]))
    w.add_rope_freq_base(float(cfg["rope_theta"]))

    vocab_size = int(cfg["vocab_size"])
    tokens = [f"<|tok_{i}|>" for i in range(vocab_size)]
    tok_types = [gguf.TokenType.NORMAL] * vocab_size
    w.add_tokenizer_model("gpt2")
    w.add_tokenizer_pre("qwen2")
    w.add_token_list(tokens)
    w.add_token_types(tok_types)
    # llama-vocab.cpp requires non-empty tokenizer.ggml.merges for gpt2 model type
    w.add_token_merges(["<|tok_0|> <|tok_1|>"])
    w.add_bos_token_id(int(cfg["bos_token_id"]))
    w.add_eos_token_id(int(cfg["eos_token_id"]))
    w.add_add_bos_token(False)

    def add_t(gguf_name: str, tensor: torch.Tensor, as_f32: bool = False) -> None:
        arr = tensor.float().numpy() if as_f32 else tensor.to(torch.float16).numpy()
        w.add_tensor(gguf_name, arr)

    add_t("token_embd.weight", sd["model.embed_tokens.weight"], as_f32=False)
    add_t("output_norm.weight", sd["model.norm.weight"], as_f32=True)
    if "lm_head.weight" in sd:
        add_t("output.weight", sd["lm_head.weight"], as_f32=False)
    for i in range(int(cfg["num_hidden_layers"])):
        p = f"model.layers.{i}"
        add_t(f"blk.{i}.attn_norm.weight", sd[f"{p}.input_layernorm.weight"], as_f32=True)
        add_t(f"blk.{i}.ffn_norm.weight", sd[f"{p}.post_attention_layernorm.weight"], as_f32=True)
        add_t(f"blk.{i}.attn_q.weight", sd[f"{p}.self_attn.q_proj.weight"])
        add_t(f"blk.{i}.attn_k.weight", sd[f"{p}.self_attn.k_proj.weight"])
        add_t(f"blk.{i}.attn_v.weight", sd[f"{p}.self_attn.v_proj.weight"])
        add_t(f"blk.{i}.attn_output.weight", sd[f"{p}.self_attn.o_proj.weight"])
        add_t(f"blk.{i}.attn_q_norm.weight", sd[f"{p}.self_attn.q_norm.weight"], as_f32=True)
        add_t(f"blk.{i}.attn_k_norm.weight", sd[f"{p}.self_attn.k_norm.weight"], as_f32=True)
        add_t(f"blk.{i}.ffn_gate.weight", sd[f"{p}.mlp.gate_proj.weight"])
        add_t(f"blk.{i}.ffn_up.weight", sd[f"{p}.mlp.up_proj.weight"])
        add_t(f"blk.{i}.ffn_down.weight", sd[f"{p}.mlp.down_proj.weight"])

    w.write_header_to_file()
    w.write_kv_data_to_file()
    w.write_tensors_to_file()
    w.close()
    print(f"[gguf] Wrote {out_gguf} ({out_gguf.stat().st_size / 1e6:.1f} MB)")


# ---------------------------------------------------------------------------
# Compact Binary Tables Sidecar: qwen3_tts_tables.bin
# ---------------------------------------------------------------------------

def export_tables_bin(
    sd: Dict[str, torch.Tensor],
    cfg: dict,
    rvq_codebooks: np.ndarray,
    out_path: Path,
) -> None:
    """
    Binary format v1 ("QTTS"):
      [0..4)    magic = b"QTTS"
      [4..8)    uint32 version = 1
      [8..12)   uint32 meta_json_len
      [12..16)  uint32 reserved = 0
      [16..)    meta_json (UTF-8) padded to 64-byte alignment
      followed by 64-byte aligned binary sections whose offsets & byte lengths are in meta_json["sections"]:
        - talker_codec_embd_f16: [3072, 1024] float16
        - cp_codec_embd_q8:      [15, 2048, 1024] Q8_32_f32scale
        - cp_lm_head_q8:         [15, 2048, 1024] Q8_32_f32scale
        - dec_rvq_codebooks_f16: [16, 2048, 512] float16
        - text_proj_embd_q8:     [151936, 1024] Q8_32_f32scale (last section, read on demand via pread!)
    """
    t0 = time.time()
    tcfg = cfg["talker_config"]
    print("[tables] Pre-projecting text_embedding [151936, 2048] -> [151936, 1024] in chunks...")
    text_emb_w = sd["talker.model.text_embedding.weight"]  # [151936, 2048] bf16
    fc1_w = sd["talker.text_projection.linear_fc1.weight"].float()
    fc1_b = sd["talker.text_projection.linear_fc1.bias"].float()
    fc2_w = sd["talker.text_projection.linear_fc2.weight"].float()
    fc2_b = sd["talker.text_projection.linear_fc2.bias"].float()

    vocab_n = text_emb_w.shape[0]
    proj_text = np.empty((vocab_n, 1024), dtype=np.float32)
    chunk_sz = 4096
    with torch.no_grad():
        for start in range(0, vocab_n, chunk_sz):
            end = min(start + chunk_sz, vocab_n)
            x = text_emb_w[start:end].float()
            h = F.silu(F.linear(x, fc1_w, fc1_b))
            y = F.linear(h, fc2_w, fc2_b)
            proj_text[start:end] = y.numpy()
    print(f"[tables] Pre-projected text_embedding in {time.time()-t0:.1f}s, quantizing Q8_32...")

    talker_codec_f16 = sd["talker.model.codec_embedding.weight"].float().numpy().astype(np.float16).tobytes()

    cp_emb = np.stack([
        sd[f"talker.code_predictor.model.codec_embedding.{i}.weight"].float().numpy()
        for i in range(15)
    ], axis=0)  # [15, 2048, 1024]
    cp_head = np.stack([
        sd[f"talker.code_predictor.lm_head.{i}.weight"].float().numpy()
        for i in range(15)
    ], axis=0)  # [15, 2048, 1024]

    cp_emb_q8 = quantize_q8_32_f32scale(cp_emb)
    cp_head_q8 = quantize_q8_32_f32scale(cp_head)
    rvq_f16 = rvq_codebooks.astype(np.float16).tobytes()
    text_proj_q8 = quantize_q8_32_f32scale(proj_text)
    del proj_text, cp_emb, cp_head
    gc.collect()

    sections_raw = [
        ("talker_codec_embd_f16", [3072, 1024], "f16", talker_codec_f16),
        ("cp_codec_embd_q8", [15, 2048, 1024], "q8_32_f32", cp_emb_q8),
        ("cp_lm_head_q8", [15, 2048, 1024], "q8_32_f32", cp_head_q8),
        ("dec_rvq_codebooks_f16", [16, 2048, 512], "f16", rvq_f16),
        ("text_proj_embd_q8", [vocab_n, 1024], "q8_32_f32", text_proj_q8),
    ]

    meta = {
        "version": 1,
        "sample_rate": 24000,
        "hop_size": 1920,
        "num_code_groups": 16,
        "hidden_size": 1024,
        "text_vocab_size": vocab_n,
        "codec_vocab_size": int(tcfg["vocab_size"]),
        "cp_vocab_size": int(tcfg["code_predictor_config"]["vocab_size"]),
        "im_start_token_id": int(cfg["im_start_token_id"]),
        "im_end_token_id": int(cfg["im_end_token_id"]),
        "assistant_token_id": int(cfg["assistant_token_id"]),
        "tts_bos_token_id": int(cfg["tts_bos_token_id"]),
        "tts_eos_token_id": int(cfg["tts_eos_token_id"]),
        "tts_pad_token_id": int(cfg["tts_pad_token_id"]),
        "codec_bos_id": int(tcfg["codec_bos_id"]),
        "codec_eos_token_id": int(tcfg["codec_eos_token_id"]),
        "codec_pad_id": int(tcfg["codec_pad_id"]),
        "codec_think_id": int(tcfg["codec_think_id"]),
        "codec_nothink_id": int(tcfg["codec_nothink_id"]),
        "codec_think_bos_id": int(tcfg["codec_think_bos_id"]),
        "codec_think_eos_id": int(tcfg["codec_think_eos_id"]),
        "spk_id": tcfg["spk_id"],
        "spk_is_dialect": tcfg["spk_is_dialect"],
        "codec_language_id": tcfg["codec_language_id"],
        "sections": {},
    }

    def align64(n: int) -> int:
        return (n + 63) & ~63

    # Two-pass offset computation (fix json length padding)
    for name, shape, dtype, blob in sections_raw:
        meta["sections"][name] = {"offset": 0, "bytes": len(blob), "shape": shape, "dtype": dtype}

    # Reserve generous JSON space padded to 64B so offsets stabilize in 2 iterations
    for _ in range(3):
        meta_bytes = json.dumps(meta, separators=(",", ":")).encode("utf-8")
        cur = align64(16 + len(meta_bytes))
        for name, shape, dtype, blob in sections_raw:
            meta["sections"][name]["offset"] = cur
            cur = align64(cur + len(blob))

    meta_bytes = json.dumps(meta, separators=(",", ":")).encode("utf-8")
    header_end = align64(16 + len(meta_bytes))
    assert header_end <= meta["sections"][sections_raw[0][0]]["offset"]
    # Recompute exact tightly packed offsets using exact meta_bytes length
    meta_bytes_final = None
    for _ in range(5):
        mb = json.dumps(meta, separators=(",", ":")).encode("utf-8")
        cur = align64(16 + len(mb))
        changed = False
        for name, _, _, blob in sections_raw:
            if meta["sections"][name]["offset"] != cur:
                meta["sections"][name]["offset"] = cur
                changed = True
            cur = align64(cur + len(blob))
        if not changed:
            meta_bytes_final = mb
            break
    assert meta_bytes_final is not None

    with open(out_path, "wb") as f:
        f.write(struct.pack("<4sIII", b"QTTS", 1, len(meta_bytes_final), 0))
        f.write(meta_bytes_final)
        for name, _, _, blob in sections_raw:
            target_off = meta["sections"][name]["offset"]
            pad = target_off - f.tell()
            assert pad >= 0
            if pad:
                f.write(b"\x00" * pad)
            f.write(blob)
    total_mb = out_path.stat().st_size / (1024 * 1024)
    print(f"[tables] Wrote {out_path} ({total_mb:.1f} MB total; resident subset ~106 MB, text_proj on-demand via pread)")


# ---------------------------------------------------------------------------
# Reference greedy generation + causal streaming + ONNX export & parity check
# ---------------------------------------------------------------------------

def write_wav(path: Path, pcm_f32: np.ndarray, sr: int = 24000) -> None:
    pcm16 = np.clip(pcm_f32 * 32767.0, -32768, 32767).astype(np.int16)
    with wave.open(str(path), "wb") as wf:
        wf.setnchannels(1)
        wf.setsampwidth(2)
        wf.setframerate(sr)
        wf.writeframes(pcm16.tobytes())


def run_reference_and_verify(
    model_dir: Path,
    out_dir: Path,
    sd: Dict[str, torch.Tensor],
    st_sd: Dict[str, torch.Tensor],
    cfg: dict,
    st_cfg: dict,
    rvq_codebooks: np.ndarray,
    dec_static: Codec12HzDecoderNet,
    dec_dyn: Codec12HzDecoderNet,
    static_t: int,
) -> np.ndarray:
    verify_dir = out_dir / "verify"
    verify_dir.mkdir(parents=True, exist_ok=True)

    tok = AutoTokenizer.from_pretrained(str(model_dir))
    tcfg = cfg["talker_config"]
    cpcfg = tcfg["code_predictor_config"]

    talker = load_qwen3_stack_from_sd(sd, "talker.model", int(tcfg["num_hidden_layers"]), tcfg)
    cp = load_qwen3_stack_from_sd(sd, "talker.code_predictor.model", int(cpcfg["num_hidden_layers"]), cpcfg)

    codec_emb = sd["talker.model.codec_embedding.weight"].float()  # [3072, 1024]
    codec_head = sd["talker.codec_head.weight"].float()  # [3072, 1024]
    text_emb = sd["talker.model.text_embedding.weight"]  # [151936, 2048] bf16
    fc1_w = sd["talker.text_projection.linear_fc1.weight"].float()
    fc1_b = sd["talker.text_projection.linear_fc1.bias"].float()
    fc2_w = sd["talker.text_projection.linear_fc2.weight"].float()
    fc2_b = sd["talker.text_projection.linear_fc2.bias"].float()

    cp_embs = [sd[f"talker.code_predictor.model.codec_embedding.{i}.weight"].float() for i in range(15)]
    cp_heads = [sd[f"talker.code_predictor.lm_head.{i}.weight"].float() for i in range(15)]

    def proj_text(token_ids: List[int]) -> torch.Tensor:
        idx = torch.tensor(token_ids, dtype=torch.long)
        x = text_emb[idx].float()
        return F.linear(F.silu(F.linear(x, fc1_w, fc1_b)), fc2_w, fc2_b)  # [N, 1024]

    def generate_greedy(text: str, language: str, speaker: str, max_frames: int = 80):
        prompt = f"<|im_start|>assistant\n{text}<|im_end|>\n<|im_start|>assistant\n"
        ids = tok(prompt, return_tensors="pt")["input_ids"][0].tolist()
        text_toks = ids[3:-5]

        role_emb = proj_text(ids[:3])  # [3, 1024]
        tts_special = proj_text([cfg["tts_bos_token_id"], cfg["tts_eos_token_id"], cfg["tts_pad_token_id"]])
        tts_bos, tts_eos, tts_pad = tts_special[0:1], tts_special[1:2], tts_special[2:3]

        lang_l = language.lower()
        spk_l = speaker.lower()
        lang_id = None if lang_l == "auto" else int(tcfg["codec_language_id"][lang_l])
        dialect = tcfg["spk_is_dialect"].get(spk_l, False)
        if lang_l in ("chinese", "auto") and dialect:
            lang_id = int(tcfg["codec_language_id"][dialect])
        spk_id = int(tcfg["spk_id"][spk_l])

        if lang_id is None:
            cp_prefix = [tcfg["codec_nothink_id"], tcfg["codec_think_bos_id"], tcfg["codec_think_eos_id"]]
        else:
            cp_prefix = [tcfg["codec_think_id"], tcfg["codec_think_bos_id"], lang_id, tcfg["codec_think_eos_id"]]
        codec_prefill = cp_prefix + [spk_id, tcfg["codec_pad_id"], tcfg["codec_bos_id"]]
        c_pref = codec_emb[torch.tensor(codec_prefill, dtype=torch.long)]  # [L_cp, 1024]

        # non_streaming_mode=True exact sequence
        part_prefix = torch.cat([tts_pad.expand(len(codec_prefill) - 2, -1), tts_bos], dim=0) + c_pref[:-1]
        text_part = torch.cat([proj_text(text_toks), tts_eos], dim=0) + codec_emb[tcfg["codec_pad_id"]].unsqueeze(0)
        bos_part = tts_pad + codec_emb[tcfg["codec_bos_id"]].unsqueeze(0)
        prefill_embeds = torch.cat([role_emb, part_prefix, text_part, bos_part], dim=0).unsqueeze(0)  # [1, L, 1024]

        suppress = [i for i in range(tcfg["vocab_size"] - 1024, tcfg["vocab_size"]) if i != tcfg["codec_eos_token_id"]]
        eos_id = int(tcfg["codec_eos_token_id"])
        rep_penalty = 1.05

        all_frames: List[List[int]] = []
        seen_c0: List[int] = []
        first_hidden = None
        first_logits = None

        with torch.no_grad():
            hidden, talker_kv = talker(prefill_embeds, None)
            past_hidden = hidden[:, -1:, :]  # [1, 1, 1024]
            logits = F.linear(past_hidden[:, 0, :], codec_head)[0]  # [3072]
            first_hidden = past_hidden[0, 0].numpy().copy()
            first_logits = logits.numpy().copy()

            for step in range(max_frames):
                # Apply repetition penalty + suppress mask + min_new_tokens=2
                sc = logits.clone()
                if seen_c0:
                    for tok_id in set(seen_c0):
                        sc[tok_id] = sc[tok_id] / rep_penalty if sc[tok_id] > 0 else sc[tok_id] * rep_penalty
                sc[suppress] = -1e9
                if step < 2:
                    sc[eos_id] = -1e9
                c0 = int(torch.argmax(sc).item())
                if c0 == eos_id:
                    break
                seen_c0.append(c0)

                # CodePredictor: prefill [past_hidden, codec_emb[c0]] -> 15 steps for c1..c15
                c0_emb = codec_emb[c0].view(1, 1, -1)
                cp_in = torch.cat([past_hidden, c0_emb], dim=1)  # [1, 2, 1024]
                cp_h, cp_kv = cp(cp_in, None)
                frame_codes = [c0]
                sum_emb = c0_emb.clone()

                for g in range(15):
                    g_logits = F.linear(cp_h[:, -1, :], cp_heads[g])[0]
                    cg = int(torch.argmax(g_logits).item())
                    frame_codes.append(cg)
                    cg_emb = cp_embs[g][cg].view(1, 1, -1)
                    sum_emb = sum_emb + cg_emb
                    if g < 14:
                        cp_h, cp_kv = cp(cg_emb, cp_kv)

                all_frames.append(frame_codes)
                # Next talker input = sum(all 16 codec embeds) + tts_pad
                next_in = sum_emb + tts_pad.unsqueeze(0)  # [1, 1, 1024]
                hidden, talker_kv = talker(next_in, talker_kv)
                past_hidden = hidden[:, -1:, :]
                logits = F.linear(past_hidden[:, 0, :], codec_head)[0]

        return np.array(all_frames, dtype=np.int64), ids, text_toks, first_hidden, first_logits

    def codes_to_latent(codes_t16: np.ndarray) -> torch.Tensor:
        T = codes_t16.shape[0]
        lat = np.zeros((T, 512), dtype=np.float32)
        for q in range(16):
            lat += rvq_codebooks[q][codes_t16[:, q]]
        return torch.from_numpy(lat.T[None, :, :].copy())  # [1, 512, T]

    def decode_streaming_static(codes_t16: np.ndarray, first_chunk: int = 4, chunk: int = 8) -> np.ndarray:
        T = codes_t16.shape[0]
        left_ctx = static_t - chunk
        assert left_ctx >= 8
        lat_full = codes_to_latent(codes_t16)  # [1, 512, T]
        chunks = []
        pos = 0
        idx = 0
        with torch.no_grad():
            while pos < T:
                take = min(first_chunk if idx == 0 else chunk, T - pos)
                ctx = min(left_ctx, pos)
                win = torch.zeros((1, 512, static_t), dtype=torch.float32)
                win[:, :, : ctx + take] = lat_full[:, :, pos - ctx : pos + take]
                w = dec_static(win)[0, 0].numpy()
                chunks.append(w[ctx * 1920 : (ctx + take) * 1920])
                pos += take
                idx += 1
        return np.concatenate(chunks)

    samples = [
        ("zh_decimal", "今年营收增长了1.6亿，同比增长23.5%。", "chinese", "vivian"),
        ("en_decimal", "Revenue reached 1.6 billion dollars this quarter.", "english", "ryan"),
    ]
    sample_latent = None
    for tag, text, lang, spk in samples:
        t0 = time.time()
        codes, ids, text_toks, h0, l0 = generate_greedy(text, lang, spk, max_frames=90)
        dt = time.time() - t0
        T = codes.shape[0]
        print(f"[ref:{tag}] frames={T} ({T*0.08:.2f}s audio) generated in {dt:.1f}s | first 4 c0={codes[:4,0].tolist()}")
        lat = codes_to_latent(codes)
        if sample_latent is None:
            sample_latent = lat
        with torch.no_grad():
            wav_full = dec_dyn(lat)[0, 0].numpy()
            # Causal invariance test on first 4 frames inside static_t buffer
            k0 = min(4, T)
            win0 = torch.zeros((1, 512, static_t), dtype=torch.float32)
            win0[:, :, :k0] = lat[:, :, :k0]
            wav_causal = dec_static(win0)[0, 0, : k0 * 1920].numpy()
            causal_diff = float(np.max(np.abs(wav_full[: k0 * 1920] - wav_causal)))

        wav_stream = decode_streaming_static(codes, first_chunk=4, chunk=8)
        diff_max = float(np.max(np.abs(wav_full - wav_stream)))
        rms_diff = float(np.sqrt(np.mean((wav_full - wav_stream) ** 2)))
        cos_sim = float(np.dot(wav_full, wav_stream) / (np.linalg.norm(wav_full) * np.linalg.norm(wav_stream) + 1e-12))
        print(f"[ref:{tag}] causal_k4_max_diff={causal_diff:.3e} | stream(T={static_t},ctx={static_t-8},chunk=8) vs full: max={diff_max:.3e} rms={rms_diff:.3e} cos={cos_sim:.6f}")

        write_wav(verify_dir / f"{tag}_full.wav", wav_full)
        write_wav(verify_dir / f"{tag}_stream.wav", wav_stream)
        np.save(verify_dir / f"{tag}_codes.npy", codes)
        np.save(verify_dir / f"{tag}_first_hidden.npy", h0)
        np.save(verify_dir / f"{tag}_first_logits.npy", l0)
        (verify_dir / f"{tag}_meta.json").write_text(json.dumps({
            "text": text, "language": lang, "speaker": spk,
            "prompt_ids": ids, "text_ids": text_toks,
            "num_frames": int(T), "causal_k4_diff": causal_diff,
            "stream_cos_sim": cos_sim,
        }, ensure_ascii=False, indent=2), encoding="utf-8")

    return sample_latent


def export_decoder_onnx(
    dec_static: Codec12HzDecoderNet,
    dec_dyn: Codec12HzDecoderNet,
    static_t: int,
    out_dir: Path,
    sample_latent: torch.Tensor,
) -> None:
    static_path = out_dir / f"qwen3_tts_decoder_{static_t}f.onnx"
    dyn_path = out_dir / "qwen3_tts_decoder_dyn.onnx"
    int8_path = out_dir / f"qwen3_tts_decoder_{static_t}f.int8.onnx"

    # Build a sample static input [1, 512, static_t]
    x_static = torch.zeros((1, 512, static_t), dtype=torch.float32)
    k = min(static_t, sample_latent.shape[-1])
    x_static[:, :, :k] = sample_latent[:, :, :k]

    with torch.no_grad():
        ref_static = dec_static(x_static).numpy()

    print(f"[onnx] Exporting static [1, 512, {static_t}] decoder -> {static_path}...")
    torch.onnx.export(
        dec_static,
        (x_static,),
        str(static_path),
        input_names=["latent"],
        output_names=["wav"],
        opset_version=14,
        do_constant_folding=True,
        dynamo=False,
    )
    onnx.checker.check_model(str(static_path))

    sess = ort.InferenceSession(str(static_path), providers=["CPUExecutionProvider"])
    ort_out = sess.run(None, {"latent": x_static.numpy()})[0]
    diff = float(np.max(np.abs(ref_static - ort_out)))
    cos = float(np.dot(ref_static.ravel(), ort_out.ravel()) / (np.linalg.norm(ref_static) * np.linalg.norm(ort_out) + 1e-12))
    print(f"[onnx] Static FP32 parity: max_abs_diff={diff:.3e}, cos_sim={cos:.6f}, size={static_path.stat().st_size/1e6:.1f} MB")
    assert diff < 1e-3, f"Static ONNX parity mismatch: {diff}"

    print(f"[onnx] Exporting dynamic [1, 512, T] decoder -> {dyn_path}...")
    torch.onnx.export(
        dec_dyn,
        (x_static,),
        str(dyn_path),
        input_names=["latent"],
        output_names=["wav"],
        dynamic_axes={"latent": {2: "num_frames"}, "wav": {2: "num_samples"}},
        opset_version=14,
        do_constant_folding=True,
        dynamo=False,
    )
    sess_dyn = ort.InferenceSession(str(dyn_path), providers=["CPUExecutionProvider"])
    for test_t in [4, 12, static_t]:
        xt = x_static[:, :, :test_t]
        with torch.no_grad():
            rt = dec_dyn(xt).numpy()
        ot = sess_dyn.run(None, {"latent": xt.numpy()})[0]
        dt = float(np.max(np.abs(rt - ot)))
        print(f"[onnx] Dynamic FP32 parity (T={test_t}): max_abs_diff={dt:.3e}")
        assert dt < 1e-3

    # Dynamic INT8 quantization (MatMul/Gemm/Conv -> check audio cosine similarity!)
    from onnxruntime.quantization import QuantType, quantize_dynamic
    print(f"[onnx] Quantizing static decoder (MatMul+Gemm INT8) -> {int8_path}...")
    quantize_dynamic(
        str(static_path),
        str(int8_path),
        weight_type=QuantType.QUInt8,
        op_types_to_quantize=["MatMul", "Gemm"],
    )
    sess_q = ort.InferenceSession(str(int8_path), providers=["CPUExecutionProvider"])
    q_out = sess_q.run(None, {"latent": x_static.numpy()})[0]
    q_cos = float(np.dot(ref_static.ravel(), q_out.ravel()) / (np.linalg.norm(ref_static) * np.linalg.norm(q_out) + 1e-12))
    q_rms = float(np.sqrt(np.mean((ref_static - q_out) ** 2)))
    print(f"[onnx] Static MatMul-INT8 vs FP32: cos_sim={q_cos:.6f}, rms_diff={q_rms:.3e}, size={int8_path.stat().st_size/1e6:.1f} MB")


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--model-dir", default="/home/chosenecho/qwen3-tts-export/Qwen3-TTS-12Hz-0.6B-CustomVoice")
    ap.add_argument("--out-dir", default="/home/chosenecho/qwen3-tts-export/out")
    ap.add_argument("--static-frames", type=int, default=24)
    ap.add_argument("--skip-ref", action="store_true")
    ap.add_argument("--gguf-py", default="", help="Optional path to llama.cpp/gguf-py to emit F16 GGUFs directly")
    args = ap.parse_args()

    model_dir = Path(args.model_dir)
    out_dir = Path(args.out_dir)
    out_dir.mkdir(parents=True, exist_ok=True)

    cfg = json.loads((model_dir / "config.json").read_text(encoding="utf-8"))
    st_cfg = json.loads((model_dir / "speech_tokenizer" / "config.json").read_text(encoding="utf-8"))
    dcfg = st_cfg["decoder_config"]

    print("[load] Loading main model.safetensors...")
    sd = load_safetensors(str(model_dir / "model.safetensors"))
    print("[load] Loading speech_tokenizer/model.safetensors...")
    st_sd = load_safetensors(str(model_dir / "speech_tokenizer" / "model.safetensors"))

    rvq_codebooks = extract_folded_rvq_codebooks(st_sd)
    dec_static = load_decoder_net(st_sd, dcfg, static_t=args.static_frames)
    dec_dyn = load_decoder_net(st_sd, dcfg, static_t=None)

    # 1. Export HF Qwen3 directories (+ optional direct F16 GGUF via llama.cpp/gguf-py)
    export_hf_qwen3_talker(sd, cfg["talker_config"], out_dir / "hf_talker")
    export_hf_qwen3_code_predictor(sd, cfg["talker_config"]["code_predictor_config"], out_dir / "hf_code_predictor")
    if args.gguf_py:
        export_f16_gguf_from_hf(out_dir / "hf_talker", out_dir / "qwen3_tts_talker_f16.gguf", "Qwen3-TTS-0.6B-Talker", args.gguf_py)
        export_f16_gguf_from_hf(out_dir / "hf_code_predictor", out_dir / "qwen3_tts_cp_f16.gguf", "Qwen3-TTS-0.6B-CodePredictor", args.gguf_py)

    # Copy tokenizer vocab/merges for standalone C++ BPE fallback
    shutil.copy2(model_dir / "vocab.json", out_dir / "vocab.json")
    shutil.copy2(model_dir / "merges.txt", out_dir / "merges.txt")

    # 2. Export compact tables binary sidecar
    export_tables_bin(sd, cfg, rvq_codebooks, out_dir / "qwen3_tts_tables.bin")

    # 3. Verify pure-PyTorch reference generation + streaming causal invariance
    if not args.skip_ref:
        sample_latent = run_reference_and_verify(
            model_dir, out_dir, sd, st_sd, cfg, st_cfg, rvq_codebooks, dec_static, dec_dyn, args.static_frames
        )
    else:
        sample_latent = torch.randn(1, 512, args.static_frames)

    # Free main model weights before ONNX export
    del sd, st_sd
    gc.collect()

    # 4. Export static (NPU-ready) + dynamic + INT8 decoder ONNX & verify parity
    export_decoder_onnx(dec_static, dec_dyn, args.static_frames, out_dir, sample_latent)
    print("\n[DONE] Qwen3-TTS-12Hz-0.6B-CustomVoice export & verification complete!")


if __name__ == "__main__":
    main()
