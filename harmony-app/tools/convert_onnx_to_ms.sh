#!/usr/bin/env bash
# Offline conversion script: ONNX -> MindSpore Lite (.ms) for Kirin NPU NNRt acceleration.
# Requires MindSpore Lite converter_lite (Linux x86_64) from HarmonyOS MindSpore Lite Kit toolchain.
# Place output .ms files into app sandbox:
#   - files/models/campp/campplus.ms
#   - files/models/sensevoice-small/sensevoice.ms
set -euo pipefail

MODELS_DIR="${1:-../../pc-poc/models}"
OUT_DIR="${2:-./ms_models}"
mkdir -p "$OUT_DIR/campp" "$OUT_DIR/sensevoice-small"

if ! command -v converter_lite >/dev/null 2>&1; then
  echo "ERROR: converter_lite not found in PATH."
  echo "Download MindSpore Lite converter from https://www.mindspore.cn/lite/docs/zh-CN/master/use/downloads.html"
  exit 1
fi

echo "[1/2] Converting 3D-Speaker CAM++ ONNX -> MindSpore Lite (.ms, FP16 NNRt-ready)..."
converter_lite \
  --fmk=ONNX \
  --modelFile="$MODELS_DIR/campp/3dspeaker_speech_campplus_sv_zh_en_16k-common_advanced.onnx" \
  --outputFile="$OUT_DIR/campp/campplus" \
  --fp16=on \
  --optimize=general

echo "[2/2] Converting SenseVoice-Small ONNX -> MindSpore Lite (.ms, FP16 NNRt-ready)..."
converter_lite \
  --fmk=ONNX \
  --modelFile="$MODELS_DIR/sensevoice-small/model.int8.onnx" \
  --outputFile="$OUT_DIR/sensevoice-small/sensevoice" \
  --fp16=on \
  --optimize=general

echo "Done! Push $OUT_DIR/campp/campplus.ms and $OUT_DIR/sensevoice-small/sensevoice.ms to device via hdc."
