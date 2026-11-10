"""The BCP server against a fake doorbell: the protocol genkand's BCPDevice speaks (design §4.2)."""

import asyncio
import os
import tempfile

import pytest

from genkan_bcp.adapter import FakeAdapter
from genkan_bcp.protocol import Decoder, PCMBlock, encode_block, encode_message
from genkan_bcp.server import BCPServer


class Client:
    def __init__(self, reader, writer):
        self.reader, self.writer, self.decoder, self.inbox, self.next_id = reader, writer, Decoder(), [], 0

    async def recv(self, type_, timeout=2.0):
        async with asyncio.timeout(timeout):
            while True:
                for i, m in enumerate(self.inbox):
                    if isinstance(m, dict) and m["type"] == type_:
                        return self.inbox.pop(i)
                self.inbox += self.decoder.feed(await self.reader.read(65536))

    def send(self, m):
        self.next_id += 1
        self.writer.write(encode_message({**m, "id": self.next_id}))

    def block(self, seq, samples=1025):
        self.writer.write(encode_block(PCMBlock(seq, b"\x00\x01" * samples)))


@pytest.fixture
async def rig():
    path = os.path.join(tempfile.mkdtemp(), "bcp.sock")
    fake = FakeAdapter()
    server = BCPServer(fake, path)
    await server.start()
    reader, writer = await asyncio.open_unix_connection(path)
    client = Client(reader, writer)
    yield server, fake, client
    writer.close()
    await server.stop()


async def test_hello_announces_the_talk_format(rig):
    _, _, c = rig
    hello = await c.recv("hello")
    assert hello["provider"] == "bcp-sidecar" and hello["simulated"] is False
    assert hello["talk"] == {"sampleRate": 16000, "samplesPerBlock": 1025}


async def test_edges_flow_only_after_subscribe(rig):
    _, fake, c = rig
    await c.recv("hello")
    fake.edge("press", True)  # before subscribe: dropped
    c.send({"type": "subscribe"})
    await c.recv("subscribed")
    fake.edge("press", True)
    fake.edge("press", False)
    a, b = await c.recv("edge"), await c.recv("edge")
    assert (a["on"], b["on"]) == (True, False) and b["providerSeq"] == a["providerSeq"] + 1


async def test_talk_blocks_are_handed_over_in_order_and_acked(rig):
    _, fake, c = rig
    await c.recv("hello")
    c.send({"type": "talk.open"})
    opened = await c.recv("talk.opened")
    for seq in range(1, 4):
        c.block(seq)
    acks = [await c.recv("talk.ack") for _ in range(3)]
    assert [a["seq"] for a in acks] == [1, 2, 3] and all(a["session"] == opened["session"] for a in acks)
    assert len(fake.audio) == 3


async def test_reset_drops_queued_audio_and_reopens(rig):
    _, fake, c = rig
    fake.playout = 0.2  # the device is slow to take audio, so blocks queue up here
    await c.recv("hello")
    c.send({"type": "talk.open"})
    first = await c.recv("talk.opened")
    for seq in range(1, 8):
        c.block(seq)
    await asyncio.sleep(0.25)
    c.send({"type": "talk.reset", "session": first["session"], "reopen": True})
    await c.recv("talk.reset.done")
    ready = await c.recv("talk.ready")
    assert ready["session"] == first["session"] + 1
    assert "stop(wait=False)" in fake.calls
    await asyncio.sleep(0.5)
    assert len(fake.audio) < 7  # the rest of the cut sentence never reached the speaker


async def test_late_close_of_an_old_session_keeps_the_new_one(rig):
    server, _, c = rig
    await c.recv("hello")
    c.send({"type": "talk.open"})
    s1 = (await c.recv("talk.opened"))["session"]
    c.send({"type": "talk.reset", "session": s1, "reopen": True})
    s2 = (await c.recv("talk.ready"))["session"]
    c.send({"type": "talk.close", "session": s1, "drain": True})
    closed = await c.recv("talk.closed")
    assert closed["session"] == s1 and server._worker is not None and server._session == s2


async def test_busy_speaker_is_reported(rig):
    _, fake, c = rig
    fake.busy = True
    await c.recv("hello")
    c.send({"type": "talk.open"})
    assert (await c.recv("talk.opened"))["error"] == "busy"


async def test_overrun_is_rejected_not_buffered(rig):
    _, fake, c = rig
    fake.playout = 1.0
    await c.recv("hello")
    c.send({"type": "talk.open"})
    await c.recv("talk.opened")
    for seq in range(1, 60):  # ~3.8 s of audio at once
        c.block(seq)
    err = await c.recv("talk.error")
    assert err["error"] == "overrun"


async def test_disconnect_releases_the_speaker(rig):
    server, fake, c = rig
    await c.recv("hello")
    c.send({"type": "talk.open"})
    await c.recv("talk.opened")
    c.writer.close()
    await asyncio.sleep(0.2)
    assert server._worker is None and fake.calls[-1].startswith("stop(")


async def test_device_failure_is_reported_and_close_still_works(rig):
    _, fake, c = rig

    async def broken(pcm):
        raise TimeoutError("camera stopped acknowledging")

    fake.send_audio = broken
    await c.recv("hello")
    c.send({"type": "talk.open"})
    s = (await c.recv("talk.opened"))["session"]
    c.block(1)
    assert (await c.recv("talk.error"))["error"] == "device"
    c.send({"type": "talk.close", "session": s, "drain": True})
    assert (await c.recv("talk.closed"))["session"] == s


async def test_doorbell_outage_is_reported_and_replayed_to_a_new_genkand(rig):
    server, fake, client = rig
    await client.recv("hello")
    fake.health(False)
    assert (await client.recv("device.health"))["on"] is False
    # A genkand that (re)connects during the outage hears about it right after hello.
    reader, writer = await asyncio.open_unix_connection(server.socket_path)
    late = Client(reader, writer)
    await late.recv("hello")
    assert (await late.recv("device.health"))["on"] is False
    fake.health(True)
    assert (await late.recv("device.health"))["on"] is True
    writer.close()


class _FlakyBaichuan:
    def __init__(self):
        self.fail = True
        self.subscribed = 0

    async def check_subscribe_events(self):
        if self.fail:
            raise TimeoutError("doorbell gone")

    async def subscribe_events(self):
        self.subscribed += 1


class _Host:
    def __init__(self, *args, **kwargs):
        self.baichuan = _FlakyBaichuan()

    async def get_ai_state_all_ch(self):
        pass

    async def get_motion_state_all_ch(self):
        pass

    def visitor_detected(self, ch):
        return False

    def ai_detected(self, ch, kind):
        return False


async def test_watchdog_reports_offline_then_resubscribes_on_recovery(monkeypatch):
    from genkan_bcp import adapter as mod

    monkeypatch.setattr(mod, "OFFLINE_AFTER", 0.0)
    a = mod.ReolinkAdapter("192.0.2.1", "u", "p", host_factory=_Host)
    a._last_push = mod.time.monotonic()
    seen = []
    a.on_health = seen.append
    await a._watch_once()
    await a._watch_once()  # still failing: reported once
    assert seen == [False]
    a.host.baichuan.fail = False
    await a._watch_once()
    assert seen == [False, True]
    assert a.host.baichuan.subscribed == 1
    await a._watch_once()  # healthy and quiet
    assert seen == [False, True]


class _WifiBaichuan(_FlakyBaichuan):
    def __init__(self, host):
        super().__init__()
        self.fail = False
        self.host = host

    async def get_wifi_signal(self, channel=None):
        self.host.reads += 1
        self.host._signal = -58 - self.host.reads


class _WifiHost(_Host):
    def __init__(self, *args, **kwargs):
        self.reads = 0
        self._signal = None
        self.baichuan = _WifiBaichuan(self)

    def wifi_signal(self, channel=None):
        return self._signal


async def test_wifi_signal_is_read_once_a_minute_while_online(monkeypatch):
    from genkan_bcp import adapter as mod

    a = mod.ReolinkAdapter("192.0.2.1", "u", "p", host_factory=_WifiHost)
    a._last_push = mod.time.monotonic()
    seen = []
    a.on_wifi = seen.append
    await a._watch_once()
    await a._watch_once()  # within the minute: no second read
    assert seen == [-59]
    a._wifi_at -= mod.WIFI_EVERY
    await a._watch_once()
    assert seen == [-59, -60]


async def test_wifi_reaches_genkand(rig):
    _server, fake, client = rig
    await client.recv("hello")
    fake.wifi(-61)
    assert (await client.recv("device.wifi"))["signal"] == -61
