#!/usr/bin/env python3
"""SBCoop dedicated relay for the Stellar Blade co-op player replication mod.

Run it on any machine with Python 3.11 or newer (no third-party packages):

    python3 sbcoop_relay.py                 # listens on UDP 0.0.0.0:25560
    python3 sbcoop_relay.py --port 25561 --max-clients 16 --motd "Our relay"

Its settings live in sbcoop_relay.ini beside this file (written with the defaults at the first start when it is
missing; --config names another one). An option given on the command line wins over the file.

Open that UDP port on the server. Players then type `connect <server-ip>` (or `connect <ip>:<port>`)
in the game console. The protocol is described in docs/PROTOCOL.md; the in-game host (`host`)
speaks the same protocol, so the two are interchangeable. It admits anyone who knows the address
(it ignores the 1.2.0 CONNECT auth block and never sends PUNCH). Ctrl+C tells every player the relay
is shutting down (so their games stop trying to reconnect), gives that up to 2 s to arrive, then
stops. SIGTERM (a service manager restarting it) says only goodbye, so players reconnect when it is
back; with --end, SIGTERM ends the session like Ctrl+C.

This one file holds everything a server needs (kept as one file so it can be copied anywhere):
UdpLink and FrameBuffer (the transport, also used by the tests) and RelayServer (the rules).
"""
from __future__ import annotations

import argparse
import asyncio
import configparser
import hashlib
import logging
import os
import re
import signal
import socket
import struct
import sys
import threading
import time
from pathlib import Path
from typing import Callable, Dict, List, Optional, Tuple

RELAY_VERSION = "1.3.0"       # this relay's release, said at start (1.3.0: enemy streaming needs a relay this new)
PROTOCOL_VERSION = 2          # message protocol (H|2|name); 2 = UDP transport
UDP_VERSION = 2               # transport version byte in CONNECT
DEFAULT_PORT = 25560
MAX_FRAME = 256 * 1024
MAX_APPEARANCE = 128 * 1024
MAX_POSE = 192 * 1024  # a keyframe of a 4095-bone skeleton fits
MAX_SOUND = 8 * 1024  # 1.2.24: one frame's sounds (S), a few lines of asset paths
MAX_NAME = 24
MAX_LEVEL = 128
MAX_ROOM = 64                 # 1.2.26: a room's name (R|<room>); "" is the public room
NEAR_CM = 5000.0              # 1.2.26: players further apart than this (50 m) on one level get each other's poses only
                              # as keyframes (about once a second) and none of each other's sounds: a hub's traffic
# 1.3.0 enemy streaming (docs/PROTOCOL.md): N (an enemy's pose), O (its look), Z (it is gone), B (a receiver's interest)
MAX_ENEMY_POSE = 24 * 1024    # N: a keyframe of a 600-bone enemy is about 19 KB
MAX_ENEMY_LOOK = 32 * 1024    # O
ENEMY_RANGE_M = (1, 200)      # B's friendM and enemyM, whole metres
DEMAND_LOCATION_EVERY = 1.0   # a peer's moves recompute D at most once a second (its poses come many times a second)
INTEREST_EVERY = 1.0          # 1.3.0 review: a peer's changed B is applied at most once a second (each change of D
                              # makes every sender around it resend its enemies' looks); the latest one wins
MAX_REASON = 64               # Q|<reason>
DEFAULT_REASON = "session closed"  # a reason with nothing printable left
CLOSING_REFUSAL = "the session is closing"  # REFUSE for a CONNECT during a close
ASCII_WHITESPACE = " \t\n\r\x0b\x0c"  # what the in-game host trims too
HELLO_TIMEOUT = 10.0
IDLE_TIMEOUT = 20.0
CLOSE_GRACE = 2.0
BYE_COPIES = 3                # BYE is sent three times at a close (a lost one would leave the player waiting)
POSE_DROP_BACKLOG = 1 * 1024 * 1024
DISCONNECT_BACKLOG = 4 * 1024 * 1024

# Transport (must match native/src/udp_link.hpp).
MAX_DATAGRAM = 1200
DATA, ACK, FRAG, BYE = 0x01, 0x02, 0x03, 0x04
CONNECT, CHALLENGE, ACCEPT, REFUSE = 0x10, 0x11, 0x12, 0x13
CONNECT_SIZE = 64
DATA_HEADER, FRAG_HEADER = 9, 13
DATA_PAYLOAD = MAX_DATAGRAM - DATA_HEADER
FRAG_PAYLOAD = MAX_DATAGRAM - FRAG_HEADER

log = logging.getLogger("sbcoop.relay")


def clean_text(value: str, limit: int) -> Optional[str]:
    """Printable ASCII without '|', at most `limit` characters; None when it does not qualify."""
    if len(value) > limit:
        return None
    for ch in value:
        if ch == "|" or not (32 <= ord(ch) < 127):
            return None
    return value


_DELTA_TRACK = re.compile(r";\d+=D")  # a pose track sent as a delta (1.2.26: not sent to far players)
_ENEMY_ID = re.compile(r"\d{1,3}")     # an enemy's id (1.3.0): 1..255, the sender's own numbering
_ENEMY_WORD = re.compile(r"[A-Za-z0-9_]{1,96}")  # an enemy's class or object name (1.3.0; Lua's [%w_]+)
_ENEMY_RANGE = re.compile(r"[1-9][0-9]{0,2}", re.ASCII)  # B's ranges (1.3.0 review): 1-3 ASCII digits, like small_number


def enemy_id(text: str) -> Optional[int]:
    """The enemy id in `text` (1..255), or None (1.3.0)."""
    if _ENEMY_ID.fullmatch(text) is None:
        return None
    value = int(text)
    return value if 1 <= value <= 255 else None


def enemy_interest(text: str) -> Optional[Tuple[bool, int, int]]:
    """B's "<on 0|1>|<friendM>|<enemyM>" as (on, friendM, enemyM), or None when anything is off (1.3.0). The ranges are
    whole metres, 1-3 ASCII digits each, as the native relay reads them (1.3.0 review: float() took "20.5", "1e2",
    " 20" and other scripts' digits, and the relay then sent a D that Protocol.parse refuses)."""
    parts = text.split("|")
    if len(parts) != 3 or parts[0] not in ("0", "1"):
        return None
    if _ENEMY_RANGE.fullmatch(parts[1]) is None or _ENEMY_RANGE.fullmatch(parts[2]) is None:
        return None
    friend, enemy = int(parts[1]), int(parts[2])
    low, high = ENEMY_RANGE_M
    if not (low <= friend <= high and low <= enemy <= high):
        return None
    return parts[0] == "1", friend, enemy


def pose_location(blob: str) -> Optional[Tuple[float, float, float]]:
    """The location in a pose blob ("1;<seq>;<x>,<y>,<z>;..."), or None (1.2.26: interest management)."""
    parts = blob.split(";", 3)
    if len(parts) < 3 or parts[0] != "1":
        return None
    xyz = parts[2].split(",")
    if len(xyz) != 3:
        return None
    try:
        x, y, z = float(xyz[0]), float(xyz[1]), float(xyz[2])
    except ValueError:
        return None
    if not all(abs(v) < 1e7 for v in (x, y, z)):
        return None
    return x, y, z


def clean_reason(value: str) -> str:
    """Q's reason: printable ASCII without '|' (anything else is dropped), trimmed, at most MAX_REASON
    characters. The same cleaning as clean_reason() in native/src/relay_rules.cpp."""
    kept = "".join(ch for ch in value if 32 <= ord(ch) < 127 and ch != "|").strip(" ")
    return kept[:MAX_REASON].rstrip(" ") or DEFAULT_REASON


def encode_frame(text: str) -> bytes:
    data = text.encode("utf-8")
    return struct.pack(">I", len(data)) + data


def make_connect(nonce: int, cookie: int) -> bytes:
    return (bytes([CONNECT]) + b"SBC" + bytes([UDP_VERSION]) + struct.pack(">II", nonce, cookie)).ljust(CONNECT_SIZE, b"\0")


def make_challenge(nonce: int, cookie: int) -> bytes:
    return bytes([CHALLENGE]) + struct.pack(">II", nonce, cookie)


def make_accept(nonce: int, session: int) -> bytes:
    return bytes([ACCEPT]) + struct.pack(">II", nonce, session)


def make_refuse(nonce: int, reason: str) -> bytes:
    return bytes([REFUSE]) + struct.pack(">I", nonce) + reason.encode("ascii", "replace")[:48]


def make_bye(session: int) -> bytes:
    return bytes([BYE]) + struct.pack(">I", session)


class FrameBuffer:
    """Turns the reliable byte stream back into length-prefixed frames."""

    def __init__(self) -> None:
        self._buf = bytearray()
        self.last_length = 0

    def feed(self, data: bytes) -> None:
        self._buf += data

    def next(self) -> Tuple[str, Optional[bytes]]:
        """('frame', bytes) | ('more', None) | ('invalid', None)."""
        if len(self._buf) < 4:
            return "more", None
        (n,) = struct.unpack(">I", self._buf[:4])
        self.last_length = n
        if n == 0 or n > MAX_FRAME:
            return "invalid", None
        if len(self._buf) < 4 + n:
            return "more", None
        frame = bytes(self._buf[4:4 + n])
        del self._buf[:4 + n]
        return "frame", frame


class UdpLink:
    """One reliable-UDP link (same wire format as native/src/udp_link.cpp).

    reliable: an ordered byte stream in numbered DATA packets, acknowledged (cumulative + 32-bit mask)
    and resent with backoff; unreliable: whole messages in FRAG packets, reassembled, lossy."""

    WINDOW = 512
    GIVE_UP = 15.0
    MAX_PARTIALS = 32
    MAX_PARTIAL_BYTES = 2 * 1024 * 1024
    MAX_FRAGMENTS = 256

    def __init__(self, session: int, send: Callable[[bytes], None], now: float) -> None:
        self.session = session
        self._send = send
        self._pending = bytearray()
        self._inflight: Dict[int, list] = {}  # seq -> [packet, sent, first, tries]
        self._inflight_bytes = 0
        self._next_seq = 1
        self._srtt = 0.1
        self._rto = 0.3
        self._delivered = 0
        self._early: Dict[int, bytes] = {}
        self._ack_due = False
        self._next_message = 1
        self._partials: Dict[int, dict] = {}
        self._partial_bytes = 0
        self.last_heard = now

    def queue_reliable(self, data: bytes) -> None:
        self._pending += data

    def send_unreliable(self, message: bytes) -> None:
        if not message:
            return
        count = (len(message) + FRAG_PAYLOAD - 1) // FRAG_PAYLOAD
        if count > self.MAX_FRAGMENTS:
            return
        mid = self._next_message
        self._next_message += 1
        for i in range(count):
            self._send(bytes([FRAG]) + struct.pack(">IIHH", self.session, mid, i, count)
                       + message[i * FRAG_PAYLOAD:(i + 1) * FRAG_PAYLOAD])

    def backlog(self) -> int:
        return len(self._pending) + self._inflight_bytes

    def on_datagram(self, data: bytes, now: float, stream: bytearray, messages: List[bytes]) -> str:
        """Returns 'ok', 'ignored' or 'bye'."""
        if len(data) < 5 or struct.unpack(">I", data[1:5])[0] != self.session:
            return "ignored"
        kind = data[0]
        self.last_heard = now
        if kind == DATA:
            if len(data) < DATA_HEADER:
                return "ignored"
            (seq,) = struct.unpack(">I", data[5:9])
            self._ack_due = True
            if seq <= self._delivered:
                return "ok"
            if seq == self._delivered + 1:
                stream += data[DATA_HEADER:]
                self._delivered += 1
                while self._delivered + 1 in self._early:
                    stream += self._early.pop(self._delivered + 1)
                    self._delivered += 1
            elif seq - self._delivered <= 1024 and len(self._early) < 1024:
                self._early[seq] = data[DATA_HEADER:]
            return "ok"
        if kind == ACK:
            if len(data) < 13:
                return "ignored"
            cumulative, mask = struct.unpack(">II", data[5:13])
            for seq in [s for s in self._inflight if s <= cumulative]:
                self._acknowledge(seq, now)
            for i in range(32):
                if mask & (1 << i):
                    self._acknowledge(cumulative + 1 + i, now)
            return "ok"
        if kind == FRAG:
            self._on_fragment(data, now, messages)
            return "ok"
        if kind == BYE:
            return "bye"
        return "ignored"

    def _acknowledge(self, seq: int, now: float) -> None:
        entry = self._inflight.pop(seq, None)
        if entry is None:
            return
        packet, sent, _first, tries = entry
        if tries == 1:
            self._srtt = self._srtt * 0.875 + (now - sent) * 0.125
            self._rto = min(2.0, max(0.1, self._srtt * 2 + 0.05))
        self._inflight_bytes -= len(packet) - DATA_HEADER

    def _on_fragment(self, data: bytes, now: float, messages: List[bytes]) -> None:
        if len(data) < FRAG_HEADER:
            return
        _session, mid, index, count = struct.unpack(">IIHH", data[1:FRAG_HEADER])
        if count == 0 or count > self.MAX_FRAGMENTS or index >= count:
            return
        part = data[FRAG_HEADER:]
        if count == 1:
            messages.append(part)
            return
        entry = self._partials.get(mid)
        if entry is None:
            if len(self._partials) >= self.MAX_PARTIALS:
                return
            entry = self._partials[mid] = {"count": count, "parts": {}, "bytes": 0, "started": now}
        if entry["count"] != count or index in entry["parts"] or self._partial_bytes + len(part) > self.MAX_PARTIAL_BYTES:
            return
        entry["parts"][index] = part
        entry["bytes"] += len(part)
        self._partial_bytes += len(part)
        if len(entry["parts"]) == count:
            self._partial_bytes -= entry["bytes"]
            del self._partials[mid]
            messages.append(b"".join(entry["parts"][i] for i in range(count)))

    def pump(self, now: float) -> None:
        while self._pending and len(self._inflight) < self.WINDOW:
            chunk = bytes(self._pending[:DATA_PAYLOAD])
            del self._pending[:DATA_PAYLOAD]
            packet = bytes([DATA]) + struct.pack(">II", self.session, self._next_seq) + chunk
            self._inflight[self._next_seq] = [packet, now, now, 1]
            self._inflight_bytes += len(chunk)
            self._next_seq += 1
            self._send(packet)
        resent = 0
        for entry in self._inflight.values():
            if now - entry[1] >= self._rto * (1 << min(entry[3] - 1, 3)):
                self._send(entry[0])
                entry[1] = now
                entry[3] += 1
                resent += 1
                if resent >= 128:
                    break
        if self._ack_due:
            mask = 0
            for seq in self._early:
                bit = seq - self._delivered - 1
                if 0 <= bit < 32:
                    mask |= 1 << bit
            self._send(bytes([ACK]) + struct.pack(">III", self.session, self._delivered, mask))
            self._ack_due = False
        for mid in [m for m, e in self._partials.items() if now - e["started"] > 2.0]:
            self._partial_bytes -= self._partials.pop(mid)["bytes"]

    def dead(self, now: float) -> bool:
        if not self._inflight:
            return False
        return now - min(e[2] for e in self._inflight.values()) > self.GIVE_UP

    def bye(self) -> None:
        self._send(make_bye(self.session))


class _Peer:
    """One player: identity, level, cached appearance, and its UdpLink."""

    def __init__(self, peer_id: int, address: Tuple[str, int], nonce: int, link: UdpLink, now: float) -> None:
        self.id = peer_id
        self.address = address
        self.nonce = nonce
        self.link = link
        self.frames = FrameBuffer()
        self.name: Optional[str] = None
        self.level = ""
        self.appearance: Optional[str] = None
        self.accepted = now
        self.closing = False
        self.closing_since = 0.0
        self.closed = False
        self.dropped_poses = 0
        self.room = ""                       # 1.2.26: the room it is in ("" = the public room)
        self.location: Optional[Tuple[float, float, float]] = None  # from its last pose (interest management)
        # 1.3.0 enemy streaming. As a receiver: its B (wants enemies, its friend range in cm, its enemy range in m). As a
        # sender: the D it was last told ((False, 0) is what it assumes before any) and when its moves last recomputed D.
        self.enemy_on = False
        self.friend_cm = 0.0
        self.enemy_m = 0
        # 1.3.0 review: its B as last applied, when, and the latest changed one waiting out that second (RelayServer.tick)
        self.interest: Tuple[bool, int, int] = (False, 0, 0)
        self.interest_at = float("-inf")
        self.interest_waiting: Optional[Tuple[bool, int, int]] = None
        self.demand: Tuple[bool, int] = (False, 0)
        self.demand_moved_at = float("-inf")
        self.demand_moved = False  # moved since then: recomputed once that second is over (RelayServer.tick)

    @property
    def greeted(self) -> bool:
        return self.name is not None

    def send(self, text: str, droppable: bool = False) -> None:
        if self.closed or self.closing:
            return
        backlog = self.link.backlog()
        if backlog > DISCONNECT_BACKLOG:
            log.warning("peer %d backlog %d bytes: disconnecting", self.id, backlog)
            self.closed = True
            return
        if droppable:
            if backlog > POSE_DROP_BACKLOG:
                self.dropped_poses += 1
            else:
                self.link.send_unreliable(text.encode("utf-8"))
            return
        if len(text.encode("utf-8")) > MAX_FRAME:
            return  # never send what clients must reject (the limits keep this unreachable)
        self.link.queue_reliable(encode_frame(text))


class _Protocol(asyncio.DatagramProtocol):
    def __init__(self, server: "RelayServer") -> None:
        self.server = server

    def connection_made(self, transport) -> None:  # type: ignore[override]
        self.server._transport = transport

    def datagram_received(self, data: bytes, addr) -> None:  # type: ignore[override]
        try:
            self.server.datagram_received(data, (addr[0], addr[1]))
        except Exception:  # never let one datagram take the relay down
            log.exception("datagram from %s crashed its handler", addr)

    def error_received(self, exc) -> None:  # ICMP unreachable for an earlier send: harmless
        pass


def _ignore_udp_connreset(sock: socket.socket) -> None:
    """Windows reports an ICMP "port unreachable" for an earlier send as an error on the next receive.

    asyncio's Windows (proactor) datagram reader stops reading for good after such an error, so one
    client that closed its socket would deafen the relay. A server must ignore it (a gone client is
    found by its timeout). Python's socket.ioctl does not know SIO_UDP_CONNRESET, so call WSAIoctl."""
    if sys.platform != "win32":
        return
    import ctypes
    from ctypes import wintypes

    sio_udp_connreset = 0x9800000C  # _WSAIOW(IOC_VENDOR, 12)
    off = wintypes.BOOL(False)
    returned = wintypes.DWORD(0)
    ws2 = ctypes.WinDLL("ws2_32")
    ws2.WSAIoctl.argtypes = [ctypes.c_size_t, wintypes.DWORD, ctypes.c_void_p, wintypes.DWORD, ctypes.c_void_p,
                             wintypes.DWORD, ctypes.POINTER(wintypes.DWORD), ctypes.c_void_p, ctypes.c_void_p]
    ws2.WSAIoctl.restype = ctypes.c_int
    if ws2.WSAIoctl(sock.fileno(), sio_udp_connreset, ctypes.byref(off), ctypes.sizeof(off), None, 0,
                    ctypes.byref(returned), None, None) != 0:
        log.warning("could not turn off UDP connection-reset reports; a closed client may stop the relay")


class RelayServer:
    """Relays SBCoop messages between players, filtered by level. Never interprets blobs."""

    near_cm = NEAR_CM

    def __init__(self, host: str = "0.0.0.0", port: int = DEFAULT_PORT, max_clients: int = 32,
                 motd: str = "SBCoop relay", clock=time.monotonic) -> None:
        self._host = host
        self._port = port
        self._max_clients = max_clients
        self._motd = clean_text(motd, 64) or "SBCoop relay"
        self._clock = clock
        self._peers: Dict[Tuple[str, int], _Peer] = {}
        self._next_id = 1
        self._secret = os.urandom(16)
        self._sock: Optional[socket.socket] = None  # the transport's socket: a close sends its BYEs on it
        self._transport = None
        self._ticker: Optional[asyncio.Task] = None
        self._closing = False             # close_session() under way or done: CONNECTs are refused
        self._stopped = asyncio.Event()   # set once close_session() has closed the socket
        self._wanting: set = set()        # 1.3.0: the peers whose B is on (none: enemy streaming costs nothing here)
        self.enemy_dropped = 0            # 1.3.0: B, N, O and Z frames dropped as malformed or over their caps

    # ----- lifecycle -------------------------------------------------------------------------
    @property
    def port(self) -> int:
        if self._transport is not None:
            return self._transport.get_extra_info("sockname")[1]
        return self._port

    @property
    def client_count(self) -> int:
        return sum(1 for p in self._peers.values() if not p.closed)

    @property
    def closing(self) -> bool:
        """True from close_session() (or stop()) until the relay has stopped."""
        return self._closing and not self._stopped.is_set()

    async def start(self) -> None:
        """Binds the UDP socket and serves. RuntimeError while the last session is still closing (the
        close would end the new one) or while this relay already listens."""
        if self.closing:
            raise RuntimeError("the last session is still closing")
        if self._transport is not None:
            raise RuntimeError("already listening on UDP port %d" % self.port)
        self._closing = False
        self._stopped = asyncio.Event()
        loop = asyncio.get_running_loop()
        sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        sock.bind((self._host, self._port))
        _ignore_udp_connreset(sock)
        try:
            sock.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 4 * 1024 * 1024)
        except OSError:
            pass
        await loop.create_datagram_endpoint(lambda: _Protocol(self), sock=sock)
        self._sock = sock  # non-blocking now (asyncio set it so)
        self._ticker = asyncio.ensure_future(self._tick_forever())
        log.info("SBCoop relay %s listening on UDP %s:%d (max %d clients)", RELAY_VERSION, self._host, self.port,
                 self._max_clients)

    async def stop(self, grace: float = CLOSE_GRACE) -> None:
        """Graceful: tells every player the relay is shutting down, then stops (see close_session)."""
        await self.close_session("relay shutting down", grace)

    async def close_session(self, reason: str, grace: float = CLOSE_GRACE) -> None:
        """Ends the session and stops the relay: Q|<reason> to every player (the session is over, do not
        reconnect), up to `grace` seconds for each link to deliver what it has queued (new connections
        are refused meanwhile), then BYE and the socket closes. grace=0 stops at once with BYE only.
        A call while a close is under way waits for that one."""
        if self._closing:
            await self._stopped.wait()
            return
        if self._transport is None:
            return
        self._closing = True
        try:
            if self._ticker:
                self._ticker.cancel()  # from here this coroutine pumps and reaps
                self._ticker = None
            if grace > 0:
                await self._flush_session(reason, grace)
        finally:  # also when cancelled or failed half-way: every player still gets its BYE
            self._say_bye()
            # The BYEs went straight to the socket (_bye), so what asyncio may still hold is only resends
            # and acknowledgements, useless after BYE. abort() drops them and closes the socket (on
            # Windows, close() with a send still in flight leaves the socket open until garbage collection).
            self._transport.abort()
            self._transport = None
            self._sock = None
            self._stopped.set()

    async def _flush_session(self, reason: str, grace: float) -> None:
        """Q to every player, then up to `grace` seconds while each link delivers what it queued;
        _reap says BYE to each once its backlog is empty (or after CLOSE_GRACE)."""
        now = self._clock()
        told = self._close_all(reason)
        for peer in self._peers.values():
            if not peer.closing:
                peer.closing, peer.closing_since = True, now
        log.info("closing the session (%s): %d player(s) told", clean_reason(reason), told)
        loop = asyncio.get_running_loop()
        deadline = loop.time() + grace
        while self._peers and loop.time() < deadline:
            await asyncio.sleep(0.005)
            self.tick(self._clock())

    def _say_bye(self) -> None:
        for peer in self._peers.values():
            if not peer.closed:
                self._bye(peer)
        self._peers.clear()

    def _bye(self, peer: _Peer) -> None:
        """BYE to one player, BYE_COPIES times. During a close it goes straight to the socket, like every
        datagram then (see _sendto)."""
        for _ in range(BYE_COPIES):
            peer.link.bye()

    async def _tick_forever(self) -> None:
        while True:
            await asyncio.sleep(0.005)
            try:
                self.tick(self._clock())
            except Exception:
                log.exception("tick failed")

    def tick(self, now: float) -> None:
        for peer in list(self._peers.values()):
            if not peer.closed:
                peer.link.pump(now)
        self._interest_waits(now)
        self._demand_moves(now)
        self._reap(now)

    def _sendto(self, address: Tuple[str, int]) -> Callable[[bytes], None]:
        """The send function of one address. While closing, every datagram (the Q, its resends, the
        acknowledgements, the BYEs) goes straight to the kept socket with a non-blocking sendto: the Windows
        datagram transport sends what it queues one datagram per loop turn and drops the rest when it
        closes, so a BYE sent straight could overtake a Q resend still waiting in that queue (the player
        would take it for a lost connection and reconnect) and the last BYEs could be lost."""
        def send(datagram: bytes) -> None:
            if self._closing and self._sock is not None:
                try:
                    self._sock.sendto(datagram, address)
                except OSError:  # a full send buffer, an unreachable address: lost like any datagram
                    pass
            elif self._transport is not None:
                self._transport.sendto(datagram, address)
        return send

    # ----- datagrams ---------------------------------------------------------------------------
    def _cookie(self, address: Tuple[str, int], nonce: int, bucket: int) -> int:
        digest = hashlib.blake2b(f"{address[0]}:{address[1]}:{nonce}:{bucket}".encode(), key=self._secret,
                                 digest_size=4).digest()
        return struct.unpack(">I", digest)[0] or 1

    def datagram_received(self, data: bytes, address: Tuple[str, int]) -> None:
        if not data:
            return
        now = self._clock()
        if data[0] == CONNECT:
            self._on_connect(data, address, now)
            return
        peer = self._peers.get(address)
        if peer is None or peer.closed:
            return
        stream = bytearray()
        messages: List[bytes] = []
        if peer.link.on_datagram(data, now, stream, messages) == "bye":
            self._drop(peer)
            return
        if peer.closing:
            return
        if stream:
            peer.frames.feed(bytes(stream))
            while not peer.closing and not peer.closed:
                state, frame = peer.frames.next()
                if state == "more":
                    break
                if state == "invalid":
                    self._reject(peer, "frame size %d out of range" % peer.frames.last_length)
                    return
                self._receive(peer, frame)
        for message in messages:
            if peer.closing or peer.closed:
                return
            if len(message) <= MAX_FRAME:
                self._receive(peer, message)

    def _on_connect(self, data: bytes, address: Tuple[str, int], now: float) -> None:
        # CONNECT is padded to 64 bytes, so no answer is ever larger than the request.
        if len(data) < CONNECT_SIZE or data[1:4] != b"SBC":
            return
        nonce, cookie = struct.unpack(">II", data[5:13])
        send = self._sendto(address)
        if data[4] != UDP_VERSION:
            send(make_refuse(nonce, "protocol mismatch: relay speaks %d" % UDP_VERSION))
            return
        if self._closing:  # nobody joins a session that is ending
            send(make_refuse(nonce, CLOSING_REFUSAL))
            return
        existing = self._peers.get(address)
        if existing is not None and existing.nonce == nonce and not existing.closed:
            send(make_accept(nonce, existing.link.session))  # our ACCEPT was lost
            return
        bucket = int(now // 10)
        if cookie == 0 or cookie not in (self._cookie(address, nonce, bucket), self._cookie(address, nonce, bucket - 1)):
            send(make_challenge(nonce, self._cookie(address, nonce, bucket)))
            return
        if existing is not None:  # the same address reconnecting: the old link is over
            self._drop(existing)
        if self.client_count >= self._max_clients:
            send(make_refuse(nonce, "relay full"))
            return
        session = struct.unpack(">I", os.urandom(4))[0] or 1
        peer = _Peer(self._next_id, address, nonce, UdpLink(session, send, now), now)
        self._next_id += 1
        self._peers[address] = peer
        send(make_accept(nonce, session))
        log.info("peer %d connected from %s:%d", peer.id, *address)

    def _reap(self, now: float) -> None:
        for peer in list(self._peers.values()):
            if peer.closed:
                self._drop(peer)
                continue
            if not peer.closing:
                limit = IDLE_TIMEOUT if peer.greeted else HELLO_TIMEOUT
                if now - peer.link.last_heard > limit or peer.link.dead(now):
                    log.info("peer %d timed out", peer.id)
                    peer.closing, peer.closing_since = True, now
            if peer.closing and (peer.link.backlog() == 0 or now - peer.closing_since > CLOSE_GRACE):
                peer.link.pump(now)
                self._drop(peer)

    # ----- protocol --------------------------------------------------------------------------
    def _reject(self, peer: _Peer, reason: str) -> None:
        log.warning("peer %d (%s:%d): %s", peer.id, peer.address[0], peer.address[1], reason)
        peer.send("E|" + reason)
        peer.closing, peer.closing_since = True, self._clock()

    def _receive(self, peer: _Peer, body: bytes) -> None:
        if b"\x00" in body:
            self._reject(peer, "NUL byte in frame")
            return
        try:
            text = body.decode("utf-8")
        except UnicodeDecodeError:
            self._reject(peer, "frame is not UTF-8")
            return
        self.handle_message(peer, text)

    def handle_message(self, peer: _Peer, text: str) -> None:
        kind = text[:1]
        rest = text[2:] if len(text) > 1 and text[1] == "|" else ""
        if not peer.greeted:
            if kind != "H":
                self._reject(peer, "expected hello")
                return
            self._on_hello(peer, rest)
            return
        size = len(rest.encode("utf-8"))  # limits are in bytes, like the frame cap
        if kind == "P":
            if size <= MAX_POSE:
                moved = pose_location(rest)
                if moved is not None and moved != peer.location:
                    peer.location = moved
                    self._on_moved(peer)
                text = "P|%d|%s" % (peer.id, rest)
                # far: no deltas (1.2.26). Keyframes, cutscene poses and poses without bones (only where the player
                # stands: sent while their animation threading settles or cannot be changed) still go out.
                delta = _DELTA_TRACK.search(rest) is not None and "=K" not in rest
                for other in self._same_level(peer):
                    if not delta or self._near(peer, other):
                        other.send(text, droppable=True)
        elif kind == "S":  # 1.2.24: the sounds a player's game started on them, for the copies on their level
            if size <= MAX_SOUND:
                text = "S|%d|%s" % (peer.id, rest)
                for other in self._same_level(peer):
                    if self._near(peer, other):  # far: out of hearing anyway (1.2.26)
                        other.send(text, droppable=True)
        elif kind == "R":  # 1.2.26: join a room ("" = the public room)
            room = clean_text(rest, MAX_ROOM)
            if room is not None:
                self._set_room(peer, room)
        elif kind == "A":
            if size <= MAX_APPEARANCE:
                peer.appearance = rest
                self._to_level(peer, "A|%d|%s" % (peer.id, rest))
        elif kind == "L":
            level = clean_text(rest, MAX_LEVEL)
            if level is not None:
                self._set_level(peer, level)
        elif kind == "K":
            peer.send("K")
        elif kind in ("B", "N", "O", "Z"):  # 1.3.0 enemy streaming
            self._on_enemy(peer, kind, rest, size)
        # unknown kinds are ignored so newer clients can add messages

    def _on_hello(self, peer: _Peer, rest: str) -> None:
        proto, _, name = rest.partition("|")
        if proto != str(PROTOCOL_VERSION):
            shown = clean_text(proto[:16], 16) or "?"
            self._reject(peer, "protocol mismatch: relay speaks %d, client %s" % (PROTOCOL_VERSION, shown))
            return
        peer.name = clean_text(name.strip(ASCII_WHITESPACE), MAX_NAME) or "Player"
        peer.send("W|%d|%d|%s" % (peer.id, PROTOCOL_VERSION, self._motd))
        log.info("peer %d is %r", peer.id, peer.name)
        # the session's roster (1.2.20): every other player and its level, whatever level they are on
        for other in self._roster(peer):
            peer.send(self._roster_entry(other))
        self._announce(peer)
        self._send_demand(peer)  # 1.3.0: D on its welcome when someone already wants its enemies

    def _roster(self, peer: _Peer):
        return [p for p in self._peers.values()
                if p is not peer and p.greeted and not p.closed and not p.closing and p.room == peer.room]

    def _near(self, a: _Peer, b: _Peer) -> bool:
        if a.location is None or b.location is None:
            return True
        dx, dy, dz = a.location[0] - b.location[0], a.location[1] - b.location[1], a.location[2] - b.location[2]
        return dx * dx + dy * dy + dz * dz <= self.near_cm * self.near_cm

    def _set_room(self, peer: _Peer, room: str) -> None:
        """1.2.26: moves `peer` into `room`: the old room's players forget it (X on its level, G from the roster) and
        it them; the new room's players learn of it (V, and J + A on its level) and it of them. M|<room>|<players>
        tells it where it is."""
        if room != peer.room:
            left = self._same_level(peer)
            for other in left:
                other.send("X|%d" % peer.id)
                peer.send("X|%d" % other.id)
            for other in self._roster(peer):
                other.send("G|%d" % peer.id)
                peer.send("G|%d" % other.id)
            peer.room = room
            log.info("peer %d (%s) is in room %s", peer.id, peer.name, "public" if not room else "<private>")
            for other in self._roster(peer):
                peer.send(self._roster_entry(other))
            self._announce(peer)
            for other in self._same_level(peer):
                other.send("J|%d|%s" % (peer.id, peer.name))
                if peer.appearance is not None:
                    other.send("A|%d|%s" % (peer.id, peer.appearance))
                peer.send("J|%d|%s" % (other.id, other.name))
                if other.appearance is not None:
                    peer.send("A|%d|%s" % (other.id, other.appearance))
            self._update_demand(left + self._same_level(peer) + [peer])  # 1.3.0: both rooms' D may change
        peer.send("M|%s|%d" % (room, len(self._roster(peer)) + 1))

    @staticmethod
    def _roster_entry(peer: _Peer) -> str:
        return "V|%d|%s|%s" % (peer.id, peer.level, peer.name)

    def _announce(self, peer: _Peer) -> None:
        entry = self._roster_entry(peer)
        for other in self._roster(peer):
            other.send(entry)

    def _same_level(self, peer: _Peer):
        if not peer.level:
            return []
        return [p for p in self._peers.values()
                if p is not peer and p.greeted and not p.closed and not p.closing and p.level == peer.level
                and p.room == peer.room]

    def _to_level(self, peer: _Peer, text: str, droppable: bool = False) -> None:
        for other in self._same_level(peer):
            other.send(text, droppable=droppable)

    def _set_level(self, peer: _Peer, level: str) -> None:
        if level == peer.level:
            return
        left = self._same_level(peer)
        for other in left:
            other.send("X|%d" % peer.id)
            peer.send("X|%d" % other.id)
        peer.level = level
        log.info("peer %d (%s) is on level %r", peer.id, peer.name, level or "<none>")
        for other in self._same_level(peer):
            other.send("J|%d|%s" % (peer.id, peer.name))
            if peer.appearance is not None:
                other.send("A|%d|%s" % (peer.id, peer.appearance))
            peer.send("J|%d|%s" % (other.id, other.name))
            if other.appearance is not None:
                peer.send("A|%d|%s" % (other.id, other.appearance))
        self._announce(peer)
        self._update_demand(left + self._same_level(peer) + [peer])  # 1.3.0: both levels' D may change

    # ----- enemy streaming (1.3.0) ----------------------------------------------------------------
    def _on_enemy(self, peer: _Peer, kind: str, rest: str, size: int) -> None:
        """B, N, O and Z. Malformed or over its cap: dropped and counted (enemy_dropped); the link stays. Nothing is
        cached: a sender resends each enemy's O itself (on D rising and every few seconds), so the relay keeps no
        per-enemy state."""
        if kind == "B":
            interest = enemy_interest(rest)
            if interest is None:
                self.enemy_dropped += 1
                return
            self._on_interest(peer, interest)
            return
        if kind == "Z":
            eid = enemy_id(rest)
            if eid is None:
                self.enemy_dropped += 1
                return
            self._to_wanting(peer, "Z|%d|%d" % (peer.id, eid))
            return
        head, bar, body = rest.partition("|")
        eid = enemy_id(head)
        if kind == "N":
            if eid is None or not bar or not body or size > MAX_ENEMY_POSE:
                self.enemy_dropped += 1
                return
            self._to_wanting(peer, "N|%d|%d|%s" % (peer.id, eid, body), droppable=True)
            return
        fields = body.split("|", 2)  # O: <class>|<name>|<blob>
        if (eid is None or not bar or len(fields) != 3 or size > MAX_ENEMY_LOOK
                or _ENEMY_WORD.fullmatch(fields[0]) is None or _ENEMY_WORD.fullmatch(fields[1]) is None):
            self.enemy_dropped += 1
            return
        self._to_wanting(peer, "O|%d|%d|%s" % (peer.id, eid, body))

    def _to_wanting(self, sender: _Peer, text: str, droppable: bool = False) -> None:
        """To the peers of the sender's level and room whose B is on; a droppable one (N) only to those within their own
        friend range of the sender (no location yet on either side: sent)."""
        for other in self._same_level(sender):
            if other.enemy_on and (not droppable or self._within(sender, other, other.friend_cm)):
                other.send(text, droppable=droppable)

    @staticmethod
    def _within(a: _Peer, b: _Peer, cm: float) -> bool:
        if a.location is None or b.location is None:
            return True
        dx, dy, dz = a.location[0] - b.location[0], a.location[1] - b.location[1], a.location[2] - b.location[2]
        return dx * dx + dy * dy + dz * dz <= cm * cm

    def _on_interest(self, peer: _Peer, interest: Tuple[bool, int, int]) -> None:
        """A well-formed B (1.3.0 review). The same as the one applied: ignored (and a changed one still waiting is
        dropped, since the latest wins). Changed: applied at once when the last one applied is a second old, else kept
        (the latest only) and applied once that second is over (tick). So flipping B many times a second changes D, and
        makes the senders around it resend their enemies' looks, at most once a second."""
        if interest == peer.interest:
            peer.interest_waiting = None
            return
        now = self._clock()
        if now - peer.interest_at >= INTEREST_EVERY:
            self._apply_interest(peer, interest, now)
        else:
            peer.interest_waiting = interest

    def _interest_waits(self, now: float) -> None:
        for peer in list(self._peers.values()):
            if peer.interest_waiting is not None and now - peer.interest_at >= INTEREST_EVERY:
                self._apply_interest(peer, peer.interest_waiting, now)

    def _apply_interest(self, peer: _Peer, interest: Tuple[bool, int, int], now: float) -> None:
        peer.interest, peer.interest_at, peer.interest_waiting = interest, now, None
        if not peer.closed and not peer.closing:
            self._set_interest(peer, *interest)

    def _set_interest(self, peer: _Peer, on: bool, friend_m: int, enemy_m: int) -> None:
        peer.enemy_on, peer.friend_cm, peer.enemy_m = on, friend_m * 100.0, enemy_m
        if on:
            self._wanting.add(peer)
        else:
            self._wanting.discard(peer)
        self._update_demand(self._same_level(peer))  # it is a receiver: the senders around it may change

    def _on_moved(self, peer: _Peer) -> None:
        """A peer's location changed: D around it is recomputed at once when its last move's recompute is a second old,
        else once that second is over (tick), so a pose stream costs at most one recompute a second per peer. Nobody
        wanting enemies: nothing to do."""
        if not self._wanting:
            return
        now = self._clock()
        if now - peer.demand_moved_at >= DEMAND_LOCATION_EVERY:
            self._recompute_moved(peer, now)
        else:
            peer.demand_moved = True

    def _demand_moves(self, now: float) -> None:
        for peer in list(self._peers.values()):
            if peer.demand_moved and now - peer.demand_moved_at >= DEMAND_LOCATION_EVERY:
                self._recompute_moved(peer, now)

    def _recompute_moved(self, peer: _Peer, now: float) -> None:
        peer.demand_moved, peer.demand_moved_at = False, now
        if self._wanting and peer.greeted and not peer.closed and not peer.closing:
            self._update_demand(self._same_level(peer) + [peer])  # it as a sender, and as a receiver of the others

    def _update_demand(self, senders) -> None:
        for sender in senders:
            self._send_demand(sender)

    def _send_demand(self, sender: _Peer) -> None:
        """D|<0|1>|<enemyM> to `sender` when it changed: 1 while a peer of its level and room has B on and is within that
        peer's friend range of it; enemyM is the largest enemy range among those peers (0 when none)."""
        ranges = [other.enemy_m for other in self._same_level(sender)
                  if other.enemy_on and self._within(sender, other, other.friend_cm)]
        demand = (True, max(ranges)) if ranges else (False, 0)
        if demand != sender.demand:
            sender.demand = demand
            sender.send("D|%d|%d" % (1 if demand[0] else 0, demand[1]))  # whole metres (1.3.0 review: was %g)

    def _close_all(self, reason: str) -> int:
        """Q|<reason> (cleaned): the session is over. The same targets as RelayRules::close_all: every
        player with a live link that was not refused or is not already closing (send() skips those),
        greeted or not (one that has not said hello yet must not reconnect either). Returns how many."""
        notice = "Q|" + clean_reason(reason)
        targets = [p for p in self._peers.values() if not p.closing and not p.closed]
        for peer in targets:
            peer.send(notice)
        return len(targets)

    def _drop(self, peer: _Peer) -> None:
        if self._peers.get(peer.address) is not peer:
            return
        del self._peers[peer.address]
        self._wanting.discard(peer)
        if peer.greeted:
            for other in self._same_level(peer):
                other.send("X|%d" % peer.id)
            for other in self._roster(peer):  # gone from the session's roster (1.2.20)
                other.send("G|%d" % peer.id)
            self._update_demand(self._same_level(peer))  # 1.3.0: a receiver gone may end the others' D
        if not peer.closed:
            self._bye(peer)
        peer.closed = True
        log.info("peer %d (%s) disconnected", peer.id, peer.name or "?")


CONFIG_NAME = "sbcoop_relay.ini"
DEFAULT_CONFIG_PATH = Path(__file__).resolve().with_name(CONFIG_NAME)
# 1.2.28: the settings file a server operator edits (also shipped beside the script); written when missing.
DEFAULT_CONFIG = """; SBCoop relay settings. Edit, save, then restart the relay.
; Lines starting with ; are notes. An option given on the command line wins over the same setting here.

[relay]
; UDP port players connect to. Empty: the panel's port (SERVER_PORT, e.g. Pterodactyl), else 25560.
; On a panel, leave it empty or use the UDP port the panel gave this server.
port =

; Address to listen on. 0.0.0.0: every network card (the usual).
host = 0.0.0.0

; Most players connected at once (1-256).
max_players = 32

; Short message players see when they connect.
motd = SBCoop relay

; Players closer than this (metres) on one level get each other's every pose and sound; further away, about one
; pose a second and no sounds (1-100000).
near_metres = 50

; yes: log every join, level change and leave (room names are never logged). no: warnings only.
verbose = no

; What "stop" on the console (and a panel's stop or restart, or SIGTERM) does.
;   restart: players are told goodbye and their games reconnect when the relay is back (an update or a restart
;            goes unnoticed but for a short wait).
;   end:     the session ends: players are told and stop reconnecting.
; Typing "end" on the console always ends the session.
stop_means = restart
"""
_CONFIG_KEYS = ("port", "host", "max_players", "motd", "near_metres", "verbose", "stop_means")
_YES = ("yes", "true", "on", "1")
_NO = ("no", "false", "off", "0")


def ensure_config(path: Path) -> bool:
    """Writes the default settings file at `path` when there is none; never overwrites one. -> whether it wrote."""
    if path.exists():
        return False
    try:
        with path.open("x", encoding="utf-8", newline="\n") as f:
            f.write(DEFAULT_CONFIG)
    except OSError:
        return False
    return True


def _read_config(path: Path, fail: Callable[[str], None]) -> Dict[str, str]:
    """The [relay] settings in `path` that have a value, by name; `fail(message)` (which exits) for anything wrong."""
    parser = configparser.ConfigParser(interpolation=None, comment_prefixes=(";", "#"), inline_comment_prefixes=None)
    try:
        with path.open(encoding="utf-8") as f:
            parser.read_file(f)
    except configparser.MissingSectionHeaderError:
        fail("%s: the settings must come after a [relay] line" % path.name)
    except (configparser.Error, OSError, UnicodeDecodeError) as e:
        fail("%s: cannot be read (%s)" % (path.name, str(e).splitlines()[0][:120]))
    if not parser.has_section("relay"):
        fail("%s: no [relay] section" % path.name)
    values = {}
    for key, value in parser.items("relay"):
        if key not in _CONFIG_KEYS:
            fail("%s: unknown setting %r (known: %s)" % (path.name, key, ", ".join(_CONFIG_KEYS)))
        if value.strip():
            values[key] = value.strip()
    return values


def parse_args(argv=None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description="SBCoop relay server (Stellar Blade co-op, UDP).",
                                     epilog="Every option can also be set in %s beside the script." % CONFIG_NAME)
    parser.add_argument("--config", default=None,
                        help="the settings file (default: %s beside this script)" % CONFIG_NAME)
    parser.add_argument("--host", default=None, help="address to bind (default 0.0.0.0)")
    parser.add_argument("--port", type=int, default=None,
                        help="UDP port (default: SERVER_PORT from the panel, e.g. Pterodactyl, else %d)" % DEFAULT_PORT)
    parser.add_argument("--near", type=float, default=None,
                        help="metres within which players get each other's every pose and sound (default %d); "
                             "further on the same level: keyframes only" % int(NEAR_CM / 100))
    parser.add_argument("--max-clients", type=int, default=None, help="maximum connected players (default 32)")
    parser.add_argument("--motd", default=None, help="short message shown to players on connect")
    parser.add_argument("--verbose", action="store_true", default=None,
                        help="log every join, level change and leave")
    parser.add_argument("--end", action="store_true", default=None,
                        help="a SIGTERM ends the session as Ctrl+C does (players are told and stop reconnecting); "
                             "without it a SIGTERM only says goodbye, so players reconnect when the relay is back")
    args = parser.parse_args(argv)

    # the settings file (1.2.28): a named one must exist; the default one is optional (main writes it when missing)
    path = Path(args.config) if args.config else DEFAULT_CONFIG_PATH
    if args.config and not path.is_file():
        parser.error("%s: not found" % path.name)
    conf = _read_config(path, parser.error) if path.is_file() else {}
    args.config_path = path

    def number(key, kind, low, high):
        text = conf.get(key)
        if text is None:
            return None
        try:
            value = kind(text)
        except ValueError:
            value = None
        if value is None or value != value or not low <= value <= high:
            parser.error("%s: %s must be a number from %s to %s (it is %r)" % (path.name, key, low, high, text))
        return value

    def choice(key, yes, no):
        text = conf.get(key)
        if text is None:
            return None
        if text.lower() in yes:
            return True
        if text.lower() in no:
            return False
        parser.error("%s: %s must be %s or %s (it is %r)" % (path.name, key, yes[0], no[0], text))
        return None

    file_port = number("port", int, 1, 65535)
    file_players = number("max_players", int, 1, 256)
    file_near = number("near_metres", float, 1, 100000)
    file_verbose = choice("verbose", _YES, _NO)
    file_end = choice("stop_means", ("end",), ("restart",))
    if args.host is None:
        args.host = conf.get("host", "0.0.0.0")
    if args.port is None:
        args.port = file_port
    if args.port is None:
        env_port = os.environ.get("SERVER_PORT", "")
        args.port = int(env_port) if env_port.isdigit() else DEFAULT_PORT
    if args.max_clients is None:
        args.max_clients = file_players if file_players is not None else 32
    if args.motd is None:
        args.motd = conf.get("motd", "SBCoop relay")
    if args.near is None:
        args.near = file_near if file_near is not None else NEAR_CM / 100.0
    if args.verbose is None:
        args.verbose = bool(file_verbose)
    if args.end is None:
        args.end = bool(file_end)
    if not 1 <= args.near <= 100000:
        parser.error("--near must be 1-100000 metres")
    if not 1 <= args.port <= 65535:
        parser.error("--port must be 1-65535")
    if not 1 <= args.max_clients <= 256:
        parser.error("--max-clients must be 1-256")
    return args


class _Shutdown:
    """How the relay stops: Ctrl+C (or SIGTERM with --end) ends the session (Q|relay shutting down, so
    players stop reconnecting); a plain SIGTERM (a restart) says only BYE, so they reconnect."""

    def __init__(self, end_on_sigterm: bool) -> None:
        self.event = asyncio.Event()
        self.grace = CLOSE_GRACE  # what an interrupt (Ctrl+C) means, also when it arrives as a cancellation
        self._end_on_sigterm = end_on_sigterm

    def interrupt(self) -> None:
        self.grace = CLOSE_GRACE
        self.event.set()

    def terminate(self) -> None:
        if not self.event.is_set():
            self.grace = CLOSE_GRACE if self._end_on_sigterm else 0.0
        self.event.set()

    def install(self, loop: asyncio.AbstractEventLoop) -> None:
        for name, handler in (("SIGINT", self.interrupt), ("SIGTERM", self.terminate)):
            sig = getattr(signal, name, None)
            if sig is None:
                continue
            try:
                loop.add_signal_handler(sig, handler)
            except (NotImplementedError, RuntimeError):
                # Windows: Ctrl+C reaches asyncio.run, which cancels _main (a cancellation means Ctrl+C);
                # SIGTERM gets a plain handler that hands it to the loop.
                if name == "SIGTERM":
                    signal.signal(sig, lambda *_: loop.call_soon_threadsafe(handler))


STOP_WORDS = ("stop", "quit", "exit")  # a restart as SIGTERM is (players reconnect); with --end, the session ends
END_WORDS = ("end",)                     # the session ends: players are told and stop reconnecting


def _watch_stdin(loop: asyncio.AbstractEventLoop, shutdown: "_Shutdown", stream=None) -> None:
    """A game panel (Pterodactyl) stops a server by typing a command on its console, for a stop and for a restart
    alike (review wf_ebd957df-5d3): 'stop' (or 'quit', 'exit') is handled as SIGTERM, so a panel restart does not end
    the session; 'end' ends it as Ctrl+C does. Runs on a thread; ends at the end of input (no console)."""
    try:
        for line in (stream if stream is not None else sys.stdin):
            word = line.strip().lower()
            if word in STOP_WORDS:
                loop.call_soon_threadsafe(shutdown.terminate)
                return
            if word in END_WORDS:
                loop.call_soon_threadsafe(shutdown.interrupt)
                return
    except (OSError, ValueError):
        return


def _stdin_watchable() -> bool:
    """Whether reading the console is safe: there is one, and (on a terminal) this process is in its foreground. A
    relay started in the background from a shell (python3 sbcoop_relay.py &) would be stopped by the terminal on its
    first read (SIGTTIN), so it does not read."""
    if sys.stdin is None or sys.stdin.closed:
        return False
    try:
        fd = sys.stdin.fileno()
        if os.isatty(fd) and hasattr(os, "tcgetpgrp") and os.tcgetpgrp(fd) != os.getpgrp():
            return False
    except (OSError, ValueError, AttributeError):
        return False
    return True


async def _main(args: argparse.Namespace) -> None:
    relay = RelayServer(args.host, args.port, args.max_clients, args.motd)
    relay.near_cm = args.near * 100.0
    await relay.start()
    log.info("settings: %s%s", args.config_path.name, getattr(args, "config_note", ""))
    log.info("SBCoop relay %s listening on UDP port %d (type stop to stop or restart, end to end the session)",
             RELAY_VERSION, relay.port)
    shutdown = _Shutdown(args.end)
    shutdown.install(asyncio.get_running_loop())
    if _stdin_watchable():
        threading.Thread(target=_watch_stdin, args=(asyncio.get_running_loop(), shutdown), daemon=True).start()
    try:
        await shutdown.event.wait()
    finally:
        await relay.stop(shutdown.grace)  # grace 0: BYE only; otherwise Q|relay shutting down first, then BYE


MIN_PYTHON = (3, 11)


def _names_config(argv) -> bool:
    return any(a == "--config" or a.startswith("--config=") for a in (sys.argv[1:] if argv is None else argv))


def main(argv=None) -> None:
    args = parse_args(argv)
    # the default settings file, written beside the script when missing (a server gets one to edit; --help exits
    # before this, and a file named with --config is never written)
    written = False if _names_config(argv) else ensure_config(DEFAULT_CONFIG_PATH)
    args.config_note = " (written with the defaults: edit it, then restart)" if written else ""
    if sys.version_info < MIN_PYTHON:
        print("warning: Python %d.%d is past end of life; use Python %d.%d or newer" % (
            sys.version_info[0], sys.version_info[1], MIN_PYTHON[0], MIN_PYTHON[1]), file=sys.stderr)
    logging.basicConfig(level=logging.INFO if args.verbose else logging.WARNING,
                        format="%(asctime)s %(levelname)s %(message)s")
    if not args.verbose:
        log.setLevel(logging.INFO)
    try:
        asyncio.run(_main(args))
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
