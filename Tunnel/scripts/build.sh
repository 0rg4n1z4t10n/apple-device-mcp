#!/bin/sh
# Builds apple-device-tunnel for release. Usage: scripts/build.sh VERSION OUTDIR
#   OUTDIR/darwin/apple-device-tunnel                   universal macOS binary (for the PKG; lipo needs macOS)
#   OUTDIR/apple-device-tunnel-VERSION-linux-ARCH.tar.gz Linux clients for sandboxes and runners
set -eu
version="$1"; out="$2"
cd "$(dirname "$0")/.."
mkdir -p "$out/darwin"
ld="-s -w -X main.version=$version"
build() { CGO_ENABLED=0 GOOS="$1" GOARCH="$2" go build -trimpath -ldflags "$ld" -o "$3" ./cmd/apple-device-tunnel; }
build darwin arm64 "$out/darwin/arm64"
build darwin amd64 "$out/darwin/amd64"
if command -v lipo >/dev/null 2>&1; then
  lipo -create -output "$out/darwin/apple-device-tunnel" "$out/darwin/arm64" "$out/darwin/amd64"
  rm "$out/darwin/arm64" "$out/darwin/amd64"
fi
for arch in amd64 arm64; do
  tmp="$(mktemp -d)"
  build linux "$arch" "$tmp/apple-device-tunnel"
  tar -C "$tmp" -czf "$out/apple-device-tunnel-$version-linux-$arch.tar.gz" apple-device-tunnel
  rm -r "$tmp"
done
