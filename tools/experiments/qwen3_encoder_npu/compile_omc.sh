#!/usr/bin/env bash
# Compile a standalone Qwen3-ASR audio encoder graph; this does not run it.
set -euo pipefail

if [[ $# -ne 2 || "$1" == "-h" || "$1" == "--help" ]]; then
  printf 'Usage: bash %s ENCODER.onnx OUTPUT.omc\n' "$0" >&2
  if [[ ${1:-} == "-h" || ${1:-} == "--help" ]]; then exit 0; fi
  exit 2
fi
model="$1"
out="$2"
[[ "$model" == *.onnx && -s "$model" ]] || { echo "Missing or empty ONNX graph: $model" >&2; exit 2; }
[[ "$out" == *.omc && ! -e "$out" && ! -L "$out" ]] || { echo "Provide a new .omc output path: $out" >&2; exit 2; }
command -v atc >/dev/null || {
  echo "Kirin mobile CANN ATC not found. Source the mobile toolkit's set_env.sh on Linux first." >&2
  exit 127
}
model="$(cd -- "$(dirname -- "$model")" && pwd -P)/$(basename -- "$model")"
mkdir -p -- "$(dirname -- "$out")"
out="$(cd -- "$(dirname -- "$out")" && pwd -P)/$(basename -- "$out")"
stage="$(mktemp -d "$(dirname -- "$out")/qwen_encoder_atc_XXXXXXXX")"
echo "ATC working directory: $stage"
(
  cd -- "$stage"
  atc --model="$model" --framework=5 --soc_version=Kirin9030 --target=omc \
    --input_format=ND --precision_mode=allow_fp32_to_fp16 --output="$stage/encoder"
)
[[ -s "$stage/encoder.omc" ]] || { echo "ATC exited successfully but produced no OMC." >&2; exit 1; }
# Source and destination are on one filesystem. Do not overwrite even in a race.
ln -- "$stage/encoder.omc" "$out"
rm -- "$stage/encoder.omc"
printf 'Compiled %s. Device execution is not verified.\n' "$out"
