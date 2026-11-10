"""Contract with the vendored reolink-aio 0.22.0 + PR #219 (design §4.6, E12): fails on any drift."""

import inspect
import struct

from genkan_bcp.adapter import REQUIRED_BAICHUAN_ATTRS, REQUIRED_HOST_ATTRS, firmware_build, self_check


def make_host():
    from reolink_aio.api import Host

    return Host("192.0.2.1", "genkan", "x" * 31, port=443, use_https=True)


async def test_private_attributes_and_talk_api_are_present():
    host = make_host()
    assert self_check(host) == []
    for name in REQUIRED_HOST_ATTRS:
        assert hasattr(host, name), name
    for name in REQUIRED_BAICHUAN_ATTRS:
        assert hasattr(host.baichuan, name), name
    assert list(inspect.signature(host.stop_talk).parameters) == ["channel", "wait"]
    assert inspect.iscoroutinefunction(host.send_talk_audio)


def test_adpcm_block_holds_length_per_encoder_plus_one_samples():
    from reolink_aio.baichuan.audio import AdpcmEncoder, bcmedia_adpcm_frame

    enc = AdpcmEncoder(1024)
    pcm = struct.pack("<1025h", *([0, 1000, -1000, 500] * 257)[:1025])
    blocks = enc.encode(pcm)
    assert len(blocks) == 1 and len(blocks[0]) == 4 + 512  # header + 1024 nibbles
    frame = bcmedia_adpcm_frame(blocks[0])
    assert frame.startswith(b"01wb") and len(frame) % 8 == 0


def test_firmware_gate_parses_reolink_versions():
    assert firmware_build("v3.0.0.7106_2609241883") == 7106
    assert firmware_build("v3.0.0.4867_2305") == 4867
    assert firmware_build("?") is None
