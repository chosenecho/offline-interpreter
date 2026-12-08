#!/usr/bin/env bash
# Offline conversion script: ONNX -> Huawei CANN Kirin 9030 NPU (.omc) for Mate 80 Pro.
# Requires Huawei Ascend CANN 9.2.0 Mobile Station toolkit in Linux/WSL2:
#   Ascend-cann-toolkit-9.2.0-linux-x86_64-mobile-station.run
#   source /usr/local/Ascend/ascend-toolkit/set_env.sh
#
# Output layout expected by harmony-app sandbox (files/models/):
#   - funasr-mlt-nano/encoder_adaptor.omc  (4-bucket --dynamic_dims: 3s/6s/10s/15s)
#     OR per-bucket fallback: encoder_adaptor_{3s,6s,10s,15s}.omc
#   - campp/campplus_3s.omc                (fixed 3.0s window: [1, 298, 80])
set -euo pipefail

IN_DIR="${1:-$HOME/funasr-export/out}"
OUT_DIR="${2:-$HOME/funasr-export/omc_kirin9030}"
SOC_VERSION="${SOC_VERSION:-Kirin9030}"
CAMPP_ONNX="${CAMPP_ONNX:-$IN_DIR/3dspeaker_speech_campplus_sv_zh_en_16k-common_advanced.onnx}"

if ! command -v atc >/dev/null 2>&1; then
  for env_sh in "$HOME"/Ascend/cann*/set_env.sh "$HOME"/Ascend/ascend-toolkit/set_env.sh /usr/local/Ascend/cann*/set_env.sh /usr/local/Ascend/ascend-toolkit/set_env.sh; do
    if [ -f "$env_sh" ]; then
      set +u
      # shellcheck disable=SC1090
      source "$env_sh"
      set -u
      break
    fi
  done
fi

if ! command -v atc >/dev/null 2>&1; then
  echo "ERROR: Huawei CANN 'atc' not found in PATH."
  echo "Install Ascend-cann-toolkit_9.2.0_linux-x86_64-mobile-station.run in WSL2 and source set_env.sh"
  exit 1
fi

mkdir -p "$OUT_DIR/funasr-mlt-nano" "$OUT_DIR/campp"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENC_ONNX="$IN_DIR/encoder_adaptor.onnx"
if [ -f "$ENC_ONNX" ]; then
  # Kirin 9030 OMG forbids INT64 inputs on Less/Equal comparison ops; patch to INT32 (0.0 diff verified)
  ENC_NPU_ONNX="$IN_DIR/encoder_adaptor_npu.onnx"
  PYTHON_BIN="${PYTHON_BIN:-$HOME/funasr-export/.venv/bin/python}"
  if [ ! -x "$PYTHON_BIN" ]; then PYTHON_BIN="$(command -v python3)"; fi
  if [ -f "$SCRIPT_DIR/patch_encoder_onnx_kirin9030.py" ]; then
    echo "[0/2] Patching INT64 Less/Equal ops -> INT32 for Kirin 9030 OMG..."
    "$PYTHON_BIN" "$SCRIPT_DIR/patch_encoder_onnx_kirin9030.py" "$ENC_ONNX" "$ENC_NPU_ONNX"
    ENC_ONNX="$ENC_NPU_ONNX"
  fi
  echo "[1/2] Compiling Fun-ASR-MLT-Nano encoder_adaptor -> $SOC_VERSION .omc (4 buckets: 3s/6s/10s/15s)..."
  # Bucket LFR frames (10ms * lfr_n=6 = 60ms/frame): 3s=50, 6s=100, 10s=167, 15s=250
  if atc \
    --model="$ENC_ONNX" \
    --framework=5 \
    --soc_version="$SOC_VERSION" \
    --target=omc \
    --input_format=ND \
    --input_shape="speech:1,-1,560;speech_lengths:1" \
    --dynamic_dims="50;100;167;250" \
    --precision_mode=allow_fp32_to_fp16 \
    --output="$OUT_DIR/funasr-mlt-nano/encoder_adaptor"; then
    echo "[OK] Single multi-bucket dynamic_dims OMC ready: $OUT_DIR/funasr-mlt-nano/encoder_adaptor.omc"
  else
    echo "[WARN] dynamic_dims compilation unsupported for some ops; falling back to 4 static bucket .omc files..."
    for pair in "3s:50" "6s:100" "10s:167" "15s:250"; do
      tag="${pair%%:*}"
      frames="${pair##*:}"
      echo "  -> Compiling static bucket $tag (T=$frames)..."
      atc \
        --model="$ENC_ONNX" \
        --framework=5 \
        --soc_version="$SOC_VERSION" \
        --target=omc \
        --input_format=ND \
        --input_shape="speech:1,${frames},560;speech_lengths:1" \
        --precision_mode=allow_fp32_to_fp16 \
        --output="$OUT_DIR/funasr-mlt-nano/encoder_adaptor_${tag}"
    done
    echo "[OK] 4 static bucket OMC files ready under $OUT_DIR/funasr-mlt-nano/"
  fi
else
  echo "[SKIP] $ENC_ONNX not found."
fi

if [ -f "$CAMPP_ONNX" ]; then
  echo "[2/2] Compiling 3D-Speaker CAM++ -> $SOC_VERSION fixed 3.0s .omc (x:1,298,80)..."
  atc \
    --model="$CAMPP_ONNX" \
    --framework=5 \
    --soc_version="$SOC_VERSION" \
    --target=omc \
    --input_format=ND \
    --input_shape="x:1,298,80" \
    --precision_mode=allow_fp32_to_fp16 \
    --output="$OUT_DIR/campp/campplus_3s"
  echo "[OK] CAM++ OMC ready: $OUT_DIR/campp/campplus_3s.omc"
else
  echo "[SKIP] CAM++ ONNX not found at $CAMPP_ONNX (set CAMPP_ONNX=... to convert)."
fi

echo "Done! Push $OUT_DIR/* to Mate 80 Pro via harmony-app/push_models_hdc.ps1"
