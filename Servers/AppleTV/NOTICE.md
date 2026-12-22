# Licenses in the Apple TV package

The package holds three programs:

| Program | License | Source |
|---|---|---|
| `appletv-mcp` (the MCP server) | MIT, see `appletv-mcp-MIT.txt` | `Servers/AppleTV/src/appletv_mcp` in https://github.com/0rg4n1z4t10n/apple-device-mcp |
| `atv-devtools` (screenshot and recording helper) | GPL-3.0-or-later, because it includes pymobiledevice3 | `Servers/AppleTV/src/atv_devtools` in the same repository; pymobiledevice3 from https://github.com/doronz88/pymobiledevice3 |
| `atv-capture` (QuickTime-style frame grabber) | MIT | `Servers/AppleTV/Helper` in the same repository |

`appletv-mcp` and `atv-devtools` are separate programs: the server starts the helper
as its own process and talks to it over stdin/stdout. Both are frozen with PyInstaller and
share one bundled Python runtime folder.

Third-party components include pyatv (MIT), the MCP Python SDK (MIT), Pillow (MIT-CMU),
pymobiledevice3 (GPL-3.0-or-later) and their dependencies, each under its own license; their
license files are inside `_internal/*.dist-info`.

## pyatv play_url patch

`patches/pyatv-0.18-airplay-play-url.patch` is adapted from pyatv pull request 2846 (AirPlay 2
remote-control queue for playing URLs on tvOS 26.2 and later; commits by jlacivita). pyatv is MIT
licensed. The build applies it to pyatv 0.18.0 with `scripts/patch_pyatv.py`.
