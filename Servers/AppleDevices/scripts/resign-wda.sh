#!/bin/bash
# Signs the unsigned WebDriverAgent runner from a release with your Apple development identity.
#
#   resign-wda.sh WebDriverAgentRunner-unsigned.zip "Apple Development: Name (TEAMID)" profile.mobileprovision [BUNDLE_ID]
#
# The profile must include your iPhone (a wildcard development profile works). Pass BUNDLE_ID
# when the profile is for one explicit app id. Writes ./WebDriverAgentRunner-Runner.app; install it with
#   xcrun devicectl device install app --device "Your iPhone" WebDriverAgentRunner-Runner.app
set -euo pipefail

ZIP="${1:?usage: resign-wda.sh ZIP IDENTITY PROFILE [BUNDLE_ID]}"
IDENTITY="${2:?usage: resign-wda.sh ZIP IDENTITY PROFILE [BUNDLE_ID]}"
PROFILE="${3:?usage: resign-wda.sh ZIP IDENTITY PROFILE [BUNDLE_ID]}"
BUNDLE_ID="${4:-}"
OUT="$PWD/WebDriverAgentRunner-Runner.app"
PB=/usr/libexec/PlistBuddy

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
ditto -x -k "$ZIP" "$WORK"
APP="$(find "$WORK" -maxdepth 3 -name 'WebDriverAgentRunner*-Runner.app' -type d | head -1)"
[ -d "$APP" ] || { echo "No WebDriverAgentRunner-Runner.app in $ZIP" >&2; exit 1; }
OUT="$PWD/$(basename "$APP")"

cp "$PROFILE" "$APP/embedded.mobileprovision"
if [ -n "$BUNDLE_ID" ]; then
  $PB -c "Set :CFBundleIdentifier $BUNDLE_ID" "$APP/Info.plist"
fi
APP_BUNDLE_ID="$($PB -c 'Print :CFBundleIdentifier' "$APP/Info.plist")"

# Entitlements come from the profile, with a wildcard app id made concrete.
security cms -D -i "$PROFILE" > "$WORK/profile.plist"
$PB -x -c 'Print :Entitlements' "$WORK/profile.plist" > "$WORK/entitlements.plist"
PREFIX="$($PB -c 'Print :ApplicationIdentifierPrefix:0' "$WORK/profile.plist")"
$PB -c "Set :application-identifier $PREFIX.$APP_BUNDLE_ID" "$WORK/entitlements.plist"

# Sign nested code first, deepest first, then the app.
find "$APP" -depth \( -name '*.dylib' -o -name '*.framework' -o -name '*.xctest' -o -name '*.appex' \) -print0 |
  while IFS= read -r -d '' item; do
    codesign --force --sign "$IDENTITY" --timestamp=none --generate-entitlement-der "$item"
  done
codesign --force --sign "$IDENTITY" --timestamp=none --generate-entitlement-der --entitlements "$WORK/entitlements.plist" "$APP"
codesign --verify --deep --strict "$APP"

rm -rf "$OUT"
mv "$APP" "$OUT"
echo "Signed $OUT ($APP_BUNDLE_ID)."
echo "Install: xcrun devicectl device install app --device \"Your iPhone\" \"$OUT\""
