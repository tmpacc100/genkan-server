"""bcp-sidecar: serve BCP on a unix socket for one Reolink doorbell.

    bcp-sidecar --socket var/run/bcp.sock --host 192.168.1.40 --user genkan --password-file var/secrets/door
    bcp-sidecar --socket var/run/bcp.sock --fake        # no hardware: a fake doorbell, for wiring checks
"""

from __future__ import annotations

import argparse
import asyncio
import logging
import os
import signal
import stat
import sys

from . import telemetry
from .adapter import FakeAdapter, ReolinkAdapter, SetupError
from .server import BCPServer


def read_secret(path: str) -> str:
    st = os.stat(path)
    if st.st_mode & (stat.S_IRWXG | stat.S_IRWXO):
        raise SetupError(f"{path} must be readable by its owner only (chmod 600)")
    with open(path, encoding="utf-8") as f:
        return f.read().strip()


async def run(args: argparse.Namespace) -> int:
    if args.fake:
        adapter = FakeAdapter()
    else:
        adapter = ReolinkAdapter(args.host, args.user, read_secret(args.password_file), port=args.port)
    server = BCPServer(adapter, args.socket)
    try:
        await server.start()
    except SetupError as err:
        logging.getLogger("bcp-sidecar").error("setup error: %s", err)
        return 78  # EX_CONFIG: launchd must not restart-loop on a setup error
    stop = asyncio.Event()
    loop = asyncio.get_running_loop()
    for sig in (signal.SIGTERM, signal.SIGINT):
        loop.add_signal_handler(sig, stop.set)
    await stop.wait()
    await server.stop()
    return 0


def main() -> None:
    p = argparse.ArgumentParser(prog="bcp-sidecar")
    p.add_argument("--socket", required=True)
    p.add_argument("--host")
    p.add_argument("--user", default="genkan")
    p.add_argument("--password-file")
    p.add_argument("--port", type=int, default=443)
    p.add_argument("--fake", action="store_true")
    p.add_argument("--verbose", action="store_true")
    p.add_argument("--otlp-endpoint", help="send traces (OTLP/HTTP) to this collector, e.g. http://127.0.0.1:4318")
    p.add_argument("--pyroscope", help="send CPU profiles to this Pyroscope address, e.g. http://127.0.0.1:4040")
    args = p.parse_args()
    if not args.fake and not (args.host and args.password_file):
        p.error("--host and --password-file are required unless --fake")
    logging.basicConfig(level=logging.DEBUG if args.verbose else logging.INFO, format="%(asctime)s %(name)s %(levelname)s %(message)s")
    # reolink_aio logs request bodies at DEBUG; never let credentials reach the log.
    logging.getLogger("reolink_aio").setLevel(logging.INFO)
    telemetry.setup(args.otlp_endpoint, args.pyroscope)
    sys.exit(asyncio.run(run(args)))


if __name__ == "__main__":
    main()
