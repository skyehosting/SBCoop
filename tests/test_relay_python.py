"""Runs the relay scenarios against the dedicated Python relay (relay/sbcoop_relay.py), and the
graceful-close scenarios (HostCloseScenarios, shared with the in-game host in test_native.py)."""
from __future__ import annotations

import asyncio
import concurrent.futures
import socket
import struct
import subprocess
import sys
import threading
import time
import unittest
from pathlib import Path
from typing import List

from relay.sbcoop_relay import RelayServer, clean_reason, clean_text, enemy_interest, make_connect, parse_args
from tests.relay_scenarios import RelayScenarios
from tests.wire_client import WireClient

ROOT = Path(__file__).resolve().parent.parent


class _RelayThread:
    """Runs one RelayServer on its own event loop in a daemon thread."""

    def __init__(self) -> None:
        self.loop = asyncio.new_event_loop()
        self.relay = RelayServer("127.0.0.1", 0, max_clients=PythonRelayTest.max_clients)
        self._thread = threading.Thread(target=self.loop.run_forever, daemon=True)

    def start(self) -> int:
        self._thread.start()
        self.submit(self.relay.start()).result(5)
        return self.relay.port

    def submit(self, coroutine) -> concurrent.futures.Future:
        """Runs a coroutine on the relay's loop; the future completes when it has."""
        return asyncio.run_coroutine_threadsafe(coroutine, self.loop)

    def stop(self, grace: float = 0.0) -> None:
        """Stops the relay, at once by default (like the in-game host's stop); waits for a close under way."""
        self.submit(self.relay.stop(grace)).result(5)
        self.loop.call_soon_threadsafe(self.loop.stop)
        self._thread.join(5)
        if not self._thread.is_alive():
            self.loop.close()


class PythonRelayTest(RelayScenarios, unittest.TestCase):
    max_clients = 8

    @classmethod
    def setUpClass(cls) -> None:
        cls.runner = _RelayThread()
        cls.port = cls.runner.start()

    @classmethod
    def tearDownClass(cls) -> None:
        cls.runner.stop()


class RawPlayer:
    """A player that only does the handshake (CONNECT, CHALLENGE, CONNECT with the cookie, ACCEPT) on a
    plain socket and then never acknowledges anything, so the test can count what the relay sends it."""

    def __init__(self, port: int) -> None:
        self.sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        self.sock.connect(("127.0.0.1", port))
        self.sock.settimeout(0.2)
        nonce, cookie = 0x5EED0001, 0
        deadline = time.monotonic() + 3
        self.session = None
        while self.session is None and time.monotonic() < deadline:
            self.sock.send(make_connect(nonce, cookie))
            try:
                data = self.sock.recv(2048)
            except (socket.timeout, OSError):
                continue
            if len(data) >= 9 and data[0] == 0x11:
                cookie = struct.unpack(">I", data[5:9])[0]
            elif len(data) >= 9 and data[0] == 0x12:
                self.session = struct.unpack(">I", data[5:9])[0]
        if self.session is None:
            raise ConnectionError("no ACCEPT")

    def byes(self, within: float) -> int:
        """How many BYEs for its session arrive within `within` seconds (it stops reading 0.5 s after one)."""
        count, deadline, last = 0, time.monotonic() + within, None
        while time.monotonic() < deadline and (last is None or time.monotonic() - last < 0.5):
            try:
                data = self.sock.recv(2048)
            except (socket.timeout, OSError):
                continue
            if data[:5] == bytes([0x04]) + struct.pack(">I", self.session):
                count += 1
                last = time.monotonic()
        return count

    def close(self) -> None:
        self.sock.close()


class HostCloseScenarios:
    """A graceful close, the same for both relays: Q|<reason> to every player, then BYE, then the
    relay stops. A concrete case starts a fresh relay for each test and provides start_host(),
    stop_host(), begin_close(reason) (returns at once), closing() and wait_stopped(timeout)."""

    port: int

    def setUp(self) -> None:  # noqa: D401 - unittest hook
        self._clients: List[WireClient] = []
        self.port = self.start_host()

    def tearDown(self) -> None:
        for c in self._clients:
            c.close()
        self.stop_host()

    def players(self, count: int) -> List[WireClient]:
        """`count` players that said hello and share a level, with nothing left to read."""
        out = []
        for i in range(count):
            c = WireClient(self.port)
            self._clients.append(c)
            c.hello("P%d" % i)
            c.send("L|CLOSE1")
            out.append(c)
        for c in out:
            c.drain(0.1)
        return out

    def wait_closing(self, timeout: float) -> bool:
        deadline = time.monotonic() + timeout
        while not self.closing():
            if time.monotonic() >= deadline:
                return False
            time.sleep(0.005)
        return True

    def test_close_tells_every_player_then_stops(self):
        clients = self.players(3)
        start = time.monotonic()
        self.begin_close("host closed the session")
        for c in clients:
            self.assertEqual(c.recv_until("Q|", timeout=3), "Q|host closed the session")
            self.assertTrue(c.is_closed(3), "the link closes after the notice")
            self.assertEqual(list(c.inbox), [], "nothing follows the notice (no despawns, no keepalives)")
        self.assertTrue(self.wait_stopped(3), "the relay stops")
        self.assertLess(time.monotonic() - start, 1.8, "everyone acknowledged: the close did not wait out its 2 s grace")

    def test_close_ends_on_time_when_a_player_stops_answering(self):
        deaf, *others = self.players(3)
        start = time.monotonic()
        self.begin_close("bye")
        # `deaf` is never serviced from here on: it acknowledges nothing, as if it lost every packet.
        for c in others:
            self.assertEqual(c.recv_until("Q|", timeout=3), "Q|bye")
            self.assertTrue(c.is_closed(3))
        self.assertTrue(self.wait_stopped(3), "the relay stops although one link never acknowledges")
        self.assertLess(time.monotonic() - start, 3.0)
        # once it reads again, the silent player finds the notice first, then the goodbye
        self.assertEqual(deaf.recv_until("Q|", timeout=1), "Q|bye")
        self.assertTrue(deaf.is_closed(1))

    def test_every_silent_player_still_gets_its_goodbye(self):
        silent = self.players(3)  # none is serviced during the close: all time out together
        start = time.monotonic()
        self.begin_close("bye")
        self.assertTrue(self.wait_stopped(3))
        self.assertLess(time.monotonic() - start, 3.0)
        for c in silent:
            self.assertEqual(c.recv_until("Q|", timeout=1), "Q|bye")
            self.assertTrue(c.is_closed(1), "each one got BYE, not only the first")

    def test_new_connection_during_a_close_is_refused(self):
        self.players(1)  # never serviced again: holds the close open for its 2 s grace
        self.begin_close("bye")
        self.assertTrue(self.wait_closing(1))
        late = WireClient(self.port)
        self._clients.append(late)
        self.assertEqual(late.recv_until("E|"), "E|the session is closing")
        self.assertTrue(late.closed)
        self.assertTrue(self.wait_stopped(3))

    def test_close_reason_is_cleaned(self):
        c, = self.players(1)
        self.begin_close("Bye|now\té" + "x" * 80)  # '|', a tab and a non-ASCII letter are dropped
        self.assertEqual(c.recv_until("Q|", timeout=3), "Q|Byenow" + "x" * 58)
        self.assertTrue(c.is_closed(3))
        self.assertTrue(self.wait_stopped(3))

    def test_close_reason_cut_at_64_loses_the_space_before_the_cut(self):
        c, = self.players(1)
        self.begin_close("y" * 63 + " z")
        self.assertEqual(c.recv_until("Q|", timeout=3), "Q|" + "y" * 63)
        self.assertTrue(c.is_closed(3))
        self.assertTrue(self.wait_stopped(3))

    def test_a_player_that_never_said_hello_gets_the_notice_too(self):
        # 1.2.0: Q goes to every member with a live link, greeted or not, so one that is still on its way
        # in (it has the link, its hello is not out yet) stops instead of dialing again.
        player, = self.players(1)
        joining = WireClient(self.port)  # connected, but it never says hello
        self._clients.append(joining)
        self.begin_close("bye")
        self.assertEqual(player.recv_until("Q|", timeout=3), "Q|bye")
        self.assertEqual(joining.recv_until("Q|", timeout=3), "Q|bye", "the link without a hello hears it too")
        self.assertTrue(joining.is_closed(3), "then BYE")
        self.assertTrue(player.is_closed(3))
        self.assertTrue(self.wait_stopped(3))

    def test_bye_is_sent_three_times(self):
        deaf = RawPlayer(self.port)  # handshakes, then acknowledges nothing: its Q goes unanswered
        try:
            self.begin_close("bye")
            byes = deaf.byes(within=3.5)
            self.assertEqual(byes, 3, "a lost BYE must not leave the player waiting")
        finally:
            deaf.close()
        self.assertTrue(self.wait_stopped(3))

    def test_close_stops_once_every_player_has_its_goodbye(self):
        clients = self.players(2)
        self.begin_close("bye")
        for c in clients:
            self.assertEqual(c.recv_until("Q|", timeout=3), "Q|bye")
            self.assertTrue(c.is_closed(3))
        done = time.monotonic()
        self.assertTrue(self.wait_stopped(3))
        self.assertLess(time.monotonic() - done, 0.3, "nothing is left to wait for once every BYE is out")


class PythonRelayCloseTest(HostCloseScenarios, unittest.TestCase):
    """RelayServer.close_session(reason) and the graceful RelayServer.stop()."""

    def start_host(self) -> int:
        self.runner = _RelayThread()
        self._close = None
        return self.runner.start()

    def stop_host(self) -> None:
        self.runner.stop()

    def begin_close(self, reason: str) -> None:
        self._close = self.runner.submit(self.runner.relay.close_session(reason))

    def closing(self) -> bool:
        return self.runner.relay.closing

    def wait_stopped(self, timeout: float) -> bool:
        try:
            self._close.result(timeout)
        except concurrent.futures.TimeoutError:
            return False
        return True

    def test_stop_tells_players_the_relay_is_shutting_down(self):
        clients = self.players(2)
        start = time.monotonic()
        self._close = self.runner.submit(self.runner.relay.stop())
        for c in clients:
            self.assertEqual(c.recv_until("Q|", timeout=3), "Q|relay shutting down")
            self.assertTrue(c.is_closed(3))
        self.assertTrue(self.wait_stopped(3))
        self.assertLess(time.monotonic() - start, 3.0)
        self.assertFalse(self.runner.relay.closing)

    def test_while_closing_every_datagram_goes_straight_to_the_socket(self):
        # asyncio's Windows datagram transport sends what it queues one datagram per loop turn: a BYE sent
        # straight to the socket could overtake a Q resend still waiting there. From the close on, nothing
        # goes through that queue.
        clients = self.players(2)
        relay = self.runner.relay
        transport = relay._transport
        queued = []
        real = transport.sendto

        def recording(data, addr=None):
            if relay._closing:
                queued.append(data[:1])
            return real(data, addr)

        transport.sendto = recording
        self.begin_close("bye")
        for c in clients:
            self.assertEqual(c.recv_until("Q|", timeout=3), "Q|bye")
            self.assertTrue(c.is_closed(3))
        self.assertTrue(self.wait_stopped(3))
        self.assertEqual(queued, [], "nothing went through asyncio's send queue during the close")

    def test_start_during_a_close_is_refused_until_it_ends(self):
        relay = self.runner.relay
        self.players(1)  # never serviced again: the close waits out its 2 s grace
        self.begin_close("bye")
        self.assertTrue(self.wait_closing(1))
        with self.assertRaises(RuntimeError) as refused:
            self.runner.submit(relay.start()).result(5)
        self.assertEqual(str(refused.exception), "the last session is still closing")
        self.assertTrue(self.wait_stopped(3), "the close still ends on its own")
        self.runner.submit(relay.start()).result(5)
        with self.assertRaises(RuntimeError) as twice:
            self.runner.submit(relay.start()).result(5)
        self.assertEqual(str(twice.exception), "already listening on UDP port %d" % relay.port)
        again = WireClient(relay.port)
        self._clients.append(again)
        self.assertIsNotNone(again.hello("Again"), "the new session takes players")


class RelayCliTest(unittest.TestCase):
    def _signalled_session(self, signal_name: str, args: List[str]) -> List[str]:
        """Runs the relay's own entry point with `args`, joins it, makes a thread in it raise `signal_name`
        (SIGINT is what Ctrl+C delivers), and returns what the player got before the link closed."""
        probe = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        probe.bind(("127.0.0.1", 0))
        port = probe.getsockname()[1]
        probe.close()
        code = ("import signal, sys, threading\n"
                "from relay.sbcoop_relay import main\n"
                "def raise_it():\n"
                "    sys.stdin.readline()\n"
                "    signal.raise_signal(signal.%s)\n"
                "threading.Thread(target=raise_it, daemon=True).start()\n"
                "main(['--host', '127.0.0.1', '--port', '%d'] + %r)\n" % (signal_name, port, args))
        proc = subprocess.Popen([sys.executable, "-c", code], cwd=str(ROOT), stdin=subprocess.PIPE,
                                stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
        client = None
        try:
            client = WireClient(port, timeout=10)
            client.hello("Cli")
            client.drain(0.2)
            proc.stdin.write(b"\n")
            proc.stdin.flush()
            self.assertTrue(client.is_closed(5), "the link ends with BYE")
            got = list(client.inbox)
            _, err = proc.communicate(timeout=10)
            self.assertEqual(proc.returncode, 0, err.decode(errors="replace"))
            return got
        finally:
            if client is not None:
                client.close()
            if proc.poll() is None:
                proc.kill()
                proc.communicate()

    def test_ctrl_c_tells_players_the_relay_is_shutting_down(self):
        self.assertEqual(self._signalled_session("SIGINT", []), ["Q|relay shutting down"])

    def test_sigterm_says_only_goodbye_so_players_reconnect(self):
        self.assertEqual(self._signalled_session("SIGTERM", []), [], "BYE only: no Q, the players come back")

    def test_sigterm_with_end_ends_the_session(self):
        self.assertEqual(self._signalled_session("SIGTERM", ["--end"]), ["Q|relay shutting down"])


class RelayHelpersTest(unittest.TestCase):
    def test_clean_text(self):
        self.assertEqual(clean_text("Eve 01", 24), "Eve 01")
        self.assertIsNone(clean_text("a|b", 24))
        self.assertIsNone(clean_text("x" * 25, 24))
        self.assertIsNone(clean_text("tab\there", 24))

    def test_clean_reason(self):
        self.assertEqual(clean_reason("host closed the session"), "host closed the session")
        self.assertEqual(clean_reason("a|b\tcé\x7f"), "abc")
        self.assertEqual(clean_reason("  padded  "), "padded")
        self.assertEqual(clean_reason("y" * 63 + " z"), "y" * 63, "cut at 64, then no trailing space")
        self.assertEqual(clean_reason(""), "session closed")
        self.assertEqual(clean_reason("éé |"), "session closed")

    def test_args(self):
        args = parse_args(["--port", "25561", "--max-clients", "4"])
        self.assertEqual((args.port, args.max_clients, args.end), (25561, 4, False))
        self.assertTrue(parse_args(["--end"]).end)
        with self.assertRaises(SystemExit):
            parse_args(["--port", "0"])



class PythonRelayRoomsTest(unittest.TestCase):
    """1.2.26, the dedicated relay as the mod's hub: rooms (R|<room>; "" is the public room), and players far apart on
    one level getting each other's poses as keyframes only and none of each other's sounds."""

    @classmethod
    def setUpClass(cls) -> None:
        cls.runner = _RelayThread()
        cls.port = cls.runner.start()
        cls.runner.relay.near_cm = 5000.0

    @classmethod
    def tearDownClass(cls) -> None:
        cls.runner.stop()

    def setUp(self) -> None:
        self._clients = []

    def tearDown(self) -> None:
        for c in self._clients:
            c.close()

    def client(self, name, level="F02", room=None):
        c = WireClient(self.port)
        self._clients.append(c)
        c.hello(name)
        if room is not None:
            c.send("R|" + room)
            c.recv_until("M|")
        c.send("L|" + level)
        return c

    def test_rooms_keep_their_players_apart(self):
        a = self.client("A", room="sbr-friends-123")
        b = self.client("B", room="sbr-friends-123")
        c = self.client("C")  # the public room
        self.assertEqual(b.recv_until("J|"), "J|%d|A" % a.id, "same room, same level: joined")
        joined_c = [m for m in c.drain(0.5) if m.startswith(("J|", "V|"))]
        self.assertFalse([m for m in joined_c if "|A" in m or "|B" in m], "the public room never hears of them")
        a.drain(); b.drain(); c.drain()
        a.send("P|1;1;0,0,0;0,0,0,1;1,1,1;0=K3:x")
        self.assertTrue(b.recv_until("P|").startswith("P|%d|" % a.id))
        self.assertEqual([m for m in c.drain(0.5) if m.startswith("P|")], [], "nor their poses")

    def test_moving_to_a_room_and_back(self):
        a = self.client("A2")
        c = self.client("C2")
        self.assertEqual(c.recv_until("J|"), "J|%d|A2" % a.id)
        a.drain(); c.drain()
        a.send("R|secret-room-xyz")
        self.assertEqual(a.recv_until("M|"), "M|secret-room-xyz|1", "alone in its room")
        self.assertEqual(c.recv_until("X|"), "X|%d" % a.id, "left the public room's level")
        self.assertEqual(c.recv_until("G|"), "G|%d" % a.id, "and its roster")
        a.send("R|")
        self.assertTrue(a.recv_until("M|").startswith("M||"), "back in the public room")
        self.assertEqual(c.recv_until("J|"), "J|%d|A2" % a.id)

    def test_far_players_get_keyframes_only_and_no_sounds(self):
        room = "far-test-room"
        a = self.client("FA", room=room)
        b = self.client("FB", room=room)
        b.recv_until("J|")
        b.send("P|1;1;0,0,0;0,0,0,1;1,1,1;0=K3:x")  # B at the origin
        a.send("P|1;1;9000,0,0;0,0,0,1;1,1,1;0=K3:x")  # A 90 m away: a keyframe still arrives
        self.assertTrue(b.recv_until("P|").startswith("P|%d|1;1;9000" % a.id))
        b.drain()
        a.send("P|1;2;9001,0,0;0,0,0,1;1,1,1;0=D3:y")  # a delta, far: not forwarded
        a.send("S|/Game/Sound/FootSteps/X.X,-,1,1,-,1")  # a sound, far: not forwarded
        a.send("P|1;3;100,0,0;0,0,0,1;1,1,1;0=D3:z")  # A comes within 50 m: deltas again
        got = [m for m in b.drain(1.0) if m.startswith(("P|", "S|"))]
        self.assertEqual(got, ["P|%d|1;3;100,0,0;0,0,0,1;1,1,1;0=D3:z" % a.id], got)

    def test_far_players_still_get_poses_without_bones(self):
        # review wf_ebd957df-5d3: a player whose game cannot share bones sends only where they stand; far away, they
        # must still appear and move
        room = "far-bones-room"
        a = self.client("GA", room=room)
        b = self.client("GB", room=room)
        b.recv_until("J|")
        b.send("P|1;1;0,0,0;0,0,0,1;1,1,1;0=K3:x")
        a.send("P|1;1;9000,0,0;0,0,0,1;1,1,1")  # 90 m away, no tracks
        a.send("P|1;2;9100,0,0;0,0,0,1;1,1,1;s")  # seated
        a.send("P|1;3;9200,0,0;0,0,0,1;1,1,1;c")  # in a cutscene
        got = [m.split("|", 2)[2] for m in b.drain(1.0) if m.startswith("P|")]
        self.assertEqual(got, ["1;1;9000,0,0;0,0,0,1;1,1,1", "1;2;9100,0,0;0,0,0,1;1,1,1;s",
                               "1;3;9200,0,0;0,0,0,1;1,1,1;c"], got)

    def test_console_stop_restarts_and_end_ends(self):
        # review wf_ebd957df-5d3: Pterodactyl types its stop command for a restart too: 'stop' must not end the session
        import io
        from relay.sbcoop_relay import _Shutdown, _watch_stdin

        class Loop:
            def call_soon_threadsafe(self, fn):
                fn()

        for text, grace_is_zero in (("hello\nstop\n", True), ("end\n", False), ("QUIT\n", True)):
            shutdown = _Shutdown(False)
            _watch_stdin(Loop(), shutdown, io.StringIO(text))
            self.assertTrue(shutdown.event.is_set(), text)
            self.assertEqual(shutdown.grace == 0.0, grace_is_zero, text)
        shutdown = _Shutdown(True)  # --end: a stop ends the session too
        _watch_stdin(Loop(), shutdown, io.StringIO("stop\n"))
        self.assertNotEqual(shutdown.grace, 0.0)
        shutdown = _Shutdown(False)
        _watch_stdin(Loop(), shutdown, io.StringIO(""))  # no console: nothing happens
        self.assertFalse(shutdown.event.is_set())

    def test_pose_location_reads_only_a_pose(self):
        from relay.sbcoop_relay import pose_location
        self.assertEqual(pose_location("1;5;1.5,-2,3;0,0,0,1;1,1,1"), (1.5, -2.0, 3.0))
        for bad in ("", "2;5;1,2,3", "1;5;1,2", "1;5;a,b,c", "1;5;1e9,0,0"):
            self.assertIsNone(pose_location(bad), bad)

    def test_the_port_comes_from_the_panel(self):
        import os
        old = os.environ.get("SERVER_PORT")
        try:
            os.environ["SERVER_PORT"] = "27015"
            self.assertEqual(parse_args([]).port, 27015, "Pterodactyl's SERVER_PORT")
            self.assertEqual(parse_args(["--port", "30000"]).port, 30000, "--port wins")
            os.environ["SERVER_PORT"] = "junk"
            self.assertEqual(parse_args([]).port, 25560)
        finally:
            if old is None:
                os.environ.pop("SERVER_PORT", None)
            else:
                os.environ["SERVER_PORT"] = old


class RelayConfigFileTest(unittest.TestCase):
    """1.2.28: the relay's settings file, sbcoop_relay.ini beside the script (the operator's ask: a config file to set
    the options up on the server)."""

    def setUp(self) -> None:
        import os
        import tempfile
        self._dir = tempfile.TemporaryDirectory()
        self.path = Path(self._dir.name) / "sbcoop_relay.ini"
        self._port = os.environ.pop("SERVER_PORT", None)

    def tearDown(self) -> None:
        import os
        if self._port is not None:
            os.environ["SERVER_PORT"] = self._port
        else:
            os.environ.pop("SERVER_PORT", None)
        self._dir.cleanup()

    def write(self, text: str) -> None:
        self.path.write_text(text, encoding="utf-8")

    def refused(self, argv) -> str:
        import contextlib
        import io
        err = io.StringIO()
        with contextlib.redirect_stderr(err), self.assertRaises(SystemExit):
            parse_args(argv)
        return err.getvalue()

    def test_the_settings_in_the_file_are_used(self):
        self.write("[relay]\nport = 25570\nhost = 127.0.0.1\nmax_players = 12\nmotd = Nova's hub; welcome\n"
                   "near_metres = 80\nverbose = yes\nstop_means = end\n")
        args = parse_args(["--config", str(self.path)])
        self.assertEqual((args.port, args.host, args.max_clients, args.motd, args.near, args.verbose, args.end),
                         (25570, "127.0.0.1", 12, "Nova's hub; welcome", 80.0, True, True))

    def test_the_command_line_wins_over_the_file(self):
        self.write("[relay]\nport = 25570\nmax_players = 12\nmotd = from the file\nverbose = no\n")
        args = parse_args(["--config", str(self.path), "--port", "25580", "--max-clients", "5", "--motd", "cli",
                           "--verbose"])
        self.assertEqual((args.port, args.max_clients, args.motd, args.verbose), (25580, 5, "cli", True))

    def test_an_empty_port_takes_the_panels_then_the_default(self):
        import os
        self.write("[relay]\nport =\n")
        self.assertEqual(parse_args(["--config", str(self.path)]).port, 25560)
        os.environ["SERVER_PORT"] = "27015"
        self.assertEqual(parse_args(["--config", str(self.path)]).port, 27015)
        self.write("[relay]\nport = 25570\n")
        self.assertEqual(parse_args(["--config", str(self.path)]).port, 25570, "the file's port wins over the panel's")

    def test_a_bad_setting_is_refused_with_its_file_and_name(self):
        for text, words in (("[relay]\nmax_players = lots\n", "max_players"),
                            ("[relay]\nmax_players = 0\n", "max_players"),
                            ("[relay]\nport = 70000\n", "port"),
                            ("[relay]\nnear_metres = -3\n", "near_metres"),
                            ("[relay]\nverbose = maybe\n", "verbose"),
                            ("[relay]\nstop_means = later\n", "stop_means"),
                            ("[relay]\nmaxplayers = 4\n", "maxplayers"),
                            ("port = 25570\n", "[relay]")):
            self.write(text)
            message = self.refused(["--config", str(self.path)])
            self.assertIn("sbcoop_relay.ini", message, text)
            self.assertIn(words, message, text)

    def test_a_named_file_that_is_missing_is_refused(self):
        self.assertIn("not found", self.refused(["--config", str(self.path)]))

    def test_the_default_file_is_written_when_missing_and_gives_the_defaults(self):
        from relay.sbcoop_relay import DEFAULT_CONFIG, ensure_config
        self.assertTrue(ensure_config(self.path), "written")
        self.assertEqual(self.path.read_text(encoding="utf-8"), DEFAULT_CONFIG)
        self.write("[relay]\nmax_players = 9\n")
        self.assertFalse(ensure_config(self.path), "an existing file is never overwritten")
        self.assertIn("max_players = 9", self.path.read_text(encoding="utf-8"))
        self.write(DEFAULT_CONFIG)
        args = parse_args(["--config", str(self.path)])
        self.assertEqual((args.port, args.host, args.max_clients, args.motd, args.near, args.verbose, args.end),
                         (25560, "0.0.0.0", 32, "SBCoop relay", 50.0, False, False))
        self.assertEqual((ROOT / "relay" / "sbcoop_relay.ini").read_text(encoding="utf-8"), DEFAULT_CONFIG,
                         "the copy shipped beside the script is the default file")

    def test_the_relay_writes_its_file_beside_itself_and_says_so(self):
        import shutil
        import tempfile
        with tempfile.TemporaryDirectory() as box:
            script = Path(box) / "sbcoop_relay.py"
            shutil.copy(ROOT / "relay" / "sbcoop_relay.py", script)
            proc = subprocess.run([sys.executable, str(script), "--port", "0", "--help"], capture_output=True,
                                  text=True, timeout=30)
            self.assertEqual(proc.returncode, 0, proc.stderr)
            self.assertIn("--config", proc.stdout)
            proc = subprocess.Popen([sys.executable, "-u", str(script), "--port", "25599", "--verbose"],
                                    stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                                    text=True)
            try:
                lines = []
                deadline = time.monotonic() + 20
                while time.monotonic() < deadline:
                    line = proc.stdout.readline()
                    if not line:
                        break
                    lines.append(line)
                    if "listening on UDP port" in line:
                        break
                proc.stdin.write("end\n")
                proc.stdin.flush()
                proc.wait(15)
            finally:
                if proc.poll() is None:
                    proc.kill()
            text = "".join(lines)
            self.assertIn("listening on UDP port 25599", text)
            self.assertIn("settings: sbcoop_relay.ini (written with the defaults", text)
            self.assertTrue((Path(box) / "sbcoop_relay.ini").exists())
            self.assertNotIn(box, text, "the server's folder is not logged")


class PythonRelayEnemyTest(unittest.TestCase):
    """1.3.0, enemy streaming on the dedicated relay: B (a receiver's interest and ranges), D (to a sender: someone near
    wants its enemies), N/O/Z (an enemy's pose, look and end) forwarded to the wanting peers of the sender's level and
    room, N only within each receiver's friend range. Every test uses a room of its own (the relay is shared)."""

    @classmethod
    def setUpClass(cls) -> None:
        cls.runner = _RelayThread()
        cls.port = cls.runner.start()

    @classmethod
    def tearDownClass(cls) -> None:
        cls.runner.stop()

    def setUp(self) -> None:
        self._clients = []

    def tearDown(self) -> None:
        for c in self._clients:
            c.close()

    def client(self, name, room, level="F03"):
        c = WireClient(self.port)
        self._clients.append(c)
        c.hello(name)
        c.send("R|" + room)
        c.recv_until("M|")
        if level:
            c.send("L|" + level)
        return c

    @staticmethod
    def at(x):
        """A keyframe pose standing at (x cm, 0, 0)."""
        return "P|1;1;%s,0,0;0,0,0,1;1,1,1;0=K3:x" % x

    @staticmethod
    def kinds(messages, *prefixes):
        return [m for m in messages if m.startswith(prefixes)]

    def settle(self, *clients):
        for c in clients:
            c.drain(0.2)

    def test_b_on_tells_the_sender_d_with_the_largest_enemy_range(self):
        s = self.client("S", "enemy-d-1")
        r = self.client("R", "enemy-d-1")
        q = self.client("Q", "enemy-d-1")
        self.settle(s, r, q)
        r.send("B|1|20|30")
        self.assertEqual(s.recv_until("D|"), "D|1|30")
        q.send("B|1|20|50")
        self.assertEqual(s.recv_until("D|"), "D|1|50", "the largest enemyM among the receivers")
        self.assertEqual(r.recv_until("D|", timeout=0.5), "D|1|50", "R is a sender too: Q wants its enemies")
        q.send("B|0|20|50")      # within Q's second: applied once that second is over (1.3.0 review)
        self.assertEqual(s.recv_until("D|"), "D|1|30")
        r.send("B|0|20|30")
        self.assertEqual(s.recv_until("D|"), "D|0|0")

    def test_d_is_sent_on_change_only(self):
        s = self.client("S", "enemy-d-2")
        r = self.client("R", "enemy-d-2")
        self.settle(s, r)
        r.send("B|1|20|30")
        r.send("B|1|20|30")      # the same again: no new D
        r.send("B|1|25|30")      # another friendM, still in range (no location yet): D is the same
        got = self.kinds(s.drain(0.6), "D|")
        self.assertEqual(got, ["D|1|30"])
        self.assertEqual(self.kinds(r.drain(0.2), "D|"), [], "nobody wants R's enemies: it never hears D")

    def test_d_follows_level_room_and_leave(self):
        s = self.client("S", "enemy-d-3", level="OTHER")
        r = self.client("R", "enemy-d-3")
        self.settle(s, r)
        r.send("B|1|20|30")
        self.assertEqual(self.kinds(s.drain(0.4), "D|"), [], "another level: nobody near")
        s.send("L|F03")
        self.assertEqual(s.recv_until("D|"), "D|1|30", "on R's level now")
        s.send("L|OTHER")
        self.assertEqual(s.recv_until("D|"), "D|0|0", "left the level")
        s.send("L|F03")
        self.assertEqual(s.recv_until("D|"), "D|1|30")
        s.send("R|enemy-d-3-elsewhere")
        self.assertEqual(s.recv_until("D|"), "D|0|0", "another room")
        s.send("R|enemy-d-3")
        s.send("L|F03")
        self.assertEqual(s.recv_until("D|"), "D|1|30")
        r.close()
        self.assertEqual(s.recv_until("D|", timeout=3), "D|0|0", "the receiver left")

    def test_d_follows_locations_at_most_once_a_second(self):
        s = self.client("S", "enemy-d-4")
        r = self.client("R", "enemy-d-4")
        self.settle(s, r)
        s.send(self.at(0))
        r.send("B|1|20|30")
        self.assertEqual(s.recv_until("D|"), "D|1|30", "R has no location yet: counted as in range")
        r.send(self.at(500))     # R's first location, 5 m away: still in range
        start = time.monotonic()
        r.send(self.at(3000))    # 30 m away, past R's 20 m friend range: within the same second
        self.assertEqual(s.recv_until("D|", timeout=3), "D|0|0")
        self.assertGreater(time.monotonic() - start, 0.6, "a location recompute waits out its second")
        # R walking in and out of range many times a second makes at most one recompute a second
        flips = 0
        end = time.monotonic() + 2.0
        while time.monotonic() < end:
            r.send(self.at(500 if flips % 2 == 0 else 3000))
            flips += 1
            s.service(0.05)
        r.send(self.at(500))
        got = self.kinds(s.drain(1.5), "D|")
        self.assertGreater(flips, 20)
        self.assertLessEqual(len(got), 4, got)
        self.assertEqual(got[-1], "D|1|30", "ends with where R stands at last")

    def test_n_o_z_go_to_wanting_peers_of_the_level_and_room(self):
        s = self.client("S", "enemy-f-1")
        r = self.client("R", "enemy-f-1")
        w = self.client("W", "enemy-f-1")               # same level, B off
        x = self.client("X", "enemy-f-1", level="OTHER")  # B on, another level
        y = self.client("Y", "enemy-f-1-b")             # B on, another room
        x.send("B|1|200|200")
        y.send("B|1|200|200")
        r.send("B|1|20|30")
        self.settle(s, r, w, x, y)
        s.send("O|1|CH_M_NA_34_Blueprint_C|CH_M_NA_34_Blueprint_C_2147471384|1;look|with|bars")
        self.assertEqual(r.recv_until("O|"),
                         "O|%d|1|CH_M_NA_34_Blueprint_C|CH_M_NA_34_Blueprint_C_2147471384|1;look|with|bars" % s.id)
        s.send_unreliable("N|1|1;7;10,0,0;0,0,0,1;1,1,1;0=K3:x")
        self.assertEqual(r.recv_until("N|"), "N|%d|1|1;7;10,0,0;0,0,0,1;1,1,1;0=K3:x" % s.id)
        s.send("Z|1")
        self.assertEqual(r.recv_until("Z|"), "Z|%d|1" % s.id)
        for other in (w, x, y):
            self.assertEqual(self.kinds(other.drain(0.3), "N|", "O|", "Z|"), [], other.id)

    def test_n_goes_only_within_the_receivers_friend_range(self):
        s = self.client("S", "enemy-f-2")
        near = self.client("NEAR", "enemy-f-2")     # friendM 20, 10 m away
        far = self.client("FAR", "enemy-f-2")       # friendM 20, 30 m away
        wide = self.client("WIDE", "enemy-f-2")     # friendM 50, 30 m away
        lost = self.client("LOST", "enemy-f-2")     # friendM 20, no location yet
        s.send(self.at(0))
        near.send(self.at(1000))
        far.send(self.at(3000))
        wide.send(self.at(-3000))
        near.send("B|1|20|30")
        far.send("B|1|20|30")
        wide.send("B|1|50|30")
        lost.send("B|1|20|30")
        self.settle(s, near, far, wide, lost)
        s.send("O|2|CH_Drone_BP_C|CH_Drone_BP_C_1|blob")
        s.send("N|2|1;1;0,0,0;0,0,0,1;1,1,1;0=K3:x")
        s.send("Z|2")
        for c, gets_n in ((near, True), (far, False), (wide, True), (lost, True)):
            # N goes unreliable, O and Z reliable: N may arrive before O
            got = sorted(m.split("|")[0] for m in self.kinds(c.drain(0.5), "N|", "O|", "Z|"))
            self.assertEqual(got, ["N", "O", "Z"] if gets_n else ["O", "Z"], c.id)

    def test_bad_enemy_frames_are_dropped_and_counted(self):
        s = self.client("S", "enemy-bad")
        r = self.client("R", "enemy-bad")
        r.send("B|1|200|200")
        self.settle(s, r)
        relay = self.runner.relay
        before = relay.enemy_dropped
        bad = ["N|0|blob", "N|256|blob", "N|x|blob", "N|1", "N|1|" + "y" * (24 * 1024),
               "O|1|Bad-Class|name|blob", "O|1|C|" + "n" * 97 + "|blob", "O|1|C|n", "O|1||n|blob",
               "O|1|C|n|" + "y" * (32 * 1024), "Z|0", "Z|", "Z|1|2", "Z|-1",
               "B|2|20|20", "B|1|0|20", "B|1|20|201", "B|1|abc|20", "B|1|20", "B|1|nan|20",
               # 1.3.0 review: whole ASCII metres only, like the native relay (D is written with %d)
               "B|1|20|20.5", "B|1| 20|20", "B|1|20|20 ", "B|1|1e2|20", "B|1|020|20", "B|1|2_0|20",
               "B|1|" + chr(0x662) + chr(0x660) + "|20", "B|1|+20|20", "B|1|20|1000"]
        for text in bad:
            s.send(text)
        s.send("Z|9")  # a good one after them: everything before it was read
        self.assertEqual(r.recv_until("Z|"), "Z|%d|9" % s.id, "the bad ones were dropped, the link stays open")
        self.assertEqual(relay.enemy_dropped - before, len(bad))
        self.assertEqual(self.kinds(s.drain(0.3), "D|", "E|"), [], "a bad B changed nothing and closed nothing")
        s.send("K")
        self.assertEqual(s.recv_until("K"), "K")

    def test_b_ranges_are_whole_ascii_metres(self):
        """1.3.0 review: B's ranges parse like the native relay's (1-3 ASCII digits, 1..200) and come back as ints, so D
        is always "D|<0|1>|<whole metres>" (Protocol.parse refuses anything else)."""
        self.assertEqual(enemy_interest("1|20|30"), (True, 20, 30))
        self.assertEqual(enemy_interest("0|1|200"), (False, 1, 200))
        for value in enemy_interest("1|20|30")[1:]:
            self.assertIs(type(value), int)
        for bad in ("1|20|20.5", "1|20.0|20", "1|1e2|20", "1|020|20", "1| 20|20", "1|2_0|20", "1|" + chr(0x662) + chr(0x660) + "|20",
                    "1|0|20", "1|20|201", "1|-5|20"):
            self.assertIsNone(enemy_interest(bad), bad)

    def test_an_unchanged_b_is_ignored(self):
        """1.3.0 review: a B equal to the peer's interest costs no D recompute."""
        s = self.client("S", "enemy-b-same")
        r = self.client("R", "enemy-b-same")
        self.settle(s, r)
        relay = self.runner.relay
        calls = []
        original = relay._update_demand
        relay._update_demand = lambda senders: (calls.append(1), original(senders))
        try:
            for _ in range(10):
                r.send("B|1|20|30")
            self.assertEqual(s.recv_until("D|"), "D|1|30")
            self.settle(s, r)
            r.send("K")
            r.recv_until("K")
        finally:
            del relay._update_demand
        self.assertEqual(len(calls), 1, "only the first B changed anything")

    def test_changed_b_applies_at_most_once_a_second_keeping_the_latest(self):
        """1.3.0 review: a peer flipping B many times a second (each flip would make every sender re-upload its enemies'
        looks) changes D at most once a second; the latest B wins once that second is over."""
        s = self.client("S", "enemy-b-flip")
        r = self.client("R", "enemy-b-flip")
        self.settle(s, r)
        r.send("B|1|200|200")
        self.assertEqual(s.recv_until("D|"), "D|1|200")
        flips = 0
        end = time.monotonic() + 2.0
        while time.monotonic() < end:
            r.send("B|1|200|199" if flips % 2 == 0 else "B|1|200|200")
            flips += 1
            s.service(0.05)
        r.send("B|1|200|150")
        got = self.kinds(s.drain(1.5), "D|")
        self.assertGreater(flips, 20)
        self.assertLessEqual(len(got), 4, got)
        self.assertEqual(got[-1], "D|1|150", "the latest B is applied once its second is over")
        start = time.monotonic()
        r.send("B|0|200|150")
        self.assertEqual(s.recv_until("D|", timeout=3), "D|0|0")
        self.assertLess(time.monotonic() - start, 0.6, "a B after a quiet second applies at once")

    def test_largest_frames_within_the_caps_pass(self):
        s = self.client("S", "enemy-caps")
        r = self.client("R", "enemy-caps")
        r.send("B|1|200|200")
        self.settle(s, r)
        n = "N|255|" + "y" * (24 * 1024 - len("255|"))
        o_head = "O|255|%s|%s|" % ("C" * 96, "n" * 96)
        o = o_head + "y" * (32 * 1024 - (len(o_head) - 2))
        s.send(n)
        s.send(o)
        self.assertEqual(r.recv_until("N|", timeout=3), "N|%d|%s" % (s.id, n[2:]))
        self.assertEqual(r.recv_until("O|", timeout=3), "O|%d|%s" % (s.id, o[2:]))

    def test_the_relay_says_its_version_at_start(self):
        from relay import sbcoop_relay
        self.assertEqual(sbcoop_relay.RELAY_VERSION, "1.3.0")
        runner = _RelayThread()
        try:
            with self.assertLogs("sbcoop.relay", "INFO") as logs:
                runner.start()
            self.assertTrue(any("SBCoop relay 1.3.0" in line for line in logs.output), logs.output)
        finally:
            runner.stop()


if __name__ == "__main__":
    unittest.main()
