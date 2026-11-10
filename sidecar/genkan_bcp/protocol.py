"""BCP framing (design §4.2), byte-for-byte the same as server/Sources/GenkanDevice/BCP.swift.

Frame: u32 length (big-endian, counts the kind byte) | u8 kind | payload.
Kind 1 = UTF-8 JSON. Kind 2 = PCM block: u32 seq (BE) | u16 sampleCount (BE) | sampleCount x s16le.
"""

from __future__ import annotations

import json
import struct
from dataclasses import dataclass
from typing import Any

KIND_JSON = 1
KIND_PCM = 2
MAX_FRAME = 8_000_000


@dataclass(frozen=True)
class PCMBlock:
    seq: int
    pcm: bytes  # s16le mono

    @property
    def samples(self) -> int:
        return len(self.pcm) // 2


def encode_message(message: dict[str, Any]) -> bytes:
    payload = json.dumps({k: v for k, v in message.items() if v is not None}, ensure_ascii=False, separators=(",", ":")).encode()
    return struct.pack(">IB", len(payload) + 1, KIND_JSON) + payload


def encode_block(block: PCMBlock) -> bytes:
    payload = struct.pack(">IH", block.seq & 0xFFFFFFFF, block.samples) + block.pcm[: block.samples * 2]
    return struct.pack(">IB", len(payload) + 1, KIND_PCM) + payload


class Decoder:
    """Incremental decoder: feed bytes, get complete frames as dicts (JSON) or PCMBlock."""

    def __init__(self) -> None:
        self._buf = bytearray()

    def feed(self, data: bytes) -> list[dict[str, Any] | PCMBlock]:
        self._buf += data
        out: list[dict[str, Any] | PCMBlock] = []
        while len(self._buf) >= 5:
            (length,) = struct.unpack_from(">I", self._buf, 0)
            if length < 1 or length >= MAX_FRAME:
                self._buf.clear()  # desynchronised: drop everything, the peer reconnects
                break
            if len(self._buf) < 4 + length:
                break
            kind = self._buf[4]
            payload = bytes(self._buf[5 : 4 + length])
            del self._buf[: 4 + length]
            if kind == KIND_JSON:
                try:
                    obj = json.loads(payload)
                except ValueError:
                    continue
                if isinstance(obj, dict) and isinstance(obj.get("type"), str):
                    out.append(obj)
            elif kind == KIND_PCM and len(payload) >= 6:
                seq, count = struct.unpack_from(">IH", payload, 0)
                if len(payload) >= 6 + count * 2:
                    out.append(PCMBlock(seq, payload[6 : 6 + count * 2]))
        return out
