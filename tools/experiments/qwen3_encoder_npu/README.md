# Qwen3-ASR-0.6B audio encoder: Kirin NPU feasibility prototype

This folder is offline tooling only. It does not change the app, the CPU fallback,
the streaming algorithm, or packages deployed to a device.

## Model boundary

The fixed graph takes **800 log-Mel frames** from a complete current
[llama.cpp mel window](https://github.com/ggml-org/llama.cpp/blob/0a59041a37667478c8dd35f5b37ed264455372ef/tools/mtmd/mtmd-audio.cpp#L667-L703)
(roughly 8 seconds), not raw PCM or an entire transcription session.
Input `input_features` is FP32 `[1,128,800]`. Output `encoder_hidden` is
FP32 `[104,896]` after the encoder's final LayerNorm and before the two
projection layers. Neither projection nor text decoding is exported.
A future integration must preserve whole-input Mel normalization, the existing
subchunk layout, and the original attention/position semantics. A partial
window is not accepted here; a future integration can continue processing it
on CPU. This prototype alone does not accelerate draft updates at 2/4/6 seconds.

## Export and compile

Use an isolated Python environment with PyTorch, ONNX, ONNX Runtime, and
safetensors. Obtain the original
[Qwen model snapshot](https://huggingface.co/Qwen/Qwen3-ASR-0.6B/tree/5eb144179a02acc5e5ba31e748d22b0cf3e303b0)
(`config.json` and `model.safetensors`), not GGUF.

```sh
python tools/experiments/qwen3_encoder_npu/export_encoder.py \
  --model-dir /path/to/snapshot --output /path/to/encoder-800.onnx

# Linux, with the Kirin mobile CANN toolkit already installed and activated:
bash tools/experiments/qwen3_encoder_npu/compile_omc.sh \
  /path/to/encoder-800.onnx /path/to/encoder-800.omc
```

The ONNX graph retains FP32 tensor I/O. The compiler is allowed to lower
eligible operations to FP16; output precision and device placement are
not inferred from this flag. The target name `Kirin9030` comes from
[Huawei's ATC example](https://developer.huawei.com/consumer/cn/doc/harmonyOS-guides/cannkit-model-conversion-example/).

A valid ONNX file, CPU parity, ATC compilation, and entirely NPU execution
are separate checks. An OMC file is not evidence of device execution or
speedup. In particular, output agreement must be confirmed and CPU fallback
must be ruled out before treating a target run as NPU validation.

## CPU check

```sh
python tools/experiments/qwen3_encoder_npu/verify_encoder.py \
  --model-dir /path/to/snapshot --onnx /path/to/encoder-800.onnx
```

One deterministic full-window input passed with the pinned real model weights:
ONNX Runtime CPU versus the independent PyTorch reference differed by at most
`1.69e-5`. This check is for encoder activations, not ASR quality. Use a short
ASCII-only build path; the mobile OMG compiler rejects some path characters
(including a staging directory beginning with a dot).

CANN 9.2.0 mobile ATC also compiled the real-weight ONNX for `Kirin9030`.
The resulting OMC was 371,119,799 bytes (SHA-256
`7108275ae40d39097a7f038f41f347c38c0e865dd83d3cb2dbf9158ca65b3970`).
It was not run on a device; full NPU placement and numerical agreement after
CANN compilation have not been established.
