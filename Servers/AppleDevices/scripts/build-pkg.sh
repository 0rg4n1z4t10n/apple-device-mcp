#!/bin/bash
# Builds the apple-device-mcp server (universal binary) and its installer package.
#   scripts/build-pkg.sh VERSION OUTPUT_DIR [APPLETV_HELPER_TARBALL]
# Produces OUTPUT_DIR/apple-device-mcp-VERSION.pkg, which installs
#   /usr/local/bin/apple-device-mcp
#   /usr/local/lib/apple-device-mcp/appletv/   the Apple TV helper (self-contained, from the
#                                              Apple TV build's appletv-mcp-*-macos-arm64.tar.gz)
# and OUTPUT_DIR/apple-device-mcp-VERSION-macos-universal.zip (the bare server binary). Unsigned.
set -euo pipefail

VERSION="${1:?usage: build-pkg.sh VERSION OUTPUT_DIR [APPLETV_HELPER_TARBALL]}"
OUT="${2:?usage: build-pkg.sh VERSION OUTPUT_DIR [APPLETV_HELPER_TARBALL]}"
HELPER_TGZ="${3:-}"
HERE="$(cd "$(dirname "$0")/.." && pwd)"
mkdir -p "$OUT"
OUT="$(cd "$OUT" && pwd)"

cd "$HERE"
VERSION_FILE="Sources/IPhoneKit/Version.swift"
cp "$VERSION_FILE" "$VERSION_FILE.bak"
trap 'mv -f "$HERE/$VERSION_FILE.bak" "$HERE/$VERSION_FILE"' EXIT
perl -pi -e "s/\"0\\.0\\.0-dev\"/\"$VERSION\"/" "$VERSION_FILE"
grep -q "\"$VERSION\"" "$VERSION_FILE"

swift build -c release --arch arm64 --arch x86_64
BIN_DIR="$(swift build -c release --arch arm64 --arch x86_64 --show-bin-path)"
BIN="$BIN_DIR/apple-device-mcp"
lipo -info "$BIN"
"$BIN" --version | grep -qx "$VERSION"

STAGE="$(mktemp -d)"
ROOT="$STAGE/root"
mkdir -p "$ROOT/usr/local/bin" "$ROOT/usr/local/lib/apple-device-mcp"
cp "$BIN" "$ROOT/usr/local/bin/apple-device-mcp"
chmod 755 "$ROOT/usr/local/bin/apple-device-mcp"
# Ad-hoc signature so Apple silicon runs it; replace with your own Developer ID if you sign.
codesign --force --sign - "$ROOT/usr/local/bin/apple-device-mcp"

if [ -n "$HELPER_TGZ" ]; then
  tar -xzf "$HELPER_TGZ" -C "$STAGE"
  test -x "$STAGE/appletv-mcp/appletv-mcp"
  mv "$STAGE/appletv-mcp" "$ROOT/usr/local/lib/apple-device-mcp/appletv"
  "$ROOT/usr/local/lib/apple-device-mcp/appletv/appletv-mcp" --version
else
  echo "warning: no Apple TV helper given; the package will have no appletv_* tools" >&2
fi

pkgbuild --root "$ROOT" \
  --identifier "io.github.0rg4n1z4t10n.apple-device-mcp" \
  --version "$VERSION" \
  --install-location / \
  "$OUT/apple-device-mcp-$VERSION.pkg"

(cd "$ROOT/usr/local/bin" && ditto -c -k --keepParent apple-device-mcp "$OUT/apple-device-mcp-$VERSION-macos-universal.zip")
rm -rf "$STAGE"
ls -l "$OUT"
