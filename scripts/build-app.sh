#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."

# The bundle is deleted and rebuilt, and a running app executes its own copy:
# stop every instance first so a build never pulls the binary out from under a
# session that is still using it.
scripts/stop-app.sh
sleep 1

scripts/setup.sh
rm -f .build/out/Products/Release/agent-browser
swift build -c release ${SWIFT_BUILD_FLAGS:-}

PRODUCTS=".build/out/Products/Release"
APP="dist/Agent Browser.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/engine"
cp "$PRODUCTS/agent-browser" "$APP/Contents/MacOS/agent-browser"
cp Resources/Info.plist "$APP/Contents/Info.plist"
HELPERS=(formal-web-content formal-web-net formal-web-graphics)
HELPER_DIR=".build/formal-web/bin"
for helper in "${HELPERS[@]}"; do
  if [[ ! -x "$HELPER_DIR/$helper" ]]; then
    echo "missing required engine helper: $helper" >&2
    exit 1
  fi
  cp "$HELPER_DIR/$helper" "$APP/Contents/Resources/engine/$helper"
done
for bundle in "$PRODUCTS"/*.bundle; do
  [[ -e "$bundle" ]] || continue
  cp -R "$bundle" "$APP/Contents/Resources/"
  cp -R "$bundle" "$APP/Contents/MacOS/"
done

codesign --force --deep --sign - "$APP"
FORMAL_WEB_REVISION="$(tr -d '[:space:]' < formal-web.pin)"
FORMAL_WEB_REMOTE="${FORMAL_WEB_REMOTE:-https://github.com/gterzian/formal-web}"
ENGINE_BINARY_SHA256="$(shasum -a 256 "$APP/Contents/MacOS/agent-browser" | awk '{print $1}')"
BINDING_LIBRARY_SHA256="$(shasum -a 256 Engine/target/release/libagent_browser_engine.a | awk '{print $1}')"
{
  printf '{\n'
  printf '  "formalWebRevision": "%s",\n' "$FORMAL_WEB_REVISION"
  printf '  "formalWebRemote": "%s",\n' "$FORMAL_WEB_REMOTE"
  printf '  "engineBinarySHA256": "%s",\n' "$ENGINE_BINARY_SHA256"
  printf '  "bindingLibrarySHA256": "%s",\n' "$BINDING_LIBRARY_SHA256"
  printf '  "helpers": {\n'
  for index in "${!HELPERS[@]}"; do
    helper="${HELPERS[$index]}"
    helper_hash="$(shasum -a 256 "$APP/Contents/Resources/engine/$helper" | awk '{print $1}')"
    separator=","
    if [[ "$index" -eq "$(( ${#HELPERS[@]} - 1 ))" ]]; then
      separator=""
    fi
    printf '    "%s": "%s"%s\n' "$helper" "$helper_hash" "$separator"
  done
  printf '  }\n'
  printf '}\n'
} > "dist/agent-browser-build.json"

echo "$APP"
