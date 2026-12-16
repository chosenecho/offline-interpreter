"""Static Qwen3-ASR-0.6B audio encoder, ending at ln_post.

The fixed 800-frame window matches the pinned mtmd preprocessor's full audio
window. Only this case is exported: no padding, no shortened window, no
cross-window attention. The acoustic convolution still has eight separate
100-frame groups; their positions reset at each group. Transformer attention
is bidirectional over all 104 valid tokens in this one encoder window.

References:
- Qwen3-ASR 7c6daf77, qwen_asr/core/transformers_backend/modeling_qwen3_asr.py.
- llama.cpp 0a59041a, tools/mtmd/{mtmd-audio.cpp,models/qwen3a.cpp}.
"""

import json
import math
from pathlib import Path

import torch
from safetensors import safe_open
from torch import Tensor, nn
from torch.nn import functional as F

MODEL_ID = "Qwen/Qwen3-ASR-0.6B"
MODEL_REVISION = "5eb144179a02acc5e5ba31e748d22b0cf3e303b0"
MEL_BINS = 128
FRAMES = 800
FRAMES_PER_CONV_GROUP = 100
CONV_GROUPS = FRAMES // FRAMES_PER_CONV_GROUP
TOKENS_PER_GROUP = 13
ENCODER_TOKENS = CONV_GROUPS * TOKENS_PER_GROUP
WIDTH = 896
HEADS = 14
HEAD_WIDTH = WIDTH // HEADS
FFN_WIDTH = 3584
LAYERS = 18
CONV_WIDTH = 480
CONV_MEL_BINS = MEL_BINS // 8
INPUT_NAME, OUTPUT_NAME = "input_features", "encoder_hidden"
INPUT_SHAPE, OUTPUT_SHAPE = (1, MEL_BINS, FRAMES), (ENCODER_TOKENS, WIDTH)
WEIGHT_PREFIX = "thinker.audio_tower."


class AudioAttention(nn.Module):
    def __init__(self) -> None:
        super().__init__()
        self.q_proj = nn.Linear(WIDTH, WIDTH)
        self.k_proj = nn.Linear(WIDTH, WIDTH)
        self.v_proj = nn.Linear(WIDTH, WIDTH)
        self.out_proj = nn.Linear(WIDTH, WIDTH)

    def forward(self, x: Tensor) -> Tensor:
        q = self.q_proj(x).reshape(ENCODER_TOKENS, HEADS, HEAD_WIDTH).transpose(0, 1)
        k = self.k_proj(x).reshape(ENCODER_TOKENS, HEADS, HEAD_WIDTH).transpose(0, 1)
        v = self.v_proj(x).reshape(ENCODER_TOKENS, HEADS, HEAD_WIDTH).transpose(0, 1)
        scores = torch.matmul(q, k.transpose(-2, -1)) * (HEAD_WIDTH ** -0.5)
        values = torch.matmul(torch.softmax(scores, dim=-1), v)
        return self.out_proj(values.transpose(0, 1).reshape(ENCODER_TOKENS, WIDTH))


class AudioLayer(nn.Module):
    def __init__(self) -> None:
        super().__init__()
        self.self_attn = AudioAttention()
        self.self_attn_layer_norm = nn.LayerNorm(WIDTH)
        self.final_layer_norm = nn.LayerNorm(WIDTH)
        self.fc1 = nn.Linear(WIDTH, FFN_WIDTH)
        self.fc2 = nn.Linear(FFN_WIDTH, WIDTH)

    def forward(self, x: Tensor) -> Tensor:
        x = x + self.self_attn(self.self_attn_layer_norm(x))
        return x + self.fc2(F.gelu(self.fc1(self.final_layer_norm(x))))


class StaticAudioEncoder(nn.Module):
    def __init__(self) -> None:
        super().__init__()
        self.conv2d1 = nn.Conv2d(1, CONV_WIDTH, 3, stride=2, padding=1)
        self.conv2d2 = nn.Conv2d(CONV_WIDTH, CONV_WIDTH, 3, stride=2, padding=1)
        self.conv2d3 = nn.Conv2d(CONV_WIDTH, CONV_WIDTH, 3, stride=2, padding=1)
        self.conv_out = nn.Linear(CONV_WIDTH * CONV_MEL_BINS, WIDTH, bias=False)
        self.layers = nn.ModuleList(AudioLayer() for _ in range(LAYERS))
        self.ln_post = nn.LayerNorm(WIDTH)
        # Same sinusoidal table as the Qwen encoder, but only the positions used.
        # Buffers are computed once; ONNX need not run sin/cos for every input.
        steps = torch.arange(WIDTH // 2, dtype=torch.float32, device="cpu")
        omega = torch.exp(steps * (-math.log(10000.0) / (WIDTH // 2 - 1)))
        positions = torch.arange(TOKENS_PER_GROUP, dtype=torch.float32, device="cpu")
        phase = positions[:, None] * omega[None, :]
        self.register_buffer("positions", torch.cat((phase.sin(), phase.cos()), dim=-1), persistent=False)

    def forward(self, input_features: Tensor) -> Tensor:
        # One full mel window, already normalized by the caller.
        x = input_features.reshape(MEL_BINS, CONV_GROUPS, FRAMES_PER_CONV_GROUP)
        x = x.permute(1, 0, 2).unsqueeze(1).contiguous()
        x = F.gelu(self.conv2d1(x))
        x = F.gelu(self.conv2d2(x))
        x = F.gelu(self.conv2d3(x))
        # [group, channel, frequency, time] -> [group, time, channel * frequency]
        x = x.permute(0, 3, 1, 2).reshape(CONV_GROUPS, TOKENS_PER_GROUP, CONV_WIDTH * CONV_MEL_BINS)
        x = (self.conv_out(x) + self.positions).reshape(ENCODER_TOKENS, WIDTH)
        for layer in self.layers:
            x = layer(x)
        # Deliberately stops before proj1 -> GELU -> proj2. Decoder is not loaded.
        return self.ln_post(x)


def load_encoder(model_dir: Path) -> StaticAudioEncoder:
    """Strictly load the encoder tensors from the local official single-file checkpoint."""
    config = json.loads((model_dir / "config.json").read_text(encoding="utf-8"))
    audio = config.get("thinker_config", {}).get("audio_config", {})
    expected = {
        "model_type": "qwen3_asr_audio_encoder",
        "num_mel_bins": MEL_BINS,
        "d_model": WIDTH,
        "encoder_attention_heads": HEADS,
        "encoder_ffn_dim": FFN_WIDTH,
        "encoder_layers": LAYERS,
        "downsample_hidden_size": CONV_WIDTH,
        "n_window": FRAMES_PER_CONV_GROUP // 2,
        "n_window_infer": FRAMES,
        "activation_function": "gelu",
    }
    if config.get("model_type") != "qwen3_asr":
        raise ValueError(f"Expected a {MODEL_ID} checkpoint")
    mismatches = [f"{k}: {audio.get(k)!r} != {v!r}" for k, v in expected.items() if audio.get(k) != v]
    if mismatches:
        raise ValueError(f"Not the supported {MODEL_ID} encoder configuration: {', '.join(mismatches)}")

    # No random full-size allocation and no import/instantiation of the text model.
    with torch.device("meta"):
        encoder = StaticAudioEncoder()
    state: dict[str, Tensor] = {}
    with safe_open(str(model_dir / "model.safetensors"), framework="pt", device="cpu") as file:
        keys = set(file.keys())
        for name, param in encoder.named_parameters():
            key = WEIGHT_PREFIX + name
            if key not in keys:
                raise ValueError(f"Missing required encoder tensor: {key}")
            weight = file.get_tensor(key)
            if weight.shape != param.shape or not weight.is_floating_point():
                raise ValueError(f"Unexpected encoder tensor shape or dtype for {key}: {weight.shape} / {weight.dtype}")
            state[name] = weight.to(dtype=torch.float32, device="cpu")
    encoder.load_state_dict(state, strict=True, assign=True)
    return encoder.eval().requires_grad_(False)
