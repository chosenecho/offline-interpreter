#!/usr/bin/env bash
set -euo pipefail

DEST="${1:-$HOME/funasr-export/Fun-ASR-MLT-Nano-2512}"
BASE="https://www.modelscope.cn/models/FunAudioLLM/Fun-ASR-MLT-Nano-2512/resolve/master"

mkdir -p "$DEST/Qwen3-0.6B" "$DEST/example"

SMALL_FILES=(
  "config.yaml"
  "configuration.json"
  "README.md"
  "Qwen3-0.6B/config.json"
  "Qwen3-0.6B/generation_config.json"
  "Qwen3-0.6B/merges.txt"
  "Qwen3-0.6B/tokenizer.json"
  "Qwen3-0.6B/tokenizer_config.json"
  "Qwen3-0.6B/vocab.json"
  "example/en.mp3"
  "example/ja.mp3"
  "example/ko.mp3"
  "example/yue.mp3"
  "example/zh.mp3"
)

for f in "${SMALL_FILES[@]}"; do
  echo "[DL] $f"
  curl -fsSL -L -C - --retry 3 -o "$DEST/$f" "$BASE/$f"
done

echo "=== config.yaml ==="
cat "$DEST/config.yaml"
echo ""
echo "=== Qwen3-0.6B/config.json ==="
cat "$DEST/Qwen3-0.6B/config.json"
echo ""

if [ "${SKIP_WEIGHTS:-0}" != "1" ]; then
  echo "[DL] model.pt (~1.88 GB)..."
  curl -fL -C - --retry 3 --progress-bar -o "$DEST/model.pt" "$BASE/model.pt"
  ls -lh "$DEST/model.pt"
fi
echo "[DONE] Downloaded to $DEST"
