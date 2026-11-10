"""Doorbell adapters behind the BCP server (design §4.6).

`ReolinkAdapter` owns the one reolink_aio `Host` (HTTP + Baichuan) for a D340P/D340W. Talk uses PR #219
(`start_talk` / `send_talk_audio` / `stop_talk`), vendored in `vendor/reolink_aio`. The BCP server only
sees the `DoorbellAdapter` interface, so tests drive it with `FakeAdapter`.
"""

from __future__ import annotations

import asyncio
import logging
import re
import time
from collections.abc import Callable
from dataclasses import dataclass
from typing import Any

log = logging.getLogger("bcp-sidecar")

EdgeCallback = Callable[[str, bool], None]
HealthCallback = Callable[[bool], None]
WifiCallback = Callable[[int], None]
OFFLINE_AFTER = 15.0  # seconds of failing keep-alives before the doorbell counts as unreachable
WIFI_EVERY = 60.0  # seconds between Wi-Fi signal reads (the doorbell's link is the weakest hop)
MIN_FIRMWARE_BUILD = 7106  # earlier firmware does not ring during talk (research E1, A8)


class TalkBusy(Exception):
    """Another client holds the speaker (rspCode 421/422)."""


class TalkUnsupported(Exception):
    """Two-way audio is not available (no PR #219 API, or the device lacks TalkAbility)."""


class SetupError(Exception):
    """A condition the owner must fix (credentials, firmware, certificate); never retried."""


@dataclass
class DeviceInfo:
    model: str
    firm_ver: str
    sample_rate: int | None  # None: talk unavailable (voice-disabled mode, quick replies only)
    samples_per_block: int | None


class DoorbellAdapter:
    """What the BCP server needs from a doorbell."""

    #: Set by the server: called with False when the doorbell stops answering, True when it is back.
    on_health: HealthCallback | None = None
    #: Set by the server: called with the doorbell's Wi-Fi signal (as reported by the device) about once a minute.
    on_wifi: WifiCallback | None = None

    async def start(self, on_edge: EdgeCallback) -> DeviceInfo:
        raise NotImplementedError

    async def open_talk(self) -> None:
        raise NotImplementedError

    async def send_audio(self, pcm: bytes) -> None:
        raise NotImplementedError

    async def stop_talk(self, wait: bool) -> None:
        raise NotImplementedError

    async def play_quick_reply(self, file_id: int) -> None:
        raise NotImplementedError

    async def close(self) -> None:
        raise NotImplementedError


def firmware_build(version: str) -> int | None:
    """`v3.0.0.7106_2609241883` → 7106."""
    m = re.search(r"v?\d+\.\d+\.\d+\.(\d+)", version or "")
    return int(m.group(1)) if m else None


# Private attributes and PR #219 methods the adapter relies on; tests/test_contract.py pins them.
REQUIRED_HOST_ATTRS = ("_token", "_lease_time", "baichuan", "start_talk", "send_talk_audio", "stop_talk", "talk_sample_rate")
REQUIRED_BAICHUAN_ATTRS = ("_talk_ability", "_talk_sessions", "register_callback", "subscribe_events", "check_subscribe_events")


def self_check(host: Any) -> list[str]:
    """Names missing from a Host (and its Baichuan); empty when everything we use is present."""
    missing = [a for a in REQUIRED_HOST_ATTRS if not hasattr(host, a)]
    bc = getattr(host, "baichuan", None)
    if bc is not None:
        missing += [f"baichuan.{a}" for a in REQUIRED_BAICHUAN_ATTRS if not hasattr(bc, a)]
    return missing


class ReolinkAdapter(DoorbellAdapter):
    """One reolink_aio Host for the whole process (research §0 #1, A3)."""

    CHANNEL = 0

    def __init__(self, host: str, username: str, password: str, port: int = 443, host_factory: Callable[..., Any] | None = None) -> None:
        if host_factory is None:
            from reolink_aio.api import Host  # imported lazily so tests run without network deps

            host_factory = Host
        self.host = host_factory(host, username, password, port=port, use_https=True)
        self._on_edge: EdgeCallback | None = None
        self._state = {"press": False, "person": False}
        self._last_push = 0.0
        self._watchdog: asyncio.Task[None] | None = None
        self._talk_ok = False
        self._online = True
        self._failing_since: float | None = None
        self._wifi_at = 0.0

    async def start(self, on_edge: EdgeCallback) -> DeviceInfo:
        self._on_edge = on_edge
        missing = self_check(self.host)
        try:
            await self.host.get_host_data()
        except Exception as err:  # credential errors and 406 are setup errors (A2, A4)
            text = str(err)
            if "credential" in text.lower() or "login" in text.lower() or "406" in text:
                raise SetupError(f"login failed: {type(err).__name__}") from err
            raise
        firm = self.host.sw_version or "?"
        build = firmware_build(firm)
        if build is not None and build < MIN_FIRMWARE_BUILD:
            raise SetupError(f"firmware {firm} is older than v3.0.0.{MIN_FIRMWARE_BUILD}; update it in the Reolink app first")
        await self._open_stream_ports()
        try:
            await self.host.set_quick_reply(self.CHANNEL, enable=False)  # AutoReply off: the butler answers (F1)
        except Exception as err:
            log.warning("could not turn AutoReply off: %s", type(err).__name__)
        self.host.baichuan.register_callback("genkan", self._pushed, cmd_id=33, channel=self.CHANNEL)
        await self.host.baichuan.subscribe_events()
        self._last_push = time.monotonic()
        self._watchdog = asyncio.create_task(self._watch())
        rate = None
        spb = None
        if missing:
            log.error("voice disabled: reolink_aio is missing %s (vendored tree drifted)", ", ".join(missing))
        else:
            rate = self.host.talk_sample_rate(self.CHANNEL)
            ability = self.host.baichuan._talk_ability.get(self.CHANNEL) or {}
            if rate and ability.get("length_per_encoder"):
                spb = int(ability["length_per_encoder"]) + 1  # an ADPCM block holds length_per_encoder + 1 samples
        self._talk_ok = rate is not None and spb is not None
        return DeviceInfo(model=self.host.model or "Reolink doorbell", firm_ver=firm, sample_rate=rate, samples_per_block=spb)

    async def _open_stream_ports(self) -> None:
        """go2rtc pulls HTTP-FLV (port 80, served from RTMP 1935); the Reolink app ships both off. Open them."""
        bc = self.host.baichuan
        try:
            from reolink_aio.baichuan.util import PortType

            await bc.get_ports()
            opened = []
            if not bc.http_enabled:
                await bc.set_port_enabled(PortType.http, True)
                opened.append("http")
            if not bc.rtmp_enabled:
                await bc.set_port_enabled(PortType.rtmp, True)
                opened.append("rtmp")
            if opened:
                log.info("opened %s for the FLV stream", "+".join(opened))
        except Exception as err:
            log.warning("could not check the stream ports: %s", type(err).__name__)

    def _pushed(self) -> None:
        """cmd 33 push: diff the states and stamp edges on receipt (A9, D10)."""
        self._last_push = time.monotonic()
        self._diff()

    def _diff(self) -> None:
        now = {
            "press": bool(self.host.visitor_detected(self.CHANNEL)),
            "person": bool(self.host.ai_detected(self.CHANNEL, "people")),
        }
        for kind, on in now.items():
            if on != self._state[kind]:
                self._state[kind] = on
                if self._on_edge:
                    self._on_edge(kind, on)

    async def _watch(self) -> None:
        """Every second: keep the push subscription alive; after 45 s without a push, poll (D1, D3)."""
        while True:
            await asyncio.sleep(1)
            await self._watch_once()

    async def _watch_once(self) -> None:
        try:
            await self.host.baichuan.check_subscribe_events()
            if time.monotonic() - self._last_push > 45:
                await self.host.get_ai_state_all_ch()
                await self.host.get_motion_state_all_ch()
                self._diff()
        except asyncio.CancelledError:
            raise
        except Exception as err:
            self._failed(err)
        else:
            await self._recovered()
            await self._poll_wifi()

    async def _poll_wifi(self) -> None:
        """Read the Wi-Fi signal once a minute while the doorbell answers; a failed read is not an outage."""
        now = time.monotonic()
        if not self._online or now - self._wifi_at < WIFI_EVERY:
            return
        self._wifi_at = now
        try:
            await self.host.baichuan.get_wifi_signal()
            signal = self.host.wifi_signal()
        except asyncio.CancelledError:
            raise
        except Exception as err:
            log.debug("wifi signal: %s", type(err).__name__)
            return
        if signal is not None and self.on_wifi:
            self.on_wifi(int(signal))

    def _failed(self, err: Exception) -> None:
        now = time.monotonic()
        if self._failing_since is None:
            self._failing_since = now
            log.warning("watchdog: %s", type(err).__name__)
        if self._online and now - self._failing_since >= OFFLINE_AFTER:
            self._online = False
            log.error("doorbell unreachable for %.0f s (%s)", now - self._failing_since, type(err).__name__)
            if self.on_health:
                self.on_health(False)

    async def _recovered(self) -> None:
        self._failing_since = None
        if self._online:
            return
        # The doorbell is back (Wi-Fi drop, reboot): subscribe afresh rather than trusting the old push
        # subscription, and resync the states so a press during the outage is not stuck "on".
        try:
            await self.host.baichuan.subscribe_events()
            self._last_push = time.monotonic()
            await self.host.get_ai_state_all_ch()
            self._diff()
        except Exception as err:
            log.warning("resubscribe failed: %s", type(err).__name__)
            self._failing_since = time.monotonic()
            return
        self._online = True
        log.info("doorbell reachable again; events resubscribed")
        if self.on_health:
            self.on_health(True)

    async def open_talk(self) -> None:
        if not self._talk_ok:
            raise TalkUnsupported("talk unavailable")
        try:
            await self.host.start_talk(self.CHANNEL)
        except Exception as err:
            if "in use" in str(err) or "421" in str(err) or "422" in str(err):
                raise TalkBusy(str(err)) from err
            raise

    async def send_audio(self, pcm: bytes) -> None:
        await self.host.send_talk_audio(self.CHANNEL, pcm)

    async def stop_talk(self, wait: bool) -> None:
        await self.host.stop_talk(self.CHANNEL, wait=wait)

    async def play_quick_reply(self, file_id: int) -> None:
        await self.host.play_quick_reply(self.CHANNEL, file_id)

    async def close(self) -> None:
        if self._watchdog:
            self._watchdog.cancel()
        try:
            async with asyncio.timeout(2):
                if self.host.baichuan._talk_sessions:
                    await self.host.stop_talk(self.CHANNEL, wait=False)  # TalkReset before exit
                await self.host.logout()
        except Exception as err:
            log.warning("close: %s", type(err).__name__)


class FakeAdapter(DoorbellAdapter):
    """In-memory doorbell for tests: records audio, simulates busy/unsupported, and can raise edges."""

    def __init__(self, sample_rate: int = 16000, samples_per_block: int = 1025, busy: bool = False, playout: float = 0.0) -> None:
        self.info = DeviceInfo("Reolink Video Doorbell PoE (fake)", "v3.0.0.7106_2609241883", sample_rate, samples_per_block)
        self.busy = busy
        self.playout = playout
        self.talking = False
        self.audio: list[bytes] = []
        self.calls: list[str] = []
        self._on_edge: EdgeCallback | None = None

    async def start(self, on_edge: EdgeCallback) -> DeviceInfo:
        self._on_edge = on_edge
        return self.info

    def edge(self, kind: str, on: bool) -> None:
        assert self._on_edge
        self._on_edge(kind, on)

    def health(self, online: bool) -> None:
        assert self.on_health
        self.on_health(online)

    def wifi(self, signal: int) -> None:
        assert self.on_wifi
        self.on_wifi(signal)

    async def open_talk(self) -> None:
        self.calls.append("open")
        if self.busy:
            raise TalkBusy("busy")
        if self.info.sample_rate is None:
            raise TalkUnsupported("no talk")
        self.talking = True

    async def send_audio(self, pcm: bytes) -> None:
        if self.playout:
            await asyncio.sleep(self.playout)
        self.audio.append(pcm)

    async def stop_talk(self, wait: bool) -> None:
        self.calls.append(f"stop(wait={wait})")
        self.talking = False

    async def play_quick_reply(self, file_id: int) -> None:
        self.calls.append(f"quick({file_id})")

    async def close(self) -> None:
        self.calls.append("close")
