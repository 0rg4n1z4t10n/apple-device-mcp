#!/bin/bash
# Builds a universal (Apple silicon + Intel) iphone-mcp binary and an installer package.
#   scripts/build-pkg.sh VERSION OUTPUT_DIR
# Produces OUTPUT_DIR/iphone-mcp-VERSION.pkg (installs /usr/local/bin/iphone-mcp) and
# OUTPUT_DIR/iphone-mcp-VERSION-macos-universal.zip (the bare binary). Unsigned.
set -euo pipefail

VERSION="${1:?usage: build-pkg.sh VERSION OUTPUT_DIR}"
OUT="${2:?usage: build-pkg.sh VERSION OUTPUT_DIR}"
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
BIN="$BIN_DIR/iphone-mcp"
lipo -info "$BIN"
"$BIN" --version | grep -qx "$VERSION"

STAGE="$(mktemp -d)"
mkdir -p "$STAGE/root/usr/local/bin"
cp "$BIN" "$STAGE/root/usr/local/bin/iphone-mcp"
chmod 755 "$STAGE/root/usr/local/bin/iphone-mcp"
# Ad-hoc signature so Apple silicon runs it; replace with your own Developer ID if you sign.
codesign --force --sign - "$STAGE/root/usr/local/bin/iphone-mcp"

pkgbuild --root "$STAGE/root" \
  --identifier "io.github.0rg4n1z4t10n.apple-device-mcp.iphone-mcp" \
  --version "$VERSION" \
  --install-location / \
  "$OUT/iphone-mcp-$VERSION.pkg"

(cd "$STAGE/root/usr/local/bin" && ditto -c -k --keepParent iphone-mcp "$OUT/iphone-mcp-$VERSION-macos-universal.zip")
rm -rf "$STAGE"
ls -l "$OUT"
