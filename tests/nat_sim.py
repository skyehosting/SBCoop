"""A NAT simulator for the invite-joining tests (spec section 12), on a virtual millisecond clock.

    Router    a home router: NAT mapping endpoint-independent ("eim") or endpoint-dependent ("edm"),
              the port kept or a random one, filtering "eif" / "adf" / "apdf", an idle timeout,
              hairpin on or off, random loss each way
    Firewall  Windows Firewall on one PC: with an allow rule for the game everything inbound passes;
              without one only a datagram matching the exact 5-tuple of something the PC sent
    StunNode  a STUN server on the internet (tests/stun_server.py's StunResponder), with an alternate
              IP and port for OTHER-ADDRESS and CHANGE-REQUEST
    GateApp   an in-game host: the DLL's HostGate behind a test handle on a PC socket, and, standing in
              for RelayHost, a Python UdpLink (relay/sbcoop_relay.py) for every peer it admits
    DialerApp a joiner: the DLL's PunchDialer behind a test handle; once it is connected its socket
              hears only the host, through a Python UdpLink

Every datagram a PC socket or a STUN server sends is kept in Sim.log for the traffic checks."""
from __future__ import annotations

import heapq
import random
from dataclasses import dataclass
from typing import Callable, Dict, List, Optional, Tuple

from relay.sbcoop_relay import FrameBuffer, UdpLink, encode_frame
from tests.native_dll import Core, parse_endpoint
from tests.stun_server import StunResponder

Address = Tuple[str, int]
CONNECT, PUNCH = 0x10, 0x14


@dataclass
class Sent:
    at: int
    source: Address
    to: Address
    data: bytes


class Sim:
    """The clock, the event queue and the internet (a map from public IP to whoever owns it)."""

    def __init__(self, dll, seed: int = 1, latency_ms: int = 20, tick_ms: int = 10) -> None:
        self.dll = dll
        self.now = 0
        self.latency = latency_ms
        self.tick_ms = tick_ms
        self.rng = random.Random(seed)
        self.owners: Dict[str, object] = {}
        self.apps: List[object] = []
        self.log: List[Sent] = []
        self._queue: List[Tuple[int, int, Callable[[], None]]] = []
        self._seq = 0
        self._next_tick = 0

    def at(self, when: int, fn: Callable[[], None]) -> None:
        self._seq += 1
        heapq.heappush(self._queue, (when, self._seq, fn))

    def after(self, delay: int, fn: Callable[[], None]) -> None:
        self.at(self.now + delay, fn)

    def run_until(self, end: int) -> None:
        while True:
            due = self._queue[0][0] if self._queue else None
            if self._next_tick <= end and (due is None or self._next_tick <= due):
                self.now = self._next_tick
                for app in list(self.apps):
                    app.tick(self.now)
                self._next_tick += self.tick_ms
                continue
            if due is None or due > end:
                break
            when, _, fn = heapq.heappop(self._queue)
            self.now = when
            fn()
        self.now = end

    def run_for(self, ms: int) -> None:
        self.run_until(self.now + ms)

    def wait_for(self, predicate: Callable[[], bool], limit_ms: int, step_ms: int = 10) -> Optional[int]:
        """Runs until `predicate` holds (returns the virtual time) or `limit_ms` pass (returns None)."""
        end = self.now + limit_ms
        while self.now < end:
            if predicate():
                return self.now
            self.run_until(min(end, self.now + step_ms))
        return self.now if predicate() else None

    def internet(self, source: Address, to: Address, data: bytes) -> None:
        owner = self.owners.get(to[0])
        if owner is not None:
            self.after(self.latency, lambda: owner.from_internet(source, to, data))


class Firewall:
    def __init__(self, allow_rule: bool, timeout_ms: int = 60000) -> None:
        self.allow_rule = allow_rule
        self.timeout = timeout_ms
        self._flows: Dict[Tuple[int, Address], int] = {}
        self.dropped = 0

    def outbound(self, port: int, remote: Address, now: int) -> None:
        self._flows[(port, remote)] = now

    def inbound(self, port: int, remote: Address, now: int) -> bool:
        if self.allow_rule:
            return True
        seen = self._flows.get((port, remote))
        if seen is not None and now - seen < self.timeout:
            return True
        self.dropped += 1
        return False


class _Mapping:
    def __init__(self, inside: Address, external: int, now: int) -> None:
        self.inside = inside
        self.external = external
        self.created = now
        self.last_out = now
        self.sent_ips: Dict[str, int] = {}
        self.sent_to: Dict[Address, int] = {}


class Router:
    def __init__(self, sim: Sim, public_ip: str, lan: str, mapping: str = "eim", port_kept: bool = True,
                 filtering: str = "apdf", timeout_ms: int = 30000, hairpin: bool = False, loss: float = 0.0) -> None:
        assert mapping in ("eim", "edm") and filtering in ("eif", "adf", "apdf")
        self.sim = sim
        self.public_ip = public_ip
        self.lan = lan  # "192.168.1": a /24
        self.mapping = mapping
        self.port_kept = port_kept
        self.filtering = filtering
        self.timeout = timeout_ms
        self.hairpin = hairpin
        self.loss = loss
        self.pcs: Dict[str, "Pc"] = {}
        self._maps: Dict[tuple, _Mapping] = {}
        self._by_port: Dict[int, _Mapping] = {}
        self._rng = random.Random(sim.rng.random())
        self.dropped: Dict[str, int] = {}
        sim.owners[public_ip] = self

    @property
    def subnet(self) -> str:
        return self.lan + ".0/24"

    def _drop(self, why: str) -> None:
        self.dropped[why] = self.dropped.get(why, 0) + 1

    def _live(self, m: _Mapping) -> bool:
        return self.sim.now - m.last_out < self.timeout

    def _port_for(self, inside_port: int) -> int:
        taken = {p for p, m in self._by_port.items() if self._live(m)}
        if self.port_kept and inside_port not in taken:
            return inside_port
        while True:
            port = self._rng.randint(1024, 65535)
            if port not in taken:
                return port

    def mapping_for(self, inside: Address, to: Optional[Address] = None) -> Optional[_Mapping]:
        m = self._maps.get((inside,) if self.mapping == "eim" else (inside, to))
        return m if m is not None and self._live(m) else None

    def outbound(self, source: Address, to: Address, data: bytes) -> None:
        if self.loss and self._rng.random() < self.loss:
            return self._drop("loss")
        key = (source,) if self.mapping == "eim" else (source, to)
        m = self._maps.get(key)
        if m is None or not self._live(m):
            if m is not None:
                self._by_port.pop(m.external, None)
            m = _Mapping(source, self._port_for(source[1]), self.sim.now)
            self._maps[key] = m
            self._by_port[m.external] = m
        now = self.sim.now
        m.last_out = now
        m.sent_ips[to[0]] = now
        m.sent_to[to] = now
        outside = (self.public_ip, m.external)
        if to[0] == self.public_ip:
            if not self.hairpin:
                return self._drop("hairpin")
            self.sim.after(1, lambda: self.from_internet(outside, to, data))
            return
        self.sim.internet(outside, to, data)

    def from_internet(self, source: Address, to: Address, data: bytes) -> None:
        if self.loss and self._rng.random() < self.loss:
            return self._drop("loss")
        m = self._by_port.get(to[1])
        if m is None or not self._live(m):
            return self._drop("no mapping")
        now = self.sim.now
        if self.filtering == "adf":
            seen = m.sent_ips.get(source[0])
        elif self.filtering == "apdf":
            seen = m.sent_to.get(source)
        else:
            seen = now
        if seen is None or now - seen >= self.timeout:
            return self._drop("filtered")
        pc = self.pcs.get(m.inside[0])
        if pc is not None:
            self.sim.after(1, lambda: pc.receive(m.inside[1], source, data))


class Pc:
    """A PC with UDP sockets, behind a router (or on the internet when `router` is None)."""

    def __init__(self, sim: Sim, name: str, ip: str, router: Optional[Router] = None, firewall_rule: bool = True) -> None:
        self.sim = sim
        self.name = name
        self.ip = ip
        self.router = router
        self.firewall = Firewall(firewall_rule)
        self.sockets: Dict[int, Callable[[Address, bytes], None]] = {}
        if router is not None:
            router.pcs[ip] = self
        else:
            sim.owners[ip] = self

    def bind(self, port: int, handler: Callable[[Address, bytes], None]) -> None:
        self.sockets[port] = handler

    def send(self, port: int, to: Address, data: bytes) -> None:
        source = (self.ip, port)
        self.sim.log.append(Sent(self.sim.now, source, to, data))
        self.firewall.outbound(port, to, self.sim.now)
        if self.router is not None and to[0] in self.router.pcs:  # the same LAN
            peer = self.router.pcs[to[0]]
            self.sim.after(1, lambda: peer.receive(to[1], source, data))
        elif self.router is not None:
            self.router.outbound(source, to, data)
        else:
            self.sim.internet(source, to, data)

    def receive(self, port: int, source: Address, data: bytes) -> None:
        if not self.firewall.inbound(port, source, self.sim.now):
            return
        handler = self.sockets.get(port)
        if handler is not None:
            handler(source, data)

    def from_internet(self, source: Address, to: Address, data: bytes) -> None:
        self.receive(to[1], source, data)


class StunNode:
    def __init__(self, sim: Sim, primary: Address, alternate: Optional[Address] = None, fault: str = "none") -> None:
        self.sim = sim
        self.responder = StunResponder(primary, alternate, fault)
        for ip in {primary[0]} | ({alternate[0]} if alternate else set()):
            sim.owners[ip] = self

    def from_internet(self, source: Address, to: Address, data: bytes) -> None:
        if to not in self.responder.addresses():
            return
        for reply_from, answer in self.responder.respond(data, source, to):
            self.sim.log.append(Sent(self.sim.now, reply_from, source, answer))
            self.sim.internet(reply_from, source, answer)


class _LinkEnd:
    """One side of an established link: a Python UdpLink and what arrived on it."""

    def __init__(self, session: int, send: Callable[[bytes], None], now_ms: int) -> None:
        self.link = UdpLink(session, send, now_ms / 1000.0)
        self.frames = FrameBuffer()
        self.received: List[str] = []
        self.closed = False

    def take(self, data: bytes, now_ms: int) -> None:
        stream, messages = bytearray(), []
        if self.link.on_datagram(data, now_ms / 1000.0, stream, messages) == "bye":
            self.closed = True
            return
        if stream:
            self.frames.feed(bytes(stream))
            while True:
                state, frame = self.frames.next()
                if state != "frame":
                    break
                self.received.append(frame.decode("utf-8"))
        self.received.extend(m.decode("utf-8") for m in messages)

    def send(self, text: str) -> None:
        self.link.queue_reliable(encode_frame(text))


class GateApp:
    """An in-game host on `pc`:`port`: HostGate for everything that is not an established link."""

    def __init__(self, sim: Sim, pc: Pc, port: int, config: Dict[str, object], keepalive_answers: bool = True) -> None:
        self.sim, self.pc, self.port = sim, pc, port
        self.core = Core(sim.dll, "gate", dict(config, port=port), sim.now)
        self.links: Dict[Address, _LinkEnd] = {}
        self.events: List[Tuple[int, str]] = []
        self.keepalive_answers = keepalive_answers
        pc.bind(port, self._receive)
        sim.apps.append(self)
        self._flush()

    def _receive(self, source: Address, data: bytes) -> None:
        end = self.links.get(source)
        if data and data[0] != CONNECT and end is not None:
            before = len(end.received)
            end.take(data, self.sim.now)
            if self.keepalive_answers:
                for text in end.received[before:]:
                    if text == "K":
                        end.send("K")
            return
        self.core.input(source, data, self.sim.now)
        self._flush()

    def _flush(self) -> None:
        for to, data in self.core.outputs():
            self.pc.send(self.port, to, data)
        for event in self.core.events():
            self.events.append((self.sim.now, event))
            if event.startswith("joined|"):
                _, where, session, _nonce, _player, _trust = event.split("|")
                peer = parse_endpoint(where)
                self.links[peer] = _LinkEnd(int(session), lambda d, p=peer: self.pc.send(self.port, p, d), self.sim.now)

    def tick(self, now: int) -> None:
        self.core.tick(now)
        self._flush()
        for end in self.links.values():
            if not end.closed:
                end.link.pump(now / 1000.0)

    def command(self, text: str) -> str:
        out = self.core.command(text, self.sim.now)
        self._flush()
        return out

    def info(self) -> Dict[str, str]:
        return self.core.info(self.sim.now)

    def invite(self, new: bool = False) -> str:
        return self.command("invite new" if new else "invite").split("|")[0]

    def event_texts(self, prefix: str) -> List[str]:
        return [e for _, e in self.events if e.startswith(prefix)]

    def close(self) -> None:
        if self in self.sim.apps:
            self.sim.apps.remove(self)
        self.pc.sockets.pop(self.port, None)
        self.core.close()


class CheckApp:
    """The network check alone (the DLL's MappingMonitor, core "check") on `pc`:`port`."""

    def __init__(self, sim: Sim, pc: Pc, port: int, config: Dict[str, object]) -> None:
        self.sim, self.pc, self.port = sim, pc, port
        self.core = Core(sim.dll, "check", dict(config, port=port), sim.now)
        self.events: List[Tuple[int, str]] = []
        pc.bind(port, self._receive)
        sim.apps.append(self)
        self._flush()

    def _receive(self, source: Address, data: bytes) -> None:
        self.core.input(source, data, self.sim.now)
        self._flush()

    def _flush(self) -> None:
        for to, data in self.core.outputs():
            self.pc.send(self.port, to, data)
        self.events.extend((self.sim.now, e) for e in self.core.events())

    def tick(self, now: int) -> None:
        self.core.tick(now)
        self._flush()

    def command(self, text: str) -> str:
        out = self.core.command(text, self.sim.now)
        self._flush()
        return out

    def info(self) -> Dict[str, str]:
        return self.core.info(self.sim.now)

    def close(self) -> None:
        if self in self.sim.apps:
            self.sim.apps.remove(self)
        self.core.close()


class DialerApp:
    """A joiner on `pc`:`port` dialing an invite: PunchDialer until connected, then a UdpLink to the host."""

    def __init__(self, sim: Sim, pc: Pc, port: int, config: Dict[str, object], keepalive_ms: int = 0) -> None:
        self.sim, self.pc, self.port = sim, pc, port
        self.core = Core(sim.dll, "dialer", dict(config, port=port), sim.now)
        self.end: Optional[_LinkEnd] = None
        self.host: Optional[Address] = None
        self.connected_at: Optional[int] = None
        self.last_info: Dict[str, str] = {}
        self.keepalive_ms = keepalive_ms
        self._next_keepalive = 0
        pc.bind(port, self._receive)
        sim.apps.append(self)
        self._flush()

    @property
    def connected(self) -> bool:
        return self.end is not None

    def _receive(self, source: Address, data: bytes) -> None:
        if self.end is not None:
            if source == self.host:  # the socket is connect()ed to the host now
                self.end.take(data, self.sim.now)
            return
        self.core.input(source, data, self.sim.now)
        self._flush()

    def _flush(self) -> None:
        for to, data in self.core.outputs():
            self.pc.send(self.port, to, data)

    def tick(self, now: int) -> None:
        if self.end is None:
            self.core.tick(now)
            self._flush()
            self.last_info = self.core.info(now)
            if self.last_info.get("phase") == "connected":
                self.host = parse_endpoint(self.last_info["host"])
                host = self.host
                self.end = _LinkEnd(int(self.last_info["session"]), lambda d: self.pc.send(self.port, host, d), now)
                self.connected_at = now
                self._next_keepalive = now
            return
        if self.keepalive_ms and now >= self._next_keepalive:
            self.end.send("K")
            self._next_keepalive = now + self.keepalive_ms
        self.end.link.pump(now / 1000.0)

    def info(self) -> Dict[str, str]:
        return self.last_info if self.end is not None else self.core.info(self.sim.now)

    def close(self) -> None:
        if self in self.sim.apps:
            self.sim.apps.remove(self)
        self.pc.sockets.pop(self.port, None)
        self.core.close()
