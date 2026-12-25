#!/bin/bash
# Builds the apple-device-mcp server (universal binary) and its installer package.
#   scripts/build-pkg.sh VERSION OUTPUT_DIR [APPLETV_HELPER_TARBALL]
# Produces OUTPUT_DIR/apple-device-mcp-VERSION.pkg, which installs
#   /usr/local/bin/apple-device-mcp
#   /usr/local/bin/apple-device-tunnel  the device tunnel (Tunnel/), when TUNNEL_BIN names its universal binary
#   /usr/local/lib/apple-device-mcp/AppleDeviceCamera.app  Continuity Camera (iPhone camera and mic)
#   /usr/local/lib/apple-device-mcp/appletv/   the Apple TV helper (self-contained, from the
#                                              Apple TV build's appletv-mcp-*-macos-arm64.tar.gz)
#   /usr/local/share/doc/apple-device-mcp/     LICENSE, NOTICE.md and, with TUNNEL_NOTICES, the
#                                              tunnel's third-party licenses
# and OUTPUT_DIR/apple-device-mcp-VERSION-macos-universal.zip (the server binary, LICENSE and
# NOTICE.md). Unsigned.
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

# The Continuity Camera app: its own bundle, so macOS keeps the camera and microphone permission
# for it and its Info.plist can opt in to Continuity Camera devices.
APP="$ROOT/usr/local/lib/apple-device-mcp/AppleDeviceCamera.app"
mkdir -p "$APP/Contents/MacOS"
for arch in arm64 x86_64; do
  swiftc -O -target "$arch-apple-macos14.0" -o "$STAGE/AppleDeviceCamera-$arch" CameraHelper/main.swift
done
lipo -create -output "$APP/Contents/MacOS/AppleDeviceCamera" "$STAGE/AppleDeviceCamera-arm64" "$STAGE/AppleDeviceCamera-x86_64"
sed "s/0\.0\.0-dev/$VERSION/g" CameraHelper/Info.plist > "$APP/Contents/Info.plist"
plutil -lint "$APP/Contents/Info.plist"
codesign --force --sign - "$APP"
"$APP/Contents/MacOS/AppleDeviceCamera" --version | grep -q "$VERSION"

if [ -n "${TUNNEL_BIN:-}" ]; then
  cp "$TUNNEL_BIN" "$ROOT/usr/local/bin/apple-device-tunnel"
  chmod 755 "$ROOT/usr/local/bin/apple-device-tunnel"
  codesign --force --sign - "$ROOT/usr/local/bin/apple-device-tunnel"
  "$ROOT/usr/local/bin/apple-device-tunnel" --version | grep -qx "$VERSION"
else
  echo "warning: no TUNNEL_BIN given; the package will have no apple-device-tunnel" >&2
fi

if [ -n "$HELPER_TGZ" ]; then
  tar -xzf "$HELPER_TGZ" -C "$STAGE"
  test -x "$STAGE/appletv-mcp/appletv-mcp"
  mv "$STAGE/appletv-mcp" "$ROOT/usr/local/lib/apple-device-mcp/appletv"
  HELPER_EXE="$ROOT/usr/local/lib/apple-device-mcp/appletv/appletv-mcp"
  if lipo -archs "$HELPER_EXE" | grep -qw "$(uname -m)"; then
    "$HELPER_EXE" --version
  else
    echo "Apple TV helper is built for $(lipo -archs "$HELPER_EXE"), not this $(uname -m) Mac; not running it"
  fi
else
  echo "warning: no Apple TV helper given; the package will have no appletv_* tools" >&2
fi

DOC="$ROOT/usr/local/share/doc/apple-device-mcp"
mkdir -p "$DOC"
cp "$HERE/../../LICENSE" "$HERE/../../NOTICE.md" "$DOC/"
if [ -n "${TUNNEL_NOTICES:-}" ]; then
  cp "$TUNNEL_NOTICES" "$DOC/apple-device-tunnel-THIRD-PARTY.txt"
elif [ -n "${TUNNEL_BIN:-}" ]; then
  echo "TUNNEL_BIN given without TUNNEL_NOTICES: the tunnel's third-party licenses must ship with it" >&2
  exit 1
fi

pkgbuild --root "$ROOT" \
  --identifier "io.github.0rg4n1z4t10n.apple-device-mcp" \
  --version "$VERSION" \
  --install-location / \
  "$OUT/apple-device-mcp-$VERSION.pkg"

ZIPDIR="$STAGE/zip"
mkdir -p "$ZIPDIR"
cp "$ROOT/usr/local/bin/apple-device-mcp" "$DOC/LICENSE" "$DOC/NOTICE.md" "$ZIPDIR/"
(cd "$ZIPDIR" && zip -q -y "$OUT/apple-device-mcp-$VERSION-macos-universal.zip" apple-device-mcp LICENSE NOTICE.md)
rm -rf "$STAGE"
ls -l "$OUT"
