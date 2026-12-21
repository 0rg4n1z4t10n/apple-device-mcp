# Signing the Apple TV package yourself

Releases are built unsigned. With a paid Apple Developer account you can sign and notarize
them on your Mac so macOS opens them without warnings.

You need two certificates in your login keychain (Xcode > Settings > Accounts > Manage Certificates):
**Developer ID Application** and **Developer ID Installer**.

```sh
V=0.0.1                               # the release you downloaded
TEAM="Your Name (TEAMID1234)"         # as shown by: security find-identity -v
tar -xzf appletv-mcp-$V-macos-arm64.tar.gz   # gives ./appletv-mcp

# 1. Sign every Mach-O file inside (libraries first, the three programs last), hardened runtime on.
SIGN=(codesign --force --timestamp --options runtime --sign "Developer ID Application: $TEAM")
find appletv-mcp/_internal -type f -print0 | while IFS= read -r -d '' f; do
  file -b "$f" | grep -q Mach-O && "${SIGN[@]}" "$f"
done
for exe in atv-capture atv-devtools appletv-mcp; do "${SIGN[@]}" "appletv-mcp/$exe"; done

# 2. Rebuild the package, signed.
mkdir -p root/usr/local/lib root/usr/local/bin
cp -R appletv-mcp root/usr/local/lib/appletv-mcp
ln -s ../lib/appletv-mcp/appletv-mcp root/usr/local/bin/appletv-mcp
pkgbuild --root root --identifier io.github.0rg4n1z4t10n.appletv-mcp --version $V \
  --install-location / --sign "Developer ID Installer: $TEAM" appletv-mcp-$V-signed.pkg

# 3. Notarize and staple (store an app-specific password once with notarytool store-credentials).
xcrun notarytool submit appletv-mcp-$V-signed.pkg --keychain-profile notary --wait
xcrun stapler staple appletv-mcp-$V-signed.pkg
```

PyInstaller programs run with the hardened runtime without extra entitlements. If a signed build
fails to start, add `--entitlements` with `com.apple.security.cs.disable-library-validation` to the
codesign calls for `appletv-mcp` and `atv-devtools`.

To sign in CI instead, add the certificates and an App Store Connect API key as repository
secrets and add the same steps to `.github/workflows/release.yml` after "Build package".
