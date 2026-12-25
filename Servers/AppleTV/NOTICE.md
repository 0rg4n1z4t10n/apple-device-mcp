# Licenses in the Apple TV helper

Every file here is licensed under the Apache License, Version 2.0 (`LICENSE-Apache-2.0.txt` in the
package, `LICENSE` at the top of https://github.com/0rg4n1z4t10n/apple-device-mcp), except
`patches/pyatv-0.18-airplay-play-url.patch`, which is MIT like the pyatv code it changes.

The helper folder holds three programs:

| Program | License as distributed | Source |
|---|---|---|
| `appletv-mcp` (the MCP server) | Apache-2.0 | `Servers/AppleTV/src/appletv_mcp` |
| `atv-capture` (QuickTime-style frame grabber) | Apache-2.0 | `Servers/AppleTV/Helper` |
| `atv-devtools` (developer-services helper) | GPL-3.0-or-later (`GPL-3.0.txt`), because it includes pymobiledevice3 | `Servers/AppleTV/src/atv_devtools` (Apache-2.0) and the GPL libraries listed in `GPL-SOURCES.txt` |

## atv-devtools and the GPL

`atv-devtools` combines this repository's `atv_devtools` source (Apache-2.0) with pymobiledevice3,
pmd-pytcp and pmd-net-addr (GPL-3.0-or-later). The Apache License 2.0 is compatible with GPL
version 3, so the built program is distributed under GPL-3.0-or-later as a whole.
`GPL-SOURCES.txt`, written at build time, gives the exact versions and where their Corresponding
Source is: this repository at the release's tag, and each GPL library's source distribution,
attached to the GitHub release the package came from and also on PyPI. The build script is
`Servers/AppleTV/packaging`.

`appletv-mcp`, and the `apple-device-mcp` server in the main package, are separate programs: they
start `atv-devtools` as its own process and exchange plain JSON messages over stdin and stdout,
and never import pymobiledevice3. `appletv-mcp` and `atv-devtools` are frozen with PyInstaller
into one folder; each has its own executable and its own archive of Python modules, and the
`appletv-mcp` build excludes pymobiledevice3 and `atv_devtools`. The folder's shared files are
the Python runtime and libraries; pymobiledevice3's data files sit there too, read only by
`atv-devtools`.

## Third-party components

pyatv (MIT), the MCP Python SDK (MIT), Pillow (MIT-CMU), developer-disk-image (MIT), qh3 (BSD),
pymobiledevice3, pmd-pytcp and pmd-net-addr (GPL-3.0-or-later), and their dependencies, each under
its own license; their license files are inside `_internal/*.dist-info`, and pyatv's is also
`pyatv-MIT.txt`.

## pyatv play_url patch

`patches/pyatv-0.18-airplay-play-url.patch` is adapted from pyatv pull request 2846 (AirPlay 2
remote-control queue for playing URLs on tvOS 26.2 and later; commits by jlacivita). pyatv is MIT
licensed, and the patched pyatv keeps its MIT license. The build applies it to pyatv 0.18.0 with
`scripts/patch_pyatv.py`.
