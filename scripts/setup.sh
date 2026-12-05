#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."

if [[ ! -e formal-web/.git ]]; then
  remote="${FORMAL_WEB_REMOTE:-https://github.com/gterzian/formal-web.git}"
  git clone "$remote" formal-web
  git -C formal-web checkout "$(cat formal-web.pin)"
fi

EXPECTED_FORMAL_WEB="$(cat formal-web.pin)"
ACTUAL_FORMAL_WEB="$(git -C formal-web rev-parse HEAD)"
if [[ "$ACTUAL_FORMAL_WEB" != "$EXPECTED_FORMAL_WEB" ]] \
  && [[ "${AGENT_BROWSER_ALLOW_UNPINNED_FORMAL_WEB:-0}" != "1" ]]; then
  echo "formal-web is at $ACTUAL_FORMAL_WEB; expected $EXPECTED_FORMAL_WEB from formal-web.pin" >&2
  echo "Check out the pinned revision or set AGENT_BROWSER_ALLOW_UNPINNED_FORMAL_WEB=1 for development." >&2
  exit 1
fi
if [[ -n "$(git -C formal-web status --short)" ]]; then
  echo "formal-web has uncommitted changes; builds must use its pinned clean checkout" >&2
  exit 1
fi

(cd formal-web && cargo build --release \
  --bin formal-web-content \
  --bin formal-web-net \
  --bin formal-web-graphics)

(cd Engine && cargo build --release)

(cd formal-web/.agents/skills/browser-debug && npm install)
