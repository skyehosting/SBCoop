"""Relay behaviour every SBCoop relay must have (Python dedicated relay and in-game C++ host).

A concrete test case mixes this in and provides `self.port` for a running relay.
"""
from __future__ import annotations

import socket
import struct
import time

from tests.wire_client import WireClient


class RelayScenarios:
    port: int
    max_clients: int

    def setUp(self) -> None:  # noqa: D401 - unittest hook
        self._clients = []

    def tearDown(self) -> None:
        for c in self._clients:
            c.close()

    def client(self, name: str = "Tester", level: str = "") -> WireClient:
        c = WireClient(self.port)
        self._clients.append(c)
        c.hello(name)
        if level:
            c.send("L|" + level)
        return c

    # --- hello ----------------------------------------------------------------------------
    def test_welcome_assigns_distinct_ids(self):
        a = self.client("A")
        b = self.client("B")
        self.assertNotEqual(a.id, b.id)

    def test_protocol_mismatch_is_rejected(self):
        c = WireClient(self.port)
        self._clients.append(c)
        c.send("H|999|Old")
        msg = c.recv_until("E|")
        self.assertIsNotNone(msg)
        self.assertIn("protocol", msg)
        self.assertTrue(c.is_closed())

    def test_first_frame_must_be_hello(self):
        c = WireClient(self.port)
        self._clients.append(c)
        c.send("P|sneaky")
        self.assertIsNotNone(c.recv_until("E|"))
        self.assertTrue(c.is_closed())

    def test_oversized_frame_closes_connection(self):
        c = WireClient(self.port)
        self._clients.append(c)
        c.send_raw(struct.pack(">I", 10 * 1024 * 1024))
        self.assertEqual(c.recv_until("E|"), "E|frame size 10485760 out of range")
        self.assertTrue(c.is_closed())

    def test_refused_peer_is_not_announced_while_closing(self):
        a = self.client("A", "F02")
        bad = self.client("Bad", "F02")
        a.drain()
        bad.send_raw(struct.pack(">I", 10 * 1024 * 1024))
        late = self.client("Late", "F02")
        joined = [m for m in late.drain(0.5) if m.startswith("J|")]
        self.assertEqual(joined, ["J|%d|A" % a.id], "a refused peer must not be announced to newcomers")

    def test_nul_byte_closes_connection(self):
        c = self.client("A")
        c.send_raw(struct.pack(">I", 3) + b"P|\x00")
        self.assertTrue(c.is_closed())

    # --- level filter ---------------------------------------------------------------------
    def test_same_level_peers_are_joined_both_ways(self):
        a = self.client("Alice", "F02")
        b = self.client("Bob", "F02")
        self.assertEqual(a.recv_until("J|"), "J|%d|Bob" % b.id)
        self.assertEqual(b.recv_until("J|"), "J|%d|Alice" % a.id)

    def test_pose_reaches_only_same_level(self):
        a = self.client("A", "F02")
        b = self.client("B", "F02")
        c = self.client("C", "Xion")
        a.drain(); b.drain(); c.drain()
        a.send("P|pose-1")
        self.assertEqual(b.recv_until("P|"), "P|%d|pose-1" % a.id)
        self.assertNotIn("P|%d|pose-1" % a.id, c.drain())

    def test_sender_does_not_get_its_own_pose(self):
        a = self.client("A", "F02")
        self.client("B", "F02")
        a.drain()
        a.send("P|mine")
        self.assertFalse(any(m.startswith("P|") for m in a.drain()))

    def test_no_level_means_invisible(self):
        a = self.client("A", "")
        b = self.client("B", "")
        a.send("P|x")
        self.assertFalse(any(m.startswith("P|") for m in b.drain()))

    def test_cached_appearance_is_sent_to_late_joiner(self):
        a = self.client("A", "F02")
        a.send("A|look-v1")
        a.send("A|look-v2")
        b = self.client("B", "F02")
        self.assertEqual(b.recv_until("J|"), "J|%d|A" % a.id)
        self.assertEqual(b.recv_until("A|"), "A|%d|look-v2" % a.id)

    def test_appearance_update_is_live(self):
        a = self.client("A", "F02")
        b = self.client("B", "F02")
        b.drain()
        a.send("A|new-outfit")
        self.assertEqual(b.recv_until("A|"), "A|%d|new-outfit" % a.id)

    def test_level_change_despawns_and_spawns(self):
        a = self.client("A", "F02")
        b = self.client("B", "F02")
        c = self.client("C", "Xion")
        a.drain(); b.drain(); c.drain()
        a.send("L|Xion")
        self.assertEqual(b.recv_until("X|"), "X|%d" % a.id)
        self.assertEqual(a.recv_until("X|"), "X|%d" % b.id)
        self.assertEqual(c.recv_until("J|"), "J|%d|A" % a.id)

    # --- sounds (1.2.24): forwarded like poses, to the sender's level only -------------------
    def test_sounds_reach_only_the_same_level(self):
        a = self.client("A", "F02")
        b = self.client("B", "F02")
        c = self.client("C", "Xion")
        a.drain(); b.drain(); c.drain()
        a.send("S|/Game/Sound/X.X|Bip001-L-Foot|1|1|-")
        self.assertEqual(b.recv_until("S|"), "S|%d|/Game/Sound/X.X|Bip001-L-Foot|1|1|-" % a.id)
        self.assertEqual([m for m in c.drain(0.5) if m.startswith("S|")], [], "another level hears nothing")
        self.assertEqual([m for m in a.drain(0.3) if m.startswith("S|")], [], "not echoed to the sender")

    # --- roster (1.2.20): every player's level, whatever level you are on --------------------
    def test_roster_names_every_player_and_level(self):
        a = self.client("A", "F02")
        b = self.client("B", "Xion")
        # a shared relay may still hold players of earlier tests: only these two are looked at
        roster_b = [m for m in b.drain(0.5) if m.startswith("V|%d|" % a.id)]
        self.assertEqual(roster_b, ["V|%d|F02|A" % a.id], "the newcomer hears of everyone already there")
        roster_a = [m for m in a.drain(0.5) if m.startswith("V|%d|" % b.id)]
        self.assertEqual(roster_a[-1], "V|%d|Xion|B" % b.id, "on another level, still in the roster")
        self.assertNotIn("J|%d|B" % b.id, roster_a)
        b.send("L|E04")
        self.assertEqual(a.recv_until("V|"), "V|%d|E04|B" % b.id, "a level change is told to everyone")
        b.close()
        self.assertEqual(a.recv_until("G|", timeout=3.0), "G|%d" % b.id, "gone from the session")

    def test_disconnect_sends_leave(self):
        a = self.client("A", "F02")
        b = self.client("B", "F02")
        b.drain()
        a.close()
        self.assertEqual(b.recv_until("X|", timeout=3.0), "X|%d" % a.id)

    def test_keepalive_is_answered(self):
        a = self.client("A")
        a.send("K")
        self.assertEqual(a.recv_until("K"), "K")

    def test_pipes_in_blob_survive(self):
        a = self.client("A", "F02")
        b = self.client("B", "F02")
        b.drain()
        a.send("P|1|2|3")
        self.assertEqual(b.recv_until("P|"), "P|%d|1|2|3" % a.id)

    def test_bad_name_is_replaced(self):
        a = self.client("A", "F02")
        self.client("Bad|Name", "F02")
        self.assertTrue(a.recv_until("J|").endswith("|Player"))

    def test_unknown_message_kind_is_ignored(self):
        a = self.client("A", "F02")
        a.send("Z|future")
        a.send("K")
        self.assertEqual(a.recv_until("K"), "K")

    # --- review fixes (pass 1): byte limits, UTF-8, names, rejected ids, sanitized errors --------
    def test_multibyte_appearance_over_byte_limit_is_dropped(self):
        a = self.client("A", "F02")
        b = self.client("B", "F02")
        b.drain()
        a.send("A|" + "é" * 70000)  # 70000 characters but 140000 bytes > 128 KiB
        a.send("K")
        a.recv_until("K")
        self.assertFalse(any(m.startswith("A|") for m in b.drain()))
        late = self.client("Late", "F02")
        self.assertFalse(any(m.startswith("A|") for m in late.drain()), "oversized blob must not be cached")

    def test_invalid_utf8_closes_connection(self):
        a = self.client("A", "F02")
        b = self.client("B", "F02")
        b.drain()
        a.send_raw(struct.pack(">I", 4) + b"P|\xff\xfe")
        self.assertTrue(a.is_closed())
        self.assertFalse(any(m.startswith("P|") for m in b.drain()))

    def test_name_whitespace_is_trimmed(self):
        a = self.client("A", "F02")
        self.client("Bob\t", "F02")
        self.assertTrue(a.recv_until("J|").endswith("|Bob"))

    def test_protocol_error_text_is_sanitized(self):
        c = WireClient(self.port)
        self._clients.append(c)
        c.send("H|1\nforged log line " + "x" * 500)
        msg = c.recv_until("E|")
        self.assertIsNotNone(msg)
        self.assertNotIn("\n", msg)
        self.assertLess(len(msg), 120)

    def test_rejected_connection_uses_no_id(self):
        clients = [self.client("P%d" % i) for i in range(self.max_clients)]
        extra = WireClient(self.port)
        self._clients.append(extra)
        self.assertEqual(extra.recv_until("E|"), "E|relay full")
        self.assertTrue(extra.is_closed())
        last = max(c.id for c in clients)
        clients[0].close()
        time.sleep(0.3)
        again = self.client("Again")
        self.assertEqual(again.id, last + 1, "the rejected connection must not take an id")

    # --- review fixes (native-v2 pass 1) -------------------------------------------------------
    def test_only_ascii_whitespace_is_trimmed_from_names(self):
        a = self.client("A", "F02")
        self.client("\x1cBob", "F02")  # a Unicode-only separator: not trimmed, so the name is not clean
        self.assertTrue(a.recv_until("J|").endswith("|Player"))

    def test_large_skeleton_keyframe_is_forwarded(self):
        a = self.client("A", "F02")
        b = self.client("B", "F02")
        b.drain()
        a.send("P|" + "K" * 150000)  # about 4600 bones' worth of keyframe text
        self.assertTrue(b.recv_until("P|", timeout=3).endswith("K" * 100))

    # --- UDP transport --------------------------------------------------------------------------
    def test_closed_client_socket_does_not_deafen_relay(self):
        # A client that vanishes without a goodbye makes Windows report "port unreachable" for the
        # relay's next sends to it; the relay must keep serving everyone else.
        a = self.client("A", "GONE1")
        b = self.client("B", "GONE1")
        b.drain()
        a.sock.close()  # stays on the relay until its idle timeout, so this test has a level of its own
        for _ in range(5):
            b.send_unreliable("P|tick")
            b.send("A|look")
            b.service(0.05)
        time.sleep(0.3)
        c = self.client("C", "GONE1")
        self.assertIsNotNone(c.id)
        b.send("A|after")
        self.assertIsNotNone(c.recv_until("A|%d|after" % b.id, timeout=3))
        # Say goodbye for the vanished client from its old port, so it does not hold a slot for 20 s.
        port = a.sock_port
        ghost = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        try:
            ghost.bind(("127.0.0.1", port))
            ghost.sendto(bytes([0x04]) + struct.pack(">I", a.link.session), ("127.0.0.1", self.port))
        finally:
            ghost.close()
        self.assertIsNotNone(b.recv_until("X|%d" % a.id, timeout=3))

    def test_reliable_messages_survive_heavy_loss_in_order(self):
        sender = WireClient(self.port, loss=0.2, seed=7)
        self._clients.append(sender)
        receiver = WireClient(self.port, loss=0.2, seed=11)
        self._clients.append(receiver)
        sender.hello("Lossy")
        receiver.hello("Far")
        sender.send("L|LOSSY1")
        receiver.send("L|LOSSY1")
        deadline = time.monotonic() + 10
        joined = False
        while not joined and time.monotonic() < deadline:
            sender.service(0.005)  # a lost datagram is resent only while its sender runs
            msg = receiver.recv(0.01)
            joined = msg is not None and msg.startswith("J|")
        self.assertTrue(joined)
        blob = "".join(chr(65 + (i * 7) % 26) for i in range(100000))
        sender.send("A|" + blob)
        for i in range(20):
            sender.send("A|n%d" % i)
        got = []
        deadline = time.monotonic() + 30
        while len(got) < 21 and time.monotonic() < deadline:
            sender.service(0.005)
            msg = receiver.recv(0.01)
            if msg is not None and msg.startswith("A|"):
                got.append(msg.split("|", 2)[2])
        self.assertEqual(len(got), 21, "every reliable message arrives despite 20% loss each way")
        self.assertEqual(got[0], blob, "the 100 KB appearance arrives intact")
        self.assertEqual(got[1:], ["n%d" % i for i in range(20)], "and in order")
