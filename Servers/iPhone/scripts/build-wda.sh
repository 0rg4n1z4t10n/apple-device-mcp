#!/bin/bash
# Builds Appium's WebDriverAgent runner for real iPhones, unsigned, as a zip.
#   scripts/build-wda.sh WDA_SOURCE_DIR OUTPUT_DIR
set -euo pipefail
SRC="${1:?usage: build-wda.sh WDA_SOURCE_DIR OUTPUT_DIR}"
OUT="${2:?usage: build-wda.sh WDA_SOURCE_DIR OUTPUT_DIR}"
mkdir -p "$OUT"
OUT="$(cd "$OUT" && pwd)"
DD="$(mktemp -d)"

xcodebuild build-for-testing \
  -project "$SRC/WebDriverAgent.xcodeproj" \
  -scheme WebDriverAgentRunner \
  -destination 'generic/platform=iOS' \
  -derivedDataPath "$DD" \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY="" \
  | tail -n 30

APP="$(find "$DD/Build/Products" -maxdepth 2 -name 'WebDriverAgentRunner-Runner.app' -type d | head -1)"
[ -d "$APP" ] || { echo "Build produced no WebDriverAgentRunner-Runner.app" >&2; exit 1; }
test -d "$APP/PlugIns/WebDriverAgentRunner.xctest"
(cd "$(dirname "$APP")" && ditto -c -k --keepParent WebDriverAgentRunner-Runner.app "$OUT/WebDriverAgentRunner-unsigned.zip")
rm -rf "$DD"
ls -l "$OUT"
