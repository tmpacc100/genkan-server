"""Standard-library stand-in for the three orjson names reolink_aio used (genkan vendoring, 2026-12-18).

orjson 3.13.0, the last release, has four open advisories with no fixed version (PYSEC-2026-4403..4406:
hash-collision key substitution and use-after-free in loads, heap overflows in dumps). The sidecar parses a
few small JSON bodies per request from one camera, so the C speed-up is not needed.
Behaviour kept: dumps returns compact UTF-8 bytes; loads takes str or bytes; undecodable bytes raise
JSONDecodeError (as orjson does), not UnicodeDecodeError.
"""
import json
from json import JSONDecodeError
from typing import Any

__all__ = ["JSONDecodeError", "dumps", "loads"]


def dumps(obj: Any) -> bytes:
    return json.dumps(obj, separators=(",", ":"), ensure_ascii=False).encode("utf-8")


def loads(data: str | bytes | bytearray | memoryview) -> Any:
    if isinstance(data, memoryview):
        data = data.tobytes()
    if isinstance(data, (bytes, bytearray)):
        try:
            data = bytes(data).decode("utf-8")
        except UnicodeDecodeError as err:
            raise JSONDecodeError(f"invalid UTF-8: {err.reason}", "", err.start) from err
    return json.loads(data)
