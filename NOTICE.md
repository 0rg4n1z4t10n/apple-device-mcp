# Licenses

Every file in this repository is licensed under the Apache License, Version 2.0 (`LICENSE`),
except these, which carry their own license in their header:

| File | License | Why |
|---|---|---|
| `Servers/AppleTV/patches/pyatv-0.18-airplay-play-url.patch` | MIT | It changes pyatv's own files, adapted from pyatv pull request 2846 |

Third-party libraries that builds download keep their own licenses.

## What each shipped program is under

| Program | Shipped in | License as distributed |
|---|---|---|
| `apple-device-mcp` (the MCP server) | the PKG, `apple-device-mcp-*-macos-universal.zip` | Apache-2.0 |
| `AppleDeviceCamera.app` (Continuity Camera) | the PKG | Apache-2.0 |
| `apple-device-tunnel` | the PKG, `apple-device-tunnel-*-linux-*.tar.gz` | Apache-2.0, plus the notices of its Go libraries in `apple-device-tunnel-THIRD-PARTY.txt` |
| `appletv-mcp` and `atv-capture` (the Apple TV helper) | the PKG, under `lib/apple-device-mcp/appletv` | Apache-2.0, plus pyatv, the MCP Python SDK and their dependencies, each under its own license |
| `atv-devtools` (developer-services helper) | the PKG, under `lib/apple-device-mcp/appletv` | GPL-3.0-or-later, because it includes pymobiledevice3 |
| `WebDriverAgentRunner*.zip` | release assets | WebDriverAgent's BSD-3-Clause license, in `WebDriverAgent-LICENSE.txt` |

The details for the Apple TV helper, including where to get the Corresponding Source of
`atv-devtools`, are in [Servers/AppleTV/NOTICE.md](Servers/AppleTV/NOTICE.md); the package
installs them in `lib/apple-device-mcp/appletv/licenses`.

## The GPL helper

`atv-devtools` is built from this repository's `Servers/AppleTV/src/atv_devtools` (Apache-2.0)
together with pymobiledevice3, pmd-pytcp and pmd-net-addr (GPL-3.0-or-later). The Apache License
2.0 is compatible with GPL version 3, so the combined program is distributed as a whole under
GPL-3.0-or-later while its own source stays Apache-2.0.

The other programs are separate from it. `appletv-mcp` and `apple-device-mcp` start
`atv-devtools` as its own process and exchange plain JSON messages with it over stdin and
stdout; neither imports, links or loads pymobiledevice3. `appletv-mcp` and `atv-devtools` are
frozen with PyInstaller into one folder: each has its own executable and its own archive of
Python modules (the `appletv-mcp` build excludes pymobiledevice3 and `atv_devtools`), and the
folder's shared files are the Python runtime and libraries, not GPL code that `appletv-mcp` uses.
Shipping the programs side by side in one package is an aggregate under section 5 of the GPL.

## Credits

The CoreDevice wire format, the picture-stream start sequence and the tunnel keep-alive were
learned from [ipb](https://github.com/ipbtools/ipb) (MIT); the implementation here is
independent. `Servers/AppleTV/patches/pyatv-0.18-airplay-play-url.patch` is adapted from pyatv
(MIT); see `Servers/AppleTV/NOTICE.md`.
