"""Tests of native/build/SBCoopNet.dll (build it first: python tools/build_native.py).

- the in-game C++ relay host passes the same scenarios as the Python relay, the graceful close
  (SBNet_HostClose, SBNet_HostInfo) included, and its handshake cookie keeps its 10 s window;
- every SBNet_*/SBPose_* global the mod's Lua calls is in the table luaopen_SBCoopNet registers;
- the C++ client talks to the Python relay;
- the pose codec round-trips, delta-compresses, remaps, interpolates and survives bad addresses.
"""
from __future__ import annotations

import ctypes
import math
import random
import re
import socket
import time
import unittest
from pathlib import Path

from relay.sbcoop_relay import PROTOCOL_VERSION
from tests import native_dll
from tests.native_dll import Bindings, FakeComponent, host_close, host_info, quat_angle_deg, quat_from_axis_angle
from tests.relay_scenarios import RelayScenarios
from tests.test_relay_python import HostCloseScenarios, _RelayThread
from tests.wire_client import WireClient

DLL = native_dll.load()
needs_dll = unittest.skipIf(DLL is None, "native/build/SBCoopNet.dll not built")
LUA_SCRIPTS = Path(__file__).resolve().parent.parent / "mod" / "SBCoop" / "Scripts"


def set_admission(mode: str) -> None:
    """The in-game host's admission for the next start (and a running host). The relay scenarios are
    1.1.0 behaviour, which since 1.2.0 is "open"; the default, "invite", refuses their kind-0 CONNECTs.
    The host's STUN goes to a local socket that never answers, never to the internet."""
    if hasattr(DLL, "sbcoop_c_configure"):
        native_dll.keep_stun_local(DLL)
        err = ctypes.create_string_buffer(256)
        if not DLL.sbcoop_c_configure(b"admission", mode.encode(), err, len(err)):
            raise RuntimeError("configure admission failed: " + err.value.decode())


@needs_dll
class NativeRelayHostTest(RelayScenarios, unittest.TestCase):
    max_clients = 8

    @classmethod
    def setUpClass(cls) -> None:
        set_admission("open")
        err = ctypes.create_string_buffer(512)
        cls.port = DLL.sbcoop_c_host_start(0, cls.max_clients, err, 512)
        if not cls.port:
            raise RuntimeError("host_start failed: " + err.value.decode())

    @classmethod
    def tearDownClass(cls) -> None:
        DLL.sbcoop_c_host_stop()
        set_admission("invite")

    def test_second_start_is_refused(self):
        err = ctypes.create_string_buffer(512)
        self.assertEqual(DLL.sbcoop_c_host_start(0, 16, err, 512), 0)
        self.assertIn(b"already hosting", err.value)


@needs_dll
class NativeHostCloseTest(HostCloseScenarios, unittest.TestCase):
    """SBNet_HostClose and SBNet_HostInfo: the in-game host's graceful close, through
    sbcoop_c_host_close and sbcoop_c_host_info (the Lua bindings' results and texts)."""

    def start_host(self) -> int:
        set_admission("open")  # the scenarios' players dial by address (kind 0)
        err = ctypes.create_string_buffer(512)
        port = DLL.sbcoop_c_host_start(0, 8, err, 512)
        if not port:
            raise RuntimeError("host_start failed: " + err.value.decode())
        return port

    def stop_host(self) -> None:
        DLL.sbcoop_c_host_stop()  # immediate; also joins a host thread that ended on its own
        set_admission("invite")

    def begin_close(self, reason: str) -> None:
        self.assertEqual(host_close(DLL, reason.encode("utf-8")), (True, b""))

    def closing(self) -> bool:
        return host_info(DLL)[3]

    def wait_stopped(self, timeout: float) -> bool:
        deadline = time.monotonic() + timeout
        while True:
            running, _port, _clients, closing = host_info(DLL)
            if not running and not closing:
                return True
            if time.monotonic() >= deadline:
                return False
            time.sleep(0.01)

    def test_host_info_reports_the_session_and_its_close(self):
        self.assertEqual(host_info(DLL), (True, self.port, 0, False))
        self.players(2)  # never serviced again: the close waits out its 2 s grace
        self.assertEqual(host_info(DLL), (True, self.port, 2, False))
        self.begin_close("bye")
        running, port, _clients, closing = host_info(DLL)
        self.assertEqual((running, port, closing), (True, self.port, True), "running stays true while closing")
        self.assertTrue(self.wait_stopped(3))
        self.assertEqual(host_info(DLL)[2], 0, "no players once it has stopped")

    def test_host_start_during_a_close_is_refused_until_it_ends(self):
        self.players(1)  # never serviced again: the close waits out its 2 s grace
        self.begin_close("bye")
        err = ctypes.create_string_buffer(512)
        self.assertEqual(DLL.sbcoop_c_host_start(0, 8, err, 512), 0)
        self.assertEqual(err.value, b"the last session is still closing")
        self.assertEqual(host_close(DLL, b"again"), (False, b"already closing"), "one close at a time")
        self.assertTrue(self.wait_stopped(3))
        port = DLL.sbcoop_c_host_start(0, 8, err, 512)  # joins the finished host thread first
        self.assertNotEqual(port, 0, err.value)
        self.assertEqual(host_info(DLL), (True, port, 0, False))
        again = WireClient(port)
        self._clients.append(again)
        self.assertIsNotNone(again.hello("Again"), "the new session takes players")

    def test_close_without_a_session_is_refused(self):
        DLL.sbcoop_c_host_stop()
        self.assertEqual(host_close(DLL, b"bye"), (False, b"not hosting"))
        running, _port, _clients, closing = host_info(DLL)
        self.assertEqual((running, closing), (False, False))


@needs_dll
class HandshakeCookieTest(unittest.TestCase):
    """HandshakeCookie: bound to the session's secret, the address and the nonce, and good in the 10 s
    bucket it was issued in and the next one only."""

    SECRET, KEY, NONCE, BUCKET = 0x1234_5678_9ABC_DEF0, (0x7F00_0001 << 16) | 50000, 0xCAFE_BABE, 17_280_000

    def issue(self) -> int:
        return DLL.sbcoop_c_cookie_issue(self.SECRET, self.KEY, self.NONCE, self.BUCKET)

    def accepts(self, cookie: int, secret: int = SECRET, key: int = KEY, nonce: int = NONCE, bucket: int = BUCKET) -> bool:
        return DLL.sbcoop_c_cookie_accepts(secret, cookie, key, nonce, bucket) == 1

    def test_a_cookie_is_good_in_its_bucket_and_the_next_only(self):
        cookie = self.issue()
        self.assertNotEqual(cookie, 0)
        self.assertTrue(self.accepts(cookie))
        self.assertTrue(self.accepts(cookie, bucket=self.BUCKET + 1), "issued just before a bucket boundary")
        self.assertFalse(self.accepts(cookie, bucket=self.BUCKET + 2), "20 s on, it has expired")
        self.assertFalse(self.accepts(cookie, bucket=self.BUCKET - 1))
        self.assertFalse(self.accepts(0, bucket=self.BUCKET), "0 is never a cookie")

    def test_a_cookie_is_bound_to_its_secret_address_and_nonce(self):
        cookie = self.issue()
        self.assertFalse(self.accepts(cookie, secret=self.SECRET + 1), "another session's secret")
        self.assertFalse(self.accepts(cookie, key=self.KEY + 1), "another port")
        self.assertFalse(self.accepts(cookie, nonce=self.NONCE + 1), "another CONNECT")


def loopback_unreachable_delivered(within: float = 6.0, wait: float = 0.5):
    """(delivered, seconds): whether Windows answers a datagram to 127.0.0.1:1 with an ICMP port-unreachable
    (ConnectionResetError on the next receive). A probe waits `wait` seconds; probes go on for `within`
    seconds, since a spent budget comes back once whatever spent it stops (an earlier test's queued
    datagrams to a closed socket, say)."""
    start = time.monotonic()
    while True:
        probe = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        try:
            probe.connect(("127.0.0.1", 1))
            probe.settimeout(wait)
            probe.send(b"probe")
            try:
                probe.recv(64)
            except ConnectionResetError:
                return True, time.monotonic() - start
            except socket.timeout:
                pass
        finally:
            probe.close()
        if time.monotonic() - start >= within:
            return False, time.monotonic() - start
        time.sleep(0.25)


def native_names_used(script: Path) -> set:
    """Every SBNet_*/SBPose_*/SBPerf_* name a Lua file uses outside its comments (SBPerf_: 1.3.0)."""
    code = re.sub(r"--\[(=*)\[.*?\]\1\]", "", script.read_text(encoding="utf-8"), flags=re.S)
    code = re.sub(r"--[^\n]*", "", code)
    return set(re.findall(r"\bSB(?:Net|Pose|Perf)_\w+", code))


@needs_dll
class LuaBindingTableTest(unittest.TestCase):
    """register_all() needs UE4SS, so it never runs in tests; sbcoop_c_lua_globals lists its table."""

    def test_every_native_global_the_mod_calls_is_registered(self):
        registered = DLL.sbcoop_c_lua_globals().decode("ascii").split(",")
        self.assertEqual(len(registered), len(set(registered)), "no global is registered twice")
        scripts = sorted(LUA_SCRIPTS.glob("*.lua"))
        self.assertGreater(len(scripts), 30, "every script of the mod is scanned")
        callers = {}
        for script in scripts:
            used = native_names_used(script)
            if used:
                callers[script.name] = used
            self.assertEqual(sorted(used - set(registered)), [], "%s calls globals the DLL does not register" % script.name)
        self.assertIn("NetLink.lua", callers, "NetLink calls the DLL")
        self.assertIn("PoseLink.lua", callers, "PoseLink calls the DLL")

    def test_the_scan_reads_code_not_comments(self):
        import tempfile
        with tempfile.TemporaryDirectory() as folder:
            sample = Path(folder) / "Sample.lua"
            sample.write_text("-- SBNet_InComment()\n--[[ SBPose_InBlock() ]]\nlocal x = api.SBNet_Missing_For_Test()\n",
                              encoding="utf-8")
            self.assertEqual(native_names_used(sample), {"SBNet_Missing_For_Test"})


@needs_dll
class NativeClientTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.runner = _RelayThread()
        cls.port = cls.runner.start()

    @classmethod
    def tearDownClass(cls) -> None:
        cls.runner.stop()

    def tearDown(self) -> None:
        DLL.sbcoop_c_disconnect()

    def poll_until(self, prefix: str, timeout: float = 3.0):
        buf = ctypes.create_string_buffer(300 * 1024)
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            n = DLL.sbcoop_c_poll(buf, len(buf))
            if n >= 0:
                msg = buf.value.decode()
                if msg.startswith(prefix):
                    return msg
            else:
                time.sleep(0.01)
        return None

    def connect(self):
        err = ctypes.create_string_buffer(512)
        self.assertEqual(DLL.sbcoop_c_connect(b"127.0.0.1", self.port, err, 512), 1, err.value)
        deadline = time.monotonic() + 3
        while DLL.sbcoop_c_state() != 2 and time.monotonic() < deadline:
            time.sleep(0.01)
        self.assertEqual(DLL.sbcoop_c_state(), 2)

    def test_round_trip_through_python_relay(self):
        self.connect()
        DLL.sbcoop_c_send(b"H|2|Native", 0)
        welcome = self.poll_until("W|")
        self.assertIsNotNone(welcome)
        DLL.sbcoop_c_send(b"L|F02", 0)
        other = WireClient(self.port)
        try:
            other.hello("Py")
            other.send("L|F02")
            self.assertTrue(other.recv_until("J|").endswith("|Native"))
            self.assertTrue(self.poll_until("J|").endswith("|Py"))
            DLL.sbcoop_c_send(b"P|hello-pose", 1)
            self.assertTrue(other.recv_until("P|").endswith("|hello-pose"))
            other.send("A|big|" + "x" * 100000)
            got = self.poll_until("A|")
            self.assertEqual(len(got), len("A|%d|big|" % other.id) + 100000)
        finally:
            other.close()

    def test_refused_connection_reports_closed(self):
        # The refusal is Windows' ICMP "port unreachable" for the CONNECT. Windows rations those errors
        # (about 100 per half second for the whole PC), and while the budget is spent it sends none, so
        # a dial can only time out. A direct probe right before the dial (and again if the dial does not
        # end) tells that apart from a real bug; a timeout never passes as a refusal.
        delivered, waited = loopback_unreachable_delivered()
        if not delivered:
            self.skipTest("Windows is not delivering loopback ICMP port-unreachable right now (probes to 127.0.0.1:1 "
                          "got no error for %.1f s: its ICMP error budget is spent), so a refusal cannot be seen" % waited)
        err = ctypes.create_string_buffer(512)
        self.assertEqual(DLL.sbcoop_c_connect(b"127.0.0.1", 1, err, 512), 1)
        deadline = time.monotonic() + 3
        while DLL.sbcoop_c_state() == 1 and time.monotonic() < deadline:
            time.sleep(0.02)
        state, error = Bindings(DLL).state()
        if state == 1:
            delivered, waited = loopback_unreachable_delivered(within=1.0)
            if not delivered:
                self.skipTest("Windows stopped delivering loopback ICMP port-unreachable during the dial (probes after "
                              "it got no error for %.1f s)" % waited)
            self.fail("Windows delivers the ICMP (probes before and after) but the dial still reads connecting after 3 s")
        self.assertEqual(state, 3)
        self.assertEqual(error, "cannot connect to 127.0.0.1:1: refused (no SBCoop host on that port)")

    def test_nul_and_empty_are_refused(self):
        self.connect()
        self.assertEqual(DLL.sbcoop_c_send(b"", 0), 0)

    def test_disconnect_never_blocks_on_a_pending_connect(self):
        err = ctypes.create_string_buffer(512)
        self.assertEqual(DLL.sbcoop_c_connect(b"10.255.255.1", 25560, err, 512), 1)  # unroutable: connect hangs
        time.sleep(0.2)
        start = time.monotonic()
        DLL.sbcoop_c_disconnect()
        self.assertLess(time.monotonic() - start, 0.5)
        self.assertEqual(DLL.sbcoop_c_state(), 0)
        start = time.monotonic()
        self.assertEqual(DLL.sbcoop_c_connect(b"10.255.255.1", 25560, err, 512), 1)
        self.assertEqual(DLL.sbcoop_c_connect(b"127.0.0.1", self.port, err, 512), 0, "second connect is refused")
        DLL.sbcoop_c_disconnect()
        self.assertLess(time.monotonic() - start, 0.5)

    def test_outbound_backlog_refuses_poses_first(self):
        import socket
        import struct
        # A host that accepts the handshake and then never acknowledges anything.
        server = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        server.bind(("127.0.0.1", 0))
        server.settimeout(3)
        port = server.getsockname()[1]
        err = ctypes.create_string_buffer(512)
        try:
            self.assertEqual(DLL.sbcoop_c_connect(b"127.0.0.1", port, err, 512), 1)
            data, addr = server.recvfrom(2048)
            nonce = struct.unpack(">I", data[5:9])[0]
            server.sendto(bytes([0x12]) + struct.pack(">II", nonce, 777), addr)  # ACCEPT, session 777
            deadline = time.monotonic() + 3
            while DLL.sbcoop_c_state() != 2 and time.monotonic() < deadline:
                time.sleep(0.01)
            self.assertEqual(DLL.sbcoop_c_state(), 2)
            self.assertEqual(DLL.sbcoop_c_send(b"P|" + b"x" * 1000, 1), 1, "poses go out while nothing is backed up")
            big = b"A|" + b"y" * 100000
            for _ in range(40):  # 4 MB of reliable data that is never acknowledged
                self.assertEqual(DLL.sbcoop_c_send(big, 0), 1)
            time.sleep(0.3)
            self.assertEqual(DLL.sbcoop_c_send(b"P|" + b"x" * 1000, 1), 0, "poses are refused once reliable data backs up")
            self.assertEqual(DLL.sbcoop_c_send(b"K", 0), 1, "reliable messages still queue below the hard limit")
            for _ in range(60):  # past the 8 MiB hard limit
                DLL.sbcoop_c_send(big, 0)
            time.sleep(0.2)
            self.assertEqual(DLL.sbcoop_c_send(big, 0), 0, "nothing queues past the hard limit")
        finally:
            DLL.sbcoop_c_disconnect()
            server.close()

    def test_inbound_queue_is_capped_and_keeps_joins(self):
        self.connect()
        DLL.sbcoop_c_send(b"H|2|Native", 0)
        self.assertIsNotNone(self.poll_until("W|"))
        DLL.sbcoop_c_send(b"L|F02", 0)
        other = WireClient(self.port)
        try:
            other.hello("Flood")
            other.send("L|F02")
            other.recv_until("J|")
            pose = "P|" + "x" * 30000
            for _ in range(700):  # about 21 MB, more than the 16 MiB cap
                other.send(pose)
            other.send("K")
            other.recv_until("K", timeout=10)
            time.sleep(0.5)
            buf = ctypes.create_string_buffer(300 * 1024)
            first, total, count = None, 0, 0
            while True:
                n = DLL.sbcoop_c_poll(buf, len(buf))
                if n < 0:
                    break
                kind = buf.value.decode()[:2]
                if kind != "V|":  # the roster entries (1.2.20) come before the join
                    first = first or kind
                total += n
                count += 1
            self.assertEqual(first, "J|", "the join survives the flood")
            self.assertLessEqual(total, 16 * 1024 * 1024 + 64 * 1024)
            self.assertLess(count, 701)
        finally:
            other.close()


def random_pose(n: int, seed: int):
    rng = random.Random(seed)
    pose = []
    for _ in range(n):
        axis = (rng.uniform(-1, 1), rng.uniform(-1, 1), rng.uniform(-1, 1) + 0.01)
        q = quat_from_axis_angle(axis, rng.uniform(-179, 179))
        t = (rng.uniform(-50, 50), rng.uniform(-50, 50), rng.uniform(-50, 50))
        s = (1.0, 1.0, 1.0)
        pose.append((q, t, s))
    return pose


@needs_dll
class PoseCodecTest(unittest.TestCase):
    N = 180

    def encode(self, slot, comp, keyframe, rot_db=2, trans_db=2):
        buf = ctypes.create_string_buffer(64 * 1024)
        n = DLL.sbcoop_c_encode(slot, comp.address, comp.offset, comp.num, int(keyframe), rot_db, trans_db, buf, len(buf))
        self.assertGreaterEqual(n, 0)
        return buf.value

    def assertPoseClose(self, got, want, rot_deg=0.05, trans=0.011):
        for i, ((gq, gt, gs), (wq, wt, ws)) in enumerate(zip(got, want)):
            self.assertLess(quat_angle_deg(gq, wq), rot_deg, "bone %d rotation" % i)
            for a, b in zip(gt, wt):
                self.assertAlmostEqual(a, b, delta=trans, msg="bone %d translation" % i)
            for a, b in zip(gs, ws):
                self.assertAlmostEqual(a, b, delta=0.002, msg="bone %d scale" % i)

    def test_finds_the_array(self):
        comp = FakeComponent(random_pose(self.N, 1))
        out = (ctypes.c_int * 8)()
        n = DLL.sbcoop_c_find_arrays(comp.address, self.N, out, 8)
        self.assertIn(comp.offset, list(out)[:n])
        self.assertEqual(DLL.sbcoop_c_find_arrays(comp.address, self.N + 1, out, 8), 0)

    def test_keyframe_round_trip(self):
        pose = random_pose(self.N, 2)
        sender = FakeComponent(pose)
        receiver = FakeComponent(random_pose(self.N, 99))
        text = self.encode(0, sender, True)
        self.assertTrue(text.startswith(b"K%d:" % self.N))
        self.assertEqual(DLL.sbcoop_c_decode(1, 0, text), 1)
        self.assertEqual(DLL.sbcoop_c_apply(1, 0, receiver.address, receiver.offset, self.N, 1.0), 1)
        self.assertPoseClose(receiver.read_all(), pose)
        DLL.sbcoop_c_forget(1)

    def test_delta_carries_only_moved_bones(self):
        pose = random_pose(self.N, 3)
        sender = FakeComponent(pose)
        receiver = FakeComponent(random_pose(self.N, 98))
        DLL.sbcoop_c_decode(2, 0, self.encode(1, sender, True))
        self.assertEqual(self.encode(1, sender, False), b"")  # nothing moved
        q, t, s = pose[7]
        moved = (quat_from_axis_angle((0, 0, 1), 37), (t[0] + 5, t[1], t[2]), s)
        sender.write(7, *moved)
        delta = self.encode(1, sender, False)
        self.assertTrue(delta.startswith(b"D%d:" % self.N))
        self.assertLess(len(delta), 40)
        self.assertEqual(DLL.sbcoop_c_decode(2, 0, delta), 1)
        DLL.sbcoop_c_apply(2, 0, receiver.address, receiver.offset, self.N, 1.0)
        want = list(pose)
        want[7] = moved
        self.assertPoseClose(receiver.read_all(), want)
        DLL.sbcoop_c_forget(2)

    def test_delta_before_keyframe_is_ignored(self):
        sender = FakeComponent(random_pose(self.N, 4))
        self.encode(2, sender, True)
        sender.write(3, quat_from_axis_angle((1, 0, 0), 20), (0, 0, 0), (1, 1, 1))
        self.assertEqual(DLL.sbcoop_c_decode(3, 0, self.encode(2, sender, False)), 0)

    def test_interpolates_half_way(self):
        a = [((0, 0, 0, 1), (0, 0, 0), (1, 1, 1))] * 4
        b = [(quat_from_axis_angle((0, 0, 1), 90), (10, 0, 0), (1, 1, 1))] * 4
        sender = FakeComponent(a)
        receiver = FakeComponent(a)
        DLL.sbcoop_c_decode(4, 0, self.encode(3, sender, True))
        DLL.sbcoop_c_apply(4, 0, receiver.address, receiver.offset, 4, 1.0)
        sender.write_all(b)
        DLL.sbcoop_c_decode(4, 0, self.encode(3, sender, False))
        DLL.sbcoop_c_apply(4, 0, receiver.address, receiver.offset, 4, 0.5)
        q, t, _ = receiver.read(0)
        self.assertAlmostEqual(t[0], 5.0, delta=0.02)
        self.assertAlmostEqual(quat_angle_deg(q, (0, 0, 0, 1)), 45.0, delta=0.5)
        DLL.sbcoop_c_forget(4)

    @unittest.skipUnless(DLL is not None and hasattr(DLL, "sbcoop_c_apply_delayed"), "no SBPose_ApplyDelayed")
    def test_delayed_pose_blends_the_two_kept_poses_around_then(self):
        # 1.2.22: the puppet's skeleton is drawn a delay behind, on its root's timeline, from the poses kept with
        # their arrival times: jitter neither stalls nor jumps it
        a = [((0, 0, 0, 1), (0, 0, 0), (1, 1, 1))] * 4
        b = [(quat_from_axis_angle((0, 0, 1), 90), (10, 0, 0), (1, 1, 1))] * 4
        sender = FakeComponent(a)
        receiver = FakeComponent(a)
        self.assertEqual(DLL.sbcoop_c_decode_at(11, 0, self.encode(3, sender, True), 1000), 1)
        sender.write_all(b)
        self.assertEqual(DLL.sbcoop_c_decode_at(11, 0, self.encode(3, sender, False), 1060), 1)  # within 1.5 intervals: no gap

        def at(now_ms, delay_ms):
            self.assertEqual(DLL.sbcoop_c_apply_delayed(11, 0, receiver.address, receiver.offset, 4, delay_ms, now_ms), 1)
            q, t, _ = receiver.read(0)
            return quat_angle_deg(q, (0, 0, 0, 1)), t[0]

        angle, x = at(1130, 100)  # drawn at 1030: half way between the poses of 1000 and 1060
        self.assertAlmostEqual(x, 5.0, delta=0.02)
        self.assertAlmostEqual(angle, 45.0, delta=0.5)
        angle, x = at(1115, 100)  # 1015: a quarter
        self.assertAlmostEqual(x, 2.5, delta=0.02)
        angle, x = at(1050, 100)  # before the oldest kept pose: the oldest
        self.assertAlmostEqual(x, 0.0, delta=0.02)
        angle, x = at(1300, 100)  # past the newest (a late packet): the newest, held, never past it
        self.assertAlmostEqual(x, 10.0, delta=0.02)
        self.assertAlmostEqual(angle, 90.0, delta=0.5)
        self.assertEqual(DLL.sbcoop_c_apply_delayed(12, 0, receiver.address, receiver.offset, 4, 50, 1300), -1,
                         "no track for that peer")
        DLL.sbcoop_c_forget(11)

    @unittest.skipUnless(DLL is not None and hasattr(DLL, "sbcoop_c_apply_delayed"), "no SBPose_ApplyDelayed")
    def test_delayed_pose_does_not_blend_across_a_send_gap(self):
        # review wf_67b98c6b-ac9: she held still (nothing sent) from 1000 to 1300; the move to b is drawn over the last
        # interval before b, not slowly across the whole gap (which showed the move's start early, then held)
        a = [((0, 0, 0, 1), (0, 0, 0), (1, 1, 1))] * 4
        b = [((0, 0, 0, 1), (10, 0, 0), (1, 1, 1))] * 4
        sender = FakeComponent(a)
        receiver = FakeComponent(a)
        self.assertEqual(DLL.sbcoop_c_decode_at(14, 0, self.encode(3, sender, True), 1000), 1)
        sender.write_all(b)
        self.assertEqual(DLL.sbcoop_c_decode_at(14, 0, self.encode(3, sender, False), 1300), 1)
        DLL.sbcoop_c_apply_delayed(14, 0, receiver.address, receiver.offset, 4, 60, 1300)  # drawn at 1240
        self.assertAlmostEqual(receiver.read(0)[1][0], 0.0, delta=0.02, msg="still where she held at 1240")
        DLL.sbcoop_c_apply_delayed(14, 0, receiver.address, receiver.offset, 4, 60, 1335)  # 1275: half of 1250..1300
        self.assertAlmostEqual(receiver.read(0)[1][0], 5.0, delta=0.02)
        DLL.sbcoop_c_forget(14)

    @unittest.skipUnless(DLL is not None and hasattr(DLL, "sbcoop_c_apply_delayed"), "no SBPose_ApplyDelayed")
    def test_delayed_pose_keeps_only_the_last_sixteen(self):
        pose = [((0, 0, 0, 1), (0, 0, 0), (1, 1, 1))] * 4
        sender = FakeComponent(pose)
        receiver = FakeComponent(pose)
        self.assertEqual(DLL.sbcoop_c_decode_at(13, 0, self.encode(3, sender, True), 0), 1)
        for i in range(1, 20):  # 20 poses, one every 10 ms, x = i
            sender.write(0, (0, 0, 0, 1), (float(i), 0, 0), (1, 1, 1))
            self.assertEqual(DLL.sbcoop_c_decode_at(13, 0, self.encode(3, sender, False), i * 10), 1)
        DLL.sbcoop_c_apply_delayed(13, 0, receiver.address, receiver.offset, 4, 1000, 190)  # long before them all
        self.assertAlmostEqual(receiver.read(0)[1][0], 4.0, delta=0.02, msg="the oldest kept: poses 4..19")
        DLL.sbcoop_c_forget(13)

    def test_remap_writes_by_receiver_index(self):
        pose = random_pose(3, 5)
        sender = FakeComponent(pose)
        filler = ((0, 0, 0, 1), (1, 2, 3), (1, 1, 1))
        receiver = FakeComponent([filler] * 5)
        remap = (ctypes.c_int * 3)(4, -1, 0)
        DLL.sbcoop_c_set_remap(5, 0, remap, 3)
        DLL.sbcoop_c_decode(5, 0, self.encode(4, sender, True))
        self.assertEqual(DLL.sbcoop_c_apply(5, 0, receiver.address, receiver.offset, 5, 1.0), 1)
        got = receiver.read_all()
        self.assertPoseClose([got[4], got[0]], [pose[0], pose[2]])
        self.assertPoseClose([got[1], got[2], got[3]], [filler] * 3)
        DLL.sbcoop_c_forget(5)

    def test_remap_text_is_parsed_like_the_lua_binding(self):
        pose = random_pose(3, 10)
        sender = FakeComponent(pose)
        filler = ((0, 0, 0, 1), (1, 2, 3), (1, 1, 1))
        receiver = FakeComponent([filler] * 5)
        self.assertEqual(DLL.sbcoop_c_set_remap_text(9, 0, b"4,-1,0"), 1)
        DLL.sbcoop_c_decode(9, 0, self.encode(5, sender, True))
        self.assertEqual(DLL.sbcoop_c_apply(9, 0, receiver.address, receiver.offset, 5, 1.0), 1)
        got = receiver.read_all()
        self.assertPoseClose([got[4], got[0]], [pose[0], pose[2]])
        for bad in [b"a,b", b"1,,2", b"1,", b"99999999999"]:
            self.assertEqual(DLL.sbcoop_c_set_remap_text(9, 0, bad), 0, bad)
        self.assertEqual(DLL.sbcoop_c_set_remap_text(9, 0, b""), 1, "empty text is the identity mapping")
        DLL.sbcoop_c_forget(9)

    def test_bad_addresses_fail_safely(self):
        comp = FakeComponent(random_pose(4, 6))
        out = (ctypes.c_int * 4)()
        self.assertEqual(DLL.sbcoop_c_find_arrays(0x1234, 4, out, 4), 0)
        buf = ctypes.create_string_buffer(1024)
        self.assertEqual(DLL.sbcoop_c_encode(5, 0x1234, 0x10, 4, 1, 2, 2, buf, 1024), -3)
        self.assertEqual(DLL.sbcoop_c_encode(5, comp.address, comp.offset + 8, 4, 1, 2, 2, buf, 1024), -3)
        DLL.sbcoop_c_decode(6, 0, self.encode(6, comp, True))
        self.assertEqual(DLL.sbcoop_c_apply(6, 0, 0x1234, 0x10, 4, 1.0), -3)
        self.assertEqual(DLL.sbcoop_c_apply(6, 0, comp.address, comp.offset, 5, 1.0), -3)
        DLL.sbcoop_c_forget(6)

    def test_garbage_blobs_are_rejected(self):
        for blob in [b"", b"K", b"Kx:", b"K0:", b"K4:!!!!", b"K4:BAA", b"Q4:BAAAAAAAAAA", b"K99999:", b"K4:HAZ" + b"A" * 29]:
            self.assertEqual(DLL.sbcoop_c_decode(7, 0, blob), 0, blob)
        DLL.sbcoop_c_forget(7)

    def test_bad_track_ids_and_failed_decodes_leave_nothing(self):
        comp = FakeComponent(random_pose(4, 9))
        text = self.encode(7, comp, True)
        self.assertEqual(DLL.sbcoop_c_decode(8, 8, text), 0, "track id past the limit")
        self.assertEqual(DLL.sbcoop_c_decode(8, -1, text), 0)
        self.assertEqual(DLL.sbcoop_c_decode(8, 0, b"K4:garbage"), 0)
        self.assertEqual(DLL.sbcoop_c_apply(8, 0, comp.address, comp.offset, 4, 1.0), -1, "no track was created")
        buf = ctypes.create_string_buffer(1024)
        self.assertEqual(DLL.sbcoop_c_encode(8, comp.address, comp.offset, 4, 1, 2, 2, buf, 1024), -1, "slot past the limit")
        DLL.sbcoop_c_forget(8)

    def test_large_skeleton_fits_frame_budget(self):
        pose = random_pose(600, 8)
        text = self.encode(7, FakeComponent(pose), True)
        self.assertLess(len(text), 32 * 1024)


def scaled_pose(n: int, seed: int):
    """A local pose with non-uniform positive scales, as some game rigs have."""
    rng = random.Random(seed)
    pose = []
    for q, t, _ in random_pose(n, seed):
        pose.append((q, t, (rng.uniform(0.5, 1.5), rng.uniform(0.5, 1.5), rng.uniform(0.5, 1.5))))
    return pose


def chain_parents(n: int, seed: int):
    """A tree: every bone's parent comes before it (UE's reference skeleton order), the root has none."""
    rng = random.Random(seed)
    return [-1] + [rng.randrange(0, i) for i in range(1, n)]


def component_space(local, parents):
    cs = []
    for i, bone in enumerate(local):
        cs.append(bone if parents[i] < 0 else native_dll.compose(bone, cs[parents[i]]))
    return cs


def flat(transform):
    q, t, s = transform
    return (ctypes.c_float * 10)(*q, *t, *s)


def mirrored_pose(n: int, seed: int, every: int = 3):
    """A local pose whose every `every`-th bone is mirrored, as a 3ds Max rig's helper bones are: a negative scale of
    magnitude 1 on one axis or all three."""
    rng = random.Random(seed)
    flips = ((-1.0, 1.0, 1.0), (1.0, -1.0, 1.0), (1.0, 1.0, -1.0), (-1.0, -1.0, -1.0))
    return [(q, t, rng.choice(flips) if i % every == 1 else (1.0, 1.0, 1.0)) for i, (q, t, _) in
            enumerate(random_pose(n, seed))]


def engine_component_space(local, parents):
    """Component space the way the engine fills it: FTransform::Multiply on either path (the matrix one when a scale
    is negative)."""
    cs = []
    for i, bone in enumerate(local):
        cs.append(bone if parents[i] < 0 else native_dll.ue_multiply(bone, cs[parents[i]]))
    return cs


def check_finished(slot, comp, n):
    """SBPose_CheckFinished's core: (ok, first refused bone, why)."""
    bad = (ctypes.c_int * 2)(-9, -9)
    ok = DLL.sbcoop_c_check_finished(slot, comp.address, comp.cs_offset, comp.index_offset + 4, n, bad)
    return ok, bad[0], bad[1]


@needs_dll
@unittest.skipUnless(DLL is not None and hasattr(DLL, "sbcoop_c_encode_finished"), "a DLL before 1.2.16")
class FinishedPoseTest(unittest.TestCase):
    """1.2.16: the pose a skeletal mesh component has finished and draws (its component-space read buffer) is turned
    back into each bone's parent space and encoded, instead of its local array, which holds an animation-only pose
    for the bones physics blends in between the frame's evaluation and its physics step (the ponytail flip)."""
    N = 120

    def encode_finished(self, slot, comp, keyframe=True):
        buf = ctypes.create_string_buffer(64 * 1024)
        n = DLL.sbcoop_c_encode_finished(slot, comp.address, comp.cs_offset, comp.index_offset + 4, comp.num,
                                         int(keyframe), 2, 2, buf, len(buf))
        return n, buf.value

    def set_parents(self, slot, parents):
        return DLL.sbcoop_c_set_parents_text(slot, ",".join(str(p) for p in parents).encode())

    def test_relative_transform_is_the_engines(self):
        for k in range(200):
            local = scaled_pose(1, k)[0]
            parent = scaled_pose(1, 1000 + k)[0]
            child = native_dll.compose(local, parent)
            out = (ctypes.c_float * 10)()
            self.assertEqual(DLL.sbcoop_c_relative_transform(flat(child), flat(parent), out), 1)
            want = native_dll.relative(child, parent)
            got = (tuple(out[0:4]), tuple(out[4:7]), tuple(out[7:10]))
            self.assertLess(native_dll.quat_error_deg(got[0], want[0]), 0.01)
            self.assertLess(native_dll.quat_error_deg(got[0], local[0]), 0.01, "the local rotation comes back")
            for a, b, c in zip(got[1], want[1], local[1]):
                self.assertAlmostEqual(a, b, delta=0.002)
                self.assertAlmostEqual(a, c, delta=0.002)
            for a, c in zip(got[2], local[2]):
                self.assertAlmostEqual(a, c, delta=1e-4)

    def test_a_parent_that_is_not_normalized_is_refused_and_a_mirrored_one_is_turned(self):
        child = ((0, 0, 0.3826834, 0.9238795), (5, 6, 7), (1, 1, 1))
        out = (ctypes.c_float * 10)()
        # the engine would give FTransform::Identity: no pose the game drew, so the frame is not sent
        self.assertEqual(DLL.sbcoop_c_relative_transform(flat(child), flat(((0, 0, 0, 2.0), (1, 2, 3), (1, 1, 1))), out), 0)
        self.assertEqual(DLL.sbcoop_c_relative_transform(flat(child), flat(((0, 0, 0, 1.004), (0, 0, 0), (1, 1, 1))), out), 1,
                         "within the engine's 0.01 of a unit quaternion")
        # 1.2.16 refused a mirrored parent, and with it the whole body of a rig that has one (the 2026-11-29 dump)
        mirror = ((0, 0, 0, 1), (0, 0, 0), (-1, 1, 1))
        self.assertEqual(DLL.sbcoop_c_relative_transform(flat(child), flat(mirror), out), 1, "the engine's matrix path")
        want = native_dll.ue_relative(child, mirror)
        self.assertLess(native_dll.quat_error_deg(tuple(out[0:4]), want[0]), 0.01)
        for a, b in zip(out[4:7], want[1]):
            self.assertAlmostEqual(a, b, delta=1e-4)
        for a, b in zip(out[7:10], want[2]):
            self.assertAlmostEqual(a, b, delta=1e-6)

    def test_the_finished_pose_goes_out_as_the_local_pose_it_was_made_of(self):
        local = scaled_pose(self.N, 12)
        parents = chain_parents(self.N, 12)
        finished = component_space(local, parents)
        stale = component_space(random_pose(self.N, 13), parents)  # the buffer the engine writes next
        comp = native_dll.FakeSkinnedComponent([stale, finished], read=1)
        self.assertEqual(self.set_parents(0, parents), 1)
        n, text = self.encode_finished(0, comp)
        self.assertGreater(n, 0, n)
        self.assertTrue(text.startswith(b"K%d:" % self.N))
        receiver = FakeComponent(random_pose(self.N, 14))
        self.assertEqual(DLL.sbcoop_c_decode(21, 0, text), 1)
        self.assertEqual(DLL.sbcoop_c_apply(21, 0, receiver.address, receiver.offset, self.N, 1.0), 1)
        PoseCodecTest.assertPoseClose(self, receiver.read_all(), local, rot_deg=0.06, trans=0.02)
        DLL.sbcoop_c_forget(21)

    def test_the_read_index_picks_the_buffer(self):
        parents = chain_parents(6, 15)
        a, b = scaled_pose(6, 16), scaled_pose(6, 17)
        comp = native_dll.FakeSkinnedComponent([component_space(a, parents), component_space(b, parents)], read=0)
        self.set_parents(1, parents)
        out = (ctypes.c_float * 10)()
        self.assertEqual(DLL.sbcoop_c_read_finished_bone(comp.address, comp.cs_offset, comp.index_offset + 4, 6, 3,
                                                         parents[3], out), 1)
        self.assertLess(native_dll.quat_error_deg(tuple(out[0:4]), a[3][0]), 0.01, "buffer 0 while the index says 0")
        comp.set_read(1)
        DLL.sbcoop_c_read_finished_bone(comp.address, comp.cs_offset, comp.index_offset + 4, 6, 3, parents[3], out)
        self.assertLess(native_dll.quat_error_deg(tuple(out[0:4]), b[3][0]), 0.01, "buffer 1 once it flips")
        self.assertEqual(DLL.sbcoop_c_read_finished_bone(comp.address, comp.cs_offset, comp.index_offset + 4, 6, 3, -2,
                                                         out), 1)
        want = component_space(b, parents)[3]
        self.assertLess(native_dll.quat_error_deg(tuple(out[0:4]), want[0]), 0.01, "parent < 0: component space")
        value = ctypes.c_int32()
        self.assertEqual(DLL.sbcoop_c_read_int32(comp.address, comp.index_offset + 4, ctypes.byref(value)), 1)
        self.assertEqual(value.value, 1)
        self.assertEqual(DLL.sbcoop_c_read_int32(comp.address, 0x2000, ctypes.byref(value)), 0, "past the scanned range")

    def test_nothing_goes_out_when_the_index_the_array_or_the_parents_do_not_fit(self):
        parents = chain_parents(8, 18)
        cs = component_space(scaled_pose(8, 19), parents)
        # a third array right after the two buffers: where an index of 2 would point if it were not refused
        other = component_space(scaled_pose(8, 20), parents)
        comp = native_dll.FakeSkinnedComponent([cs, cs, other], read=1)
        self.set_parents(2, parents)
        self.assertGreater(self.encode_finished(2, comp)[0], 0)
        comp.set_read(2)
        self.assertEqual(self.encode_finished(2, comp)[0], -3, "an index that is neither 0 nor 1 (2 has an array)")
        comp.set_read(-1, editable=2)
        self.assertEqual(self.encode_finished(2, comp)[0], -3)
        comp.set_read(0, editable=0)
        self.assertEqual(self.encode_finished(2, comp)[0], -3, "one buffer: it evaluates into the array it reads")
        comp.set_read(1, editable=1)
        self.assertEqual(self.encode_finished(2, comp)[0], -3)
        comp.set_read(1)
        comp.set_count(1, 0)
        self.assertEqual(self.encode_finished(2, comp)[0], -3, "the read buffer empty for a moment")
        comp.set_count(1, 8)
        self.assertEqual(self.set_parents(2, parents[:7]), 1)
        self.assertEqual(self.encode_finished(2, comp)[0], -3, "parents for another skeleton")
        self.assertEqual(self.set_parents(2, [-1, 0, 2] + parents[3:]), 0, "a bone that is its own parent is refused")
        self.assertEqual(self.set_parents(2, [-1, 0, 8, 0, 0, 0, 0, 0]), 0, "a parent past the skeleton is refused")
        self.assertEqual(self.encode_finished(2, comp)[0], -3, "the slot keeps the parents it had (7 of them)")
        self.assertEqual(self.encode_finished(3, comp)[0], -3, "no parents set for the slot")
        self.assertEqual(self.set_parents(8, parents), 0, "a slot past the limit")
        self.assertEqual(DLL.sbcoop_c_set_parents_text(2, b"0,x"), 0, "malformed")

    def test_offsets_near_the_integer_limit_are_refused(self):
        comp = native_dll.FakeSkinnedComponent([component_space(scaled_pose(4, 21), [-1, 0, 1, 2])] * 2)
        value = ctypes.c_int32()
        for off in (0x7FFFFFFC, 0x7FFFFFFD, 0x7FFFFFFE, 0x7FFFFFFF):
            base = (comp.address - off) % (1 << 64)
            self.assertEqual(DLL.sbcoop_c_read_int32(base, off, ctypes.byref(value)), 0, hex(off))
        out = (ctypes.c_float * 10)()
        self.assertEqual(DLL.sbcoop_c_read_finished_bone(comp.address, 0x7FFFFFF0, comp.index_offset + 4, 4, 1, 0, out), 0)
        self.assertEqual(DLL.sbcoop_c_read_finished_bone(comp.address, comp.cs_offset, 0x7FFFFFFF, 4, 1, 0, out), 0)
        self.assertEqual(DLL.sbcoop_c_read_int32(comp.address, 0x1FFC, ctypes.byref(value)), 1, "the last int32 inside")

    def test_a_mirrored_child_or_root_is_turned_and_a_zero_scale_stays_finite(self):
        out = (ctypes.c_float * 10)()
        mirrored = ((0, 0, 0.3826834, 0.9238795), (5, 6, 7), (-1, 1, 1))
        self.assertEqual(DLL.sbcoop_c_relative_transform(flat(mirrored), flat(((0, 0, 0, 1), (0, 0, 0), (1, 1, 1))), out), 1,
                         "a mirrored child: the engine's matrix path")
        self.assertEqual(tuple(out[7:10]), (-1.0, 1.0, 1.0), "its scale kept")
        squashed = ((0, 0, 0, 1), (1, 2, 3), (0, 1, 1))
        self.assertEqual(DLL.sbcoop_c_relative_transform(flat(squashed), flat(squashed), out), 1)
        self.assertTrue(all(math.isfinite(v) for v in out), list(out))
        self.assertEqual(out[4], 0, "a zero scale's reciprocal is 0, as the engine's")
        self.assertEqual(out[7], 0)
        # a mirrored zero-scale parent: the engine's inverse of a zero matrix, still finite
        self.assertEqual(DLL.sbcoop_c_relative_transform(flat(mirrored), flat(((0, 0, 0, 1), (1, 2, 3), (0, 0, -0.0))), out), 1)
        self.assertTrue(all(math.isfinite(v) for v in out), list(out))
        root = native_dll.FakeSkinnedComponent([[((0, 0, 0, 1), (1, 2, 3), (-1, 1, 1))]] * 2)
        self.assertEqual(self.set_parents(4, [-1]), 1)
        self.assertGreater(self.encode_finished(4, root)[0], 0, "a mirrored root goes out as it is")
        # a NaN rotation on the mirrored path is refused, not normalized into the identity (review wf_86d68578-ec5)
        nan = ((float("nan"), 0, 0, 1), (1, 2, 3), (-1, 1, 1))
        self.assertEqual(DLL.sbcoop_c_relative_transform(flat(nan), flat(((0, 0, 0, 1), (0, 0, 0), (1, 1, 1))), out), 0)

    def test_a_mirrored_bone_is_turned_the_engines_way(self):
        # 3ds Max rigs (Bip001) carry mirrored helper bones; the engine composes and relates them on its matrix path
        # (FTransform::MultiplyUsingMatrixWithScale, GetRelativeTransformUsingMatrixWithScale)
        rng = random.Random(31)
        flips = ((-1.0, 1.0, 1.0), (1.0, -1.0, 1.0), (1.0, 1.0, -1.0), (-1.0, -1.0, -1.0), (1.0, 1.0, 1.0))
        out = (ctypes.c_float * 10)()
        for k in range(300):
            lq, lt, _ = random_pose(1, 4000 + k)[0]
            pq, pt, _ = random_pose(1, 5000 + k)[0]
            size = rng.uniform(0.5, 2.0)
            local = (lq, lt, tuple(f * rng.uniform(0.5, 2.0) for f in rng.choice(flips)))
            parent = (pq, pt, tuple(f * size for f in rng.choice(flips))) # its magnitude uniform: no shear
            if not (min(local[2]) < 0 or min(parent[2]) < 0):
                continue
            child = native_dll.ue_multiply(local, parent)
            self.assertEqual(DLL.sbcoop_c_relative_transform(flat(child), flat(parent), out), 1, k)
            got = (tuple(out[0:4]), tuple(out[4:7]), tuple(out[7:10]))
            want = native_dll.ue_relative(child, parent)
            self.assertLess(native_dll.quat_error_deg(got[0], want[0]), 0.01, k)
            self.assertLess(native_dll.quat_error_deg(got[0], local[0]), 0.01, "the local rotation comes back (%d)" % k)
            for a, b, c in zip(got[1], want[1], local[1]):
                self.assertAlmostEqual(a, b, delta=0.002, msg=k)
                self.assertAlmostEqual(a, c, delta=0.002, msg=k)
            for a, c in zip(got[2], local[2]):
                self.assertAlmostEqual(a, c, delta=1e-4, msg=k)

    def test_a_mirrored_skeleton_goes_out_as_the_local_pose_it_was_made_of(self):
        n = 90
        local = mirrored_pose(n, 32)
        parents = chain_parents(n, 32)
        comp = native_dll.FakeSkinnedComponent([engine_component_space(random_pose(n, 33), parents),
                                                engine_component_space(local, parents)], read=1)
        self.assertEqual(self.set_parents(0, parents), 1)
        self.assertEqual(check_finished(0, comp, n), (1, -1, 0))
        count, text = self.encode_finished(0, comp)
        self.assertGreater(count, 0, count)
        receiver = FakeComponent(random_pose(n, 34))
        self.assertEqual(DLL.sbcoop_c_decode(22, 0, text), 1)
        self.assertEqual(DLL.sbcoop_c_apply(22, 0, receiver.address, receiver.offset, n, 1.0), 1)
        PoseCodecTest.assertPoseClose(self, receiver.read_all(), local, rot_deg=0.06, trans=0.02)
        DLL.sbcoop_c_forget(22)

    def test_a_parent_index_past_the_skeleton_never_reads_past_it(self):
        big = native_dll.FakeSkinnedComponent([component_space(scaled_pose(120, 22), chain_parents(120, 22))] * 2)
        out = (ctypes.c_float * 10)()
        # leaves stale, valid transforms past the next part's bones in the DLL's scratch copy
        self.assertEqual(DLL.sbcoop_c_read_finished_bone(big.address, big.cs_offset, big.index_offset + 4, 120, 5, -2, out), 1)
        small = native_dll.FakeSkinnedComponent([component_space(scaled_pose(8, 23), chain_parents(8, 23))] * 2)
        for parent in (8, 100):
            self.assertEqual(DLL.sbcoop_c_read_finished_bone(small.address, small.cs_offset, small.index_offset + 4, 8, 3,
                                                             parent, out), 0, parent)

    def test_a_skeleton_is_checked_whole_before_its_pose_is_sent_this_way(self):
        n = 120
        local = scaled_pose(n, 24)
        parents = chain_parents(n, 24)
        good = native_dll.FakeSkinnedComponent([component_space(local, parents)] * 2)
        self.assertEqual(self.set_parents(5, parents), 1)
        self.assertEqual(check_finished(5, good, n), (1, -1, 0))
        # one bone of the buffer whose rotation is no unit quaternion (no pose the game drew), which a check of a few
        # bones misses: its children cannot be turned, and the check says the first of them and why
        cs = component_space(local, parents)
        q, t, s = cs[100]
        cs[100] = ((q[0] * 2, q[1] * 2, q[2] * 2, q[3] * 2), t, s)
        bad = native_dll.FakeSkinnedComponent([cs] * 2)
        first_child = min(i for i in range(n) if parents[i] == 100) if 100 in parents else None
        if first_child is None:
            parents[101] = 100
            self.assertEqual(self.set_parents(5, parents), 1)
            first_child = 101
        self.assertEqual(check_finished(5, bad, n), (0, first_child, 1), "a parent rotation not normalized")
        self.assertEqual(check_finished(6, good, n), (0, -1, 2), "no parents for the slot")
        bad.set_read(0, editable=0)
        self.assertEqual(check_finished(5, bad, n), (0, -1, 3), "one buffer: unreadable")


ENEMY_CLASS = "CH_M_NA_34_Blueprint_C"
ENEMY_NAME = "CH_M_NA_34_Blueprint_C_2147471384"


@needs_dll
class NativeEnemyRelayTest(unittest.TestCase):
    """1.3.0 enemy streaming on the in-game host (spec section 1): B kept per member, D to senders by level (on change
    only), N/O/Z forwarded only to the members on the sender's level whose B is on, with the size, eid and name caps.
    The native host has no locations, so its D is by level alone."""

    @classmethod
    def setUpClass(cls) -> None:
        set_admission("open")
        err = ctypes.create_string_buffer(512)
        cls.port = DLL.sbcoop_c_host_start(0, 8, err, 512)
        if not cls.port:
            raise RuntimeError("host_start failed: " + err.value.decode())

    @classmethod
    def tearDownClass(cls) -> None:
        DLL.sbcoop_c_host_stop()
        set_admission("invite")

    def setUp(self) -> None:
        self._clients = []

    def tearDown(self) -> None:
        for c in self._clients:
            c.close()
        time.sleep(0.05)  # the host sees the byes before the next test's players join

    def client(self, name: str, level: str = "", interest: str = "") -> WireClient:
        c = WireClient(self.port)
        self._clients.append(c)
        c.hello(name)
        if level:
            c.send("L|" + level)
        if interest:
            c.send("B|" + interest)
        self.settle(c)
        return c

    @staticmethod
    def settle(c: WireClient) -> None:
        """Everything c sent has been handled by the host (its K comes back after it). What came before the K stays
        in c's inbox, in order."""
        c.send("K")
        kept = []
        while True:
            message = c.recv(3)
            if message is None:
                raise AssertionError("no K back")
            if message == "K":
                break
            kept.append(message)
        c.inbox.extendleft(reversed(kept))

    def received(self, c: WireClient, kinds: str = "NOZD") -> list:
        """What c got of these kinds (taken out of its inbox), once the host has handled everything c sent before."""
        self.settle(c)
        messages = list(c.inbox)
        c.inbox.clear()
        return [m for m in messages + c.drain(0.2) if m[:1] in kinds and m[1:2] == "|"]

    def test_enemy_frames_go_only_to_wanting_members_on_the_senders_level(self):
        sender = self.client("Eve", "F02")
        wants = self.client("Lily", "F02", "1|20|20")
        off = self.client("Adam", "F02", "0|20|20")
        never = self.client("Tachy", "F02")
        elsewhere = self.client("Nova", "F03", "1|20|20")
        for c in (sender, wants, off, never, elsewhere):
            c.drain(0.1)
        sender.send("O|3|%s|%s|1;look-blob|with|bars" % (ENEMY_CLASS, ENEMY_NAME))
        sender.send("N|3|1;7;10,20,30;0=K...")
        sender.send("Z|3")
        self.settle(sender)
        got = self.received(wants, "NOZ")
        look = "O|%d|3|%s|%s|1;look-blob|with|bars" % (sender.id, ENEMY_CLASS, ENEMY_NAME)
        gone = "Z|%d|3" % sender.id
        # N goes droppable (the unreliable channel), O and Z reliable: only O before Z is ordered (verify 1.3.0)
        self.assertEqual(sorted(got), sorted([look, "N|%d|3|1;7;10,20,30;0=K..." % sender.id, gone]))
        self.assertLess(got.index(look), got.index(gone), "the look comes before its Z")
        for c in (off, never, elsewhere, sender):
            self.assertEqual(self.received(c, "NOZ"), [], "only members on the level with B on get enemies")

    def test_an_unreliable_enemy_pose_is_forwarded(self):
        sender = self.client("Eve", "F02")
        wants = self.client("Lily", "F02", "1|20|20")
        wants.drain(0.1)
        sender.send_unreliable("N|9|1;1;0,0,0;0=K")
        self.assertEqual(wants.recv_until("N|"), "N|%d|9|1;1;0,0,0;0=K" % sender.id)

    def test_bad_enemy_frames_are_dropped(self):
        sender = self.client("Eve", "F02")
        wants = self.client("Lily", "F02", "1|20|20")
        wants.drain(0.1)
        bad = [
            "N|0|blob", "N|256|blob", "N|x|blob", "N||blob", "N|3", "N|-1|blob", "N|1234|blob", "N|+3|blob",
            "N|3|" + "x" * (24 * 1024 - 3),  # one byte over 24 KiB, the whole message (Protocol.MAX_ENEMY_POSE)
            "O|3|C|N|" + "y" * (32 * 1024 - 7),  # one byte over 32 KiB, the whole message (Protocol.MAX_ENEMY_LOOK)
            "O|0|%s|%s|blob" % (ENEMY_CLASS, ENEMY_NAME),
            "O|3|Bad-Class|%s|blob" % ENEMY_NAME,
            "O|3|%s|bad name|blob" % ENEMY_CLASS,
            "O|3||%s|blob" % ENEMY_NAME,
            "O|3|%s||blob" % ENEMY_CLASS,
            "O|3|%s|%s|blob" % ("C" * 97, ENEMY_NAME),
            "O|3|%s|%s|blob" % (ENEMY_CLASS, "n" * 97),
            "O|3|%s" % ENEMY_CLASS,
            "O|3|%s|%s" % (ENEMY_CLASS, ENEMY_NAME),
            "Z|0", "Z|256", "Z|", "Z|3|extra", "Z|x",
        ]
        for text in bad:
            sender.send(text)
        pose = "N|7|" + "x" * (24 * 1024 - 4)  # exactly 24 KiB: kept
        look = "O|8|C|N|" + "y" * (32 * 1024 - 8)  # exactly 32 KiB: kept
        names = "O|255|%s|%s|" % ("C" * 96, "n" * 96)  # the longest names, an empty look
        for text in (pose, look, names):
            sender.send(text)
        self.settle(sender)
        got = self.received(wants, "NOZ")
        self.assertEqual([(m[0], m.split("|")[2]) for m in got], [("N", "7"), ("O", "8"), ("O", "255")],
                         "only the good frames get through")
        self.assertEqual(got, ["%s|%d|%s" % (t[0], sender.id, t[2:]) for t in (pose, look, names)])

    def test_demand_follows_the_wanting_members_on_the_level(self):
        sender = self.client("Eve", "F02")
        lily = self.client("Lily", "F02")
        self.assertEqual(self.received(sender, "D"), [], "nobody wants enemies yet")
        lily.send("B|1|20|35")
        self.settle(lily)
        self.assertEqual(self.received(sender, "D"), ["D|1|35"])
        adam = self.client("Adam", "F02", "1|20|50")
        self.assertEqual(self.received(sender, "D"), ["D|1|50"], "the largest enemy range of the wanting members")
        self.assertEqual(self.received(lily, "D"), ["D|1|50"], "Adam wants Lily's enemies too")
        self.assertEqual(self.received(adam, "D"), ["D|1|35"], "and Lily wants Adam's")
        adam.send("B|1|30|50")  # only his friend range changes, which the native host (no locations) does not use
        self.settle(adam)
        self.assertEqual(self.received(sender, "D"), [], "D is sent on change only")
        adam.close()
        time.sleep(0.3)
        self.assertEqual(self.received(sender, "D"), ["D|1|35"], "a leave is recomputed")
        lily.send("B|0|20|35")
        self.settle(lily)
        self.assertEqual(self.received(sender, "D"), ["D|0|0"])

    def test_a_refused_member_that_wanted_enemies_ends_the_demand_at_once(self):
        """1.3.0 review: a member refused for a bad frame (here a NUL byte) no longer counts, from that moment: the
        senders on its level get D|0|0 then, not only at an unrelated later B/L/join/leave."""
        sender = self.client("Eve", "F02")
        lily = self.client("Lily", "F02", "1|20|20")
        self.assertEqual(self.received(sender, "D"), ["D|1|20"])
        lily.send("B\x00")
        self.assertEqual(sender.recv_until("D|", 2), "D|0|0", "refused: its interest is gone")
        time.sleep(0.3)  # the host reaps the refused link (its leave)
        self.assertEqual(self.received(sender, "D"), [], "and the leave sends nothing more")

    def test_demand_follows_levels(self):
        lily = self.client("Lily", "F02", "1|20|20")
        sender = self.client("Eve", "F03")
        self.assertEqual(self.received(sender, "D"), [], "the wanting member is on another level")
        sender.send("L|F02")
        self.settle(sender)
        self.assertEqual(self.received(sender, "D"), ["D|1|20"], "the interest is kept per member")
        lily.send("L|F04")
        self.settle(lily)
        self.assertEqual(self.received(sender, "D"), ["D|0|0"])
        self.assertEqual(self.received(lily, "D"), [], "Lily never had demand")

    def test_bad_interest_is_ignored(self):
        sender = self.client("Eve", "F02")
        lily = self.client("Lily", "F02")
        for text in ("B|2|20|20", "B|1|0|20", "B|1|20|201", "B|1|x|20", "B|1|20", "B|1|20|20|9", "B|", "B|1|20|-5",
                     "B|1|020|20"):
            lily.send(text)
        self.settle(lily)
        self.assertEqual(self.received(sender, "D"), [])
        lily.send("B|1|200|1")
        self.settle(lily)
        self.assertEqual(self.received(sender, "D"), ["D|1|1"])


@needs_dll
class RelayRulesTest(unittest.TestCase):
    """1.3.0 review: RelayRules on its own (no sockets), through test handles: D after a refusal and a leave, and an
    unchanged B costs no D recompute (B flips must not be cheap to amplify)."""

    def setUp(self) -> None:
        if not hasattr(DLL, "sbcoop_c_rules_new"):
            self.fail("no RelayRules test surface (sbcoop_c_rules_*): a DLL before the 1.3.0 review")
        self.handle = DLL.sbcoop_c_rules_new(b"motd")

    def tearDown(self) -> None:
        DLL.sbcoop_c_rules_free(self.handle)

    def member(self, id_: int, name: str, level: str = "", interest: str = "") -> None:
        DLL.sbcoop_c_rules_join(self.handle, id_)
        self.send(id_, "H|%d|%s" % (PROTOCOL_VERSION, name))
        if level:
            self.send(id_, "L|" + level)
        if interest:
            self.send(id_, "B|" + interest)

    def send(self, id_: int, text) -> None:
        data = text.encode() if isinstance(text, str) else text
        DLL.sbcoop_c_rules_receive(self.handle, id_, data, len(data))

    def out(self) -> list:
        got = []
        buffer = ctypes.create_string_buffer(64 * 1024)
        while True:
            n = DLL.sbcoop_c_rules_poll(self.handle, buffer, len(buffer))
            if n < 0:
                return got
            got.append(buffer.raw[:n].decode())

    def demands(self, id_: int) -> list:
        return [m.split("|", 1)[1] for m in self.out() if m.startswith("%d|D|" % id_)]

    def updates(self) -> int:
        return DLL.sbcoop_c_rules_demand_updates(self.handle)

    def test_a_refused_member_that_wanted_enemies_ends_the_demand(self):
        self.member(1, "Eve", "F02")
        self.member(2, "Lily", "F02", "1|20|35")
        self.assertEqual(self.demands(1), ["D|1|35"])
        self.send(2, b"P|\x00")
        out = self.out()
        self.assertIn("2!NUL byte in frame", out)
        self.assertIn("1|D|0|0", out, "refused: the sender stops capturing at once")
        DLL.sbcoop_c_rules_leave(self.handle, 2)
        self.assertEqual(self.demands(1), [], "the leave sends nothing more")

    def test_a_transport_refusal_ends_the_demand_too(self):
        self.member(1, "Eve", "F02")
        self.member(2, "Lily", "F02", "1|20|35")
        self.assertEqual(self.demands(1), ["D|1|35"])
        DLL.sbcoop_c_rules_refuse(self.handle, 2, b"frame size 0 out of range")
        self.assertEqual(self.demands(1), ["D|0|0"])

    def test_a_leave_after_a_refusal_is_recomputed(self):
        """Even when nothing was recomputed at the refusal, the leave of a refused member is (the Python relay
        recomputes in its removal path whatever the reason)."""
        self.member(1, "Eve", "F02")
        self.member(2, "Lily", "F02", "1|20|35")
        self.out()
        DLL.sbcoop_c_rules_refuse(self.handle, 2, b"bye")
        self.out()
        before = self.updates()
        DLL.sbcoop_c_rules_leave(self.handle, 2)
        self.assertEqual(self.updates(), before + 1, "a greeted member with a level that leaves: D recomputed")

    def test_an_unchanged_interest_costs_no_recompute(self):
        self.member(1, "Eve", "F02")
        self.member(2, "Lily", "F02", "1|20|35")
        self.assertEqual(self.demands(1), ["D|1|35"])
        before = self.updates()
        for _ in range(50):
            self.send(2, "B|1|20|35")
        self.assertEqual(self.updates(), before, "the same B again: ignored")
        self.assertEqual(self.demands(1), [])
        self.send(2, "B|1|20|36")
        self.assertEqual(self.updates(), before + 1, "a changed B is applied")
        self.assertEqual(self.demands(1), ["D|1|36"])
        self.send(2, "B|0|20|36")
        self.assertEqual(self.demands(1), ["D|0|0"])

@needs_dll
class FrameQueuesTest(unittest.TestCase):
    """FrameQueues (the client's queues): on an incoming overflow an enemy pose (N) goes as readily as a pose (P), so
    joins, looks (O) and gone notices (Z) are kept (1.3.0)."""

    def setUp(self) -> None:
        if not hasattr(DLL, "sbcoop_c_queues_new"):
            self.fail("no FrameQueues test surface (sbcoop_c_queues_*): a DLL before 1.3.0")
        self.handle = DLL.sbcoop_c_queues_new()
        self.assertNotEqual(self.handle, 0)

    def tearDown(self) -> None:
        DLL.sbcoop_c_queues_free(self.handle)

    def push(self, *texts: bytes) -> None:
        for text in texts:
            DLL.sbcoop_c_queues_push_in(self.handle, text)

    def polled(self) -> list:
        buf = ctypes.create_string_buffer(64 * 1024)
        out = []
        while DLL.sbcoop_c_queues_poll(self.handle, buf, len(buf)) >= 0:
            out.append(buf.value.decode())
        return out

    def test_an_overflow_drops_an_enemy_pose_before_other_messages(self):
        self.push(b"J|1|Eve", b"N|1|3|old", b"O|1|3|C|N|look")
        self.push(*([b"K"] * (8192 - 4)))
        self.push(b"Z|1|3")  # the queue is full (8192)
        self.push(b"X|1")  # one over: the enemy pose goes, not the join
        got = self.polled()
        self.assertEqual(len(got), 8192)
        self.assertEqual(got[:2], ["J|1|Eve", "O|1|3|C|N|look"])
        self.assertEqual(got[-2:], ["Z|1|3", "X|1"])

    def test_poses_and_enemy_poses_go_oldest_first(self):
        self.push(b"J|1|Eve", b"P|1|first", b"N|1|3|second", b"P|1|third")
        self.push(*([b"K"] * (8192 - 4)))
        self.push(b"X|1", b"X|2")
        got = self.polled()
        self.assertEqual(len(got), 8192)
        self.assertEqual(got[:2], ["J|1|Eve", "P|1|third"])

if __name__ == "__main__":
    unittest.main()
