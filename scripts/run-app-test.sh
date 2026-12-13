#!/usr/bin/env bash
# Run the agent browser outside the coding agent's sandbox. The app needs this
# because MLX builds its Metal kernels at run time and the sandbox blocks that.
#
# The data directory below is only where the app opens: it starts training-off,
# and every skill command asks the running app to move to the root it needs over
# `Agent.setDataDirectory`. Point it elsewhere only to start somewhere specific.
set -euo pipefail
cd "$(dirname "$0")/.."

export AGENT_BROWSER_DATA_DIR="${AGENT_BROWSER_DATA_DIR:-$PWD/.data/session}"
# The engine builds its file-navigation policy from these at start, so the test
# launcher allows the repository's whole data directory: a root switch moves the
# app, and the pages of the root it moves to must open without restarting the
# engine. The normal launcher keeps the single root.
export AGENT_BROWSER_ALLOWED_FILE_ROOTS="${AGENT_BROWSER_ALLOWED_FILE_ROOTS:-$PWD/.data}"
export AGENT_BROWSER_MODEL="${AGENT_BROWSER_MODEL:-$HOME/Projects/Models/Qwen3.5-9B-4bit}"
export AGENT_BROWSER_CDP_PORT="${AGENT_BROWSER_CDP_PORT:-9222}"
export MLX_QWEN_FOUR_GDN="${MLX_QWEN_FOUR_GDN:-0}"

mkdir -p "$AGENT_BROWSER_DATA_DIR"
exec "dist/Agent Browser.app/Contents/MacOS/agent-browser" \
  --cdp-port "$AGENT_BROWSER_CDP_PORT" \
  --data-dir "$AGENT_BROWSER_DATA_DIR" \
  --model "$AGENT_BROWSER_MODEL" \
  --unfused-gdn \
  "$@"
