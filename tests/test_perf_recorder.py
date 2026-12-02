"""1.3.0: the native performance recorder behind the SBPerf_* Lua globals (native/src/perf_recorder.cpp, spec section 5).

- the eight SBPerf_* globals are in the table luaopen_SBCoopNet registers;
- the DLL's own recorder (sbcoop_c_perf_*, the bindings' cores) on the real clock: the header (versions, QPF, Windows,
  RAM, the loaded module names without folders, the render/RHI threads found by name), one summary line a second;
  a bad path or a second start is refused with the reason; stop says so in the file and later calls do nothing;
- a recorder of its own behind a test handle, on a clock the test moves (QPF 1 MHz, so a tick is a microsecond): the
  per-second line (frames, median/p95/p99/max, the mod's ms in total and by section), a HITCH line for a frame over
  max(50 ms, 2.5 x the rolling median) with that frame's sections and notes, the size cap, and the game-thread calls
  running while another thread holds the process heap's lock (they never allocate).
"""
from __future__ import annotations

import ctypes
import re
import tempfile
import threading
import time
import unittest
from pathlib import Path
from typing import Callable

from tests import native_dll

DLL = native_dll.load()
needs_dll = unittest.skipIf(DLL is None, "native/build/SBCoopNet.dll not built")

GLOBALS = ["SBPerf_Start", "SBPerf_Stop", "SBPerf_Active", "SBPerf_Frame", "SBPerf_Begin", "SBPerf_End", "SBPerf_Note",
           "SBPerf_LuaKB"]
TICK, SEND, COPIES, ENEMIES, BUILD, OTHER = 1, 2, 3, 4, 5, 6
STOPPED = "==== stopped"


def wait_for(predicate: Callable[[], object], timeout: float, step: float = 0.02):
    deadline = time.monotonic() + timeout
    while True:
        value = predicate()
        if value or time.monotonic() >= deadline:
            return value
        time.sleep(step)


def read(path: Path) -> str:
    try:
        return path.read_text(encoding="utf-8", errors="replace")
    except OSError:
        return ""


def needs_surface(test: unittest.TestCase) -> None:
    if not hasattr(DLL, "sbcoop_c_perf_start"):
        test.fail("no performance recorder (sbcoop_c_perf_*): a DLL before 1.3.0")


class FakeClockRecorder:
    """A PerfRecorder of its own (sbcoop_c_perf_new) on a clock the test sets, in microseconds, and game-thread cycles
    the test sets; its writer looks every wake_ms of real time."""

    def __init__(self, path: Path, cap_bytes: int = 4 * 1024 * 1024, wake_ms: int = 10, header: str = "SBCoop test"):
        why = ctypes.create_string_buffer(256)
        self.handle = DLL.sbcoop_c_perf_new(str(path).encode("mbcs"), header.encode(), cap_bytes, wake_ms, why, 256)
        if not self.handle:
            raise RuntimeError("the recorder did not start: " + why.value.decode())
        self.path = path
        self.now = 0

    def at(self, us: int) -> "FakeClockRecorder":
        self.now = us
        DLL.sbcoop_c_perf_clock(self.handle, us)
        return self

    def frame(self) -> None:
        DLL.sbcoop_c_perf_t_frame(self.handle)

    def begin(self, section: int) -> None:
        DLL.sbcoop_c_perf_t_begin(self.handle, section)

    def end(self, section: int) -> None:
        DLL.sbcoop_c_perf_t_end(self.handle, section)

    def note(self, text: str) -> None:
        DLL.sbcoop_c_perf_t_note(self.handle, text.encode())

    def active(self) -> bool:
        return DLL.sbcoop_c_perf_t_active(self.handle) == 1

    def stop(self) -> None:
        DLL.sbcoop_c_perf_t_stop(self.handle)

    def stop_after(self, seconds: float) -> None:
        DLL.sbcoop_c_perf_t_stop_after(self.handle, ctypes.c_double(seconds))

    def close(self) -> None:
        if self.handle:
            DLL.sbcoop_c_perf_free(self.handle)
            self.handle = 0

    def frames(self, count: int, ms: float, section: int = 0, section_ms: float = 0.0) -> None:
        """`count` frames of `ms` each, ending at now + count * ms; each with `section` busy for section_ms."""
        for _ in range(count):
            start = self.now
            if section:
                self.at(start + 500)
                self.begin(section)
                self.at(start + 500 + int(section_ms * 1000))
                self.end(section)
            self.at(start + int(ms * 1000))
            self.frame()

    def lines(self, prefix: str) -> list:
        return [line for line in read(self.path).splitlines() if line.startswith(prefix)]

    def wait_lines(self, prefix: str, count: int, timeout: float = 3.0) -> list:
        return wait_for(lambda: (lambda found: found if len(found) >= count else [])(self.lines(prefix)), timeout) or \
            self.lines(prefix)


@needs_dll
class PerfGlobalsTest(unittest.TestCase):
    def test_the_sbperf_globals_are_registered(self):
        registered = DLL.sbcoop_c_lua_globals().decode("ascii").split(",")
        self.assertEqual([name for name in GLOBALS if name not in registered], [])

    def test_the_dll_says_its_version(self):
        self.assertEqual(DLL.sbcoop_c_version(), b"SBCoopNet 1.3.0")


@needs_dll
class SharedPerfRecorderTest(unittest.TestCase):
    """The DLL's own recorder (what SBPerf_* drive), on the real clock."""

    def setUp(self) -> None:
        needs_surface(self)
        self.folder = tempfile.TemporaryDirectory()
        self.path = Path(self.folder.name) / "perflog.txt"

    def tearDown(self) -> None:
        if hasattr(DLL, "sbcoop_c_perf_stop"):
            DLL.sbcoop_c_perf_stop()
            wait_for(lambda: STOPPED in read(self.path) or not self.path.exists(), 3)
            time.sleep(0.05)
        self.folder.cleanup()

    def start(self, path: Path, header: str = "SBCoop 1.3.0"):
        why = ctypes.create_string_buffer(256)
        ok = DLL.sbcoop_c_perf_start(str(path).encode("mbcs"), header.encode(), why, 256)
        return ok == 1, why.value.decode()

    def test_a_recording_has_its_header_and_a_line_a_second(self):
        stop_busy = threading.Event()
        named = threading.Event()

        def render_thread():
            kernel32 = ctypes.WinDLL("kernel32")
            kernel32.GetCurrentThread.restype = ctypes.c_void_p
            kernel32.SetThreadDescription.argtypes = [ctypes.c_void_p, ctypes.c_wchar_p]
            kernel32.SetThreadDescription.restype = ctypes.c_long
            self.assertGreaterEqual(kernel32.SetThreadDescription(kernel32.GetCurrentThread(), "RenderThread 1"), 0)
            named.set()
            while not stop_busy.is_set():
                time.sleep(0.001)

        worker = threading.Thread(target=render_thread)
        worker.start()
        try:
            self.assertTrue(named.wait(2))
            self.assertEqual(self.start(self.path), (True, ""))
            self.assertEqual(DLL.sbcoop_c_perf_active(), 1)
            end = time.monotonic() + 2.3
            while time.monotonic() < end:
                DLL.sbcoop_c_perf_frame()
                DLL.sbcoop_c_perf_begin(TICK)
                DLL.sbcoop_c_perf_end(TICK)
                time.sleep(0.01)
            DLL.sbcoop_c_perf_lua_kb(ctypes.c_double(4321.0))
            DLL.sbcoop_c_perf_stop()
            self.assertEqual(DLL.sbcoop_c_perf_active(), 0, "stop takes effect at once")
            text = wait_for(lambda: (lambda t: t if STOPPED in t else "")(read(self.path)), 3)
        finally:
            stop_busy.set()
            worker.join()
        self.assertTrue(text, "the writer ends the file with the stop line")
        lines = text.splitlines()
        self.assertEqual(lines[0], "==== SBCoop performance log ====")
        self.assertIn("SBCoop 1.3.0 | SBCoopNet 1.3.0", text)
        self.assertRegex(text, r"QPF \d+ Hz")
        self.assertRegex(text, r"Windows \d+\.\d+\.\d+")
        self.assertRegex(text, r"RAM \d+ MB")
        self.assertIn('render thread "RenderThread 1"', text)
        self.assertIn("rhi thread: not found", text)
        modules = " ".join(line for line in lines if line.startswith("modules"))
        self.assertIn("python", modules.lower())
        self.assertNotIn("\\", modules, "module names only, never folders")
        self.assertNotIn(":/", modules)
        summaries = [line for line in lines if line.startswith("t ")]
        self.assertGreaterEqual(len(summaries), 1, text)
        first = summaries[0]
        frames = int(re.search(r"frames (\d+)", first).group(1))
        self.assertGreater(frames, 30)
        self.assertRegex(first, r"ms med \d+\.\d p95 \d+\.\d p99 \d+\.\d max \d+\.\d")
        self.assertRegex(first, r"busy game \d+% render \d+% rhi -")
        self.assertRegex(first, r"pf/s \d+ ws \d+ MB priv \d+ MB")
        self.assertRegex(first, r"load \d+% avail \d+ MB paged \d+ MB")
        self.assertRegex(first, r"io \d+ KB/s")
        self.assertRegex(text, r"lua 4321 KB", "the last LuaKB is in the next line")

    def test_a_bad_path_or_a_second_start_is_refused(self):
        ok, why = self.start(Path(self.folder.name) / "missing" / "perflog.txt")
        self.assertFalse(ok)
        self.assertTrue(why)
        self.assertEqual(DLL.sbcoop_c_perf_active(), 0)
        self.assertEqual(self.start(self.path), (True, ""))
        self.assertEqual(self.start(self.path), (False, "already recording"))
        DLL.sbcoop_c_perf_stop()
        self.assertTrue(wait_for(lambda: STOPPED in read(self.path), 3))
        self.assertEqual(self.start(self.path), (True, ""), "a stopped recorder starts again")
        DLL.sbcoop_c_perf_stop()

    def test_a_deadline_stops_the_recording_without_any_frame(self):
        """1.3.0 review: SBPerf_Start(path, header, seconds): the writer thread ends the recording by itself when its
        seconds are over, even with no frame coming (a long menu or loading screen while offline)."""
        if not hasattr(DLL, "sbcoop_c_perf_start_for"):
            self.fail("no SBPerf_Start deadline (sbcoop_c_perf_start_for): a DLL before the 1.3.0 review")
        why = ctypes.create_string_buffer(256)
        self.assertEqual(DLL.sbcoop_c_perf_start_for(str(self.path).encode("mbcs"), b"SBCoop 1.3.0", ctypes.c_double(1.0),
                                                     why, 256), 1, why.value.decode())
        self.assertEqual(DLL.sbcoop_c_perf_active(), 1)
        self.assertTrue(wait_for(lambda: DLL.sbcoop_c_perf_active() == 0, 3), "the deadline stopped it")
        text = wait_for(lambda: (lambda t: t if STOPPED in t else "")(read(self.path)), 3)
        self.assertRegex(text.splitlines()[-1], r"^==== stopped: its 1 s are over at t \d+\.\d \(0 frames, 0 hitches\) ====$")
        self.assertEqual(self.start(self.path), (True, ""), "and a new recording starts, without a deadline")
        time.sleep(1.5)
        self.assertEqual(DLL.sbcoop_c_perf_active(), 1, "the last recording's deadline is not this one's")

    def test_calls_while_off_do_nothing(self):
        for _ in range(100):
            DLL.sbcoop_c_perf_frame()
            DLL.sbcoop_c_perf_begin(BUILD)
            DLL.sbcoop_c_perf_end(BUILD)
            DLL.sbcoop_c_perf_note(b"nothing")
        self.assertEqual(DLL.sbcoop_c_perf_active(), 0)
        self.assertFalse(self.path.exists())


@needs_dll
class FakeClockPerfRecorderTest(unittest.TestCase):
    def setUp(self) -> None:
        needs_surface(self)
        self.folder = tempfile.TemporaryDirectory()
        self.path = Path(self.folder.name) / "perflog.txt"
        self.recorders = []

    def tearDown(self) -> None:
        for r in self.recorders:
            r.close()
        self.folder.cleanup()

    def recorder(self, **kwargs) -> FakeClockRecorder:
        r = FakeClockRecorder(self.path, **kwargs)
        self.recorders.append(r)
        return r

    def test_one_summary_line_a_second(self):
        r = self.recorder()
        r.at(0).frame()  # the first frame only starts the clock
        r.frames(99, 10, TICK, 2)  # 99 frames of 10 ms, each with 2 ms of tick: all in the first second
        r.frames(1, 10)  # at 1.000 s: the first second is over
        line = r.wait_lines("t ", 1)[0]
        self.assertTrue(line.startswith("t 1.0 frames 99 "), line)
        self.assertIn("ms med 10.0 p95 10.0 p99 10.0 max 10.0", line)
        self.assertIn("mod 198.00 ms tick 198.00 send 0.00 copies 0.00 enemies 0.00 build 0.00 other 0.00", line)
        self.assertEqual(r.lines("HITCH"), [])

    def test_a_hitch_line_names_the_frame_its_sections_and_notes(self):
        r = self.recorder()
        r.at(0).frame()
        r.frames(100, 10)  # the first second: median 10 ms
        r.frames(5, 10)
        r.frames(1, 40)  # under 50 ms: never a hitch
        start = r.now
        r.at(start + 1000).begin(COPIES)
        r.at(start + 2000).begin(BUILD)
        r.note("copy built 120 ms")
        r.at(start + 102000).end(BUILD)
        r.at(start + 103000).end(COPIES)
        r.note("look read")
        r.at(start + 120000).frame()  # a 120 ms frame
        r.frames(5, 10)
        r.frames(80, 10)  # into the third second
        hitches = r.wait_lines("HITCH", 1)
        self.assertEqual(len(hitches), 1, read(self.path))
        hitch = hitches[0]
        self.assertRegex(hitch, r"^HITCH t 1\.210 frame 120\.0 ms \(median 10\.0\)")  # t: when it ended
        self.assertIn("mod 102.00 ms copies 102.00 build 100.00 |", hitch, "the total counts nested sections once")
        self.assertIn("notes: copy built 120 ms; look read", hitch)
        self.assertRegex(hitch, r"pf \d+ that second \| avail \d+ MB")
        self.assertNotIn("look read", "".join(r.lines("t ")))

    def test_the_hitch_threshold_follows_the_rolling_median(self):
        r = self.recorder()
        r.at(0).frame()
        r.frames(34, 30)  # the first second: median 30 ms, so the threshold is 75 ms
        r.frames(1, 30)
        r.frames(1, 70)  # under 2.5 x 30
        r.frames(1, 80)  # over
        r.frames(30, 30)
        hitches = r.wait_lines("HITCH", 1)
        self.assertEqual(len(hitches), 1, read(self.path))
        self.assertIn("frame 80.0 ms (median 30.0)", hitches[0])

    def test_the_size_cap_stops_the_recording(self):
        r = self.recorder(cap_bytes=8 * 1024)
        r.at(0).frame()
        for _ in range(60):  # 60 s of frames: more lines than 8 KiB holds
            r.frames(50, 20, TICK, 1)
            if not r.active():
                break
        self.assertTrue(wait_for(lambda: not r.active(), 3), "the recorder turns itself off at the cap")
        text = wait_for(lambda: (lambda t: t if "cap" in t.splitlines()[-1] else "")(read(self.path)), 3)
        self.assertTrue(text, read(self.path)[-300:])
        self.assertLessEqual(self.path.stat().st_size, 8 * 1024)
        self.assertIn("size cap of 8 KiB reached", text.splitlines()[-1])
        size = self.path.stat().st_size
        r.frames(200, 10)
        time.sleep(0.2)
        self.assertEqual(self.path.stat().st_size, size, "nothing is written past the cap")

    def test_stop_ends_the_file_and_later_calls_do_nothing(self):
        r = self.recorder()
        r.at(0).frame()
        r.frames(150, 10)
        r.stop()
        self.assertFalse(r.active())
        text = wait_for(lambda: (lambda t: t if STOPPED in t else "")(read(self.path)), 3)
        self.assertTrue(text)
        self.assertRegex(text.splitlines()[-1], r"^==== stopped at t \d+\.\d \(\d+ frames, 0 hitches\) ====$")
        size = self.path.stat().st_size
        r.frames(200, 100)
        time.sleep(0.2)
        self.assertEqual(self.path.stat().st_size, size)

    def test_a_section_open_at_a_frame_boundary_is_charged_up_to_each_frame(self):
        """1.3.0 review: a section begun and not ended by the frame's end counts in that frame up to its end, and goes
        on in the next ones: never a whole run of frames charged to the one its end falls in (a fake HITCH cause)."""
        r = self.recorder()
        r.at(0).frame()
        r.frames(100, 10)  # the first second: median 10 ms
        start = r.now
        r.at(start + 500).begin(COPIES)  # never ended in this frame
        r.at(start + 120000).frame()  # a 120 ms hitch: copies were busy for 119.5 ms of it
        r.frames(5, 10)  # copies still open
        start = r.now
        r.at(start + 1000).end(COPIES)
        r.at(start + 120000).frame()  # a 120 ms hitch with only 1 ms of copies in it
        r.frames(90, 10)  # into the third second
        hitches = r.wait_lines("HITCH", 2)
        self.assertEqual(len(hitches), 2, read(self.path))
        self.assertIn("mod 119.50 ms copies 119.50 |", hitches[0], "the open section counts in its frame")
        self.assertIn("mod 1.00 ms copies 1.00 |", hitches[1], "its end charges only that frame's share")
        second = r.wait_lines("t 2.0 ", 1)
        self.assertTrue(second, read(self.path))
        self.assertIn("mod 170.50 ms tick 0.00 send 0.00 copies 170.50 ", second[0], "nothing lost in between")

    def test_a_deadline_stops_the_recording_by_itself(self):
        r = self.recorder()
        r.stop_after(2)
        r.at(0).frame()
        r.frames(150, 10)  # 1.5 s
        time.sleep(0.1)
        self.assertTrue(r.active(), "not yet")
        r.frames(60, 10)  # 2.1 s
        self.assertTrue(wait_for(lambda: not r.active(), 3), "its 2 s are over")
        text = wait_for(lambda: (lambda t: t if STOPPED in t else "")(read(self.path)), 3)
        self.assertRegex(text.splitlines()[-1], r"^==== stopped: its 2 s are over at t 2\.\d \(\d+ frames, 0 hitches\) ====$")
        size = self.path.stat().st_size
        r.frames(100, 10)
        time.sleep(0.2)
        self.assertEqual(self.path.stat().st_size, size, "nothing more is written")

    def test_a_deadline_needs_no_frame(self):
        r = self.recorder()
        r.stop_after(1)
        r.at(1500000)  # 1.5 s on the clock, not one frame (a menu while offline)
        self.assertTrue(wait_for(lambda: not r.active(), 3))
        self.assertTrue(wait_for(lambda: "its 1 s are over" in read(self.path), 3), read(self.path)[-300:])

    def test_a_bad_deadline_is_no_deadline(self):
        for seconds in (0, -5, float("nan"), 0.5, 100000):
            r = self.recorder()
            r.stop_after(seconds)
            r.at(0).frame()
            r.at(200 * 1000000)  # 200 s on the clock
            time.sleep(0.1)
            self.assertTrue(r.active(), "stop_after(%r) set no deadline" % seconds)
            r.close()

    def test_the_game_thread_calls_never_allocate(self):
        r = self.recorder()
        r.at(0).frame()
        # another thread holds the process heap's lock while a thread makes 300 frames of calls
        self.assertEqual(DLL.sbcoop_c_perf_test_hold_heap(r.handle, 300, 3000), 1,
                         "SBPerf_Frame/Begin/End/Note/LuaKB waited for the heap")
