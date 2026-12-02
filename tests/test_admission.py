"""Host admission (spec 1.2.0 section 2) and the HostGate around it (sections 1, 3 and 9).

Admission alone: the order (trusted source, invite tag, kind 0, bad tag), the LAN subnets it trusts,
the opt-in ranges, the kind-0 REFUSE and bad-tag limiters and their bounds. HostGate: everything the
in-game host does with a datagram outside an established link, on a virtual clock and without STUN:
the handshake after admission (version, close, lost ACCEPT, cookie, capacity), coop_accept with its
typed errors and LAN rules, knocks, and the exact event texts (T, F, C) and their bound.
The CONNECTs are built here, independently of the DLL."""
from __future__ import annotations

import hashlib
import hmac
import os
import struct
import unittest
from typing import List, Optional, Tuple

from tests import native_dll
from tests.native_dll import Core, ip_int

DLL = native_dll.load()
needs_cores = unittest.skipIf(DLL is None or not hasattr(DLL, "sbcoop_c_core_new"),
                              "native/build/SBCoopNet.dll with the 1.2.0 cores not built")

TOKEN = bytes.fromhex("0102030405060708")
KEY = bytes.fromhex("00112233445566778899aabbccddeeff")
PLAYER = bytes.fromhex("a1b2c3d4e5f60718")
INVITE_ONLY = b"this host uses invite codes: ask for one"
Address = Tuple[str, int]


def make_connect(kind: int, nonce: int, cookie: int = 0, secret: bytes = b"", player: bytes = PLAYER,
                 version: int = 2, reserved: bytes = b"\0" * 8) -> bytes:
    """A CONNECT as spec section 1 lays it out: 64 bytes, the auth block in 13..46."""
    tag = b"\0" * 16
    if kind != 0:
        message = b"SBC2" + bytes([kind]) + reserved + struct.pack(">II", nonce, cookie) + player
        tag = hmac.new(secret, message, hashlib.sha256).digest()[:16]
    head = bytes([0x10]) + b"SBC" + bytes([version]) + struct.pack(">II", nonce, cookie)
    return (head + bytes([kind]) + reserved + tag + b"\0" + player).ljust(64, b"\0")


def reply_code(pub: Address, lan: Address, flags: int = 1, token: bytes = TOKEN) -> str:
    import ctypes
    out = ctypes.create_string_buffer(128)
    DLL.sbcoop_c_code_reply(ip_int(pub[0]), pub[1], ip_int(lan[0]), lan[1], flags, token, out, len(out))
    return out.value.decode()


class _Admission:
    def __init__(self, test: unittest.TestCase, **config) -> None:
        base = {"token": TOKEN.hex(), "local_key": KEY.hex(), "subnets": "192.168.1.0/24"}
        base.update(config)
        self.core = Core(DLL, "admission", base, 0)
        test.addCleanup(self.core.close)

    def decide(self, source: Address, data: bytes, now: int = 0) -> str:
        self.core.input(source, data, now)
        (event,) = self.core.events()
        return event

    def counters(self) -> dict:
        return {k: int(v) for k, v in self.core.info(0).items()}


STRANGER = ("203.0.113.9", 40000)


@needs_cores
class AdmissionOrderTest(unittest.TestCase):
    def test_the_hosts_own_client_needs_the_local_key(self):
        a = _Admission(self)
        local = make_connect(3, 1, secret=KEY)
        self.assertEqual(a.decide(("127.0.0.1", 50000), local), "admit|local|0")
        self.assertEqual(a.decide(("127.0.0.1", 50001), make_connect(3, 2, secret=os.urandom(16))), "silent|none|0")
        self.assertEqual(a.decide(("127.0.0.1", 50002), make_connect(0, 3)), "refuse|none|1",
                         "127.0.0.1 is not trusted by address")
        self.assertEqual(a.decide(STRANGER, local), "silent|none|0", "the local key counts only from loopback")

    def test_the_hosts_lan_is_trusted_by_address(self):
        a = _Admission(self)
        self.assertEqual(a.decide(("192.168.1.50", 25562), make_connect(0, 1)), "admit|lan|0", "a 1.1.0 client")
        self.assertEqual(a.decide(("192.168.1.51", 25562), make_connect(1, 2, secret=os.urandom(8))), "admit|lan|0")
        self.assertEqual(a.decide(("192.168.2.50", 25562), make_connect(0, 3)), "refuse|none|1", "another subnet")

    def test_only_private_adapter_subnets_count_as_lan(self):
        a = _Admission(self, subnets="127.0.0.0/8,25.0.0.0/8,26.0.0.0/8,100.64.0.0/10,8.8.8.0/24,10.0.0.0/7,"
                                     "172.16.0.0/12,169.254.0.0/16")
        for source in ("25.1.2.3", "26.1.2.3", "100.64.1.2", "8.8.8.8", "11.0.0.1"):
            self.assertTrue(a.decide((source, 1000), make_connect(0, 1)).startswith("refuse"), source)
        for source in ("172.20.1.2", "169.254.10.20"):
            self.assertTrue(a.decide((source, 1000), make_connect(0, 1)).startswith("admit|lan"), source)

    def test_vpn_ranges_only_when_opted_in(self):
        self.assertTrue(_Admission(self).decide(("25.1.2.3", 1000), make_connect(0, 1)).startswith("refuse"))
        a = _Admission(self, trusted="25.0.0.0/8,100.64.0.0/10")
        self.assertEqual(a.decide(("25.1.2.3", 1000), make_connect(0, 1)), "admit|range|0")
        self.assertEqual(a.decide(("100.100.1.2", 1000), make_connect(0, 1)), "admit|range|0")

    def test_an_invite_tag_for_the_current_token(self):
        a = _Admission(self)
        self.assertEqual(a.decide(STRANGER, make_connect(1, 5, 0, TOKEN)), "admit|invite|0")
        self.assertEqual(a.decide(STRANGER, make_connect(1, 5, 0x1234, TOKEN)), "admit|invite|0", "a tag over its cookie")
        replayed = bytearray(make_connect(1, 5, 0, TOKEN))
        replayed[9:13] = struct.pack(">I", 0x1234)  # the cookie changed, the tag did not
        self.assertEqual(a.decide(STRANGER, bytes(replayed)), "silent|none|0")
        new = os.urandom(8)
        self.assertEqual(a.core.command("token " + new.hex(), 0), "1")
        self.assertEqual(a.decide(STRANGER, make_connect(1, 6, 0, TOKEN)), "silent|none|0", "an older invite")
        self.assertEqual(a.decide(STRANGER, make_connect(1, 7, 0, new)), "admit|invite|0")

    def test_kind_zero_gets_one_refusal_per_endpoint_per_10_s(self):
        a = _Admission(self)
        got = [a.decide(STRANGER, make_connect(0, n), now=n * 100) for n in range(1, 251)]  # 25 s, 10 a second
        self.assertEqual([i for i, e in enumerate(got) if e.startswith("refuse")], [0, 100, 200])
        self.assertEqual(sum(e.endswith("|1") for e in got), 1, "the first try from an IP is reported once")
        self.assertEqual(a.decide((STRANGER[0], 40001), make_connect(0, 9), now=25001), "refuse|none|0",
                         "another port of that IP: refused, not reported again")

    def test_refusals_have_a_global_budget(self):
        a = _Admission(self)
        got = [a.decide(("198.51.100.%d" % (n % 250 + 1), 1000 + n), make_connect(0, n)) for n in range(60)]
        self.assertEqual(sum(e.startswith("refuse") for e in got), 20, "20 a second across all sources")

    def test_eight_bad_tags_ignore_the_endpoint_for_a_minute(self):
        a = _Admission(self)
        for n in range(8):
            self.assertEqual(a.decide(STRANGER, make_connect(1, n, 0, b"wrongkey"), now=n), "silent|none|0")
        self.assertEqual(a.decide(STRANGER, make_connect(1, 99, 0, TOKEN), now=100), "silent|none|0",
                         "ignored, even with a good tag")
        self.assertEqual(a.decide(("203.0.113.9", 40001), make_connect(1, 99, 0, TOKEN), now=100), "admit|invite|0",
                         "per endpoint")
        self.assertEqual(a.decide(STRANGER, make_connect(1, 99, 0, TOKEN), now=60100), "admit|invite|0", "60 s later")
        self.assertGreaterEqual(a.counters()["ignored"], 1)

    def test_bad_tags_spread_over_more_than_60_s_are_not_enough(self):
        a = _Admission(self)
        for n in range(7):
            a.decide(STRANGER, make_connect(1, n, 0, b"wrongkey"), now=n)
        for n in range(7):
            a.decide(STRANGER, make_connect(1, n, 0, b"wrongkey"), now=61000 + n)
        self.assertEqual(a.decide(STRANGER, make_connect(1, 50, 0, TOKEN), now=62000), "admit|invite|0")

    def test_an_endpoint_the_host_punches_is_never_ignored(self):
        a = _Admission(self)
        a.core.command("protect %s:%d" % STRANGER, 0)
        for n in range(30):
            a.decide(STRANGER, make_connect(1, n, 0, b"wrongkey"), now=n)
        self.assertEqual(a.decide(STRANGER, make_connect(1, 99, 0, TOKEN), now=40), "admit|invite|0")

    def test_the_limiter_holds_at_most_512_endpoints(self):
        a = _Admission(self)
        for n in range(700):
            a.decide(("198.51.100.%d" % (n % 200 + 1), 2000 + n), make_connect(1, n, 0, b"wrongkey"), now=n)
        self.assertEqual(a.counters()["limited"], 512)

    def test_tag_checks_are_budgeted_except_for_punched_endpoints(self):
        a = _Admission(self)
        a.core.command("protect %s:%d" % STRANGER, 0)
        for n in range(2100):
            a.core.input(("198.51.100.%d" % (n % 200 + 1), 3000 + n), make_connect(1, n, 0, b"wrongkey"), 0)
        a.core.events()
        self.assertGreater(a.counters()["throttled"], 0)
        self.assertEqual(a.decide(STRANGER, make_connect(1, 1, 0, TOKEN)), "admit|invite|0", "punched: still checked")

    def test_unknown_kinds_are_silent(self):
        a = _Admission(self)
        self.assertEqual(a.decide(STRANGER, make_connect(2, 1, 0, TOKEN)), "silent|none|0")
        self.assertEqual(a.counters()["bad_tags"], 1)

    def test_not_a_connect(self):
        a = _Admission(self)
        self.assertEqual(a.decide(STRANGER, make_connect(1, 1, 0, TOKEN)[:63]), "unparsed")
        self.assertEqual(a.decide(STRANGER, b"\x10SBX" + make_connect(1, 1, 0, TOKEN)[4:]), "unparsed")

    def test_open_mode_admits_everything(self):
        a = _Admission(self, mode="open")
        for data in (make_connect(0, 1), make_connect(1, 2, 0, b"wrongkey"), make_connect(7, 3)):
            self.assertEqual(a.decide(STRANGER, data), "admit|open|0")

    def test_secrets_that_were_never_made_admit_nobody(self):
        a = _Admission(self, token="0" * 16, local_key="0" * 32)
        self.assertEqual(a.decide(STRANGER, make_connect(1, 1, 0, b"\0" * 8)), "silent|none|0")
        self.assertEqual(a.decide(("127.0.0.1", 5000), make_connect(3, 2, 0, b"\0" * 16)), "silent|none|0")


class _Gate:
    """A HostGate core with no STUN servers (LAN only), on a virtual clock."""

    HOST_LAN = ("192.168.1.10", 25560)

    def __init__(self, test: unittest.TestCase, **config) -> None:
        base = {"token": TOKEN.hex(), "lan_ip": "192.168.1.10", "subnets": "192.168.1.0/24",
                "adapter_ips": "192.168.1.10", "seed": 17}
        base.update(config)
        self.now = 1000
        self.core = Core(DLL, "gate", base, self.now)
        test.addCleanup(self.core.close)
        self.events: List[str] = []
        self.sent: List[Tuple[int, Address, bytes]] = []  # everything the gate sent, with the time

    def _drain(self) -> List[Tuple[Address, bytes]]:
        out = self.core.outputs()
        self.sent += [(self.now, to, data) for to, data in out]
        self.events += self.core.events()
        return out

    def send(self, source: Address, data: bytes) -> List[Tuple[Address, bytes]]:
        """One datagram in; what the gate answered to it."""
        self._drain()
        self.core.input(source, data, self.now)
        return self._drain()

    def advance(self, ms: int, step: int = 10) -> List[Tuple[int, Address, bytes]]:
        """Ticks for `ms`; what the gate sent meanwhile."""
        start = len(self.sent)
        end = self.now + ms
        while self.now < end:
            self.now = min(end, self.now + step)
            self.core.tick(self.now)
            self._drain()
        return self.sent[start:]

    def command(self, text: str) -> str:
        self._drain()
        r = self.core.command(text, self.now)
        self._drain()
        return r

    def punches(self, since: int = 0) -> List[Tuple[int, Address]]:
        return [(t, to) for t, to, d in self.sent if d[0] == 0x14 and t >= since]

    def join(self, source: Address, nonce: int, kind: int = 1, secret: bytes = TOKEN, player: bytes = PLAYER) -> bytes:
        """CONNECT, CHALLENGE, CONNECT with the cookie: the last answer (ACCEPT or REFUSE)."""
        ((to, challenge),) = self.send(source, make_connect(kind, nonce, 0, secret, player))
        assert to == source and challenge[0] == 0x11, challenge
        cookie = struct.unpack(">I", challenge[5:9])[0]
        ((_, answer),) = self.send(source, make_connect(kind, nonce, cookie, secret, player))
        return answer

    def info(self) -> dict:
        return self.core.info(self.now)


JOINER = ("203.0.113.60", 25562)


@needs_cores
class HostGateHandshakeTest(unittest.TestCase):
    def test_kind_zero_is_told_to_ask_for_a_code(self):
        g = _Gate(self)
        ((to, answer),) = g.send(JOINER, make_connect(0, 0xAB))
        self.assertEqual(answer, bytes([0x13]) + struct.pack(">I", 0xAB) + INVITE_ONLY)
        self.assertLessEqual(len(answer), 53)
        self.assertEqual(g.events, ["T|203.0.x.x"])
        g.send(("203.0.113.60", 25563), make_connect(0, 0xAC))
        self.assertEqual(g.events, ["T|203.0.x.x"], "once per IP")

    def test_an_invite_tag_completes_the_handshake(self):
        g = _Gate(self)
        accept = g.join(JOINER, 0x51)
        self.assertEqual((accept[0], accept[1:5]), (0x12, struct.pack(">I", 0x51)))
        session = struct.unpack(">I", accept[5:9])[0]
        self.assertEqual(g.events, ["joined|203.0.113.60:25562|%d|%d|%s|invite" % (session, 0x51, PLAYER.hex())])
        ((_, again),) = g.send(JOINER, make_connect(1, 0x51, 0, TOKEN))
        self.assertEqual(again, accept, "a lost ACCEPT is sent again")

    def test_admission_comes_before_the_version(self):
        g = _Gate(self)
        ((_, refused),) = g.send(JOINER, make_connect(1, 1, 0, TOKEN, version=3))
        self.assertEqual(refused[5:], b"protocol mismatch: host speaks 2")
        self.assertEqual(g.send(("203.0.113.61", 25562), make_connect(1, 1, 0, b"wrongkey", version=3)), [],
                         "a stranger learns nothing, not even the version")

    def test_a_closing_host(self):
        g = _Gate(self)
        g.command("closing")
        ((_, refused),) = g.send(JOINER, make_connect(1, 1, 0, TOKEN))
        self.assertEqual(refused[5:], b"the session is closing")
        self.assertEqual(g.send(("203.0.113.61", 1), make_connect(1, 1, 0, b"wrongkey")), [])

    def test_capacity_and_a_reconnect_from_the_same_address(self):
        g = _Gate(self, max_clients=1)
        self.assertEqual(g.join(JOINER, 1)[0], 0x12)
        self.assertEqual(g.join(("198.51.100.30", 25562), 2)[5:], b"relay full")
        self.assertEqual(g.join(JOINER, 3)[0], 0x12, "the same address again replaces its old link")

    def test_bad_tags_get_nothing(self):
        g = _Gate(self)
        for n in range(20):
            self.assertEqual(g.send(("198.51.100.40", 1000), make_connect(1, n, 0, b"wrongkey")), [])
        self.assertEqual(g.send(("198.51.100.40", 1000), make_connect(1, 99, 0, TOKEN)), [], "ignored now")

    def test_nobody_answers_punch_or_stun_requests(self):
        g = _Gate(self)
        punch = bytes([0x14]) + b"SBP" + bytes([2]) + b"\0" * 19
        self.assertEqual(g.send(JOINER, punch), [])
        stun = struct.pack(">HHI", 1, 0, 0x2112A442) + os.urandom(12)
        self.assertEqual(g.send(JOINER, stun), [])

    def test_the_hosts_own_client(self):
        g = _Gate(self)
        key = bytes.fromhex(g.info()["local_key"])
        self.assertEqual(len(key), 16)
        self.assertEqual(g.join(("127.0.0.1", 50000), 7, kind=3, secret=key)[0], 0x12)
        self.assertTrue(g.events[-1].endswith("|local"))
        g.command("greeted 127.0.0.1:50000 HostItself")
        self.assertFalse([e for e in g.events if e.startswith("F|")], "no friend record for itself")

    def test_open_mode_is_the_1_1_0_handshake(self):
        g = _Gate(self, mode="open")
        accept = g.join(("198.51.100.5", 1), 2, kind=0, secret=b"")
        self.assertEqual(accept[0], 0x12, "no code needed")
        session = struct.unpack(">I", accept[5:9])[0]
        self.assertEqual(g.events, ["joined|198.51.100.5:1|%d|2|%s|open" % (session, PLAYER.hex())])

    def test_every_answer_is_smaller_than_the_connect(self):
        g = _Gate(self, max_clients=1)
        answers = [d for _, d in g.send(JOINER, make_connect(0, 1))]
        answers.append(g.join(("198.51.100.50", 1), 2))
        answers.append(g.join(("198.51.100.51", 1), 3))  # relay full
        answers += [d for _, d in g.send(JOINER, make_connect(1, 4, 0, TOKEN, version=9))]
        self.assertTrue(answers)
        self.assertTrue(all(len(a) < 64 for a in answers), [len(a) for a in answers])


@needs_cores
class HostGateFriendsTest(unittest.TestCase):
    def test_greeted_joiner_becomes_event_f_with_its_reply_lan(self):
        g = _Gate(self)
        self.assertTrue(g.command("accept " + reply_code(JOINER, ("10.0.0.20", 25562))).startswith("ok|"))
        g.join(JOINER, 9)
        g.command("greeted 203.0.113.60:25562 Eve123")
        self.assertIn("F|%s|Eve123|203.0.113.60:25562|10.0.0.20:25562" % PLAYER.hex(), g.events)

    def test_event_f_cleans_the_name_and_skips_zero_ids(self):
        g = _Gate(self)
        g.join(JOINER, 9)
        g.command("greeted 203.0.113.60:25562 Bad|Name")
        self.assertIn("F|%s|Player|203.0.113.60:25562|0.0.0.0:0" % PLAYER.hex(), g.events)
        g.join(("198.51.100.70", 2000), 10, player=b"\0" * 8)
        g.command("greeted 198.51.100.70:2000 NoId")
        self.assertEqual(len([e for e in g.events if e.startswith("F|")]), 1)

    def test_a_lan_joiner_is_its_own_lan_endpoint(self):
        g = _Gate(self)
        g.join(("192.168.1.20", 25562), 4, kind=0, secret=b"")
        g.command("greeted 192.168.1.20:25562 Neighbour")
        self.assertIn("F|%s|Neighbour|192.168.1.20:25562|192.168.1.20:25562" % PLAYER.hex(), g.events)

    def test_two_live_peers_with_one_player_id(self):
        g = _Gate(self)
        g.join(JOINER, 1)
        g.join(("198.51.100.80", 30000), 2)
        self.assertEqual(g.info()["duplicates"], "1")

    def test_knocks_every_15_s(self):
        g = _Gate(self)
        self.assertEqual(g.command("allow %s|198.51.100.90:25562|192.168.1.30:25562" % PLAYER.hex()), "1")
        g.advance(61000)
        public = [t for t, to in g.punches() if to == ("198.51.100.90", 25562)]
        lan = [t for t, to in g.punches() if to == ("192.168.1.30", 25562)]
        self.assertEqual(public, [1000, 16000, 31000, 46000, 61000], "the first knock goes out with the allow")
        self.assertEqual(lan, public, "the LAN endpoint too: it is on the host's LAN")

    def test_allow_rejects_bad_records(self):
        g = _Gate(self)
        for record in ("", "nothex|1.2.3.4:5|", "%s|1.2.3.4:5" % PLAYER.hex(), "0000000000000000|1.2.3.4:5|",
                       "%s|1.2.3.4:5|6.7.8.9:10|x" % PLAYER.hex(), "%s|1.2.3:5|" % PLAYER.hex(),
                       "%s|0.0.0.0:0|0.0.0.0:0" % PLAYER.hex(), "%s|10.9.9.9:25562|" % PLAYER.hex()):
            self.assertEqual(g.command("allow " + record), "0", record)

    def test_forget(self):
        g = _Gate(self)
        other = os.urandom(8).hex()
        g.command("allow %s|198.51.100.90:25562|" % PLAYER.hex())
        g.command("allow %s|198.51.100.91:25562|" % other)
        self.assertEqual(g.command("forget " + "f" * 16), "0")
        self.assertEqual(g.command("forget " + PLAYER.hex().upper()), "1")
        self.assertEqual(g.command("forget ALL"), "1")
        self.assertEqual(g.info()["friends"], "0")
        start = g.now
        g.advance(20000)
        self.assertEqual(g.punches(since=start + 1), [], "no knocks left")

    def test_a_dropped_friend_is_knocked_at_its_last_endpoint(self):
        g = _Gate(self)
        g.join(JOINER, 3)
        g.command("greeted 203.0.113.60:25562 Eve")
        g.advance(20000)
        self.assertEqual(g.punches(), [], "nobody to knock while it is here")
        g.command("closed 203.0.113.60:25562")
        dropped = g.now
        g.advance(31000)
        self.assertEqual(g.punches(), [(dropped + 10, JOINER), (dropped + 15010, JOINER), (dropped + 30010, JOINER)])

    def test_a_friend_forgotten_while_connected_is_not_knocked_after_its_link_drops(self):
        for who in (PLAYER.hex(), "all"):
            g = _Gate(self)
            g.command("allow %s|203.0.113.60:25562|" % PLAYER.hex())
            g.advance(100)
            self.assertEqual(g.join(JOINER, 7)[0], 0x12)
            g.command("greeted 203.0.113.60:25562 Friend")
            self.assertEqual(g.command("forget " + who), "1")
            g.command("closed 203.0.113.60:25562")
            since = g.now
            g.advance(61000, step=50)
            self.assertEqual(g.punches(since), [], "forget %s: no knocks after the drop" % who)

    def test_forget_all_also_covers_a_joiner_let_in_by_a_reply_this_session(self):
        g = _Gate(self)
        g.command("accept " + reply_code(JOINER, ("10.0.0.20", 25562)))
        self.assertEqual(g.join(JOINER, 8)[0], 0x12)
        g.command("greeted 203.0.113.60:25562 Friend")
        g.command("forget all")
        g.command("closed 203.0.113.60:25562")
        since = g.now + 1  # the accept burst's own first PUNCH went out at g.now
        g.advance(31000, step=50)
        self.assertEqual(g.punches(since), [])

    def test_knocks_pause_while_the_friend_is_connected(self):
        g = _Gate(self)
        g.command("allow %s|203.0.113.60:25562|" % PLAYER.hex())
        g.advance(100)
        g.join(JOINER, 5)
        start = g.now
        g.advance(40000)
        self.assertEqual(g.punches(since=start), [])


@needs_cores
class HostGateAcceptTest(unittest.TestCase):
    def accept(self, g: _Gate, code: str) -> str:
        return g.command("accept " + code)

    def test_a_reply_starts_a_burst_named_by_its_masked_address(self):
        g = _Gate(self)
        self.assertEqual(self.accept(g, reply_code(JOINER, ("10.0.0.20", 25562))),
                         "ok|letting 203.0.x.x through for 60 s|")
        g.advance(70000)
        punches = g.punches()
        self.assertEqual({to for _, to in punches}, {JOINER}, "its LAN endpoint is not on the host's LAN")
        times = [t for t, _ in punches]
        self.assertEqual(times, list(range(1000, 61000, 250)), "every 250 ms for 60 s, from the accept on")
        rounds = [struct.unpack(">I", d[13:17])[0] for _, _, d in g.sent if d[0] == 0x14]
        self.assertEqual(rounds, list(range(1, 241)))

    def test_typed_errors(self):
        g = _Gate(self)
        invite = g.command("invite").split("|")[0]
        good = reply_code(JOINER, ("10.0.0.20", 1))
        cases = {
            "mistyped": good[:-1] + ("1" if good[-1] != "1" else "2"),
            "wrong_kind": invite,
            "tag_mismatch": reply_code(JOINER, ("10.0.0.20", 1), token=os.urandom(8)),
            "newer_version": "SBA2" + reply_code(JOINER, ("10.0.0.20", 1))[4:],
            "bad_address": reply_code(("0.0.0.0", 0), ("0.0.0.0", 0)),
        }
        for want, code in cases.items():
            self.assertEqual(self.accept(g, code), "fail|%s|" % want, want)

    def test_the_hosts_own_endpoint_is_refused(self):
        g = _Gate(self)
        self.assertEqual(self.accept(g, reply_code(("0.0.0.0", 0), _Gate.HOST_LAN)), "fail|own_endpoint|")

    def test_lan_rules(self):
        g = _Gate(self)
        self.assertEqual(self.accept(g, reply_code(("0.0.0.0", 0), ("192.168.1.20", 80))), "fail|unreachable|",
                         "a LAN port below 1024")
        self.assertEqual(self.accept(g, reply_code(("0.0.0.0", 0), ("10.0.0.20", 25562))), "fail|unreachable|",
                         "a LAN address outside the host's subnets")
        self.assertTrue(self.accept(g, reply_code(JOINER, ("192.168.1.20", 25562))).startswith("ok|"))
        g.advance(1000)
        self.assertEqual({to for _, to in g.punches()}, {JOINER, ("192.168.1.20", 25562)}, "the same NAT: both")

    def test_at_most_eight_bursts(self):
        g = _Gate(self)
        for n in range(8):
            self.assertTrue(self.accept(g, reply_code(("198.51.100.%d" % (n + 1), 25562), ("0.0.0.0", 0))).startswith("ok"))
        self.assertTrue(self.accept(g, reply_code(("198.51.100.1", 25562), ("0.0.0.0", 0))).startswith("ok"),
                        "the same reply again restarts its burst")
        self.assertEqual(self.accept(g, reply_code(("198.51.100.9", 25562), ("0.0.0.0", 0))), "fail|busy|")
        g.advance(61000)
        self.assertTrue(self.accept(g, reply_code(("198.51.100.9", 25562), ("0.0.0.0", 0))).startswith("ok"))

    def test_a_burst_ends_once_its_joiner_is_in(self):
        g = _Gate(self)
        self.accept(g, reply_code(JOINER, ("0.0.0.0", 0)))
        g.advance(1000)
        g.join(JOINER, 8)
        joined = g.now
        g.advance(5000)
        self.assertEqual(g.punches(since=joined + 1), [])

    def test_a_close_stops_all_punching(self):
        g = _Gate(self)
        self.accept(g, reply_code(JOINER, ("0.0.0.0", 0)))
        g.command("allow %s|198.51.100.90:25562|" % PLAYER.hex())
        g.advance(1000)
        g.command("closing")
        closed = g.now
        g.advance(30000)
        self.assertEqual(g.punches(since=closed + 1), [])
        self.assertEqual(self.accept(g, reply_code(("198.51.100.7", 25562), ("0.0.0.0", 0))), "fail|closing|")

    def test_the_pair_verdict_comes_with_the_accept(self):
        g = _Gate(self, stun="")
        self.assertTrue(self.accept(g, reply_code(JOINER, ("0.0.0.0", 0), flags=2)).endswith("|"),
                        "the host's own filtering is not known: no verdict")


@needs_cores
class HostGateInviteAndEventsTest(unittest.TestCase):
    def decode(self, code: str):
        import ctypes
        vals = [ctypes.c_uint32(), ctypes.c_int(), ctypes.c_uint32(), ctypes.c_int(), ctypes.c_int()]
        token = ctypes.create_string_buffer(8)
        r = DLL.sbcoop_c_code_decode(code.encode(), 1, None, *[ctypes.byref(v) for v in vals], token)
        return r, [v.value for v in vals], token.raw

    def test_the_invite_is_lan_only_until_a_mapping_is_known(self):
        g = _Gate(self)
        r, (pub_ip, pub_port, lan_ip, lan_port, flags), token = self.decode(g.command("invite").split("|")[0])
        self.assertEqual((r, pub_ip, pub_port, lan_ip, lan_port, token), (0, 0, 0, ip_int("192.168.1.10"), 25560, TOKEN))
        self.assertEqual(flags & 8, 8, "LAN only")

    def test_a_new_invite_retires_the_old_one(self):
        g = _Gate(self)
        old = g.command("invite").split("|")
        new = g.command("invite new").split("|")
        self.assertNotEqual(old[1], new[1])
        self.assertEqual(g.info()["token"], new[1])
        self.assertEqual(g.send(JOINER, make_connect(1, 1, 0, TOKEN)), [], "the old token's tag is silent now")
        self.assertEqual(len(g.send(JOINER, make_connect(1, 2, 0, bytes.fromhex(new[1])))), 1)

    def test_no_invite_without_any_address(self):
        g = _Gate(self, lan_ip=None)
        self.assertEqual(g.command("invite"), "|" + TOKEN.hex(), "no STUN answer and no LAN address: nothing to dial")

    def test_a_token_is_made_when_none_is_configured(self):
        g = _Gate(self, token=None)
        token = g.info()["token"]
        self.assertNotEqual(token, "0" * 16)
        self.assertEqual(g.command("invite").split("|")[1], token)

    def test_close_finished_event(self):
        g = _Gate(self)
        g.command("close_finished 3")
        self.assertEqual(g.events, ["C|3"])

    def test_no_stun_answer_is_event_u(self):
        g = _Gate(self)
        g.advance(10)
        self.assertEqual(g.events, ["U|no STUN servers configured"])
        self.assertEqual(g.info()["flags"], "8", "LAN only")

    def test_the_event_queue_is_bounded_and_drops_t_first(self):
        g = _Gate(self)
        g.command("hold")
        for n in range(100):
            g.send(("198.%d.%d.1" % (51 + n // 200, n % 200), 1000), make_connect(0, n))
        g.command("close_finished 2")
        self.assertEqual(g.command("release"), "64")
        self.assertEqual(len(g.events), 64)
        self.assertEqual(g.events[-1], "C|2", "a full queue still takes the close event")
        self.assertTrue(all(e.startswith("T|") for e in g.events[:-1]))


if __name__ == "__main__":
    unittest.main()
