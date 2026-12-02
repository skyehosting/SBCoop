"""STUN (spec 1.2.0 sections 1 and 5): the DLL's bounded parser, the probe's demux (what is STUN on a
socket), the network check's mapping and filtering verdicts through simulated routers, the 5-minute
recheck that needs two agreeing answers from the same server, and the check against a real UDP
FakeStunServer on 127.0.0.1 / 127.0.0.2.

The answers come from tests/stun_server.py, written from the RFCs independently of the DLL."""
from __future__ import annotations

import ctypes
import random
import socket
import struct
import time
import unittest
from typing import Dict, List, Optional, Tuple

from tests import native_dll
from tests.nat_sim import CheckApp, Pc, Router, Sim, StunNode
from tests.native_dll import Core
from tests.stun_server import (CHANGED_ADDRESS, MAGIC, MAPPED_ADDRESS, SOFTWARE, XOR_MAPPED_ADDRESS, FakeStunServer,
                               address_value, attribute, binding_error, binding_request, binding_success, message,
                               parse_request, BINDING_SUCCESS)

DLL = native_dll.load()
needs_cores = unittest.skipIf(DLL is None or not hasattr(DLL, "sbcoop_c_core_new"),
                              "native/build/SBCoopNet.dll with the 1.2.0 cores not built")

RESULTS = {0: "ok", 1: "not_stun", 2: "malformed", 3: "not_binding_response", 4: "no_address", 5: "bad_address"}
TXID = bytes(range(1, 13))
S1, S2 = ("192.0.2.1", 3478), ("192.0.2.2", 3478)
C, CA = ("192.0.2.10", 3478), ("192.0.2.11", 3479)
SERVERS = "192.0.2.1:3478=s1,192.0.2.2:3478=s2"
CHANGE = "192.0.2.10:3478=c1"


def parse(data: bytes) -> Tuple[str, Dict[str, str]]:
    out = ctypes.create_string_buffer(512)
    r = DLL.sbcoop_c_stun_parse(data, len(data), out, len(out))
    return RESULTS[r], dict(item.split("=", 1) for item in out.value.decode().split(" "))


def requests_of(core: Core) -> List[Tuple[Tuple[str, int], bytes, int]]:
    """(to, transaction id, change flags) of each Binding request the core sent."""
    out = []
    for to, data in core.outputs():
        request = parse_request(data)
        if request is not None:
            out.append((to, request[0], request[1]))
    return out


@needs_cores
class StunParserTest(unittest.TestCase):
    MAPPED = ("203.0.113.5", 51000)

    def test_request_builder(self):
        out = ctypes.create_string_buffer(64)
        n = DLL.sbcoop_c_stun_request(TXID, 0, out, 64)
        self.assertEqual(out.raw[:n], binding_request(TXID))
        n = DLL.sbcoop_c_stun_request(TXID, 6, out, 64)
        self.assertEqual((n, parse_request(out.raw[:n])), (28, (TXID, 6)), "CHANGE-REQUEST change IP and port")

    def test_xor_mapped_address(self):
        result, f = parse(binding_success(TXID, self.MAPPED, plain=False))
        self.assertEqual((result, f["success"], f["mapped"], f["txid"]), ("ok", "1", "203.0.113.5:51000", TXID.hex()))

    def test_xor_mapped_wins_over_mapped(self):
        cookie_txid = struct.pack(">I", MAGIC) + TXID
        body = attribute(MAPPED_ADDRESS, address_value(("198.51.100.1", 1))) + \
            attribute(XOR_MAPPED_ADDRESS, address_value(self.MAPPED, cookie_txid))
        self.assertEqual(parse(message(BINDING_SUCCESS, TXID, body))[1]["mapped"], "203.0.113.5:51000")

    def test_mapped_address_alone(self):
        self.assertEqual(parse(binding_success(TXID, self.MAPPED, xor=False))[1]["mapped"], "203.0.113.5:51000")

    def test_other_address_and_response_origin(self):
        _, f = parse(binding_success(TXID, self.MAPPED, other=CA, origin=C))
        self.assertEqual((f["other"], f["origin"]), ("192.0.2.11:3479", "192.0.2.10:3478"))

    def test_rfc3489_changed_address_stands_in_for_other_address(self):
        body = attribute(XOR_MAPPED_ADDRESS, address_value(self.MAPPED, struct.pack(">I", MAGIC) + TXID)) + \
            attribute(CHANGED_ADDRESS, address_value(CA))
        self.assertEqual(parse(message(BINDING_SUCCESS, TXID, body))[1]["other"], "192.0.2.11:3479")

    def test_error_response(self):
        result, f = parse(binding_error(TXID, 420, b"Unknown Attribute"))
        self.assertEqual((result, f["success"], f["error"]), ("ok", "0", "420"))

    def test_what_is_not_stun(self):
        good = binding_success(TXID, self.MAPPED)
        cases = {
            "too short": good[:19], "empty": b"", "top bits set": bytes([good[0] | 0x80]) + good[1:],
            "no magic cookie": good[:4] + b"\0\0\0\0" + good[8:],
            "length field too long": good[:2] + struct.pack(">H", len(good) - 16) + good[4:],
            "length not a multiple of 4": good + b"\0\0",
            "over 548 bytes": binding_success(TXID, self.MAPPED, extra=attribute(0x8050, b"x" * 540)),
            "a DATA packet": bytes([0x01]) + struct.pack(">II", 777, 1) + b"x" * 40,
        }
        for name, data in cases.items():
            self.assertEqual(parse(data)[0], "not_stun", name)

    def test_malformed(self):
        past_end = message(BINDING_SUCCESS, TXID, struct.pack(">HH", XOR_MAPPED_ADDRESS, 8) + b"\0" * 4)
        short = message(BINDING_SUCCESS, TXID, attribute(XOR_MAPPED_ADDRESS, b"\0\x01\x00\x00\x00\x00\x00"))
        family = message(BINDING_SUCCESS, TXID, attribute(XOR_MAPPED_ADDRESS, b"\0\x03" + b"\0" * 6))
        for name, data in (("past the end", past_end), ("7-byte address", short), ("unknown family", family)):
            self.assertEqual(parse(data)[0], "malformed", name)

    def test_unusable_mapped_addresses(self):
        for mapped in [("0.0.0.0", 3478), ("0.1.2.3", 3478), ("224.1.2.3", 3478), ("239.255.255.250", 1900),
                       ("255.255.255.255", 3478), ("203.0.113.5", 0)]:
            self.assertEqual(parse(binding_success(TXID, mapped))[0], "bad_address", mapped)

    def test_no_address(self):
        v6 = attribute(XOR_MAPPED_ADDRESS, struct.pack(">BBH", 0, 2, 1) + b"\x20" * 16)
        self.assertEqual(parse(message(BINDING_SUCCESS, TXID, v6))[0], "no_address", "IPv6 only (not in 1.2.0)")
        self.assertEqual(parse(message(BINDING_SUCCESS, TXID, attribute(SOFTWARE, b"x")))[0], "no_address")

    def test_unknown_attributes_are_skipped(self):
        extra = attribute(0x7FFF, b"abc") + attribute(SOFTWARE, b"server") + attribute(0x8028, b"\0\0\0\0")
        result, f = parse(binding_success(TXID, self.MAPPED, extra=extra))
        self.assertEqual((result, f["mapped"]), ("ok", "203.0.113.5:51000"))

    def test_a_request_is_not_an_answer(self):
        self.assertEqual(parse(binding_request(TXID))[0], "not_binding_response")

    def test_fuzzed_answers_never_crash(self):
        rng = random.Random(5389)
        good = binding_success(TXID, self.MAPPED, other=CA, origin=C, extra=attribute(SOFTWARE, b"fuzz"))
        for _ in range(5000):
            data = bytearray(good)
            for _ in range(rng.randrange(1, 6)):
                choice = rng.randrange(4)
                if choice == 0:
                    data[rng.randrange(len(data))] = rng.randrange(256)
                elif choice == 1:
                    del data[rng.randrange(len(data)):]
                elif choice == 2 and len(data) > 24:
                    at = rng.randrange(20, len(data) - 3)
                    data[at:at + 2] = struct.pack(">H", rng.choice([0, 1, 3, 4, 8, 20, 0xFFFF]))
                else:
                    data[2:4] = struct.pack(">H", max(0, len(data) - 20))
                if not data:
                    break
            self.assertIn(parse(bytes(data))[0], RESULTS.values())


class _Scripted:
    """A "check" core driven by hand on a virtual clock, answering its requests from the test."""

    def __init__(self, test: unittest.TestCase, servers: str = "192.0.2.1:3478", change: str = "", filtering: int = 0,
                 adapter_ips: str = "") -> None:
        self.now = 0
        self.core = Core(DLL, "check", {"stun": servers, "stun_change": change, "port": 25562, "filtering": filtering,
                                        "adapter_ips": adapter_ips, "seed": 5}, self.now)
        test.addCleanup(self.core.close)
        self.pending = requests_of(self.core)

    def advance(self, ms: int, step: int = 10) -> None:
        end = self.now + ms
        while self.now < end:
            self.now = min(end, self.now + step)
            self.core.tick(self.now)
            self.pending += requests_of(self.core)

    def answer(self, request, source=None, mapped=("203.0.113.60", 25562), other=None) -> bool:
        to, txid, _change = request
        return self.core.input(source or to, binding_success(txid, mapped, other=other), self.now)

    def events(self) -> List[str]:
        return self.core.events()


@needs_cores
class StunDemuxTest(unittest.TestCase):
    """A datagram is STUN only from a server we asked (or its answer address for a change request), with
    the magic cookie and an outstanding transaction id; everything else is left to the caller."""

    def test_the_answer_from_the_server_is_consumed(self):
        s = _Scripted(self)
        (request,) = s.pending
        self.assertEqual(request[0], ("192.0.2.1", 3478))
        self.assertTrue(s.answer(request))
        s.advance(10)
        self.assertEqual(s.events(), ["announce|4|203.0.113.60:25562|192.0.2.1:3478"], "one server: port kept, mapping unknown")

    def test_the_right_id_from_anyone_else_is_not_stun(self):
        s = _Scripted(self)
        (request,) = s.pending
        self.assertFalse(s.answer(request, source=("192.0.2.99", 3478)))
        self.assertFalse(s.answer(request, source=("192.0.2.1", 3479)), "the server's IP on another port")
        s.advance(10)
        self.assertEqual(s.events(), [])

    def test_no_cookie_or_an_unknown_id_is_not_stun(self):
        s = _Scripted(self)
        (request,) = s.pending
        answer = binding_success(request[1], ("203.0.113.60", 25562))
        self.assertFalse(s.core.input(request[0], answer[:4] + b"\x21\x12\xa4\x43" + answer[8:], s.now))
        self.assertFalse(s.core.input(request[0], binding_success(bytes(12), ("203.0.113.60", 25562)), s.now))
        self.assertFalse(s.core.input(request[0], bytes([1]) + struct.pack(">II", 5, 1) + b"data", s.now), "DATA")
        oversize = binding_success(request[1], ("203.0.113.60", 25562), extra=attribute(0x8050, b"x" * 540))
        self.assertFalse(s.core.input(request[0], oversize, s.now), "over 548 bytes")

    def test_a_late_copy_is_consumed_without_a_second_announcement(self):
        s = _Scripted(self)
        (request,) = s.pending
        self.assertTrue(s.answer(request))
        s.advance(10)
        self.assertTrue(s.answer(request))
        s.advance(10)
        self.assertEqual(len(s.events()), 1)

    def test_resends_then_gives_up(self):
        s = _Scripted(self)
        s.advance(3000)
        sent = [r for r in s.pending]
        self.assertEqual(len(sent), 3, "sent at 0, 500 and 1500 ms")
        self.assertEqual(len({r[1] for r in sent}), 1, "one transaction")
        self.assertEqual(s.events(), ["failure|no STUN server answered"])
        info = s.core.info(s.now)
        self.assertEqual((info["known"], info["flags"], info["state"]), ("0", "8", "failed"), "LAN only")

    def test_resend_times(self):
        s = _Scripted(self)
        times = [0]
        for _ in range(300):
            s.advance(10)
            if len(s.pending) > len(times):
                times.append(s.now)
        self.assertEqual(times, [0, 500, 1500])

    def test_a_change_request_answered_from_the_server_itself_is_refused(self):
        s = _Scripted(self, servers="192.0.2.1:3478,192.0.2.2:3478", change="192.0.2.10:3478", filtering=1)
        for request in list(s.pending):
            other = CA if request[0] == C else None
            self.assertTrue(s.answer(request, other=other))
        s.pending = []
        s.advance(10)
        changes = [r for r in s.pending if r[2]]
        self.assertEqual(sorted(r[2] for r in changes), [2, 6], "change port, change IP and port")
        for request in changes:  # a server that ignores CHANGE-REQUEST answers from where it was asked
            self.assertTrue(s.answer(request, source=C))
        s.advance(10)
        info = s.core.info(s.now)
        self.assertEqual(int(info["flags"]) >> 4, 0, "filtering unknown, never 'address and port'")

    def test_a_stopped_check_takes_nothing(self):
        s = _Scripted(self)
        (request,) = s.pending
        s.core.command("stop", s.now)
        self.assertFalse(s.answer(request))


def measure(mapping: str = "eim", port_kept: bool = True, filtering: str = "apdf", firewall: bool = True,
            public_pc: bool = False, faults: Optional[Dict[str, str]] = None, servers: str = SERVERS,
            change: str = CHANGE, full: int = 1, run_ms: int = 8000) -> Tuple[Sim, CheckApp, Optional[Router]]:
    faults = faults or {}
    sim = Sim(DLL, seed=11)
    StunNode(sim, S1, fault=faults.get("s1", "none"))
    StunNode(sim, S2, fault=faults.get("s2", "none"))
    StunNode(sim, C, None if faults.get("c") == "plain" else CA, fault=faults.get("c", "none").replace("plain", "none"))
    router = None
    if public_pc:
        pc = Pc(sim, "pc", "198.51.100.77", None, firewall)
    else:
        router = Router(sim, "198.51.100.20", "192.168.1", mapping, port_kept, filtering)
        pc = Pc(sim, "pc", "192.168.1.10", router, firewall)
    app = CheckApp(sim, pc, 25562, {"stun": servers, "stun_change": change, "filtering": full,
                                    "adapter_ips": pc.ip, "seed": 3})
    sim.run_for(run_ms)
    return sim, app, router


@needs_cores
class MappingAndFilteringTest(unittest.TestCase):
    """Spec section 5 through simulated routers: two servers, the same socket; CHANGE-REQUEST."""

    def test_endpoint_independent_mapping_with_each_filtering(self):
        for filtering, bits in (("eif", 1), ("adf", 2), ("apdf", 3)):
            _, app, _ = measure(filtering=filtering)
            info = app.info()
            self.assertEqual(int(info["flags"]), 1 | 4 | bits << 4, filtering)
            self.assertEqual((info["public"], info["servers"]), ("198.51.100.20:25562", "s1,s2"))

    def test_endpoint_dependent_mapping(self):
        _, app, _ = measure(mapping="edm", port_kept=False)
        self.assertEqual(int(app.info()["flags"]) & 0x07, 2, "dependent, port not kept")

    def test_independent_mapping_without_the_port(self):
        _, app, _ = measure(port_kept=False)
        self.assertEqual(int(app.info()["flags"]) & 0x07, 1)

    def test_no_nat(self):
        _, app, _ = measure(public_pc=True)
        self.assertEqual(int(app.info()["flags"]), 3 | 4 | 1 << 4, "a public address: no NAT, nothing filtered")

    def test_windows_firewall_without_a_rule_filters_like_address_and_port(self):
        _, app, _ = measure(public_pc=True, firewall=False)
        self.assertEqual(int(app.info()["flags"]) >> 4, 3, "why the game needs its inbound rule")

    def test_one_server_tells_the_address_but_not_the_mapping(self):
        _, app, _ = measure(faults={"s2": "silent"})
        info = app.info()
        self.assertEqual((int(info["flags"]) & 0x07, info["public"]), (4, "198.51.100.20:25562"))

    def test_two_servers_on_one_ip_do_not_tell_the_mapping(self):
        sim = Sim(DLL, seed=11)
        StunNode(sim, S1, ("192.0.2.1", 3479))
        router = Router(sim, "198.51.100.20", "192.168.1", "edm", False, "eif")
        app = CheckApp(sim, Pc(sim, "pc", "192.168.1.10", router), 25562,
                       {"stun": "192.0.2.1:3478,192.0.2.1:3479", "filtering": 0, "seed": 3})
        sim.run_for(5000)
        self.assertEqual(int(app.info()["flags"]) & 0x03, 0, "mapping unknown")

    def test_no_answer_at_all(self):
        _, app, _ = measure(faults={"s1": "silent", "s2": "silent", "c": "silent"})
        self.assertEqual([e for _, e in app.events], ["failure|no STUN server answered"])
        self.assertEqual(app.info()["flags"], "8")

    def test_filtering_stays_unknown_without_a_usable_change_server(self):
        for fault in ("plain", "ignore_change", "error_change", "no_other"):
            _, app, _ = measure(faults={"c": fault})
            self.assertEqual(int(app.info()["flags"]) >> 4, 0, fault)

    def test_the_answers_arrive_with_the_checks_own_timing(self):
        sim, app, _ = measure(run_ms=0)
        sim.run_for(200)
        self.assertEqual(app.events, [], "the filtering test is not over yet: nothing announced")
        sim.run_for(3000)
        (at, event), = app.events
        self.assertTrue(event.startswith("announce|53|"), event)
        self.assertLess(at, 3000, "done within the 2.5 s of the change requests")

    def test_a_full_check_on_demand(self):
        sim, app, _ = measure(full=0)
        self.assertEqual(int(app.info()["flags"]) >> 4, 0, "the first check measured the mapping only")
        self.assertEqual(app.command("check"), "1")
        self.assertEqual(app.info()["state"], "running")
        sim.run_for(4000)
        info = app.info()
        self.assertEqual((info["state"], int(info["flags"]) >> 4), ("done", 3))
        self.assertIn("filtering address and port", info["summary"])
        self.assertNotIn("198.51.100.20", info["summary"], "the summary masks the address")


@needs_cores
class RecheckTest(unittest.TestCase):
    """A recheck every 5 min; a changed answer is announced only when a second answer from the same
    server agrees (spec section 4), and each server is compared only with its own earlier answers."""

    def setUp(self) -> None:
        self.sim = Sim(DLL, seed=21)
        self.s1 = StunNode(self.sim, S1)
        self.s2 = StunNode(self.sim, S2)
        self.router = Router(self.sim, "198.51.100.20", "192.168.1", "eim", True, "eif", timeout_ms=600000)
        self.app = CheckApp(self.sim, Pc(self.sim, "pc", "192.168.1.10", self.router), 25562,
                            {"stun": SERVERS, "filtering": 0, "seed": 3})
        self.sim.run_for(3000)
        self.assertEqual([e for _, e in self.app.events], ["announce|5|198.51.100.20:25562|s1,s2"])

    def requests_between(self, start: int, end: int) -> List[int]:
        return [s.at for s in self.sim.log if s.source == ("192.168.1.10", 25562) and start <= s.at < end]

    def test_rechecks_every_five_minutes(self):
        self.sim.run_until(310000)
        sent = self.requests_between(3000, 310000)
        self.assertTrue(sent and min(sent) >= 300000, "nothing between the checks, then a recheck at 5 min")

    def test_a_change_is_announced_after_the_second_agreeing_answer(self):
        moved = ("198.51.100.20", 40000)
        self.s1.responder.mapped = self.s2.responder.mapped = moved
        self.sim.run_until(301000)
        self.assertEqual(len(self.app.events), 1, "the first changed answers are not announced")
        self.sim.run_until(310000)
        self.assertEqual(self.app.events[-1][1], "announce|1|198.51.100.20:40000|s1,s2")
        self.assertGreaterEqual(self.app.events[-1][0], 302000, "after the confirm query 2 s later")

    def test_a_flapping_answer_is_never_announced(self):
        self.s1.responder.mapped = ("198.51.100.20", 40000)
        self.sim.run_until(301000)
        self.s1.responder.mapped = None  # the confirm query sees the old address again
        self.sim.run_until(320000)
        self.assertEqual(len(self.app.events), 1)
        self.assertEqual(self.app.info()["public"], "198.51.100.20:25562")

    def test_each_server_is_compared_with_its_own_answers(self):
        sim = Sim(DLL, seed=22)
        StunNode(sim, S1)
        StunNode(sim, S2)
        router = Router(sim, "198.51.100.20", "192.168.1", "edm", False, "eif", timeout_ms=600000)
        app = CheckApp(sim, Pc(sim, "pc", "192.168.1.10", router), 25562, {"stun": SERVERS, "filtering": 0, "seed": 3})
        sim.run_until(320000)  # the recheck: each server sees its own port again, the two differ
        self.assertEqual(len(app.events), 1, "no change announced")


def run_over_udp(core: Core, sock: socket.socket, limit_s: float = 6.0) -> Dict[str, str]:
    """Drives a check core with the real clock over a real UDP socket until its check is over."""
    start = time.monotonic()
    while time.monotonic() - start < limit_s:
        now = int((time.monotonic() - start) * 1000)
        for to, data in core.outputs():
            sock.sendto(data, to)
        while True:
            try:
                data, source = sock.recvfrom(2048)
            except (BlockingIOError, InterruptedError):
                break
            except OSError:  # an ICMP report for an earlier send
                continue
            core.input(source, data, now)
        core.tick(now)
        info = core.info(now)
        if info["state"] in ("done", "failed"):
            return info
        time.sleep(0.005)
    return core.info(int((time.monotonic() - start) * 1000))


@needs_cores
class FakeStunServerTest(unittest.TestCase):
    """The network check against tests/stun_server.py's FakeStunServer over real loopback UDP."""

    def check(self, server: FakeStunServer, change: bool = True) -> Dict[str, str]:
        self.addCleanup(server.close)
        sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        self.addCleanup(sock.close)
        sock.bind(("127.0.0.1", 0))
        sock.setblocking(False)
        servers = "%s:%d=one" % server.primary
        if server.alternate:
            servers += ",%s:%d=two" % server.alternate
        core = Core(DLL, "check", {"stun": servers, "stun_change": ("%s:%d" % server.primary) if change else "",
                                   "port": sock.getsockname()[1], "adapter_ips": "127.0.0.1", "filtering": 1}, 0)
        self.addCleanup(core.close)
        return run_over_udp(core, sock)

    def test_change_requests_are_answered_from_the_asked_address(self):
        server = FakeStunServer()
        self.addCleanup(server.close)
        sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        self.addCleanup(sock.close)
        sock.bind(("127.0.0.1", 0))
        sock.settimeout(2)
        for change, want in ((0, server.primary), (6, server.alternate), (2, ("127.0.0.1", server.alternate[1]))):
            sock.sendto(binding_request(TXID, change), server.primary)
            data, source = sock.recvfrom(2048)
            self.assertEqual(source, want, change)
            _, f = parse(data)
            self.assertEqual(f["mapped"], "127.0.0.1:%d" % sock.getsockname()[1])
            self.assertEqual(f["origin"], "%s:%d" % want)

    def test_loopback_is_no_nat_with_independent_filtering(self):
        info = self.check(FakeStunServer())
        self.assertEqual((info["state"], info["flags"]), ("done", str(3 | 4 | 1 << 4)))

    def test_a_silent_server(self):
        info = self.check(FakeStunServer(fault="silent"))
        self.assertEqual((info["state"], info["error"], info["flags"]), ("failed", "no STUN server answered", "8"))

    def test_servers_that_will_not_change_leave_filtering_unknown(self):
        for fault in ("ignore_change", "error_change"):
            info = self.check(FakeStunServer(fault=fault))
            self.assertEqual((info["state"], int(info["flags"]) >> 4), ("done", 0), fault)

    def test_a_plain_server(self):
        info = self.check(FakeStunServer(rfc5780=False))
        self.assertEqual((info["state"], info["flags"]), ("done", str(3 | 4)), "no OTHER-ADDRESS: filtering unknown")

    def test_garbage_and_wrong_ids_are_ignored(self):
        for fault in ("garbage", "wrong_txid", "bad_length", "oversize", "bad_mapped", "ipv6_only"):
            info = self.check(FakeStunServer(fault=fault))
            self.assertEqual(info["state"], "failed", fault)


if __name__ == "__main__":
    unittest.main()
