#!/bin/bash
# Builds Appium's WebDriverAgent runner for real devices, unsigned, as a zip.
#   scripts/build-wda.sh WDA_SOURCE_DIR OUTPUT_DIR [iOS|tvOS]
# iOS (iPhone and iPad): WebDriverAgentRunner-unsigned.zip; tvOS: WebDriverAgentRunner-tvOS-unsigned.zip.
set -euo pipefail
SRC="${1:?usage: build-wda.sh WDA_SOURCE_DIR OUTPUT_DIR}"
OUT="${2:?usage: build-wda.sh WDA_SOURCE_DIR OUTPUT_DIR}"
mkdir -p "$OUT"
OUT="$(cd "$OUT" && pwd)"
PLATFORM="${3:-iOS}"
DD="$(mktemp -d)"
if [ "$PLATFORM" = "tvOS" ]; then
  SCHEME=WebDriverAgentRunner_tvOS; ZIP=WebDriverAgentRunner-tvOS-unsigned.zip
else
  SCHEME=WebDriverAgentRunner; ZIP=WebDriverAgentRunner-unsigned.zip
fi

xcodebuild build-for-testing \
  -project "$SRC/WebDriverAgent.xcodeproj" \
  -scheme "$SCHEME" \
  -destination "generic/platform=$PLATFORM" \
  -derivedDataPath "$DD" \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY="" \
  | tail -n 30

APP="$(find "$DD/Build/Products" -maxdepth 2 -name "${SCHEME}-Runner.app" -type d | head -1)"
[ -d "$APP" ] || { echo "Build produced no ${SCHEME}-Runner.app" >&2; exit 1; }
ls "$APP/PlugIns" | grep -q '\.xctest$'
(cd "$(dirname "$APP")" && ditto -c -k --keepParent "$(basename "$APP")" "$OUT/$ZIP")
rm -rf "$DD"
ls -l "$OUT"
