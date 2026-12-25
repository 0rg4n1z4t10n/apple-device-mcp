# PyInstaller spec: one folder holding two programs that share a Python runtime.
#   appletv-mcp   the MCP server (Apache-2.0). Never imports pymobiledevice3.
#   atv-devtools  developer-services helper (GPL-3.0-or-later as built, since it includes
#                 pymobiledevice3), started by appletv-mcp and apple-device-mcp as a separate process.
# Build from Servers/AppleTV/packaging:  pyinstaller --noconfirm --clean appletv-mcp.spec
from PyInstaller.utils.hooks import collect_all, copy_metadata


def gather(pkgs, metadata):
    datas, binaries, hidden = [], [], []
    for pkg in pkgs:
        try:
            d, b, h = collect_all(pkg)
        except Exception as e:
            print(f"skip {pkg}: {e}")
            continue
        datas += d
        binaries += b
        hidden += h
    for pkg in metadata:
        try:
            datas += copy_metadata(pkg, recursive=True)
        except Exception as e:
            print(f"no metadata for {pkg}: {e}")
    return datas, binaries, hidden


EXCLUDES = ["tkinter", "IPython", "jedi", "matplotlib"]

d1, b1, h1 = gather(["appletv_mcp", "pyatv", "mcp", "mcp_types", "zeroconf", "chacha20poly1305_reuseable",
                     "miniaudio", "srptools"], ["pyatv", "mcp", "Pillow"])
a1 = Analysis(["entry.py"], pathex=["../src"], binaries=b1, datas=d1, hiddenimports=h1,
              excludes=EXCLUDES + ["pymobiledevice3", "atv_devtools"])
exe1 = EXE(PYZ(a1.pure), a1.scripts, [], exclude_binaries=True, name="appletv-mcp", console=True)

d2, b2, h2 = gather(["atv_devtools", "pymobiledevice3", "pmd_pytcp", "pmd_net_addr", "developer_disk_image", "qh3"],
                    ["pymobiledevice3"])
a2 = Analysis(["entry_devtools.py"], pathex=["../src"], binaries=b2, datas=d2, hiddenimports=h2,
              excludes=EXCLUDES + ["appletv_mcp", "pyatv", "mcp"])
exe2 = EXE(PYZ(a2.pure), a2.scripts, [], exclude_binaries=True, name="atv-devtools", console=True)

coll = COLLECT(exe1, a1.binaries, a1.datas, exe2, a2.binaries, a2.datas, name="appletv-mcp")
