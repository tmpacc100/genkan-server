"""The BCP server: genkand connects over a unix socket; this side speaks for the doorbell (design §4.2).

Duties (§4.2 "Provider duties"): stamp edges on receipt, never burst audio, TalkReset in `finally`,
reset talk and log out within 2 s on SIGTERM, never log credentials.
"""

from __future__ import annotations

import asyncio
import contextlib
import logging
import os
import time
from typing import Any

from .adapter import DeviceInfo, DoorbellAdapter, TalkBusy, TalkUnsupported
from .protocol import Decoder, PCMBlock, encode_message
from .telemetry import span

log = logging.getLogger("bcp-sidecar")

MAX_QUEUED_SECONDS = 3.0  # more talk audio than this waiting here is an overrun (genkand keeps ~1 s ahead)


class TalkWorker:
    """One talk session: blocks are handed to the device in order, each acknowledged once handed over."""

    def __init__(self, server: BCPServer, session: int) -> None:
        self.server = server
        self.session = session
        self.queue: asyncio.Queue[PCMBlock | None] = asyncio.Queue()
        self.queued_samples = 0
        self.dead = False
        self.task = asyncio.create_task(self._run())

    async def _run(self) -> None:
        while True:
            block = await self.queue.get()
            if block is None:
                return
            self.queued_samples -= block.samples
            started = time.monotonic()
            try:
                await self.server.adapter.send_audio(block.pcm)
            except asyncio.CancelledError:
                raise
            except Exception as err:
                # The device stopped taking audio (ack stall, socket loss). Say so instead of letting the
                # butler 'speak' into nothing, and refuse further blocks for this session.
                log.warning("talk audio failed: %s", type(err).__name__)
                self.dead = True
                self.server.send({"type": "talk.error", "session": self.session, "seq": block.seq, "error": "device"})
                return
            self.server.send({"type": "talk.ack", "session": self.session, "seq": block.seq,
                              "rttMs": int((time.monotonic() - started) * 1000)})

    def put(self, block: PCMBlock) -> bool:
        if self.dead:
            return False
        rate = self.server.info.sample_rate or 16000
        if (self.queued_samples + block.samples) / rate > MAX_QUEUED_SECONDS:
            return False
        self.queued_samples += block.samples
        self.queue.put_nowait(block)
        return True

    async def drain(self) -> None:
        self.queue.put_nowait(None)
        with contextlib.suppress(Exception):
            await self.task

    async def cancel(self) -> None:
        self.task.cancel()
        with contextlib.suppress(asyncio.CancelledError, Exception):
            await self.task


class BCPServer:
    def __init__(self, adapter: DoorbellAdapter, socket_path: str) -> None:
        self.adapter = adapter
        self.socket_path = socket_path
        self.info = DeviceInfo("?", "?", None, None)
        self._writer: asyncio.StreamWriter | None = None
        self._subscribed = False
        self._provider_seq = 0
        self._session = 0
        self._worker: TalkWorker | None = None
        self._talk_lock = asyncio.Lock()
        self._server: asyncio.base_events.Server | None = None
        self._online = True

    # MARK: lifecycle

    async def start(self) -> None:
        self.adapter.on_health = self._health
        self.adapter.on_wifi = self._wifi
        self.info = await self.adapter.start(self._edge)
        with contextlib.suppress(FileNotFoundError):
            os.unlink(self.socket_path)
        self._server = await asyncio.start_unix_server(self._client, path=self.socket_path)
        os.chmod(self.socket_path, 0o600)
        if os.geteuid() == 0:
            # Run by a root launchd daemon (local-network privacy blocks user processes from the doorbell):
            # hand the socket to whoever owns its directory, i.e. the user genkand runs as.
            st = os.stat(os.path.dirname(os.path.abspath(self.socket_path)))
            os.chown(self.socket_path, st.st_uid, st.st_gid)
        talk = "off" if self.info.sample_rate is None else f"{self.info.sample_rate} Hz × {self.info.samples_per_block}"
        log.info("bcp-sidecar ready on %s: %s %s, talk %s", self.socket_path, self.info.model, self.info.firm_ver, talk)

    async def stop(self) -> None:
        """SIGTERM: reset talk (never leave the speaker owned) and log out, within 2 s."""
        try:
            async with asyncio.timeout(2):
                await self._end_talk(drain=False)
                await self.adapter.close()
        except TimeoutError:
            log.warning("shutdown took longer than 2 s")
        if self._server:
            self._server.close()
        with contextlib.suppress(FileNotFoundError):
            os.unlink(self.socket_path)

    # MARK: client

    async def _client(self, reader: asyncio.StreamReader, writer: asyncio.StreamWriter) -> None:
        if self._writer is not None:  # a newer genkand replaces the old connection
            self._writer.close()
        self._writer = writer
        self._subscribed = False
        talk = None
        if self.info.sample_rate and self.info.samples_per_block:
            talk = {"sampleRate": self.info.sample_rate, "samplesPerBlock": self.info.samples_per_block}
        self.send({"type": "hello", "proto": 1, "provider": "bcp-sidecar", "model": self.info.model,
                   "firmVer": self.info.firm_ver, "simulated": False, "talk": talk})
        if not self._online:  # a genkand that connects during an outage must not think rings can reach it
            self.send({"type": "device.health", "on": False})
        decoder = Decoder()
        try:
            while data := await reader.read(65536):
                for frame in decoder.feed(data):
                    if isinstance(frame, PCMBlock):
                        self._block(frame)
                    else:
                        await self._message(frame)
        finally:
            if self._writer is writer:
                self._writer = None
                await self._end_talk(drain=False)  # genkand went away: release the speaker

    def send(self, message: dict[str, Any]) -> None:
        if self._writer is not None and not self._writer.is_closing():
            self._writer.write(encode_message(message))

    def _health(self, online: bool) -> None:
        self._online = online
        self.send({"type": "device.health", "on": online})

    def _wifi(self, signal: int) -> None:
        self.send({"type": "device.wifi", "signal": signal})

    def _edge(self, kind: str, on: bool) -> None:
        if not self._subscribed:
            return
        self._provider_seq += 1
        self.send({"type": "edge", "kind": kind, "on": on, "providerSeq": self._provider_seq})

    # MARK: messages

    # Device round trips worth a span; the rest are cheap bookkeeping.
    TRACED = frozenset({"talk.open", "talk.reset", "talk.close", "quickReply.play"})

    async def _message(self, m: dict[str, Any]) -> None:
        if m["type"] in self.TRACED:
            with span("bcp." + m["type"]):
                await self._handle(m)
        else:
            await self._handle(m)

    async def _handle(self, m: dict[str, Any]) -> None:
        t, mid = m["type"], m.get("id")
        if t == "subscribe":
            self._subscribed = True
            self.send({"type": "subscribed", "re": mid})
        elif t == "talk.open":
            await self._open(mid)
        elif t == "talk.reset":
            await self._reset(m, mid)
        elif t == "talk.close":
            await self._close(m, mid)
        elif t == "talk.health":
            self.send({"type": "talk.health", "re": mid, "text": "unknown" if self._worker is None else "set"})
        elif t == "talk.annotate":
            log.debug("annotate %s (ignored outside the simulator)", m.get("sentenceId"))
        elif t == "quickReply.play":
            try:
                await self.adapter.play_quick_reply(int(m.get("fileId") or 0))
                self.send({"type": "quickReply.played", "re": mid})
            except Exception as err:
                self.send({"type": "quickReply.played", "re": mid, "error": type(err).__name__})
        elif t == "probe":
            self.send({"type": "probe", "re": mid, "model": self.info.model, "firmVer": self.info.firm_ver})
        else:
            log.debug("unknown message %s", t)

    async def _open(self, mid: int | None) -> None:
        async with self._talk_lock:
            if self._worker is not None:
                self.send({"type": "talk.opened", "re": mid, "session": self._session, "talk": self._format()})
                return
            try:
                await self.adapter.open_talk()
            except TalkBusy:
                self.send({"type": "talk.opened", "re": mid, "error": "busy"})
                return
            except TalkUnsupported:
                self.send({"type": "talk.opened", "re": mid, "error": "unsupported"})
                return
            except Exception as err:
                log.warning("talk open failed: %s", type(err).__name__)
                self.send({"type": "talk.opened", "re": mid, "error": "timeout"})
                return
            self._session += 1
            self._worker = TalkWorker(self, self._session)
            self.send({"type": "talk.opened", "re": mid, "session": self._session, "talk": self._format()})

    def _format(self) -> dict[str, int]:
        return {"sampleRate": self.info.sample_rate or 16000, "samplesPerBlock": self.info.samples_per_block or 1025}

    def _block(self, block: PCMBlock) -> None:
        if self._worker is None:
            return  # a late block of a closed session
        if not self._worker.put(block):
            self.send({"type": "talk.error", "session": self._session, "seq": block.seq, "error": "overrun"})

    async def _reset(self, m: dict[str, Any], mid: int | None) -> None:
        """TalkReset drops the device buffer (the takeover cut); optionally reopen at once."""
        async with self._talk_lock:
            had = self._worker is not None
            if self._worker:
                await self._worker.cancel()
                self._worker = None
            try:
                if had:
                    await self.adapter.stop_talk(wait=False)
            finally:
                self.send({"type": "talk.reset.done", "re": mid, "session": m.get("session"), "acked": True})
            if m.get("reopen"):
                try:
                    await self.adapter.open_talk()
                except Exception as err:
                    self.send({"type": "talk.opened", "error": "busy" if isinstance(err, TalkBusy) else "timeout"})
                    return
                self._session += 1
                self._worker = TalkWorker(self, self._session)
                self.send({"type": "talk.ready", "session": self._session, "talk": self._format()})

    async def _close(self, m: dict[str, Any], mid: int | None) -> None:
        session = m.get("session")
        async with self._talk_lock:
            if session is not None and session != self._session:
                # A late close of an older session never closes the one opened since.
                self.send({"type": "talk.closed", "re": mid, "session": session, "acked": True})
                return
            await self._end_talk_locked(drain=bool(m.get("drain")))
            self.send({"type": "talk.closed", "re": mid, "session": self._session, "acked": True})

    async def _end_talk(self, drain: bool) -> None:
        async with self._talk_lock:
            await self._end_talk_locked(drain)

    async def _end_talk_locked(self, drain: bool) -> None:
        worker, self._worker = self._worker, None
        if worker is None:
            return
        try:
            if drain:
                await worker.drain()
            else:
                await worker.cancel()
        finally:
            with contextlib.suppress(Exception):
                await self.adapter.stop_talk(wait=drain)
