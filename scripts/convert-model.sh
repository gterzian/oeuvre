#!/usr/bin/env bash
# Convert a Hugging Face vision-language snapshot to an MLX snapshot the app
# loads. mlx-vlm reads the source weights, optionally quantizes them and writes
# a new directory; the source snapshot is never modified.
#
# The third argument is the bit width: 4 by default, 8 for a wider snapshot,
# or `none` to write the weights unquantized.
set -euo pipefail
cd "$(dirname "$0")/.."

SOURCE="${1:?usage: convert-model.sh <hf-source> <destination> [bits]}"
DESTINATION="${2:?usage: convert-model.sh <hf-source> <destination> [bits]}"
BITS="${3:-4}"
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

# mlx-vlm is installed once, when the environment is created. A later run
# reuses it so a conversion needs no network.
if [[ ! -x "$VENV/bin/python" ]]; then
  "$PYTHON" -m venv "$VENV"
  "$VENV/bin/pip" install --quiet --upgrade mlx-vlm
fi

if [[ "$BITS" == "none" || "$BITS" == "0" ]]; then
  "$VENV/bin/python" -m mlx_vlm.convert \
    --hf-path "$SOURCE" \
    --mlx-path "$DESTINATION"
else
  "$VENV/bin/python" -m mlx_vlm.convert \
    --hf-path "$SOURCE" \
    --mlx-path "$DESTINATION" \
    --quantize \
    --q-bits "$BITS" \
    --q-group-size 64
fi

echo "converted $SOURCE -> $DESTINATION"

