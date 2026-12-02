"""A STUN server for the tests: RFC 5389 Binding with the RFC 5780 attributes (OTHER-ADDRESS,
RESPONSE-ORIGIN, CHANGE-REQUEST), and fault modes.

StunResponder builds the answers; it is written from the RFCs independently of the DLL, so the DLL's
parser and probe are checked against it rather than against themselves. FakeStunServer serves it on
real UDP sockets on 127.0.0.1 (primary) and 127.0.0.2 (alternate IP), each on two ports, so a
CHANGE-REQUEST is answered from the address it asks for. tests/nat_sim.py serves the same responder
on simulated addresses."""
from __future__ import annotations

import os
import select
import socket
import struct
import threading
from typing import List, Optional, Tuple

Address = Tuple[str, int]

MAGIC = 0x2112A442
BINDING_REQUEST, BINDING_SUCCESS, BINDING_ERROR = 0x0001, 0x0101, 0x0111
MAPPED_ADDRESS, CHANGE_REQUEST, CHANGED_ADDRESS, ERROR_CODE = 0x0001, 0x0003, 0x0005, 0x0009
XOR_MAPPED_ADDRESS, SOFTWARE, RESPONSE_ORIGIN, OTHER_ADDRESS = 0x0020, 0x8022, 0x802B, 0x802C
CHANGE_IP, CHANGE_PORT = 0x04, 0x02


def attribute(kind: int, value: bytes) -> bytes:
    """One attribute: type, length (without padding), value, padding to 4 bytes."""
    return struct.pack(">HH", kind, len(value)) + value + b"\0" * (-len(value) % 4)


def address_value(address: Address, xor_with: Optional[bytes] = None) -> bytes:
    """MAPPED-ADDRESS layout (IPv4); XOR-MAPPED-ADDRESS when `xor_with` is the 16 bytes cookie + txid."""
    port = address[1]
    ip = socket.inet_aton(address[0])
    if xor_with is not None:
        port ^= MAGIC >> 16
        ip = bytes(a ^ b for a, b in zip(ip, xor_with[:4]))
    return struct.pack(">BBH", 0, 1, port) + ip


def message(kind: int, txid: bytes, attributes: bytes, length: Optional[int] = None) -> bytes:
    return struct.pack(">HHI", kind, len(attributes) if length is None else length, MAGIC) + txid + attributes


def binding_request(txid: bytes, change: int = 0) -> bytes:
    body = attribute(CHANGE_REQUEST, struct.pack(">I", change)) if change else b""
    return message(BINDING_REQUEST, txid, body)


def binding_success(txid: bytes, mapped: Address, other: Optional[Address] = None, origin: Optional[Address] = None,
                    xor: bool = True, plain: bool = True, extra: bytes = b"") -> bytes:
    body = b""
    if xor:
        body += attribute(XOR_MAPPED_ADDRESS, address_value(mapped, struct.pack(">I", MAGIC) + txid))
    if plain:
        body += attribute(MAPPED_ADDRESS, address_value(mapped))
    if origin is not None:
        body += attribute(RESPONSE_ORIGIN, address_value(origin))
    if other is not None:
        body += attribute(OTHER_ADDRESS, address_value(other))
    return message(BINDING_SUCCESS, txid, body + extra)


def binding_error(txid: bytes, code: int, reason: bytes = b"") -> bytes:
    value = struct.pack(">HBB", 0, code // 100, code % 100) + reason
    return message(BINDING_ERROR, txid, attribute(ERROR_CODE, value))


def parse_request(data: bytes) -> Optional[Tuple[bytes, int]]:
    """(transaction id, CHANGE-REQUEST flags) of a Binding request, or None."""
    if len(data) < 20 or len(data) > 548:
        return None
    kind, length, magic = struct.unpack(">HHI", data[:8])
    if kind != BINDING_REQUEST or magic != MAGIC or length != len(data) - 20 or length % 4:
        return None
    txid, change, offset = data[8:20], 0, 20
    while offset + 4 <= len(data):
        attr, size = struct.unpack(">HH", data[offset:offset + 4])
        if offset + 4 + size > len(data):
            return None
        if attr == CHANGE_REQUEST and size == 4:
            change = struct.unpack(">I", data[offset + 4:offset + 8])[0]
        offset += 4 + size + (-size % 4)
    return txid, change


class StunResponder:
    """Answers Binding requests for a server at `primary`, with an alternate address (`alternate`:
    other IP and other port) for RFC 5780, or None for a plain RFC 5389 server.

    fault: "none"; "silent" (never answers); "garbage" (not STUN); "wrong_txid"; "no_xor" (MAPPED-ADDRESS
    only); "no_other" (no OTHER-ADDRESS); "ignore_change" (change requests answered from the address they
    reached); "error_change" (420 for change requests); "drop_change" (change requests unanswered);
    "oversize" (longer than 548 bytes); "bad_length" (length field wrong); "bad_mapped" (0.0.0.0:0);
    "ipv6_only" (an IPv6 XOR-MAPPED-ADDRESS only). `mapped` replaces the reported address when set."""

    def __init__(self, primary: Address, alternate: Optional[Address] = None, fault: str = "none",
                 mapped: Optional[Address] = None) -> None:
        self.primary = primary
        self.alternate = alternate
        self.fault = fault
        self.mapped = mapped
        self.requests: List[Tuple[Address, Address, int]] = []  # (where it arrived, source, change flags)

    def addresses(self) -> List[Address]:
        if self.alternate is None:
            return [self.primary]
        (ip1, p1), (ip2, p2) = self.primary, self.alternate
        return [(ip1, p1), (ip1, p2), (ip2, p1), (ip2, p2)]

    def _other(self, local: Address) -> Optional[Address]:
        if self.alternate is None:
            return None
        (ip1, p1), (ip2, p2) = self.primary, self.alternate
        return (ip2 if local[0] == ip1 else ip1, p2 if local[1] == p1 else p1)

    def respond(self, data: bytes, source: Address, local: Address) -> List[Tuple[Address, bytes]]:
        """The answers to one datagram that reached `local` from `source`: [(send from, bytes)]."""
        request = parse_request(data)
        if request is None:
            return []
        txid, change = request
        self.requests.append((local, source, change))
        fault = self.fault
        if fault == "silent" or (change and fault == "drop_change"):
            return []
        if fault == "garbage":
            return [(local, os.urandom(40))]
        if fault == "wrong_txid":
            txid = bytes(b ^ 0xFF for b in txid)
        if change and fault == "error_change":
            return [(local, binding_error(txid, 420, b"Unknown Attribute"))]
        reply_from = local
        if change and fault != "ignore_change":
            if self.alternate is None:
                return [(local, binding_error(txid, 420, b"Unknown Attribute"))]
            other = self._other(local)
            reply_from = (other[0] if change & CHANGE_IP else local[0], other[1] if change & CHANGE_PORT else local[1])
        mapped = self.mapped or source
        if fault == "bad_mapped":
            mapped = ("0.0.0.0", 0)
        other = None if fault == "no_other" else self._other(local)
        if fault == "ipv6_only":
            value = struct.pack(">BBH", 0, 2, mapped[1] ^ (MAGIC >> 16)) + os.urandom(16)
            return [(reply_from, message(BINDING_SUCCESS, txid, attribute(XOR_MAPPED_ADDRESS, value)))]
        extra = attribute(SOFTWARE, b"sbcoop-test")
        if fault == "oversize":
            extra += attribute(0x8050, b"x" * 560)
        answer = binding_success(txid, mapped, other=other, origin=reply_from, xor=fault != "no_xor", extra=extra)
        if fault == "bad_length":
            answer = answer[:2] + struct.pack(">H", len(answer) - 20 + 4) + answer[4:]
        return [(reply_from, answer)]


class FakeStunServer:
    """StunResponder on real UDP: primary 127.0.0.1:p1, alternate 127.0.0.2:p2 (both IPs on both ports).
    `rfc5780=False` serves only the primary address (a plain server without OTHER-ADDRESS)."""

    def __init__(self, fault: str = "none", rfc5780: bool = True, mapped: Optional[Address] = None) -> None:
        self._sockets: List[Tuple[socket.socket, Address]] = []
        for _attempt in range(20):
            try:
                self._bind(rfc5780)
                break
            except OSError:
                self._close_sockets()
        else:
            raise RuntimeError("could not bind the fake STUN server")
        self.responder = StunResponder(self.primary, self.alternate, fault, mapped)
        self._stop = threading.Event()
        self._thread = threading.Thread(target=self._serve, daemon=True)
        self._thread.start()

    def _open(self, address: Address) -> socket.socket:
        s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        s.bind(address)
        self._sockets.append((s, s.getsockname()))
        return s

    def _bind(self, rfc5780: bool) -> None:
        p1 = self._open(("127.0.0.1", 0)).getsockname()[1]
        self.primary: Address = ("127.0.0.1", p1)
        self.alternate: Optional[Address] = None
        if rfc5780:
            p2 = self._open(("127.0.0.1", 0)).getsockname()[1]
            self._open(("127.0.0.2", p1))
            self._open(("127.0.0.2", p2))
            self.alternate = ("127.0.0.2", p2)

    def _close_sockets(self) -> None:
        for s, _ in self._sockets:
            s.close()
        self._sockets = []

    @property
    def requests(self) -> List[Tuple[Address, Address, int]]:
        return self.responder.requests

    def _serve(self) -> None:
        by_address = {address: s for s, address in self._sockets}
        while not self._stop.is_set():
            try:
                ready, _, _ = select.select([s for s, _ in self._sockets], [], [], 0.05)
            except (OSError, ValueError):
                return
            for s in ready:
                try:
                    data, source = s.recvfrom(2048)
                except OSError:
                    continue
                for reply_from, answer in self.responder.respond(data, source, s.getsockname()):
                    out = by_address.get(reply_from)
                    if out is not None:
                        try:
                            out.sendto(answer, source)
                        except OSError:
                            pass

    def close(self) -> None:
        self._stop.set()
        self._thread.join(2)
        self._close_sockets()
