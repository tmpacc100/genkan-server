"""BCP frames must match server/Sources/GenkanDevice/BCP.swift byte for byte."""

import struct

from genkan_bcp.protocol import Decoder, PCMBlock, encode_block, encode_message


def test_pcm_block_layout_matches_swift():
    # Swift: u32 len (BE, includes kind) | u8 2 | u32 seq BE | u16 count BE | s16le samples
    frame = encode_block(PCMBlock(seq=7, pcm=struct.pack("<3h", 1, -2, 300)))
    assert frame == bytes.fromhex("0000000d" "02" "00000007" "0003" "0100" "feff" "2c01")


def test_json_frame_and_round_trip():
    frame = encode_message({"type": "edge", "kind": "press", "on": True, "providerSeq": 1, "id": None})
    assert frame[4] == 1
    assert struct.unpack(">I", frame[:4])[0] == len(frame) - 4
    d = Decoder()
    out = d.feed(frame[:3]) + d.feed(frame[3:] + encode_block(PCMBlock(9, b"\x01\x00" * 4)))
    assert out[0] == {"type": "edge", "kind": "press", "on": True, "providerSeq": 1}
    assert out[1] == PCMBlock(9, b"\x01\x00" * 4)


def test_garbage_length_resets_the_decoder():
    d = Decoder()
    assert d.feed(b"\xff\xff\xff\xff\x01junk") == []
    assert d.feed(encode_message({"type": "hello"})) == [{"type": "hello"}]
