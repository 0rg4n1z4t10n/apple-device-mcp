#!/usr/bin/env python3
"""Applies patches/pyatv-0.18-airplay-play-url.patch to the pyatv installed in this Python
environment, so play_url works on tvOS 26.2 and later. Run it with the environment's Python after
installing dependencies (CI does, before tests and before PyInstaller). Safe to run twice."""
import importlib.util
import pathlib
import subprocess
import sys

PATCH = pathlib.Path(__file__).resolve().parent.parent / "patches" / "pyatv-0.18-airplay-play-url.patch"

spec = importlib.util.find_spec("pyatv")
if spec is None or not spec.submodule_search_locations:
    sys.exit("pyatv isn't installed in this environment.")
pkg = pathlib.Path(list(spec.submodule_search_locations)[0])
site = pkg.parent
marker = pkg / "protocols" / "raop" / "protocols" / "airplayv2.py"
if "setup_url_stream" in marker.read_text():
    print(f"pyatv at {pkg} already has the play_url fix.")
    sys.exit(0)
from importlib.metadata import version  # noqa: E402

v = version("pyatv")
if v != "0.18.0":
    sys.exit(f"The play_url patch is made for pyatv 0.18.0, and {v} is installed. Update the patch.")
r = subprocess.run(["patch", "-p1", "--forward", "-d", str(site), "-i", str(PATCH)], capture_output=True, text=True)
print(r.stdout + r.stderr)
if r.returncode != 0:
    sys.exit("The pyatv patch didn't apply.")
print(f"Patched pyatv {v} at {pkg}.")
