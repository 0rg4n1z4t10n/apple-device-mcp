"""Command line: `appletv-mcp` runs the MCP server on stdio."""

from __future__ import annotations

import argparse
import asyncio
import json
import logging
import sys


def main(argv: list[str] | None = None) -> int:
    from . import __version__

    p = argparse.ArgumentParser(prog="appletv-mcp", description="MCP server that controls and sees an Apple TV.")
    p.add_argument("--version", action="version", version=f"appletv-mcp {__version__}")
    p.add_argument("-v", "--verbose", action="store_true", help="debug logging on stderr")
    sub = p.add_subparsers(dest="cmd")
    sub.add_parser("serve", help="run the MCP server on stdio (default)")
    sc = sub.add_parser("scan", help="list Apple TVs on the network")
    sc.add_argument("--timeout", type=float, default=5.0)
    sub.add_parser("doctor", help="check what works on this Mac")
    sub.add_parser("selftest", help="check that every bundled module loads")
    args = p.parse_args(argv)

    logging.basicConfig(level=logging.DEBUG if args.verbose else logging.WARNING, stream=sys.stderr,
                        format="%(asctime)s %(levelname)s %(name)s: %(message)s")

    if args.cmd in (None, "serve"):
        from .server import run

        run()
        return 0
    if args.cmd == "scan":
        from .remote import RemoteManager, device_summary

        async def go() -> None:
            m = RemoteManager()
            confs = await m.scan(timeout=args.timeout)
            print(json.dumps([device_summary(c) for c in confs], indent=2))

        asyncio.run(go())
        return 0
    if args.cmd == "selftest":
        from .selftest import run as selftest

        return selftest()
    if args.cmd == "doctor":
        from . import quicktime
        from .devtools import DevTools

        async def go() -> None:
            report: dict = {"version": __version__}
            d = DevTools()
            report["developer"] = await d.status()
            report["quicktime_helper"] = quicktime.helper_path()
            try:
                report["quicktime_devices"] = await quicktime.list_devices(wait=3)
            except Exception as e:  # noqa: BLE001
                report["quicktime_devices"] = str(e)
            print(json.dumps(report, indent=2, default=str))

        asyncio.run(go())
        return 0
    return 1


if __name__ == "__main__":
    sys.exit(main())
