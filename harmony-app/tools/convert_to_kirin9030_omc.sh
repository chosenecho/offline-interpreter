#!/usr/bin/env bash
# Convert only 3D-Speaker CAM++ to a Kirin 9030 NNRt model (not an ASR model).
# Requires Ascend CANN 9.2.0 Mobile Station toolkit in Linux/WSL2.
# Usage: convert_to_kirin9030_omc.sh [CAMPP_ONNX_DIR] [OUTPUT_DIR]
# Or set CAMPP_ONNX to the exact input file. Output is campp/campplus_3s.omc.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
IN_DIR="${1:-$SCRIPT_DIR/../../pc-poc/models/campp}"
OUT_DIR="${2:-$SCRIPT_DIR/../build/omc_kirin9030}"
SOC_VERSION="${SOC_VERSION:-Kirin9030}"
CAMPP_ONNX="${CAMPP_ONNX:-$IN_DIR/3dspeaker_speech_campplus_sv_zh_en_16k-common_advanced.onnx}"

if [[ ! -s "$CAMPP_ONNX" ]]; then
  echo "ERROR: CAM++ ONNX file missing or empty: $CAMPP_ONNX (set CAMPP_ONNX=... to convert)." >&2
  exit 1
fi

if ! command -v atc >/dev/null 2>&1; then
  for env_sh in "$HOME"/Ascend/cann*/set_env.sh "$HOME"/Ascend/ascend-toolkit/set_env.sh /usr/local/Ascend/cann*/set_env.sh /usr/local/Ascend/ascend-toolkit/set_env.sh; do
    if [[ -f "$env_sh" ]]; then
      set +u
      # shellcheck disable=SC1090
      source "$env_sh"
      set -u
      break
    fi
  done
fi

if ! command -v atc >/dev/null 2>&1; then
  echo "ERROR: Huawei CANN 'atc' not found in PATH. Install CANN 9.2.0 Mobile Station." >&2
  exit 1
fi

mkdir -p "$OUT_DIR/campp"
echo "Compiling 3D-Speaker CAM++ -> $SOC_VERSION fixed 3.0s .omc (x:1,298,80)..."
atc \
  --model="$CAMPP_ONNX" \
  --framework=5 \
  --soc_version="$SOC_VERSION" \
  --target=omc \
  --input_format=ND \
  --input_shape="x:1,298,80" \
  --precision_mode=allow_fp32_to_fp16 \
  --output="$OUT_DIR/campp/campplus_3s"
if [[ ! -s "$OUT_DIR/campp/campplus_3s.omc" ]]; then
  echo "ERROR: CANN did not produce campp/campplus_3s.omc." >&2
  exit 1
fi

echo "CAM++ OMC ready: $OUT_DIR/campp/campplus_3s.omc"
echo "For debug side-load, give this output directory to push_models_hdc.ps1 -OmcDir: $OUT_DIR"
