"""Loopback integration of the 1.2.0 wiring (split out of test_native.py): the real RelayHost and NetClient
of SBCoopNet.dll in this process, STUN answered by tests/stun_server.py's FakeStunServer, everything reached
through the sbcoop_c_* mirrors of the SBNet_* bindings (spec section 9).

- the full invite flow: host, invite code, connect_code, reply code, accept, punches, a peer-reflexive lock,
  W "<hostName>'s game", and a close that still reaches the code-joined player with Q;
- admission on the real socket: kind 0 gets the invite-codes REFUSE (rate-limited, one T event), a bad tag
  gets silence, the host's own client gets in only with its local key;
- coop_netcheck on its own socket, on the host socket and on a live dial socket, against fake servers;
- settings, typed errors, knocks, the busy client port, disconnect during a dial, and the clipboard;
- auto-accept's clipboard watch (section 7): over a scripted clipboard, only a reply code copied after the watch
  started ever leaves the DLL, once; on the real clipboard, one that asks watchers to leave it alone never does.
"""
from __future__ import annotations

import ctypes
import os
import socket
import struct
import time
import unittest
from typing import Callable, Optional

from relay.sbcoop_relay import make_connect
from tests import native_dll
from tests.native_dll import Bindings, FakeClipboard, black_hole_address, heap_holds, ip_int
from tests.stun_server import FakeStunServer
from tests.wire_client import WireClient

DLL = native_dll.load()
needs_bindings = unittest.skipIf(DLL is None or not hasattr(DLL, "sbcoop_c_configure"),
                                 "native/build/SBCoopNet.dll with the 1.2.0 bindings not built")
B = Bindings(DLL) if DLL is not None and hasattr(DLL, "sbcoop_c_configure") else None
INVITE_ONLY = "this host uses invite codes: ask for one"
PLAYER = "0123456789abcdef"
TOKEN = "a1b2c3d4e5f60718"  # a fixed test value, not a secret  gitleaks:allow


def wait_for(predicate: Callable[[], object], timeout: float, step: float = 0.01):
    deadline = time.monotonic() + timeout
    while True:
        value = predicate()
        if value or time.monotonic() >= deadline:
            return value
        time.sleep(step)


def free_udp_port(ip: str = "127.0.0.1") -> int:
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    s.bind((ip, 0))
    port = s.getsockname()[1]
    s.close()
    return port


def machine_ip() -> Optional[str]:
    """This PC's private LAN address (the route to a documentation address; no packet is sent), or None."""
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    try:
        s.connect(("192.0.2.1", 9))
        ip = s.getsockname()[0]
    except OSError:
        return None
    finally:
        s.close()
    first, second = (int(x) for x in ip.split(".")[:2])
    private = first == 10 or (first == 172 and 16 <= second <= 31) or (first == 192 and second == 168)
    return ip if private else None


def stun_list(server: FakeStunServer) -> str:
    """Two mapping servers with different IPs (the fake serves both): mapping can be told apart."""
    return "%s:%d,%s:%d" % (server.primary[0], server.primary[1], server.alternate[0], server.primary[1])


def raw_connect(kind: int, nonce: int, secret: bytes, cookie: int = 0, player: bytes = b"\0" * 8) -> bytes:
    out = ctypes.create_string_buffer(64)
    n = DLL.sbcoop_c_make_connect(kind, nonce, cookie, secret, len(secret), player, out, 64)
    assert n == 64
    return out.raw[:64]


def exchange(sock: socket.socket, data: bytes, to, wait: float = 0.6) -> Optional[bytes]:
    sock.sendto(data, to)
    sock.settimeout(wait)
    try:
        return sock.recv(2048)
    except (socket.timeout, OSError):
        return None


def receive_or_fail(test: unittest.TestCase, sock: socket.socket) -> bytes:
    try:
        return sock.recvfrom(2048)[0]
    except socket.timeout:
        test.fail("nothing arrived within %.1f s" % sock.gettimeout())


def poll_frames(prefix: str, timeout: float = 5.0) -> Optional[str]:
    buf = ctypes.create_string_buffer(300 * 1024)
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if DLL.sbcoop_c_poll(buf, len(buf)) >= 0:
            msg = buf.value.decode()
            if msg.startswith(prefix):
                return msg
        else:
            time.sleep(0.01)
    return None


class _Loopback(unittest.TestCase):
    """Every test starts from a clean DLL: invite admission, STUN that never answers, no fixed adapters."""

    def setUp(self) -> None:
        self.servers = []
        self.sockets = []
        self.client_port = free_udp_port()
        for key, value in (("admission", "invite"), ("trusted", ""), ("player_id", PLAYER), ("invite_token", TOKEN),
                           ("client_port", str(self.client_port)), ("stun", black_hole_address()),
                           ("stun_change", black_hole_address())):
            self.assertEqual(B.configure(key, value), (True, ""), key)
        B.set_adapters("", "", "")

    def tearDown(self) -> None:
        DLL.sbcoop_c_disconnect()
        DLL.sbcoop_c_host_stop()
        B.set_adapters(None)
        for s in self.sockets:
            s.close()
        for server in self.servers:
            server.close()
        B.host_events()
        native_dll.keep_stun_local(DLL)

    def fake_stun(self, mapped=None) -> FakeStunServer:
        server = FakeStunServer(mapped=mapped)
        self.servers.append(server)
        return server

    def use_stun(self, server: FakeStunServer) -> None:
        self.assertEqual(B.configure("stun", stun_list(server)), (True, ""))
        self.assertEqual(B.configure("stun_change", "%s:%d" % server.primary), (True, ""))

    def udp(self, ip: str = "127.0.0.1") -> socket.socket:
        s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        s.bind((ip, 0))
        self.sockets.append(s)
        return s

    def host(self, name: str = "Nova") -> int:
        port, err = B.host_start(0, 8, name)
        self.assertNotEqual(port, 0, err)
        return port

    def wait_event(self, prefix: str, timeout: float = 5.0) -> Optional[str]:
        seen = []

        def poll():
            event = B.host_poll()
            if event is not None:
                seen.append(event)
            return next((e for e in seen if e.startswith(prefix)), None)

        return wait_for(poll, timeout)


@needs_bindings
class InviteFlowTest(_Loopback):
    def test_the_full_invite_flow_ends_in_a_welcome_and_a_close_reaches_the_joiner(self):
        lan = machine_ip()
        if lan is None:
            self.skipTest("this PC has no private LAN address to stand in for the joiner's reply endpoint")
        # The host's STUN reports a public endpoint nobody listens on, so nothing reaches the host before
        # coop_accept: the joiner gets in only through the punches (a peer-reflexive lock).
        dead = ("127.0.0.2", free_udp_port("127.0.0.2"))
        self.use_stun(self.fake_stun(mapped=dead))
        B.set_adapters(lan + "/32", lan, lan)
        port = self.host("Nova")
        mapping = self.wait_event("M|")
        self.assertIsNotNone(mapping, "the host's mapping is announced")
        self.assertEqual(mapping.split("|")[2], "127.0.0.2:%d" % dead[1])
        code, token, err = B.host_invite()
        self.assertTrue(code.startswith("SBJ1-"), err)
        self.assertEqual(token, TOKEN, "the configured token is the invite's")
        self.assertEqual(B.read_code(code)[0], "invite")

        # the joiner: its own STUN, no LAN of its own (no LAN candidate), its LAN address in the reply
        self.use_stun(self.fake_stun())
        B.set_adapters("", "", lan)
        self.assertEqual(B.connect_code(code), (True, ""))
        info = wait_for(lambda: (lambda i: i if i["reply"] else None)(B.client_info()), 5)
        self.assertIsNotNone(info, "a reply code appears once the joiner's STUN answers")
        self.assertTrue(info["reply"].startswith("SBA1-"))
        self.assertEqual(B.read_code(info["reply"])[0], "reply")
        time.sleep(1.5)
        self.assertEqual(B.state()[0], 1, "nobody gets in before coop_accept")
        self.assertEqual(native_dll.host_info(DLL)[2], 0)

        ok, message, _verdict = B.host_accept(info["reply"])
        self.assertTrue(ok, message)
        self.assertRegex(message, r"^letting \d+\.\d+\.x\.x through for 60 s$")
        self.assertTrue(wait_for(lambda: B.state()[0] == 2, 5), B.state())
        info = B.client_info()
        self.assertEqual(info["phase"], "connected")
        self.assertEqual(info["path"], "reflexive", "locked onto the source of the host's punches")
        self.assertEqual(info["host"], "%s:%d" % (lan, port), "the host endpoint actually used")
        self.assertGreater(info["punches"], 0)

        DLL.sbcoop_c_send(b"H|2|Joiner", 0)
        welcome = poll_frames("W|")
        self.assertIsNotNone(welcome)
        self.assertTrue(welcome.endswith("|2|Nova's game"), welcome)
        friend = self.wait_event("F|")
        self.assertIsNotNone(friend, "a greeted joiner with a player id is a friend")
        self.assertEqual(friend.split("|")[1:3], [PLAYER, "Joiner"])

        self.assertEqual(native_dll.host_close(DLL, b"host closed the session"), (True, b""))
        self.assertEqual(poll_frames("Q|"), "Q|host closed the session")
        self.assertTrue(wait_for(lambda: B.state()[0] == 3, 4))
        self.assertEqual(B.state()[1], "the relay closed the connection")
        self.assertEqual(self.wait_event("C|"), "C|1", "the close finished with one player told")

    def test_a_valid_invite_tag_admits_a_joiner_on_the_public_path(self):
        self.use_stun(self.fake_stun())
        port = self.host("Nova")
        self.assertIsNotNone(self.wait_event("M|"))
        code, _token, err = B.host_invite()
        self.assertTrue(code, err)
        self.assertEqual(B.connect_code(code), (True, ""))
        self.assertTrue(wait_for(lambda: B.state()[0] == 2, 5), B.state())
        info = B.client_info()
        self.assertEqual((info["path"], info["host"]), ("public", "127.0.0.1:%d" % port))
        DLL.sbcoop_c_send(b"H|2|Joiner", 0)
        self.assertEqual((poll_frames("W|") or "no welcome").split("|")[2:], ["2", "Nova's game"])

    def test_a_retired_invite_no_longer_gets_in(self):
        self.use_stun(self.fake_stun())
        self.host()
        self.assertIsNotNone(self.wait_event("M|"))
        old, _, _ = B.host_invite()
        new, token, _ = B.host_invite(rotate=True)
        self.assertNotEqual(old, new)
        self.assertNotEqual(token, TOKEN)
        self.assertEqual(B.connect_code(old), (True, ""))
        time.sleep(2.5)
        self.assertEqual(B.state()[0], 1, "the old token's tag gets silence")
        DLL.sbcoop_c_disconnect()
        self.assertEqual(B.connect_code(new), (True, ""))
        self.assertTrue(wait_for(lambda: B.state()[0] == 2, 5), B.state())


@needs_bindings
class AdmissionOnTheSocketTest(_Loopback):
    def test_kind_zero_gets_the_invite_codes_refuse_once_and_one_tried_event(self):
        port = self.host()
        sock = self.udp()
        refuse = exchange(sock, make_connect(0x1001, 0), ("127.0.0.1", port))
        self.assertIsNotNone(refuse)
        self.assertEqual(refuse, bytes([0x13]) + struct.pack(">I", 0x1001) + INVITE_ONLY.encode())
        self.assertLessEqual(len(refuse), 53, "never more than the 64-byte CONNECT")
        self.assertIsNone(exchange(sock, make_connect(0x1002, 0), ("127.0.0.1", port)),
                          "one refusal per endpoint per 10 s")
        other = self.udp()
        self.assertIsNotNone(exchange(other, make_connect(0x1003, 0), ("127.0.0.1", port)), "another endpoint is told")
        events = [e for e in B.host_events() if e.startswith("T|")]
        self.assertEqual(events, ["T|127.0.x.x"], "one event per IP, masked")

    def test_a_1_1_0_client_reads_the_refusal(self):
        port = self.host()
        old = WireClient(port)
        self.addCleanup(old.close)
        self.assertEqual(list(old.inbox), ["E|" + INVITE_ONLY])
        self.assertTrue(old.closed)

    def test_a_bad_tag_gets_silence_and_the_current_token_a_challenge(self):
        port = self.host()
        sock = self.udp()
        wrong = raw_connect(1, 0x2001, os.urandom(8), player=bytes.fromhex(PLAYER))
        self.assertIsNone(exchange(sock, wrong, ("127.0.0.1", port), wait=1.0), "a bad tag gets nothing")
        right = raw_connect(1, 0x2002, bytes.fromhex(TOKEN), player=bytes.fromhex(PLAYER))
        challenge = exchange(sock, right, ("127.0.0.1", port))
        self.assertIsNotNone(challenge)
        self.assertEqual(challenge[:5], bytes([0x11]) + struct.pack(">I", 0x2002))

    def test_the_hosts_own_client_gets_in_only_with_its_local_key(self):
        port = self.host("Nova")
        err = ctypes.create_string_buffer(256)
        self.assertEqual(DLL.sbcoop_c_connect(b"127.0.0.1", port, err, len(err)), 1)
        self.assertTrue(wait_for(lambda: B.state()[0] == 2, 5), B.state())
        DLL.sbcoop_c_send(b"H|2|Nova", 0)
        self.assertEqual((poll_frames("W|") or "no welcome").split("|")[2:], ["2", "Nova's game"])
        self.assertEqual([e for e in B.host_events() if e.startswith("F|")], [], "the host's own client is no friend")
        forged = raw_connect(3, 0x3001, os.urandom(16))
        self.assertIsNone(exchange(self.udp(), forged, ("127.0.0.1", port), wait=1.0), "a wrong local key: silence")

    def test_open_admission_lets_a_1_1_0_client_in_while_hosting(self):
        port = self.host()
        self.assertEqual(B.configure("admission", "open"), (True, ""))
        c = WireClient(port)
        self.addCleanup(c.close)
        self.assertIsNotNone(c.hello("Old"))
        self.assertEqual(B.configure("admission", "invite"), (True, ""))
        late = WireClient(port)
        self.addCleanup(late.close)
        self.assertEqual(list(late.inbox), ["E|" + INVITE_ONLY], "coop_admission applies to the running host")


@needs_bindings
class HostRequestsTest(_Loopback):
    def test_without_stun_the_invite_is_lan_only_and_the_host_says_why(self):
        lan = machine_ip() or "192.168.77.5"
        B.set_adapters(lan + "/24", lan, lan)
        port = self.host()
        # (while the host thread is still starting, its LAN endpoint is not known yet)
        flags, public, lan_endpoint, age = wait_for(lambda: (lambda n: n if n and n[2] else None)(B.host_network()), 2)
        self.assertEqual((flags, public, age), (8, "", -1), "lan only until a STUN server answers")
        self.assertEqual(lan_endpoint, "%s:%d" % (lan, port))
        code, _, _ = B.host_invite()
        self.assertTrue(code.startswith("SBJ1-"), "a LAN-only invite")
        self.assertIn("LAN only", B.read_code(code)[1])
        self.assertTrue(self.wait_event("U|", 5).startswith("U|no STUN server answered"))

    def test_a_knock_reaches_a_remembered_friend_and_forget_drops_it(self):
        lan = machine_ip()
        if lan is None:
            self.skipTest("this PC has no private LAN address for the friend's endpoint")
        B.set_adapters(lan + "/32", lan, lan)
        self.host()
        friend = self.udp(lan)
        friend.settimeout(2)
        record = "%s|0.0.0.0:0|%s:%d" % ("fedcba9876543210", lan, friend.getsockname()[1])
        self.assertTrue(B.host_allow(record))
        punch = receive_or_fail(self, friend)
        self.assertEqual(punch[:5], b"\x14SBP\x02", "the first knock goes out at once")
        self.assertEqual(len(punch), 24)
        self.assertFalse(B.host_allow("junk"))
        self.assertEqual(B.host_forget("fedcba9876543210"), 1)
        self.assertEqual(B.host_forget("all"), 0)

    def test_a_knock_queued_while_the_host_starts_goes_out(self):
        # The mod knocks its friends right after SBNet_HostStart, while the host thread still looks up its STUN
        # servers (a name never looked up before makes sure of that): those knocks wait for the session.
        lan = machine_ip()
        if lan is None:
            self.skipTest("this PC has no private LAN address for the friend's endpoint")
        fresh = self.udp()
        self.assertEqual(B.configure("stun", "127.0.0.1:%d" % fresh.getsockname()[1]), (True, ""))
        B.set_adapters(lan + "/32", lan, lan)
        friend = self.udp(lan)
        friend.settimeout(3)
        self.host()
        self.assertEqual(B.host_invite()[2], "the host is starting")
        self.assertTrue(B.host_allow("%s|0.0.0.0:0|%s:%d" % ("fedcba9876543210", lan, friend.getsockname()[1])))
        punch = receive_or_fail(self, friend)
        self.assertEqual(punch[:5], b"\x14SBP\x02", "the queued knock went out once the session ran")

    def test_a_knock_forgotten_while_the_host_starts_never_goes_out(self):
        lan = machine_ip()
        if lan is None:
            self.skipTest("this PC has no private LAN address for the friend's endpoint")
        fresh = self.udp()
        self.assertEqual(B.configure("stun", "127.0.0.1:%d" % fresh.getsockname()[1]), (True, ""))
        B.set_adapters(lan + "/32", lan, lan)
        friend = self.udp(lan)
        friend.settimeout(1.5)
        self.host()
        self.assertTrue(B.host_allow("%s|0.0.0.0:0|%s:%d" % ("fedcba9876543210", lan, friend.getsockname()[1])))
        self.assertEqual(B.host_forget("FEDCBA9876543210"), 1, "the id in any case")
        with self.assertRaises(socket.timeout):
            friend.recvfrom(2048)

    def test_new_stun_names_still_resolve_after_many_others(self):
        # The DLL keeps the STUN names it looked up (at most 32); a full cache makes room, so a name configured
        # late in a long session is still looked up.
        holes = [self.udp() for _ in range(40)]
        for hole in holes:
            name = "127.0.0.1:%d" % hole.getsockname()[1]
            self.assertEqual(B.configure("stun", name), (True, ""))
            self.assertEqual(B.configure("stun_change", name), (True, ""))
            self.host()
            DLL.sbcoop_c_host_stop()
        self.use_stun(self.fake_stun())
        self.host()
        self.assertIsNotNone(self.wait_event("M|", 4), "the newest servers were looked up and answered")

    def test_requests_without_a_host_say_not_hosting(self):
        self.assertEqual(B.host_invite(), ("", "", "not hosting"))
        self.assertEqual(B.host_accept("SBA1-0000"), (False, "not hosting", ""))
        self.assertIsNone(B.host_network())
        self.assertFalse(B.host_allow("0123456789abcdef|0.0.0.0:0|0.0.0.0:0"))

    def test_settings_are_checked_and_never_echoed(self):
        self.assertEqual(B.configure("client_port", "80"), (False, "bad value for client_port"))
        self.assertEqual(B.configure("stun", "secret$value:1"), (False, "bad value for stun"))
        self.assertEqual(B.configure("player_id", "0000000000000000"), (False, "bad value for player_id"))
        self.assertEqual(B.configure("trusted", "10.0.0.0/33"), (False, "bad value for trusted"))
        self.assertEqual(B.configure("admission", "maybe"), (False, "bad value for admission"))
        self.assertEqual(B.configure("colour", "blue"), (False, "unknown setting"))
        self.assertEqual(B.configure("trusted", "25.0.0.0/8, 100.64.0.0/10"), (True, ""))


@needs_bindings
class CodeDialTest(_Loopback):
    def test_typed_errors_come_back_from_connect_code(self):
        self.assertEqual(B.connect_code("SBJ1-AAAAAA"), (False, "mistyped"))
        reply = ctypes.create_string_buffer(128)
        DLL.sbcoop_c_code_reply(ip_int("1.2.3.4"), 40000, 0, 0, 1, bytes(8), reply, 128)
        self.assertEqual(B.connect_code(reply.value.decode()), (False, "wrong_kind"))
        self.assertEqual(B.state()[0], 0, "a refused code starts no dial")

    def test_a_refusal_reaches_the_mod_word_for_word(self):
        # The mod acts on REFUSE texts ("the session is closing" ends the dial as Q does): a code dial reports
        # them exactly, after "the host refused us: ".
        fake_host = self.udp()
        fake_host.settimeout(3)
        invite = ctypes.create_string_buffer(128)
        DLL.sbcoop_c_code_invite(ip_int("127.0.0.1"), fake_host.getsockname()[1], 0, 0, 1, bytes.fromhex(TOKEN), invite, 128)
        self.assertEqual(B.connect_code(invite.value.decode()), (True, ""))
        data, source = fake_host.recvfrom(2048)
        self.assertEqual((len(data), data[0], data[13]), (64, 0x10, 1), "a kind-1 CONNECT")
        fake_host.sendto(bytes([0x13]) + data[5:9] + b"the session is closing", source)
        self.assertTrue(wait_for(lambda: B.state()[0] == 3, 3), B.state())
        self.assertEqual(B.state()[1], "the host refused us: the session is closing")
        self.assertEqual(B.client_info()["phase"], "failed")

    def test_a_busy_client_port_falls_back_with_the_warning(self):
        holder = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        holder.setsockopt(socket.SOL_SOCKET, socket.SO_EXCLUSIVEADDRUSE, 1)
        holder.bind(("0.0.0.0", self.client_port))
        self.sockets.append(holder)
        invite = ctypes.create_string_buffer(128)
        DLL.sbcoop_c_code_invite(ip_int("127.0.0.1"), free_udp_port(), 0, 0, 1, bytes.fromhex(TOKEN), invite, 128)
        ok, warning = B.connect_code(invite.value.decode())
        self.assertTrue(ok, warning)
        self.assertRegex(warning, r"^UDP port %d is busy \(another copy of the game\?\); using port \d+, so your reply "
                                  r"code lasts this session$" % self.client_port)
        self.assertEqual(B.client_info()["warning"], warning)

    def test_disconnect_never_blocks_a_dial_and_the_next_one_gets_the_port_back(self):
        invite = ctypes.create_string_buffer(128)
        DLL.sbcoop_c_code_invite(ip_int("127.0.0.1"), free_udp_port(), 0, 0, 1, bytes.fromhex(TOKEN), invite, 128)
        self.assertEqual(B.connect_code(invite.value.decode()), (True, ""))
        time.sleep(0.2)
        start = time.monotonic()
        DLL.sbcoop_c_disconnect()
        self.assertLess(time.monotonic() - start, 0.1)
        self.assertEqual(B.state()[0], 0)
        self.assertEqual(B.connect_code(invite.value.decode()), (True, ""), "our own last dial is waited for: no warning")
        self.assertTrue(wait_for(lambda: B.client_info()["phase"] in ("stun", "dialing"), 3))
        self.assertEqual(B.client_info()["warning"], "")


@needs_bindings
class NetCheckTest(_Loopback):
    def wait_result(self, timeout: float = 10.0):
        return wait_for(lambda: (lambda r: r if r[0] in ("done", "failed") else None)(B.net_check_result()), timeout)

    def test_netcheck_on_its_own_socket_reports_the_router(self):
        self.use_stun(self.fake_stun())
        self.assertEqual(B.net_check(), (True, ""))
        self.assertEqual(B.net_check(), (False, "a check is already running"))
        state, summary, err = self.wait_result()
        self.assertEqual(state, "done", err)
        self.assertIn("endpoint-independent", summary)
        self.assertIn("port kept", summary, "the check used its own socket's port")
        self.assertIn("filtering", summary)
        self.assertIn("127.0.x.x", summary, "the public address is masked")

    def test_netcheck_without_an_answer_fails_with_the_reason(self):
        self.assertEqual(B.net_check(), (True, ""))
        state, _summary, err = self.wait_result(15)
        self.assertEqual((state, err), ("failed", "no STUN server answered"))

    def test_netcheck_while_hosting_runs_on_the_host_socket(self):
        server = self.fake_stun()
        self.use_stun(server)
        port = self.host()
        self.assertIsNotNone(self.wait_event("M|"))
        before = len(server.requests)
        self.assertEqual(B.net_check(), (True, ""))
        self.assertEqual(self.wait_result()[0], "done")
        sources = {source for _local, source, _change in server.requests[before:]}
        self.assertEqual(sources, {("127.0.0.1", port)}, "every request of the check came from the host socket")

    def test_netcheck_while_dialing_runs_on_the_dial_socket(self):
        server = self.fake_stun()
        self.use_stun(server)
        invite = ctypes.create_string_buffer(128)
        DLL.sbcoop_c_code_invite(ip_int("127.0.0.1"), free_udp_port(), 0, 0, 1, bytes.fromhex(TOKEN), invite, 128)
        self.assertEqual(B.connect_code(invite.value.decode()), (True, ""))
        self.assertTrue(wait_for(lambda: B.client_info()["reply"], 5), "the dial's own STUN answered")
        before = len(server.requests)
        self.assertEqual(B.net_check(), (True, ""))
        state, summary, err = self.wait_result()
        self.assertEqual(state, "done", err)
        self.assertIn("filtering", summary)
        changes = [c for _local, _source, c in server.requests[before:] if c]
        self.assertTrue(changes, "the check measured filtering with change requests")
        sources = {source for _local, source, _change in server.requests[before:]}
        self.assertEqual(sources, {("127.0.0.1", self.client_port)}, "every request came from the dial socket")


@needs_bindings
class ClipboardTest(unittest.TestCase):
    def timing(self, copy_ms: int, paste_ms: int):
        copied, pasted = ctypes.c_int(0), ctypes.c_int(0)
        out = ctypes.create_string_buffer(256)
        n = DLL.sbcoop_c_clipboard_timing(copy_ms, paste_ms, ctypes.byref(copied), ctypes.byref(pasted), out, 256)
        return n, out.value.decode(), copied.value, pasted.value

    def test_a_copy_and_a_paste_come_back_through_the_helper_thread(self):
        n, text, _, _ = self.timing(0, 0)
        self.assertEqual((n, text), (len("SBJ1-TEST-CODE"), "SBJ1-TEST-CODE"))

    def test_a_slow_clipboard_never_holds_the_caller(self):
        n, _text, copied, pasted = self.timing(1000, 0)
        self.assertLess(copied, 50, "copy only hands the text over")
        self.assertEqual(n, -1, "the paste behind the slow copy gets no answer in time")
        self.assertLess(pasted, 400, "paste waits at most 0.2 s")
        n, _text, _copied, pasted = self.timing(0, 1000)
        self.assertEqual(n, -1)
        self.assertGreaterEqual(pasted, 150)
        self.assertLess(pasted, 400)

    def test_copy_refuses_what_it_cannot_carry(self):
        self.assertFalse(B.copy_text(""))
        self.assertFalse(B.copy_text("x" * 2000))

    def test_the_real_clipboard_gets_the_code_without_history_or_cloud(self):
        board = WindowsClipboardProbe()
        saved = board.save()
        if saved is None:
            self.skipTest("the clipboard holds more than plain text (or another program holds it), which this test "
                          "could not put back exactly")
        try:
            self.assertTrue(B.copy_text("SBJ1-CLIPBOARD-TEST"))
            self.assertTrue(wait_for(lambda: board.read_text() == "SBJ1-CLIPBOARD-TEST", 2), board.read_text())
            names = board.format_names()
            self.assertIn("ExcludeClipboardContentFromMonitorProcessing", names)
            self.assertEqual(board.dword("CanIncludeInClipboardHistory"), 0)
            self.assertEqual(board.dword("CanUploadToCloudClipboard"), 0)
            self.assertEqual(B.paste_text(), "SBJ1-CLIPBOARD-TEST", "paste reads it back once")
        finally:
            board.restore(saved)


def reply_code(pub=("203.0.113.60", 25562), lan=("10.0.0.20", 25562), flags=0x25, token=b"\x01" * 8) -> str:
    out = ctypes.create_string_buffer(128)
    assert DLL.sbcoop_c_code_reply(ip_int(pub[0]), pub[1], ip_int(lan[0]), lan[1], flags, token, out, len(out)) > 0
    return out.value.decode()


def invite_code(pub=("203.0.113.70", 25560), lan=("10.0.0.30", 25560), flags=0x25, token=b"\x02" * 8) -> str:
    out = ctypes.create_string_buffer(128)
    assert DLL.sbcoop_c_code_invite(ip_int(pub[0]), pub[1], ip_int(lan[0]), lan[1], flags, token, out, len(out)) > 0
    return out.value.decode()


@needs_bindings
class ClipboardWatchTest(unittest.TestCase):
    """Auto-accept's watch over a scripted clipboard (FakeClipboard): what it opens, reads and keeps."""

    def setUp(self) -> None:
        self.board = FakeClipboard(DLL, watch_every_ms=20)
        self.addCleanup(self.board.close)

    def settle(self, board: Optional[FakeClipboard] = None, looks: int = 4) -> None:
        """Waits for `looks` more sequence-number reads: a look that opens reads it twice, so 4 more means a
        whole look began after the last change and ended (kept or dropped what it found)."""
        board = board or self.board
        start = board.counts()["looks"]
        self.assertTrue(wait_for(lambda: board.counts()["looks"] >= start + looks, 3), "the watch keeps looking")

    def test_only_a_reply_code_ever_leaves_the_dll(self):
        self.assertTrue(self.board.watch(True))
        self.settle()
        code = reply_code()
        typo = code[:12] + ("Y" if code[12] == "Z" else "Z") + code[13:]
        for text in ("hello", "correct horse battery staple", "SBA1-NOT-A-CODE", invite_code(), typo, "my code: " + code):
            self.board.put(text)
            self.settle()
            self.assertIsNone(self.board.reply(), "%r never reaches Lua" % text)
        self.board.put("  " + code.lower().replace("-", " ") + "\r\n")  # as a chat program copies it
        self.assertEqual(wait_for(self.board.reply, 3), code, "a reply code, in its printed form")
        self.assertIsNone(self.board.reply(), "taken once")

    def test_a_text_that_only_starts_like_a_reply_code_leaves_no_copy_in_the_heap(self):
        """Spec section 7: what is not a reply code is wiped and dropped. A text that starts like one goes to the
        decoder, so the decoder must not leave copies of it (as it spells it: upper case, no dashes) either."""
        note = "sba-my private note: the quick brown fox jumps over the lazy dog, 0123456789"
        self.board.watch(True)
        self.settle()
        self.board.put(note)
        self.assertTrue(wait_for(lambda: self.board.counts()["reads"] == 1, 3), "the watch read it")
        self.settle()
        self.assertIsNone(self.board.reply())
        held = heap_holds(DLL, note)
        if held is None:
            self.skipTest("the C runtime heap could not be walked")
        self.assertFalse(held, "the decoder left a copy of the note in the heap")

    def test_a_text_its_program_renders_only_when_asked_is_one_change(self):
        """GetClipboardData renders a text its program supplies only on demand (Office, Qt apps), and Windows counts
        that render as a change: the look that rendered it must not take it for a new copy at the next look."""
        self.board.watch(True)
        self.settle()
        code = reply_code()
        self.board.put(code, FakeClipboard.DELAYED)
        self.assertEqual(wait_for(self.board.reply, 3), code)
        self.settle()
        self.assertIsNone(self.board.reply(), "its render is not a second copy")
        self.assertEqual(self.board.counts()["reads"], 1, "read once")

    def test_a_copy_that_lands_just_before_the_open_is_checked_again_and_never_read(self):
        """Another program's copy between the look's checks and its OpenClipboard (here a password manager's, which
        asks watchers to leave it alone) is never read: the look starts over at the next poll."""
        self.board.watch(True)
        self.settle()
        self.board.stage(reply_code(pub=("203.0.113.63", 25562)), FakeClipboard.EXCLUDE)  # lands at the next open
        self.board.put(reply_code())
        self.settle()
        self.settle()
        self.assertIsNone(self.board.reply(), "neither the code it checked nor the one that replaced it")
        counts = self.board.counts()
        self.assertEqual((counts["opens"], counts["reads"]), (1, 0), "opened once, and what asks to be left alone unread")

    def test_content_that_asks_to_be_left_alone_or_holds_no_text_is_never_opened(self):
        self.board.watch(True)
        self.settle()
        for flags in (FakeClipboard.EXCLUDE, FakeClipboard.VIEWER_IGNORE, FakeClipboard.NO_TEXT):
            self.board.put(reply_code(), flags)
            self.settle()
            self.assertIsNone(self.board.reply(), "flags %d" % flags)
        counts = self.board.counts()
        self.assertEqual((counts["opens"], counts["reads"]), (0, 0), "skipped before opening the clipboard")

    def test_more_than_256_characters_is_skipped_without_being_read(self):
        code = reply_code()
        self.board.watch(True)
        self.settle()
        self.board.put(code + " " * (257 - len(code)))
        self.settle()
        self.assertIsNone(self.board.reply())
        self.assertEqual(self.board.counts()["opens"], 1, "opened to learn its size")
        self.assertEqual(self.board.counts()["reads"], 0, "the size is checked before reading")
        self.board.put(code + " " * (256 - len(code)))
        self.assertEqual(wait_for(self.board.reply, 3), code, "256 characters are read")
        self.assertEqual(self.board.counts()["reads"], 1)

    def test_a_reply_code_surfaces_once_per_change_and_only_for_changes_after_watching_starts(self):
        code = reply_code()
        self.board.put(code)  # on the clipboard before the watch starts
        self.assertTrue(self.board.watch(True))
        self.settle()
        self.assertIsNone(self.board.reply(), "copied before watching started")
        self.assertEqual(self.board.counts()["opens"], 0, "nothing changed since: nothing was opened")
        self.board.put(code)  # copied again: a change
        self.assertEqual(wait_for(self.board.reply, 3), code)
        self.settle()
        self.assertIsNone(self.board.reply(), "once per change")
        self.assertEqual(self.board.counts()["reads"], 1, "an unchanged clipboard is not read again")
        other = reply_code(pub=("203.0.113.61", 25562))
        self.board.put(other)
        self.assertEqual(wait_for(self.board.reply, 3), other, "the next change")

    def test_watch_off_drops_a_kept_code_and_stops_looking(self):
        self.board.watch(True)
        self.settle()
        self.board.put(reply_code())
        self.assertTrue(wait_for(lambda: self.board.counts()["reads"] == 1, 3))
        self.settle(looks=2)  # the look that read it kept it before the next one began
        self.assertTrue(self.board.watch(False))
        self.assertIsNone(self.board.reply(), "watch off dropped the kept code")
        time.sleep(0.05)
        looks = self.board.counts()["looks"]
        self.board.put(reply_code(pub=("203.0.113.64", 25562)))  # copied while not watching (not hosting)
        time.sleep(0.2)
        self.assertEqual(self.board.counts()["looks"], looks, "no looks while off")
        self.assertTrue(self.board.watch(True))
        self.settle()
        self.assertIsNone(self.board.reply(), "a new watch starts from what is on the clipboard then")
        self.assertEqual(self.board.counts()["reads"], 1, "the copy made while it was off is never read")

    def test_a_watch_turned_off_and_on_during_a_look_keeps_nothing_from_before(self):
        """A host stopped and started again while a slow look is under way: what that look finds is dropped, and a
        copy made while the watch was off never counts (the new watch starts from it)."""
        slow = FakeClipboard(DLL, watch_every_ms=20, delay_ms=300)
        self.addCleanup(slow.close)
        slow.watch(True)
        self.assertTrue(wait_for(lambda: slow.counts()["looks"] >= 1, 2), "the watch took its starting point")
        slow.put(reply_code())
        self.assertTrue(wait_for(lambda: slow.counts()["reads"] == 1, 5), "a look read it")
        slow.watch(False)  # while that look still holds the clipboard
        slow.put(reply_code(pub=("203.0.113.65", 25562)))
        slow.watch(True)
        self.assertIsNone(wait_for(slow.reply, 3), "nothing from before the restart surfaces")

    def test_a_clipboard_another_program_holds_is_tried_again_at_the_next_look(self):
        code = reply_code()
        self.board.watch(True)
        self.settle()
        self.board.put(code, FakeClipboard.HELD)
        self.assertEqual(wait_for(self.board.reply, 3), code)
        self.assertEqual(self.board.counts()["opens"], 2, "the first open failed, the next look opened it")

    def test_the_game_thread_never_waits_for_a_slow_clipboard(self):
        slow = FakeClipboard(DLL, watch_every_ms=20, delay_ms=300)
        self.addCleanup(slow.close)

        def held(call) -> float:
            start = time.perf_counter()
            call()
            return time.perf_counter() - start

        self.assertLess(held(lambda: slow.watch(True)), 0.05, "ClipboardWatch only hands the request over")
        self.assertTrue(wait_for(lambda: slow.counts()["looks"] >= 1, 2), "the watch took its (slow) starting point")
        slow.put(reply_code())
        time.sleep(0.1)  # a slow look is under way
        for _ in range(3):
            self.assertLess(held(slow.reply), 0.05, "ClipboardReply never waits for a look")
        self.assertEqual(wait_for(slow.reply, 5), reply_code(), "the slow look still finds it")
        self.assertLess(held(lambda: slow.watch(False)), 0.05)
        self.assertLess(held(lambda: slow.watch(True)), 0.05)

    def test_the_dll_looks_every_half_second_and_opens_nothing_while_nothing_changes(self):
        board = FakeClipboard(DLL, watch_every_ms=0)  # the DLL's own cadence
        self.addCleanup(board.close)
        board.watch(True)
        time.sleep(1.25)  # a quarter second after the look at 1.0 s and before the one at 1.5 s
        counts = board.counts()
        self.assertEqual(counts["looks"], 3, "the starting point, then a look at 0.5 s and at 1.0 s")
        self.assertEqual((counts["opens"], counts["reads"]), (0, 0), "nothing opened while nothing changed")


@needs_bindings
class RealClipboardWatchTest(unittest.TestCase):
    """The DLL's own watch on this PC's clipboard (SBNet_ClipboardWatch, SBNet_ClipboardReply). It saves the
    clipboard's text and puts it back exactly; it skips when the clipboard holds anything but text."""

    def test_a_copied_reply_code_comes_through_and_one_that_asks_to_be_left_alone_does_not(self):
        board = WindowsClipboardProbe()
        saved = board.save()
        if saved is None:
            self.skipTest("the clipboard holds more than plain text (or another program holds it), which this test "
                          "could not put back exactly")
        code, other = reply_code(), reply_code(pub=("203.0.113.62", 25562))
        try:
            self.assertTrue(B.clipboard_watch(True))
            time.sleep(0.2)  # the watch takes its starting point
            self.assertIsNone(B.clipboard_reply(), "nothing copied yet")
            self.assertTrue(board.put_text(code, exclude=False))
            self.assertEqual(wait_for(B.clipboard_reply, 3), code, "copied while watching, without the exclusion format")
            self.assertTrue(board.put_text(other, exclude=True))
            time.sleep(1.2)  # two looks
            self.assertIsNone(B.clipboard_reply(), "ExcludeClipboardContentFromMonitorProcessing: never taken")
            self.assertTrue(board.put_text(other, exclude=False, viewer_ignore=True))
            time.sleep(1.2)
            self.assertIsNone(B.clipboard_reply(), "Clipboard Viewer Ignore: never taken")
            self.assertTrue(board.put_text(other + " " * (257 - len(other)), exclude=False))
            time.sleep(1.2)
            self.assertIsNone(B.clipboard_reply(), "257 characters: skipped")
            self.assertTrue(board.put_text(other + " " * (256 - len(other)), exclude=False))
            self.assertEqual(wait_for(B.clipboard_reply, 3), other, "256 characters (counted in characters) are read")
            self.assertTrue(B.clipboard_watch(False))
        finally:
            B.clipboard_watch(False)
            board.restore(saved)


class WindowsClipboardProbe:
    """Reads the Windows clipboard for ClipboardTest (user32 through ctypes) and puts back exactly the text
    it held (its UTF-16 as it was, kept out of the clipboard history). It never shows that text."""

    CF_TEXT, CF_OEMTEXT, CF_UNICODETEXT, CF_LOCALE = 1, 7, 13, 16
    EXCLUSION = ("ExcludeClipboardContentFromMonitorProcessing", "CanIncludeInClipboardHistory", "CanUploadToCloudClipboard")
    HWND_MESSAGE = -3
    GMEM_MOVEABLE = 0x0002
    MAX_SAVED = 16 * 1024 * 1024

    def __init__(self) -> None:
        from ctypes import wintypes
        self.user32 = ctypes.WinDLL("user32", use_last_error=True)
        self.kernel32 = ctypes.WinDLL("kernel32", use_last_error=True)
        u, k = self.user32, self.kernel32
        u.GetClipboardData.restype = wintypes.HANDLE
        u.GetClipboardData.argtypes = [wintypes.UINT]
        u.SetClipboardData.restype = wintypes.HANDLE
        u.SetClipboardData.argtypes = [wintypes.UINT, wintypes.HANDLE]
        u.OpenClipboard.argtypes = [wintypes.HWND]
        u.EnumClipboardFormats.argtypes = [wintypes.UINT]
        u.GetClipboardFormatNameW.argtypes = [wintypes.UINT, wintypes.LPWSTR, ctypes.c_int]
        u.RegisterClipboardFormatW.argtypes = [wintypes.LPCWSTR]
        u.RegisterClipboardFormatW.restype = wintypes.UINT
        u.CreateWindowExW.restype = wintypes.HWND
        u.CreateWindowExW.argtypes = [wintypes.DWORD, wintypes.LPCWSTR, wintypes.LPCWSTR, wintypes.DWORD, ctypes.c_int,
                                      ctypes.c_int, ctypes.c_int, ctypes.c_int, wintypes.HWND, wintypes.HMENU,
                                      wintypes.HINSTANCE, wintypes.LPVOID]
        u.DestroyWindow.argtypes = [wintypes.HWND]
        k.GlobalLock.restype = ctypes.c_void_p
        k.GlobalLock.argtypes = [wintypes.HANDLE]
        k.GlobalUnlock.argtypes = [wintypes.HANDLE]
        k.GlobalSize.argtypes = [wintypes.HANDLE]
        k.GlobalSize.restype = ctypes.c_size_t
        k.GlobalAlloc.restype = wintypes.HANDLE
        k.GlobalAlloc.argtypes = [wintypes.UINT, ctypes.c_size_t]
        k.GlobalFree.argtypes = [wintypes.HANDLE]

    def _open(self, owner=None) -> bool:
        for _ in range(50):
            if self.user32.OpenClipboard(owner):
                return True
            time.sleep(0.02)
        return False

    def save(self) -> Optional[bytes]:
        """b"" for an empty clipboard, the UTF-16 of its text when it holds nothing but text, else None."""
        if not self._open():
            return None
        try:
            plain = {self.CF_TEXT, self.CF_OEMTEXT, self.CF_UNICODETEXT, self.CF_LOCALE}
            formats = self._formats()
            if any(fmt not in plain and self._name(fmt) not in self.EXCLUSION for fmt in formats):
                return None
            if self.CF_UNICODETEXT not in formats:
                return b"" if not formats else None
            handle = self.user32.GetClipboardData(self.CF_UNICODETEXT)
            size = self.kernel32.GlobalSize(handle) if handle else 0
            if not handle or size > self.MAX_SAVED:
                return None
            p = self.kernel32.GlobalLock(handle)
            if not p:
                return None
            try:
                raw = ctypes.string_at(p, size)
            finally:
                self.kernel32.GlobalUnlock(handle)
        finally:
            self.user32.CloseClipboard()
        for i in range(0, len(raw) - 1, 2):  # up to the terminating NUL
            if raw[i] == 0 and raw[i + 1] == 0:
                return raw[:i]
        return raw[: len(raw) // 2 * 2]

    def _place(self, fmt: int, data: bytes) -> bool:
        block = self.kernel32.GlobalAlloc(self.GMEM_MOVEABLE, max(1, len(data)))
        if not block:
            return False
        p = self.kernel32.GlobalLock(block)
        ctypes.memmove(p, data, len(data))
        self.kernel32.GlobalUnlock(block)
        if self.user32.SetClipboardData(fmt, block):
            return True
        self.kernel32.GlobalFree(block)
        return False

    def restore(self, saved: bytes) -> None:
        owner = self.user32.CreateWindowExW(0, "STATIC", "", 0, 0, 0, 0, 0, self.HWND_MESSAGE, None, None, None)
        try:
            if not self._open(owner):
                return
            try:
                self.user32.EmptyClipboard()
                if saved:
                    self._place(self.CF_UNICODETEXT, saved + b"\0\0")
                    for name in self.EXCLUSION:  # the restore adds nothing to the clipboard history
                        self._place(self.user32.RegisterClipboardFormatW(name), struct.pack("<I", 0))
            finally:
                self.user32.CloseClipboard()
        finally:
            if owner:
                self.user32.DestroyWindow(owner)

    def put_text(self, text: str, exclude: bool, viewer_ignore: bool = False) -> bool:
        """Puts `text` on the clipboard as another program would, kept out of the clipboard history and the cloud
        clipboard; with ExcludeClipboardContentFromMonitorProcessing too when `exclude`, and "Clipboard Viewer
        Ignore" when `viewer_ignore` (as password managers do)."""
        owner = self.user32.CreateWindowExW(0, "STATIC", "", 0, 0, 0, 0, 0, self.HWND_MESSAGE, None, None, None)
        try:
            if not self._open(owner):
                return False
            try:
                self.user32.EmptyClipboard()
                placed = self._place(self.CF_UNICODETEXT, text.encode("utf-16-le") + b"\0\0")
                names = list(self.EXCLUSION if exclude else self.EXCLUSION[1:])
                if viewer_ignore:
                    names.append("Clipboard Viewer Ignore")
                for name in names:
                    self._place(self.user32.RegisterClipboardFormatW(name), struct.pack("<I", 0))
                return placed
            finally:
                self.user32.CloseClipboard()
        finally:
            if owner:
                self.user32.DestroyWindow(owner)

    def _formats(self):
        out, fmt = [], 0
        while True:
            fmt = self.user32.EnumClipboardFormats(fmt)
            if not fmt:
                return out
            out.append(fmt)

    def _name(self, fmt: int) -> str:
        buf = ctypes.create_unicode_buffer(256)
        return buf.value if self.user32.GetClipboardFormatNameW(fmt, buf, 256) else ""

    def _text_locked(self) -> Optional[str]:
        handle = self.user32.GetClipboardData(self.CF_UNICODETEXT)
        if not handle:
            return None
        p = self.kernel32.GlobalLock(handle)
        try:
            return ctypes.wstring_at(p) if p else None
        finally:
            self.kernel32.GlobalUnlock(handle)

    def read_text(self) -> Optional[str]:
        if not self._open():
            return None
        try:
            return self._text_locked()
        finally:
            self.user32.CloseClipboard()

    def format_names(self):
        if not self._open():
            return []
        try:
            return [self._name(f) for f in self._formats()]
        finally:
            self.user32.CloseClipboard()

    def dword(self, name: str) -> Optional[int]:
        fmt = self.user32.RegisterClipboardFormatW(name)
        if not self._open():
            return None
        try:
            handle = self.user32.GetClipboardData(fmt)
            if not handle or self.kernel32.GlobalSize(handle) < 4:
                return None
            p = self.kernel32.GlobalLock(handle)
            try:
                return struct.unpack("<I", ctypes.string_at(p, 4))[0]
            finally:
                self.kernel32.GlobalUnlock(handle)
        finally:
            self.user32.CloseClipboard()



if __name__ == "__main__":
    unittest.main()
