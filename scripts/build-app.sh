#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."

scripts/setup.sh
rm -f .build/out/Products/Release/agent-browser
swift build -c release

PRODUCTS=".build/out/Products/Release"
APP="dist/Agent Browser.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/engine"
cp "$PRODUCTS/agent-browser" "$APP/Contents/MacOS/agent-browser"
cp Resources/Info.plist "$APP/Contents/Info.plist"
HELPERS=(formal-web-content formal-web-net formal-web-graphics)
for helper in "${HELPERS[@]}"; do
  if [[ ! -x "formal-web/target/release/$helper" ]]; then
    echo "missing required engine helper: $helper" >&2
    exit 1
  fi
  cp "formal-web/target/release/$helper" "$APP/Contents/Resources/engine/$helper"
done
for bundle in "$PRODUCTS"/*.bundle; do
  [[ -e "$bundle" ]] || continue
  cp -R "$bundle" "$APP/Contents/Resources/"
  cp -R "$bundle" "$APP/Contents/MacOS/"
done

codesign --force --deep --sign - "$APP"
FORMAL_WEB_REVISION="$(git -C formal-web rev-parse HEAD)"
FORMAL_WEB_STATUS="$(git -C formal-web status --porcelain)"
ENGINE_BINARY_SHA256="$(shasum -a 256 "$APP/Contents/MacOS/agent-browser" | awk '{print $1}')"
BINDING_LIBRARY_SHA256="$(shasum -a 256 Engine/target/release/libagent_browser_engine.a | awk '{print $1}')"
{
  printf '{\n'
  printf '  "formalWebRevision": "%s",\n' "$FORMAL_WEB_REVISION"
  printf '  "formalWebClean": %s,\n' "$([[ -z "$FORMAL_WEB_STATUS" ]] && echo true || echo false)"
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
