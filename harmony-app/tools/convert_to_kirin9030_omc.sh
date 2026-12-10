#!/usr/bin/env bash
# Offline conversion script: ONNX -> Huawei CANN Kirin 9030 NPU (.omc) for Mate 80 Pro.
# Requires Huawei Ascend CANN 9.2.0 Mobile Station toolkit in Linux/WSL2:
#   Ascend-cann-toolkit-9.2.0-linux-x86_64-mobile-station.run
#   source /usr/local/Ascend/ascend-toolkit/set_env.sh
#
# Output layout expected by harmony-app sandbox (files/models/):
#   - qwen3-asr-0.6b/qwen3_asr_encoder_2s.omc  (static 2.0s: mel[1,128,200] + attn_mask[1,1,1,26])
#   - campp/campplus_3s.omc                    (fixed 3.0s window: x[1,298,80])
set -euo pipefail

IN_DIR="${1:-$HOME/qwen3-asr-export/out}"
OUT_DIR="${2:-$HOME/qwen3-asr-export/omc_kirin9030}"
SOC_VERSION="${SOC_VERSION:-Kirin9030}"
CAMPP_ONNX="${CAMPP_ONNX:-$IN_DIR/3dspeaker_speech_campplus_sv_zh_en_16k-common_advanced.onnx}"

if ! command -v atc >/dev/null 2>&1; then
  for env_sh in "$HOME"/Ascend/cann*/set_env.sh "$HOME"/Ascend/ascend-toolkit/set_env.sh /usr/local/Ascend/cann*/set_env.sh /usr/local/Ascend/ascend-toolkit/set_env.sh; do
    if [ -f "$env_sh" ]; then
      set +u
      # shellcheck disable=SC1090
      source "$env_sh" || true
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

mkdir -p "$OUT_DIR/qwen3-asr-0.6b" "$OUT_DIR/campp"

ENC_ONNX="$IN_DIR/qwen3_asr_encoder_2s_npu.onnx"
if [ -f "$ENC_ONNX" ]; then
  echo "[1/2] Compiling Qwen3-ASR 2.0s static AudioEncoder -> $SOC_VERSION .omc..."
  atc \
    --model="$ENC_ONNX" \
    --framework=5 \
    --soc_version="$SOC_VERSION" \
    --target=omc \
    --input_format=ND \
    --input_shape="mel:1,128,200;attn_mask:1,1,1,26" \
    --precision_mode=allow_fp32_to_fp16 \
    --output="$OUT_DIR/qwen3-asr-0.6b/qwen3_asr_encoder_2s"
  echo "[OK] Qwen3-ASR 2s OMC ready: $OUT_DIR/qwen3-asr-0.6b/qwen3_asr_encoder_2s.omc"
else
  echo "[SKIP] $ENC_ONNX not found (export with export_qwen3_asr.py --export-npu-2s)."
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
