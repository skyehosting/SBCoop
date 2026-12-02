"""A minimal blocking SBCoop client over UDP, used by the tests to play a game client.

It speaks the real transport (relay/sbcoop_relay.py's UdpLink and handshake), so the same tests
drive the Python relay and the in-game C++ host. `loss` drops that share of outgoing and incoming
datagrams on purpose, to exercise resending and reordering."""
from __future__ import annotations

import os
import random
import socket
import struct
import time
from collections import deque
from typing import List, Optional

from relay.sbcoop_relay import (ACCEPT, CHALLENGE, PROTOCOL_VERSION, REFUSE, FrameBuffer, UdpLink, encode_frame,
                                make_connect)


class WireClient:
    """One connection to a relay, driven by its own calls (no threads)."""

    def __init__(self, port: int, host: str = "127.0.0.1", timeout: float = 3.0, loss: float = 0.0, seed: int = 1) -> None:
        self.sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        self.sock.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 4 * 1024 * 1024)
        self.sock.connect((host, port))
        self.sock_port = self.sock.getsockname()[1]
        self.sock.setblocking(False)
        self._rng = random.Random(seed)
        self._loss = loss
        self.inbox: deque = deque()
        self.frames = FrameBuffer()
        self.closed = False
        self.id: Optional[int] = None
        self.link: Optional[UdpLink] = None
        self._handshake(timeout)

    # ----- transport ---------------------------------------------------------------------------
    def _raw_send(self, datagram: bytes) -> None:
        if self._loss and self._rng.random() < self._loss:
            return
        try:
            self.sock.send(datagram)
        except OSError:
            pass

    def _handshake(self, timeout: float) -> None:
        nonce = struct.unpack(">I", os.urandom(4))[0] or 1
        cookie = 0
        deadline = time.monotonic() + timeout
        next_send = 0.0
        while time.monotonic() < deadline:
            now = time.monotonic()
            if now >= next_send:
                self.sock.send(make_connect(nonce, cookie))
                next_send = now + 0.2
            data = self._recv_one(0.02)
            if not data or len(data) < 9 or struct.unpack(">I", data[1:5])[0] != nonce:
                continue
            if data[0] == CHALLENGE:
                cookie = struct.unpack(">I", data[5:9])[0]
                next_send = 0.0
            elif data[0] == ACCEPT:
                session = struct.unpack(">I", data[5:9])[0]
                self.link = UdpLink(session, self._raw_send, time.monotonic())
                return
            elif data[0] == REFUSE:
                self.inbox.append("E|" + data[5:].decode("ascii", "replace"))
                self.closed = True
                return
        raise ConnectionError("no answer from the relay")

    def _recv_one(self, wait: float) -> Optional[bytes]:
        end = time.monotonic() + wait
        while True:
            try:
                return self.sock.recv(65536)
            except (BlockingIOError, InterruptedError):
                if time.monotonic() >= end:
                    return None
                time.sleep(0.001)
            except OSError:
                return None

    def service(self, wait: float = 0.0) -> None:
        """Sends, resends and acknowledges, and takes in what arrived, for up to `wait` seconds."""
        end = time.monotonic() + wait
        while True:
            if self.link is not None and not self.closed:
                self.link.pump(time.monotonic())
            got = False
            while True:
                data = self._recv_one(0)
                if data is None:
                    break
                got = True
                if self._loss and self._rng.random() < self._loss:
                    continue
                self._take(data)
            if time.monotonic() >= end:
                return
            if not got:
                time.sleep(0.002)

    def _take(self, data: bytes) -> None:
        if self.link is None or self.closed:
            return
        stream = bytearray()
        messages: List[bytes] = []
        if self.link.on_datagram(data, time.monotonic(), stream, messages) == "bye":
            self.closed = True
            return
        if stream:
            self.frames.feed(bytes(stream))
            while True:
                state, frame = self.frames.next()
                if state != "frame":
                    break
                self.inbox.append(frame.decode("utf-8"))
        for m in messages:
            self.inbox.append(m.decode("utf-8"))

    # ----- the test API (unchanged from the TCP client) ----------------------------------------
    def send(self, text: str) -> None:
        if self.link is not None and not self.closed:
            self.link.queue_reliable(encode_frame(text))
            self.service(0)

    def send_unreliable(self, text: str) -> None:
        if self.link is not None and not self.closed:
            self.link.send_unreliable(text.encode("utf-8"))

    def send_raw(self, data: bytes) -> None:
        """Raw bytes into the reliable stream (to test framing errors)."""
        if self.link is not None and not self.closed:
            self.link.queue_reliable(data)
            self.service(0)

    def recv(self, timeout: float = 2.0) -> Optional[str]:
        deadline = time.monotonic() + timeout
        while not self.inbox:
            if time.monotonic() >= deadline:
                return None
            self.service(0.005)
            if self.closed and not self.inbox:
                return None
        return self.inbox.popleft()

    def recv_until(self, prefix: str, timeout: float = 2.0) -> Optional[str]:
        deadline = time.monotonic() + timeout
        while True:
            msg = self.recv(max(0.0, deadline - time.monotonic()))
            if msg is None:
                return None
            if msg.startswith(prefix):
                return msg

    def drain(self, timeout: float = 0.3) -> List[str]:
        out = []
        while True:
            msg = self.recv(timeout)
            if msg is None:
                return out
            out.append(msg)

    def hello(self, name: str = "Tester") -> int:
        self.send("H|%d|%s" % (PROTOCOL_VERSION, name))
        welcome = self.recv_until("W|")
        if welcome is None:
            raise AssertionError("no welcome")
        self.id = int(welcome.split("|")[1])
        return self.id

    def is_closed(self, timeout: float = 2.0) -> bool:
        deadline = time.monotonic() + timeout
        while not self.closed and time.monotonic() < deadline:
            self.service(0.01)
        return self.closed

    def close(self) -> None:
        if self.link is not None and not self.closed:
            self.link.bye()
        self.closed = True
        try:
            self.sock.close()
        except OSError:
            pass
