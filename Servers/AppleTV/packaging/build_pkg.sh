#!/bin/bash
# Build the Apple TV MCP server into an installer package (macOS, Apple Silicon).
# Output: Servers/AppleTV/build/out/appletv-mcp-<version>-arm64.pkg and .tar.gz
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
SERVER="$(cd "$HERE/.." && pwd)"
REPO="$(cd "$SERVER/../.." && pwd)"
VERSION="$(tr -d '[:space:]' < "$REPO/VERSION")"
ARCH="$(uname -m)"
BUILD="$SERVER/build"
OUT="$BUILD/out"
rm -rf "$BUILD"
mkdir -p "$OUT"

echo "__version__ = \"$VERSION\"" > "$SERVER/src/appletv_mcp/_version.py"

echo "== Swift capture helper"
(cd "$SERVER/Helper" && swift build -c release)
HELPER_BIN="$(cd "$SERVER/Helper" && swift build -c release --show-bin-path)/atv-capture"

echo "== PyInstaller"
(cd "$HERE" && pyinstaller --noconfirm --clean --distpath "$BUILD/dist" --workpath "$BUILD/work" appletv-mcp.spec)
APP="$BUILD/dist/appletv-mcp"
cp "$HELPER_BIN" "$APP/atv-capture"

echo "== Licenses"
mkdir -p "$APP/licenses"
cp "$REPO/LICENSE" "$APP/licenses/LICENSE-Apache-2.0.txt"
cp "$SERVER/NOTICE.md" "$APP/licenses/NOTICE.md"
PMD_LICENSE="$(python -c 'import importlib.metadata as m; d=m.distribution("pymobiledevice3"); fs=[f for f in (d.files or []) if "LICENSE" in f.name.upper()]; print(d.locate_file(fs[0]) if fs else "")')"
test -n "$PMD_LICENSE"
cp "$PMD_LICENSE" "$APP/licenses/GPL-3.0.txt"
python - "$VERSION" > "$APP/licenses/GPL-SOURCES.txt" <<'PY'
import importlib.metadata as m, sys
print("Corresponding Source for atv-devtools, distributed under GPL-3.0-or-later:")
print(f"- atv_devtools (Apache-2.0): https://github.com/0rg4n1z4t10n/apple-device-mcp/tree/v{sys.argv[1]}/Servers/AppleTV")
for name in ("pymobiledevice3", "pmd-pytcp", "pmd-net-addr"):
    try:
        d = m.distribution(name)
    except m.PackageNotFoundError:
        continue
    lic = d.metadata.get("License-Expression") or d.metadata.get("License") or "see its metadata"
    print(f"- {name} {d.version} ({lic}): https://pypi.org/project/{name}/{d.version}/#files")
print("The build script is Servers/AppleTV/packaging in the same repository.")
PY
cat "$APP/licenses/GPL-SOURCES.txt"
PYATV_LICENSE="$(python -c 'import importlib.metadata as m; d=m.distribution("pyatv"); fs=[f for f in (d.files or []) if "LICENSE" in f.name.upper()]; print(d.locate_file(fs[0]) if fs else "")')"
[ -n "$PYATV_LICENSE" ] && cp "$PYATV_LICENSE" "$APP/licenses/pyatv-MIT.txt"

echo "== Package"
ROOT="$BUILD/pkgroot"
mkdir -p "$ROOT/usr/local/lib" "$ROOT/usr/local/bin"
cp -R "$APP" "$ROOT/usr/local/lib/appletv-mcp"
ln -s ../lib/appletv-mcp/appletv-mcp "$ROOT/usr/local/bin/appletv-mcp"
pkgbuild --root "$ROOT" \
  --identifier "io.github.0rg4n1z4t10n.appletv-mcp" \
  --version "$VERSION" \
  --install-location / \
  --scripts "$HERE/scripts" \
  "$OUT/appletv-mcp-$VERSION-$ARCH.pkg"
tar -C "$BUILD/dist" -czf "$OUT/appletv-mcp-$VERSION-macos-$ARCH.tar.gz" appletv-mcp
ls -la "$OUT"
