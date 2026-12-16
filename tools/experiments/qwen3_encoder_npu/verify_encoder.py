"""Check the fixed encoder against an independent CPU forward and ONNX Runtime."""

import argparse
from pathlib import Path

import numpy as np
import onnxruntime as ort
import torch
from torch import Tensor
from torch.nn import functional as F

from static_encoder import (
    FRAMES_PER_CONV_GROUP,
    HEADS,
    INPUT_NAME,
    INPUT_SHAPE,
    OUTPUT_NAME,
    OUTPUT_SHAPE,
    TOKENS_PER_GROUP,
    WIDTH,
    StaticAudioEncoder,
    load_encoder,
)

ATOL = 3e-4
RTOL = 1e-3


def reference(encoder: StaticAudioEncoder, features: Tensor) -> Tensor:
    """Reference full-window case of the pinned Qwen PyTorch encoder, before projection.

    Build the convolution batch with the upstream time-major split and padded stack;
    use SDPA rather than the export graph's explicit MatMul/Softmax implementation.
    There is no padding in this fixture and the 104 tokens form one attention block.
    """
    groups = features[0].transpose(0, 1).split(FRAMES_PER_CONV_GROUP, dim=0)
    x = torch.nn.utils.rnn.pad_sequence(groups, batch_first=True).transpose(1, 2).unsqueeze(1)
    for convolution in (encoder.conv2d1, encoder.conv2d2, encoder.conv2d3):
        x = F.gelu(convolution(x))
    batch, channels, frequencies, time = x.shape
    x = encoder.conv_out(x.permute(0, 3, 1, 2).contiguous().view(batch, time, channels * frequencies))

    log_step = np.log(10000.0) / (WIDTH // 2 - 1)
    phase = np.arange(TOKENS_PER_GROUP)[:, None] * np.exp(-log_step * np.arange(WIDTH // 2))[None, :]
    pos = torch.from_numpy(np.concatenate([np.sin(phase), np.cos(phase)], axis=-1)).float()
    x = (x + pos[None, :, :]).flatten(0, 1)

    for layer in encoder.layers:
        residual = x
        norm = layer.self_attn_layer_norm(x)
        attn = layer.self_attn

        def as_heads(proj: Tensor) -> Tensor:
            return proj.unflatten(-1, (HEADS, -1)).transpose(0, 1).unsqueeze(0)

        q, k, v = (as_heads(proj(norm)) for proj in (attn.q_proj, attn.k_proj, attn.v_proj))
        update = F.scaled_dot_product_attention(q, k, v, dropout_p=0.0, is_causal=False)
        x = residual + attn.out_proj(update[0].transpose(0, 1).flatten(1))
        x = x + layer.fc2(F.gelu(layer.fc1(layer.final_layer_norm(x))))
    return encoder.ln_post(x)


def compare(label: str, actual: np.ndarray, expected: np.ndarray) -> None:
    if actual.shape != OUTPUT_SHAPE or actual.dtype != np.float32 or not np.isfinite(actual).all():
        raise RuntimeError(f"{label}: invalid output shape, dtype or values: {actual.shape}, {actual.dtype}")
    error = np.abs(actual - expected)
    print(f"{label}: max_abs={float(error.max()):.8g}, mean_abs={float(error.mean()):.8g}", flush=True)
    np.testing.assert_allclose(actual, expected, atol=ATOL, rtol=RTOL)


def verify(model_dir: Path, onnx_path: Path, input_npy: Path | None, threads: int) -> None:
    torch.set_num_threads(threads)
    if input_npy:
        features = np.load(input_npy, allow_pickle=False)
        if not isinstance(features, np.ndarray):
            raise ValueError("--input-npy must be an uncompressed .npy ndarray")
    else:
        features = np.random.default_rng(812).normal(0, 0.25, INPUT_SHAPE).astype(np.float32)
    if features.shape != INPUT_SHAPE or features.dtype != np.float32 or not np.isfinite(features).all():
        raise ValueError(f"Expected finite float32 mel input of shape {INPUT_SHAPE}")

    encoder = load_encoder(model_dir)
    x = torch.from_numpy(np.ascontiguousarray(features))
    with torch.inference_mode():
        expected = reference(encoder, x).numpy()
        if expected.shape != OUTPUT_SHAPE or not np.isfinite(expected).all():
            raise RuntimeError("CPU reference output has invalid shape or values")
        compare("Static PyTorch vs CPU reference", encoder(x).numpy(), expected)
    # Let ORT load the graph without keeping a second copy of the encoder weights.
    del encoder

    opts = ort.SessionOptions()
    opts.intra_op_num_threads, opts.inter_op_num_threads = threads, 1
    session = ort.InferenceSession(str(onnx_path), sess_options=opts, providers=["CPUExecutionProvider"])
    inputs = [(o.name, o.type, tuple(o.shape)) for o in session.get_inputs()]
    outputs = [(o.name, o.type, tuple(o.shape)) for o in session.get_outputs()]
    if inputs != [(INPUT_NAME, "tensor(float)", INPUT_SHAPE)] or outputs != [(OUTPUT_NAME, "tensor(float)", OUTPUT_SHAPE)]:
        raise RuntimeError(f"Unexpected static ONNX interface: {inputs} -> {outputs}")
    actual, = session.run([OUTPUT_NAME], {INPUT_NAME: x.numpy()})
    compare("ONNX Runtime CPU vs CPU reference", actual, expected)
    print(f"PASS (atol={ATOL}, rtol={RTOL}); no NPU execution or ASR accuracy was measured.")


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--model-dir", required=True, type=Path)
    parser.add_argument("--onnx", required=True, type=Path)
    parser.add_argument("--input-npy", type=Path, help=f"Optional precomputed float32 mel {INPUT_SHAPE}; defaults to a seeded fixture")
    parser.add_argument("--threads", type=int, default=4)
    args = parser.parse_args()
    if args.threads < 1:
        parser.error("--threads must be positive")
    verify(args.model_dir, args.onnx, args.input_npy, args.threads)


if __name__ == "__main__":
    main()
