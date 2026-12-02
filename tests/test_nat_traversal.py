"""Invite joining through simulated routers (spec 1.2.0 section 12), with tests/nat_sim.py driving the
DLL's socket-free HostGate and PunchDialer on a virtual clock, and the relay's Python UdpLink carrying
the traffic after ACCEPT:

  * an xFi-like host (EIM, port kept, APDF, 30 s timeout, firewall rule) against EIM joiners of each
    filtering type, with and without a firewall rule: connected within 2 virtual s of coop_accept;
  * an EDM joiner against an ADF host connects; against an APDF host it fails, with the pair
    diagnosis and no spraying;
  * the same NAT with hairpin off: the LAN path;
  * a remembered reconnect with unchanged ports needs no codes; a changed host port is found through
    its PUNCH (peer-reflexive lock) and the host's code follows it;
  * 5% loss; 10 idle virtual minutes with keepalives through 30 s NATs;
  * traffic bounds: knock spacing, burst rate and length, no reply larger than its request, no answer
    to PUNCH, the kind-0 REFUSE rate limit, bad tags silent;
  * the dialer's own rules: cadence, LAN candidates, strangers, refusals, giving up."""
from __future__ import annotations

import ctypes
import struct
import unittest
from typing import Dict, List, Optional, Tuple

from tests import native_dll
from tests.nat_sim import DialerApp, GateApp, Pc, Router, Sim, StunNode
from tests.native_dll import ip_int, ip_text
from tests.test_admission import make_connect

DLL = native_dll.load()
needs_cores = unittest.skipIf(DLL is None or not hasattr(DLL, "sbcoop_c_core_new"),
                              "native/build/SBCoopNet.dll with the 1.2.0 cores not built")

TOKEN = bytes.fromhex("5a5b5c5d5e5f6061")
PLAYER = "a1b2c3d4e5f60718"
S1, S2 = ("192.0.2.1", 3478), ("192.0.2.2", 3478)
C, CA = ("192.0.2.10", 3478), ("192.0.2.11", 3479)
STUN = "192.0.2.1:3478=s1,192.0.2.2:3478=s2"
CHANGE = "192.0.2.10:3478=c1"
HOST_PUBLIC, HOST_LAN = "198.51.100.20", "192.168.1.10"
JOINER_PUBLIC, JOINER_LAN = "203.0.113.60", "10.0.0.20"
STRANGER = "203.0.113.200"
PAIR_FAILS = "a direct link will not work for this pair: try another network, let the other one host, or use a VPN"
Address = Tuple[str, int]


class World:
    """Two STUN servers, an RFC 5780 change server, a host behind its router, a joiner behind its own."""

    def __init__(self, seed: int = 1, tick_ms: int = 10) -> None:
        self.sim = Sim(DLL, seed=seed, tick_ms=tick_ms)
        self.seed = seed
        StunNode(self.sim, S1)
        StunNode(self.sim, S2)
        StunNode(self.sim, C, CA)
        self.host_router: Optional[Router] = None
        self.gate: Optional[GateApp] = None
        self.dialer: Optional[DialerApp] = None

    def host(self, mapping: str = "eim", port_kept: bool = True, filtering: str = "apdf", timeout_ms: int = 30000,
             firewall: bool = True, hairpin: bool = False, loss: float = 0.0, router: Optional[Router] = None,
             ready: bool = True) -> GateApp:
        if router is None:
            router = Router(self.sim, HOST_PUBLIC, "192.168.1", mapping, port_kept, filtering, timeout_ms, hairpin, loss)
        self.host_router = router
        pc = router.pcs.get(HOST_LAN) or Pc(self.sim, "host", HOST_LAN, router, firewall)
        self.gate = GateApp(self.sim, pc, 25560, {"token": TOKEN.hex(), "lan_ip": HOST_LAN, "subnets": "192.168.1.0/24",
                                                  "adapter_ips": HOST_LAN, "stun": STUN, "stun_change": CHANGE,
                                                  "seed": self.seed * 7 + 1})
        if ready:
            assert self.sim.wait_for(lambda: self.gate.event_texts("M|") or self.gate.event_texts("U|"), 10000) is not None
        return self.gate

    def joiner(self, invite: str, mapping: str = "eim", port_kept: bool = True, filtering: str = "apdf",
               timeout_ms: int = 30000, firewall: bool = True, loss: float = 0.0, same_nat: bool = False,
               remembered: bool = False, keepalive_ms: int = 0, router: Optional[Router] = None,
               subnets: Optional[str] = None) -> DialerApp:
        if same_nat:
            router, ip, lan_subnet = self.host_router, "192.168.1.20", "192.168.1.0/24"
        else:
            ip, lan_subnet = JOINER_LAN, "10.0.0.0/24"
            if router is None:
                router = Router(self.sim, JOINER_PUBLIC, "10.0.0", mapping, port_kept, filtering, timeout_ms, False, loss)
        pc = router.pcs.get(ip) or Pc(self.sim, "joiner", ip, router, firewall)
        self.joiner_router = router
        self.dialer = DialerApp(self.sim, pc, 25562, {"invite": invite, "player": PLAYER, "lan_ip": ip,
                                                      "subnets": lan_subnet if subnets is None else subnets,
                                                      "adapter_ips": ip, "stun": STUN, "remembered": int(remembered),
                                                      "seed": self.seed * 13 + 5}, keepalive_ms=keepalive_ms)
        return self.dialer

    def reply(self) -> str:
        assert self.sim.wait_for(lambda: self.dialer.info().get("reply"), 10000) is not None, self.dialer.info()
        return self.dialer.info()["reply"]

    def accept(self) -> Tuple[int, str]:
        """coop_accept with the joiner's reply: (when, the answer)."""
        reply = self.reply()
        return self.sim.now, self.gate.command("accept " + reply)

    def connect(self, limit_ms: int = 2000) -> Optional[int]:
        """How long after now the joiner connected, or None."""
        start = self.sim.now
        done = self.sim.wait_for(lambda: self.dialer.connected, limit_ms)
        return None if done is None else done - start

    def sent_by(self, ip: str, port: int) -> List:
        return [s for s in self.sim.log if s.source == (ip, port)]

    def exchange(self, test: unittest.TestCase, count: int = 3, limit_ms: int = 3000) -> None:
        """Messages both ways over the established link."""
        peer = next(iter(self.gate.links))
        host_end = self.gate.links[peer]
        for n in range(count):
            self.dialer.end.send("L|from-joiner-%d" % n)
            host_end.send("J|1|from-host-%d" % n)
        want_host = ["L|from-joiner-%d" % n for n in range(count)]
        want_joiner = ["J|1|from-host-%d" % n for n in range(count)]
        self.sim.wait_for(lambda: [m for m in host_end.received if m.startswith("L|")] == want_host
                          and [m for m in self.dialer.end.received if m.startswith("J|")] == want_joiner, limit_ms)
        test.assertEqual([m for m in host_end.received if m.startswith("L|")], want_host)
        test.assertEqual([m for m in self.dialer.end.received if m.startswith("J|")], want_joiner)


def decode_invite(code: str) -> Tuple[Address, Address, int]:
    vals = [ctypes.c_uint32(), ctypes.c_int(), ctypes.c_uint32(), ctypes.c_int(), ctypes.c_int()]
    token = ctypes.create_string_buffer(8)
    assert DLL.sbcoop_c_code_decode(code.encode(), 1, None, *[ctypes.byref(v) for v in vals], token) == 0
    return (ip_text(vals[0].value), vals[1].value), (ip_text(vals[2].value), vals[3].value), vals[4].value


@needs_cores
class XfiHostTest(unittest.TestCase):
    def test_eim_joiners_of_each_filtering_connect_within_2_s_of_the_accept(self):
        for filtering in ("eif", "adf", "apdf"):
            for firewall in (True, False):
                with self.subTest(filtering=filtering, firewall_rule=firewall):
                    w = World(seed=hash((filtering, firewall)) % 1000 + 1)
                    gate = w.host()
                    self.assertEqual(gate.event_texts("M|"), ["M|53|198.51.100.20:25560|s1,s2"],
                                     "EIM, port kept, filtering address and port")
                    w.joiner(gate.invite(), filtering=filtering, firewall=firewall)
                    _, answer = w.accept()
                    self.assertEqual(answer, "ok|letting 203.0.x.x through for 60 s|")
                    took = w.connect(2000)
                    self.assertIsNotNone(took, w.dialer.info())
                    info = w.dialer.info()
                    self.assertEqual((info["path"], info["host"]), ("public", "198.51.100.20:25560"))
                    self.assertTrue(gate.event_texts("joined|203.0.113.60:25562|"), gate.events)
                    w.exchange(self)

    def test_host_network_reports_its_mapping_and_its_age(self):
        w = World(seed=4)
        gate = w.host()
        w.sim.run_for(5000)
        info = gate.info()
        self.assertEqual((info["flags"], info["public"], info["lan"]), ("53", "198.51.100.20:25560", "192.168.1.10:25560"))
        self.assertEqual(int(info["age"]), (w.sim.now - gate.events[0][0]) // 1000)
        public, lan, flags = decode_invite(gate.invite())
        self.assertEqual((public, lan, flags), ((HOST_PUBLIC, 25560), (HOST_LAN, 25560), 53))

    def test_nothing_gets_in_before_the_accept(self):
        w = World(seed=3)
        gate = w.host()
        w.joiner(gate.invite())
        w.reply()
        w.sim.run_for(20000)
        self.assertFalse(w.dialer.connected)
        self.assertGreater(w.host_router.dropped.get("filtered", 0), 10, "the host's router dropped every CONNECT")
        self.assertEqual(gate.event_texts("joined|"), [])


@needs_cores
class SymmetricJoinerTest(unittest.TestCase):
    def test_an_edm_joiner_reaches_an_adf_host(self):
        w = World(seed=5)
        gate = w.host(filtering="adf")
        w.joiner(gate.invite(), mapping="edm", port_kept=False, filtering="apdf")
        _, answer = w.accept()
        self.assertTrue(answer.startswith("ok|"), answer)
        self.assertEqual(answer.split("|")[2], "", "no pair verdict for an ADF host")
        self.assertIsNotNone(w.connect(3000), w.dialer.info())
        (joined,) = gate.event_texts("joined|")
        reply_port = decode_reply_port(w.dialer.info()["reply"])
        self.assertNotIn("|203.0.113.60:%d|" % reply_port, joined, "the joiner came from another port of its NAT")
        w.exchange(self)

    def test_an_edm_joiner_and_an_apdf_host_fail_with_the_diagnosis_and_no_spraying(self):
        w = World(seed=6)
        gate = w.host()
        w.joiner(gate.invite(), mapping="edm", port_kept=False, filtering="apdf")
        _, answer = w.accept()
        self.assertEqual(answer.split("|")[2], PAIR_FAILS, "the host sees it from the reply's flags")
        self.assertIsNone(w.connect(65000))
        info = w.dialer.info()
        self.assertEqual(info["verdict"], PAIR_FAILS)
        joiner_to = {s.to for s in w.sent_by(JOINER_LAN, 25562)}
        self.assertEqual(joiner_to, {S1, S2, (HOST_PUBLIC, 25560)}, "only STUN and the invite's endpoint: no spraying")
        reply_public = (JOINER_PUBLIC, decode_reply_port(info["reply"]))
        host_punched = {s.to for s in w.sent_by(HOST_LAN, 25560) if s.data[0] == 0x14}
        self.assertEqual(host_punched, {reply_public}, "the host punches the reply's endpoint only")

    def test_punches_without_a_challenge_flag_one_way(self):
        w = World(seed=7)
        gate = w.host()
        w.joiner(gate.invite(), mapping="edm", port_kept=False, filtering="eif")  # the host's punches get through
        w.accept()
        w.sim.run_for(12000)
        info = w.dialer.info()
        self.assertGreater(int(info["punches"]), 10)
        self.assertEqual((info["phase"], info["one_way"]), ("answering", "1"))
        connects = sorted(s.at for s in w.sent_by(JOINER_LAN, 25562) if s.data[0] == 0x10)
        busiest = max(sum(1 for t in connects if start <= t < start + 1000) for start in connects)
        self.assertLessEqual(busiest, 5, "one a second plus at most 4 answering punches")


def decode_reply_port(code: str) -> int:
    vals = [ctypes.c_uint32(), ctypes.c_int(), ctypes.c_uint32(), ctypes.c_int(), ctypes.c_int()]
    assert DLL.sbcoop_c_code_decode(code.encode(), 2, None, *[ctypes.byref(v) for v in vals], None) == 0
    return vals[1].value


@needs_cores
class SameNatTest(unittest.TestCase):
    def test_hairpin_off_takes_the_lan_path(self):
        w = World(seed=8)
        gate = w.host()
        w.joiner(gate.invite(), same_nat=True)
        self.assertIsNotNone(w.connect(3000), w.dialer.info())
        info = w.dialer.info()
        self.assertEqual((info["path"], info["host"]), ("lan", "192.168.1.10:25560"))
        self.assertTrue(gate.event_texts("joined|192.168.1.20:25562|"), "the host's LAN: trusted by address")
        self.assertTrue(gate.event_texts("joined|")[0].endswith("|lan"))
        w.exchange(self)

    def test_the_same_public_ip_adds_the_lan_candidate(self):
        w = World(seed=9)
        gate = w.host()
        w.joiner(gate.invite(), same_nat=True, subnets="")  # the joiner does not know its subnets
        w.sim.run_for(10)  # a STUN answer takes 41 ms here
        self.assertEqual(w.dialer.info()["candidates"], "198.51.100.20:25560", "not before STUN answers")
        self.assertIsNotNone(w.connect(5000), w.dialer.info())
        self.assertEqual(w.dialer.info()["path"], "lan")
        self.assertGreater(w.host_router.dropped.get("hairpin", 0), 0, "the public endpoint never worked")


@needs_cores
class RememberedTest(unittest.TestCase):
    def first_session(self, w: World, **host) -> Tuple[str, str]:
        """Connects by codes once; returns (the invite, the friend record for SBNet_HostAllow)."""
        gate = w.host(**host)
        invite = gate.invite()
        w.joiner(invite, filtering="adf")
        w.accept()
        self.assertIsNotNone(w.connect(3000))
        where = next(iter(gate.links))
        gate.command("greeted %s:%d Eve" % where)
        (event,) = gate.event_texts("F|")
        _, player, name, observed, lan = event.split("|")
        self.assertEqual((player, name, observed), (PLAYER, "Eve", "%s:%d" % where))
        gate.command("closed %s:%d" % where)
        w.dialer.close()
        gate.close()
        w.sim.run_for(300000)  # five minutes: every NAT mapping is gone
        return invite, "%s|%s|%s" % (player, observed, lan)

    def test_unchanged_ports_reconnect_without_codes(self):
        w = World(seed=10)
        invite, record = self.first_session(w)
        gate = w.host(router=w.host_router)
        self.assertEqual(gate.command("allow " + record), "1")
        w.joiner(invite, remembered=True, router=w.joiner_router)
        self.assertIsNotNone(w.connect(20000), w.dialer.info())
        self.assertEqual(w.dialer.info()["path"], "public")
        self.assertFalse([e for e in gate.events if "accept" in e])

    def test_a_changed_host_port_is_found_through_its_punch(self):
        w = World(seed=11)
        invite, record = self.first_session(w, port_kept=False)
        old_public = decode_invite(invite)[0]
        gate = w.host(router=w.host_router)
        new_public = gate.event_texts("M|")[0].split("|")[2]
        self.assertNotEqual(new_public, "%s:%d" % old_public, "the router gave the host another port")
        gate.command("allow " + record)
        w.joiner(invite, remembered=True, router=w.joiner_router)
        self.assertIsNotNone(w.connect(20000), w.dialer.info())
        info = w.dialer.info()
        self.assertEqual((info["path"], info["host"]), ("reflexive", new_public), "locked onto the punch's source")
        self.assertEqual("%s:%d" % decode_invite(gate.invite())[0], info["host"],
                         "the host's code follows its new port, the same the joiner found")


@needs_cores
class HardConditionsTest(unittest.TestCase):
    def test_five_percent_loss(self):
        for seed in (21, 22, 23):
            with self.subTest(seed=seed):
                w = World(seed=seed)
                gate = w.host(loss=0.05)
                w.joiner(gate.invite(), loss=0.05)
                w.accept()
                self.assertIsNotNone(w.connect(10000), w.dialer.info())
                w.exchange(self, count=30, limit_ms=10000)

    def test_ten_idle_minutes_with_keepalives_through_30_s_nats(self):
        w = World(seed=30, tick_ms=20)
        gate = w.host()
        w.joiner(gate.invite(), firewall=False, keepalive_ms=2000)
        w.accept()
        self.assertIsNotNone(w.connect(2000))
        joiner_map = w.joiner_router.mapping_for((JOINER_LAN, 25562))
        host_map = w.host_router.mapping_for((HOST_LAN, 25560))
        w.sim.run_for(600000)
        self.assertIs(w.joiner_router.mapping_for((JOINER_LAN, 25562)), joiner_map, "the joiner's mapping never expired")
        self.assertIs(w.host_router.mapping_for((HOST_LAN, 25560)), host_map, "nor the host's")
        end = next(iter(gate.links.values()))
        self.assertGreater(end.received.count("K"), 250, "a keepalive every 2 s")
        self.assertFalse(end.link.dead(w.sim.now / 1000.0))
        w.exchange(self)

    def test_a_late_accept_works_through_a_host_router_that_does_not_keep_ports(self):
        # Review finding nat-protocol-1: nothing left the hosted socket between STUN rechecks, so the host's
        # mapping idled out 30 s after the invite was made and an accept 40 s later punched from a new port.
        w = World(seed=101)
        gate = w.host(port_kept=False, timeout_ms=30000)
        invite = gate.invite()
        w.joiner(invite, filtering="apdf")
        reply = w.reply()
        w.sim.run_for(40000)
        mapping = w.host_router.mapping_for((HOST_LAN, 25560))
        self.assertIsNotNone(mapping, "the host's mapping idled out")
        self.assertEqual(mapping.external, decode_invite(invite)[0][1], "the keepalive kept the invite's port open")
        gate.command("accept " + reply)
        self.assertIsNotNone(w.connect(5000), w.dialer.info())

    def test_the_hosts_keepalive_is_one_small_request_every_15_s(self):
        w = World(seed=102)
        w.host(port_kept=False, timeout_ms=30000)
        w.sim.run_for(5000)
        since = w.sim.now
        w.sim.run_for(60000)
        sent = [s for s in w.sent_by(HOST_LAN, 25560) if s.at > since]
        self.assertTrue(4 <= len(sent) <= 6, [(s.at, len(s.data)) for s in sent])
        self.assertTrue(all(len(s.data) <= 28 for s in sent), "a plain Binding request")


@needs_cores
class TrafficBoundsTest(unittest.TestCase):
    def stranger(self, w: World) -> Pc:
        pc = Pc(w.sim, "stranger", STRANGER)
        self.heard: List[bytes] = []
        pc.bind(40000, lambda source, data: self.heard.append(data))
        return pc

    def test_knock_spacing(self):
        w = World(seed=40)
        gate = w.host()
        start = w.sim.now
        gate.command("allow %s|%s:25562|" % (PLAYER, JOINER_PUBLIC))
        w.sim.run_for(61000)
        knocks = [s.at - start for s in w.sent_by(HOST_LAN, 25560) if s.data[0] == 0x14]
        self.assertEqual(knocks, [0, 15000, 30000, 45000, 60000])

    def test_burst_rate_and_length(self):
        w = World(seed=41)
        gate = w.host()
        reply = reply_for(JOINER_PUBLIC, 25562)
        start = w.sim.now
        gate.command("accept " + reply)
        w.sim.run_for(70000)
        times = [s.at - start for s in w.sent_by(HOST_LAN, 25560) if s.data[0] == 0x14]
        self.assertEqual(len(times), 240)
        self.assertEqual(min(b - a for a, b in zip(times, times[1:])), 250)
        self.assertLess(times[-1], 60000)

    def test_no_reply_larger_than_its_request(self):
        w = World(seed=42)
        gate = w.host(filtering="eif")
        pc = self.stranger(w)
        for n in range(5):
            pc.send(40000, (HOST_PUBLIC, 25560), make_connect(0, n))
            pc.send(40000, (HOST_PUBLIC, 25560), make_connect(1, n, 0, TOKEN))
            pc.send(40000, (HOST_PUBLIC, 25560), make_connect(1, n, 0, TOKEN, version=7))
        w.joiner(gate.invite())
        w.accept()
        self.assertIsNotNone(w.connect(2000))
        w.sim.run_for(1000)
        handshake = [s for s in w.sent_by(HOST_LAN, 25560) if s.data[0] in (0x11, 0x12, 0x13)]
        self.assertTrue(handshake)
        self.assertTrue(all(len(s.data) < 64 for s in handshake), sorted({len(s.data) for s in handshake}))
        for source in {s.to for s in handshake}:
            asked = [s for s in w.sim.log if s.to[1] == 25560 and s.data[:1] == b"\x10" and
                     (s.source == source or (source[0] == JOINER_PUBLIC and s.source == (JOINER_LAN, 25562)))]
            answered = [s for s in handshake if s.to == source]
            self.assertLessEqual(len(answered), len(asked), source)
        stun = [s for s in w.sent_by(HOST_LAN, 25560) if s.data[4:8] == b"\x21\x12\xa4\x42"]
        self.assertTrue(all(s.data[:2] == b"\x00\x01" for s in stun), "the host only asks, it never answers STUN")
        self.assertEqual({s.to for s in stun}, {S1, S2, C}, "and asks only its configured servers")

    def test_nobody_answers_a_punch(self):
        w = World(seed=43)
        gate = w.host(filtering="eif")
        w.joiner(gate.invite(), filtering="eif")
        w.reply()
        pc = self.stranger(w)
        punch = bytes([0x14]) + b"SBP" + bytes([2]) + b"\0" * 8 + struct.pack(">I", 1) + b"\0" * 7
        for _ in range(20):
            pc.send(40000, (HOST_PUBLIC, 25560), punch)
            pc.send(40000, (JOINER_PUBLIC, 25562), punch)
        w.sim.run_for(3000)
        self.assertEqual(self.heard, [])
        self.assertEqual([s for s in w.sim.log if s.to == (STRANGER, 40000)], [])
        self.assertEqual(w.dialer.info()["candidates"], "198.51.100.20:25560", "a stranger's punch adds nothing")
        self.assertEqual(w.dialer.info()["punches"], "0")

    def test_kind_zero_refusals_are_rate_limited(self):
        w = World(seed=44)
        gate = w.host(filtering="eif")
        pc = self.stranger(w)
        for n in range(300):  # 10 a second for 30 s
            w.sim.at(w.sim.now + n * 100, lambda n=n: pc.send(40000, (HOST_PUBLIC, 25560), make_connect(0, n)))
        w.sim.run_for(31000)
        refusals = [d for d in self.heard if d[0] == 0x13]
        self.assertEqual(len(refusals), 3, "one per 10 s")
        self.assertTrue(all(d[5:] == b"this host uses invite codes: ask for one" for d in refusals))
        self.assertEqual(gate.event_texts("T|"), ["T|203.0.x.x"])

    def test_bad_tags_are_silent(self):
        w = World(seed=45)
        w.host(filtering="eif")
        pc = self.stranger(w)
        for n in range(100):
            pc.send(40000, (HOST_PUBLIC, 25560), make_connect(1, n, 0, b"guessing"))
        w.sim.run_for(1000)
        pc.send(40000, (HOST_PUBLIC, 25560), make_connect(1, 999, 0, TOKEN))
        w.sim.run_for(1000)
        self.assertEqual(self.heard, [], "silent, and then ignored even with the right code")


def reply_for(ip: str, port: int, flags: int = 1) -> str:
    out = ctypes.create_string_buffer(128)
    DLL.sbcoop_c_code_reply(ip_int(ip), port, 0, 0, flags, TOKEN, out, len(out))
    return out.value.decode()


@needs_cores
class DialerRulesTest(unittest.TestCase):
    """PunchDialer on its own (no host at all, or a scripted one): spec section 4."""

    def dial(self, invite: str, remembered: bool = False, tick_ms: int = 100, stun: str = STUN) -> World:
        w = World(seed=50, tick_ms=tick_ms)
        router = Router(w.sim, JOINER_PUBLIC, "10.0.0", "eim", True, "eif")
        pc = Pc(w.sim, "joiner", JOINER_LAN, router)
        w.dialer = DialerApp(w.sim, pc, 25562, {"invite": invite, "player": PLAYER, "lan_ip": JOINER_LAN,
                                                "subnets": "10.0.0.0/24", "adapter_ips": JOINER_LAN, "stun": stun,
                                                "remembered": int(remembered), "seed": 3})
        return w

    def invite(self, public=(HOST_PUBLIC, 25560), lan=(HOST_LAN, 25560), flags: int = 0x35) -> str:
        out = ctypes.create_string_buffer(128)
        DLL.sbcoop_c_code_invite(ip_int(public[0]), public[1], ip_int(lan[0]), lan[1], flags, TOKEN, out, len(out))
        return out.value.decode()

    def connect_times(self, w: World, to: Address) -> List[int]:
        return [s.at for s in w.sent_by(JOINER_LAN, 25562) if s.to == to and s.data[0] == 0x10]

    def test_cadence_for_a_typed_invite(self):
        w = self.dial(self.invite())
        w.sim.run_for(30 * 60000 + 1000)
        times = self.connect_times(w, (HOST_PUBLIC, 25560))
        fast = [t for t in times if t < 180000]
        self.assertEqual(len(fast), 180, "every second for 180 s")
        slow = [t for t in times if t >= 180000]
        self.assertTrue(all(b - a == 15000 for a, b in zip(slow, slow[1:])), "then every 15 s")
        self.assertLess(times[-1], 30 * 60000)
        info = w.dialer.info()
        self.assertEqual(info["phase"], "failed")
        self.assertIn("30 minutes", info["error"])

    def test_cadence_for_a_remembered_host(self):
        w = self.dial(self.invite(), remembered=True)
        w.sim.run_for(120000)
        times = self.connect_times(w, (HOST_PUBLIC, 25560))
        self.assertEqual(len([t for t in times if t < 60000]), 60)
        self.assertEqual(len([t for t in times if 60000 <= t < 120000]), 4)

    def test_dialing_never_waits_for_stun(self):
        w = self.dial(self.invite(), tick_ms=10)
        first_connect = self.connect_times(w, (HOST_PUBLIC, 25560))[0]
        self.assertEqual(first_connect, 0, "the first CONNECT goes out with the STUN requests")
        self.assertEqual(w.dialer.info()["phase"], "stun")
        w.sim.run_for(200)
        self.assertEqual(w.dialer.info()["phase"], "dialing")
        self.assertTrue(w.dialer.info()["reply"].startswith("SBA1-"))

    def test_lan_candidates(self):
        self.assertEqual(self.dial(self.invite(lan=("10.0.0.99", 25560))).dialer.info()["candidates"],
                         "198.51.100.20:25560,10.0.0.99:25560", "in this PC's subnet")
        self.assertEqual(self.dial(self.invite()).dialer.info()["candidates"], "198.51.100.20:25560",
                         "another network's LAN address")
        lan_only = self.dial(self.invite(public=("0.0.0.0", 0), flags=0x08))
        self.assertEqual(lan_only.dialer.info()["candidates"], "192.168.1.10:25560", "a LAN-only invite")
        no_stun = self.dial(self.invite(), stun="192.0.2.99:3478")
        no_stun.sim.run_for(3000)
        info = no_stun.dialer.info()
        self.assertEqual(info["candidates"], "198.51.100.20:25560,192.168.1.10:25560", "STUN failed")
        self.assertTrue(info["reply"].startswith("SBA1-"), "a LAN-only reply")
        self.assertEqual(decode_reply_port(info["reply"]), 0)

    def test_strangers_cannot_steer_the_dialer(self):
        w = self.dial(self.invite(), tick_ms=10)
        w.sim.run_for(200)
        pc = Pc(w.sim, "stranger", STRANGER)
        nonce = struct.unpack(">I", self.connect_times_data(w)[5:9])[0]
        challenge = bytes([0x11]) + struct.pack(">II", nonce, 77)
        pc.send(40000, (JOINER_PUBLIC, 25562), challenge)
        pc.send(40000, (JOINER_PUBLIC, 25562), bytes([0x13]) + struct.pack(">I", nonce) + b"go away")
        w.sim.run_for(2000)
        info = w.dialer.info()
        self.assertEqual((info["phase"], info["candidates"]), ("dialing", "198.51.100.20:25560"))
        self.assertEqual([s for s in w.sim.log if s.to[0] == STRANGER], [])

    def connect_times_data(self, w: World) -> bytes:
        return next(s.data for s in w.sent_by(JOINER_LAN, 25562) if s.data[0] == 0x10)

    def test_a_lock_resends_every_500_ms_and_lets_go_after_5_s(self):
        w = self.dial(self.invite(), tick_ms=10)
        w.sim.run_for(200)
        host = Pc(w.sim, "host", HOST_PUBLIC)
        nonce = struct.unpack(">I", self.connect_times_data(w)[5:9])[0]
        host.send(25560, (JOINER_PUBLIC, 25562), bytes([0x11]) + struct.pack(">II", nonce ^ 1, 5))
        w.sim.run_for(100)
        self.assertEqual(w.dialer.info()["phase"], "dialing", "a CHALLENGE for another nonce is not ours")
        host.send(25560, (JOINER_PUBLIC, 25562), bytes([0x11]) + struct.pack(">II", nonce, 0x0BADC0DE))
        w.sim.run_for(100)
        info = w.dialer.info()
        self.assertEqual((info["phase"], info["host"], info["path"]), ("locked", "198.51.100.20:25560", "public"))
        w.sim.run_for(5000)
        cookie = struct.pack(">I", 0x0BADC0DE)
        with_cookie = [s.at for s in w.sent_by(JOINER_LAN, 25562) if s.data[0] == 0x10 and s.data[9:13] == cookie]
        self.assertGreaterEqual(len(with_cookie), 9, "every 500 ms while locked")
        self.assertTrue(all(b - a >= 500 for a, b in zip(with_cookie, with_cookie[1:])))
        self.assertEqual(w.dialer.info()["phase"], "dialing", "no ACCEPT within 5 s: the lock is let go")
        self.assertLess(with_cookie[-1], with_cookie[0] + 5000)
        w.sim.run_for(2000)
        later = [s for s in w.sent_by(JOINER_LAN, 25562) if s.at >= with_cookie[0] + 5000 and s.data[0] == 0x10]
        self.assertTrue(later and all(s.data[9:13] == b"\0\0\0\0" for s in later), "dialing afresh, without the cookie")

    def test_an_unreadable_refusal(self):
        w = self.dial(self.invite(), tick_ms=10)
        w.sim.run_for(200)
        host = Pc(w.sim, "host", HOST_PUBLIC)
        nonce = struct.unpack(">I", self.connect_times_data(w)[5:9])[0]
        host.send(25560, (JOINER_PUBLIC, 25562), bytes([0x13]) + struct.pack(">I", nonce) + b"bad\x01|text")
        w.sim.run_for(200)
        self.assertEqual(w.dialer.info()["error"], "the host refused us: refused")

    def test_a_closing_host_ends_the_dial(self):
        w = self.dial(self.invite(), tick_ms=10)
        w.sim.run_for(200)
        host = Pc(w.sim, "host", HOST_PUBLIC)
        nonce = struct.unpack(">I", self.connect_times_data(w)[5:9])[0]
        host.send(25560, (JOINER_PUBLIC, 25562), bytes([0x13]) + struct.pack(">I", nonce) + b"the session is closing")
        w.sim.run_for(200)
        info = w.dialer.info()
        self.assertEqual((info["phase"], info["error"]), ("failed", "the host refused us: the session is closing"))
        sent = len(w.sent_by(JOINER_LAN, 25562))
        w.sim.run_for(5000)
        self.assertEqual(len(w.sent_by(JOINER_LAN, 25562)), sent, "nothing more is sent")


if __name__ == "__main__":
    unittest.main()
