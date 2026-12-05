#!/usr/bin/env bash
# Fetch the formal-web revision in formal-web.pin from GitHub and install the
# three helper executables the bundle needs, then build the binding crate.
# Nothing here needs a local formal-web checkout: Engine/Cargo.toml depends on
# the same revision through the same URL, and --locked keeps the transitive
# git dependencies at the revisions Engine/Cargo.lock records.
set -euo pipefail
cd "$(dirname "$0")/.."

PIN="$(tr -d '[:space:]' < formal-web.pin)"
if [[ ! "$PIN" =~ ^[0-9a-f]{40}$ ]]; then
  echo "formal-web.pin must hold one full git revision, got '$PIN'" >&2
  exit 1
fi
if ! grep -q "$PIN" Engine/Cargo.toml; then
  echo "Engine/Cargo.toml does not depend on $PIN; move its rev with formal-web.pin" >&2
  exit 1
fi

REMOTE="${FORMAL_WEB_REMOTE:-https://github.com/gterzian/formal-web}"
INSTALL_ROOT=".build/formal-web"
TARGET_DIR=".build/formal-web-target"

(cd Engine && cargo build --release --locked)

HELPERS=(formal-web-content formal-web-net formal-web-graphics)
PACKAGES=(content net graphics)
for index in "${!HELPERS[@]}"; do
  # --force because a new revision usually keeps the crate version, and cargo
  # would otherwise call the old binary already installed.
  cargo install "${PACKAGES[$index]}" \
    --git "$REMOTE" --rev "$PIN" --locked \
    --root "$INSTALL_ROOT" --target-dir "$TARGET_DIR" \
    --force --bin "${HELPERS[$index]}"
done

for helper in "${HELPERS[@]}"; do
  if [[ ! -x "$INSTALL_ROOT/bin/$helper" ]]; then
    echo "missing required engine helper: $helper" >&2
    exit 1
  fi
done
