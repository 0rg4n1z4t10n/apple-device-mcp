#!/bin/sh
# Builds apple-device-tunnel for release. Usage: scripts/build.sh VERSION OUTDIR
#   OUTDIR/darwin/apple-device-tunnel                   universal macOS binary (for the PKG; lipo needs macOS)
#   OUTDIR/apple-device-tunnel-VERSION-linux-ARCH.tar.gz Linux clients for sandboxes and runners
#   OUTDIR/darwin/apple-device-tunnel-THIRD-PARTY.txt   licenses of the Go libraries built in
set -eu
version="$1"; out="$2"
cd "$(dirname "$0")/.."
mkdir -p "$out/darwin"
notices="$out/darwin/apple-device-tunnel-THIRD-PARTY.txt"
{
  echo "apple-device-tunnel $version is licensed under the Apache License, Version 2.0 (LICENSE)."
  echo "It is built from these Go modules, each under the license reproduced below."
  echo "Source for each is at its module path and version (https://pkg.go.dev/<path>@<version>)."
  for os in darwin linux; do GOOS=$os go list -deps -f '{{with .Module}}{{.Path}} {{.Version}} {{.Dir}}{{end}}' ./cmd/apple-device-tunnel; done |
    sort -u | grep -v '^github.com/0rg4n1z4t10n/' | while read -r path ver dir; do
      [ -n "$dir" ] || continue
      echo
      echo "================================================================"
      echo "$path $ver"
      echo "================================================================"
      found=0
      for f in "$dir"/LICENSE* "$dir"/LICENCE* "$dir"/COPYING* "$dir"/NOTICE* "$dir"/PATENTS; do
        [ -f "$f" ] || continue
        echo "--- $(basename "$f")"
        cat "$f"
        found=1
      done
      [ "$found" = 1 ] || { echo "No license file found in $path $ver" >&2; exit 1; }
    done
} > "$notices"
grep -c '^================' "$notices" >/dev/null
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
  cp ../LICENSE "$tmp/LICENSE"
  cp "$notices" "$tmp/apple-device-tunnel-THIRD-PARTY.txt"
  tar -C "$tmp" -czf "$out/apple-device-tunnel-$version-linux-$arch.tar.gz" apple-device-tunnel LICENSE apple-device-tunnel-THIRD-PARTY.txt
  rm -r "$tmp"
done
