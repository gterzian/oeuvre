#!/usr/bin/env bash
# Convert a Hugging Face vision-language snapshot to an MLX 4-bit snapshot the
# app loads. mlx-vlm reads the source weights, quantizes them and writes a new
# directory; the source snapshot is never modified.
set -euo pipefail
cd "$(dirname "$0")/.."

SOURCE="${1:-$HOME/Projects/Models/OpenMobile-2-9B}"
DESTINATION="${2:-$HOME/Projects/Models/OpenMobile-2-9B-4bit}"
VENV=".build/mlx-vlm-venv"
PYTHON="${PYTHON:-python3.12}"

if [[ ! -f "$SOURCE/config.json" ]]; then
  echo "source snapshot has no config.json: $SOURCE" >&2
  exit 1
fi
if ! compgen -G "$SOURCE/*.safetensors" > /dev/null; then
  echo "source snapshot has no safetensors weights: $SOURCE" >&2
  exit 1
fi
if [[ -e "$DESTINATION" ]]; then
  echo "destination already exists, refusing to overwrite: $DESTINATION" >&2
  exit 1
fi

if [[ ! -x "$VENV/bin/python" ]]; then
  "$PYTHON" -m venv "$VENV"
fi
"$VENV/bin/pip" install --quiet --upgrade mlx-vlm

"$VENV/bin/python" -m mlx_vlm.convert \
  --hf-path "$SOURCE" \
  --mlx-path "$DESTINATION" \
  --quantize \
  --q-bits 4 \
  --q-group-size 64

echo "converted $SOURCE -> $DESTINATION"
