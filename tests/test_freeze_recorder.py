"""The freeze recorder of SBCoopNet.dll (SBNet_FreezeWatch, SBNet_Beat; native/src/freeze_recorder.cpp).

- through the sbcoop_c_* mirrors of the two bindings, with a test thread as the game thread: when it is stuck in a
  WaitForSingleObject for 7 s, freeze.txt appears within about 6 s with the last step, the step ring, a stack scan
  that starts in ntdll/KERNELBASE and runs through the DLL that called the wait, and the other threads; when it comes
  back, one line says after how long. A second SBNet_FreezeWatch changes nothing;
- behind a test handle, on a clock the test moves: nothing before the first beat, one record per stall however long
  it lasts, the return told, then watched again (the next stall appended); records are appended to what is in the
  file, and a file grown past 1 MiB starts over;
- the record is written while another thread holds the process heap's lock (the freeze path never allocates);
- the DLL is linked with a PDB (native/build/SBCoopNet.pdb) so our own frames can be resolved later: the DLL names it
  without this PC's folders, and the release zip never ships it.
"""
from __future__ import annotations

import re
import tempfile
import threading
import time
import unittest
from pathlib import Path
from typing import Callable

from tests import native_dll
from tests.native_dll import FreezeWatch

DLL = native_dll.load()
needs_freeze = unittest.skipIf(DLL is None or not hasattr(DLL, "sbcoop_c_freeze_watch"),
                               "SBCoopNet.dll with the freeze recorder not built")
ROOT = Path(__file__).resolve().parent.parent
SHIPPED = ROOT / "native" / "build" / "SBCoopNet.dll"
RECORD = "==== SBCoop freeze record ===="
END = "==== end of the freeze record ===="
WAITERS = ("ntdll.dll", "kernelbase.dll")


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


def complete(path: Path, records: int = 1) -> str:
    """The file's text once it holds `records` whole records, else ""."""
    text = read(path)
    return text if text.count(END) >= records else ""


def section(text: str, start: str, stop: str) -> str:
    begin = text.index(start)
    return text[begin:text.index(stop, begin + len(start))]


class _Records(unittest.TestCase):
    def parse(self, record: str) -> dict:
        """The parts of one record: stall seconds, last step, ring (newest first), rip, frames, other threads."""
        stall = re.search(r"sent no beat for (\d+\.\d) s", record)
        self.assertIsNotNone(stall, record)
        last = re.search(r"^last step: (.*)$", record, re.M)
        ring = re.findall(r"^ +\d+\.\d{3}  (.*)$", section(record, "\nsteps, newest first", "\ngame thread "), re.M)
        game = section(record, "\ngame thread ", "\nother threads")
        rip = re.search(r"^  rip (\S+)", game, re.M)
        frames = re.findall(r"^    rsp\+0x[0-9a-f]+  (\S+)$", game, re.M)
        others = {int(m.group(1)): m.group(3) for m in
                  re.finditer(r"^  (\d+)( \"[^\"\n]*\")?: (.*)$", section(record, "\nother threads", END), re.M)}
        return {"stall": float(stall.group(1)), "last": last.group(1) if last else None, "ring": ring,
                "rip": rip.group(1) if rip else None, "frames": frames, "others": others}


@needs_freeze
class FreezeWatchTest(_Records):
    """SBNet_FreezeWatch and SBNet_Beat as the mod calls them: the DLL's own recorder, once per process."""

    def test_a_game_thread_stuck_in_a_wait_is_recorded_then_its_return_is_told(self):
        with tempfile.TemporaryDirectory(ignore_cleanup_errors=True) as folder:
            path = Path(folder) / "freeze.txt"
            later = Path(folder) / "later" / "freeze.txt"
            self.assertEqual(DLL.sbcoop_c_freeze_watch(str(path).encode("mbcs"), b"1.2.2-test"), 1)
            self.assertEqual(DLL.sbcoop_c_freeze_watch(str(later).encode("mbcs"), b"other"), 1, "later calls: still on")
            game = {}

            def game_thread() -> None:
                game["id"] = threading.get_native_id()
                for step in (b"tick", b"relay pump", b"LoadAsset CH_P_EVE_09"):
                    DLL.sbcoop_c_beat(step)
                DLL.sbcoop_c_freeze_test_wait(7000)  # stuck in WaitForSingleObject, called from inside the DLL
                DLL.sbcoop_c_beat(b"tick end")

            thread = threading.Thread(target=game_thread, name="fake game thread")
            started = time.monotonic()
            thread.start()
            text = wait_for(lambda: complete(path), 6.5)
            self.assertTrue(text, "a record within 6.5 s: " + read(path))
            self.assertLess(time.monotonic() - started, 6.5)
            self.assertTrue(thread.is_alive(), "recorded while the game thread is still stuck")
            self.assertEqual(text.count(RECORD), 1, "one record")
            self.assertIn("SBCoop 1.2.2-test, SBCoopNet ", text)
            self.assertRegex(text, r"local time \d{4}-\d\d-\d\d \d\d:\d\d:\d\d")
            r = self.parse(text)
            self.assertGreaterEqual(r["stall"], 5.0)
            self.assertLess(r["stall"], 6.5)
            self.assertEqual(r["last"], "LoadAsset CH_P_EVE_09")
            self.assertEqual(r["ring"], ["LoadAsset CH_P_EVE_09", "relay pump", "tick"], "newest first")
            self.assertIn("\ngame thread %d" % game["id"], text)
            top = [r["rip"]] + r["frames"][:2]
            self.assertTrue(any(f and f.lower().startswith(WAITERS) for f in top), "waiting in ntdll/KERNELBASE: %s" % top)
            module = native_dll.DLL_PATH.name.lower()
            self.assertTrue(any(f.lower().startswith(module + "+0x") for f in r["frames"]),
                            "the DLL that called the wait is on the stack: %s" % r["frames"])
            self.assertLessEqual(len(r["frames"]), 96)
            self.assertIn(threading.main_thread().native_id, r["others"], "the other threads are listed")
            self.assertNotIn(game["id"], r["others"], "the game thread is not listed twice")

            thread.join(10)
            back = wait_for(lambda: "came back after" in read(path) and read(path), 2.0)
            self.assertTrue(back, "the return is told: " + read(path))
            after = float(re.search(r"^the game thread came back after (\d+\.\d) s$", back, re.M).group(1))
            self.assertGreaterEqual(after, 6.9)
            self.assertLess(after, 8.5)
            self.assertEqual(back.count(RECORD), 1)
            self.assertFalse(later.parent.exists(), "the second SBNet_FreezeWatch changed nothing")


@needs_freeze
class FreezeRecorderClockTest(_Records):
    """One recorder of its own per test, on a clock the test moves; the calling (main) thread is its game thread."""

    def test_one_record_per_stall_the_return_told_and_watched_again(self):
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / "freeze.txt"
            watch = FreezeWatch(DLL, path, "clock-test")
            try:
                watch.clock(60_000)
                time.sleep(0.15)
                self.assertFalse(path.exists(), "nothing is recorded before the first beat")
                watch.beat("first step")
                watch.beat("x" * 100)
                watch.beat("line\nbreak")
                watch.clock(64_999)
                time.sleep(0.15)
                self.assertFalse(path.exists(), "4.999 s without a beat is no freeze")
                watch.clock(65_000)
                text = wait_for(lambda: complete(path), 3)
                self.assertTrue(text, "recorded at 5 s")
                self.assertEqual(watch.records(), 1)
                r = self.parse(text)
                self.assertEqual(r["stall"], 5.0)
                self.assertEqual(r["last"], "line break", "control characters are shown as spaces")
                self.assertEqual(r["ring"], ["line break", "x" * 63, "first step"], "at most 63 characters a step")
                self.assertTrue(r["rip"], "the game thread's rip")
                self.assertGreater(len(r["frames"]), 0, "and return addresses on its stack")

                watch.clock(90_000)
                time.sleep(0.15)
                self.assertEqual(watch.records(), 1, "one record however long the stall lasts")
                watch.beat("back")
                back = wait_for(lambda: "came back after" in read(path) and read(path), 3)
                self.assertIn("the game thread came back after 30.0 s\n", back, "from the last beat before the stall")
                watch.clock(94_999)
                time.sleep(0.15)
                self.assertEqual(watch.records(), 1)
                watch.clock(95_000)
                text = wait_for(lambda: complete(path, 2), 3)
                self.assertTrue(text, "watched again: the next stall is recorded")
                self.assertEqual(text.count(RECORD), 2, "appended")
                self.assertTrue(text.startswith(RECORD))
                self.assertEqual(self.parse(text.split(RECORD)[2])["last"], "back")
                self.assertEqual(text.count("came back after"), 1)
            finally:
                watch.close()

    def test_records_are_appended_and_a_file_past_1_mib_starts_over(self):
        with tempfile.TemporaryDirectory() as folder:
            kept, big = Path(folder) / "kept.txt", Path(folder) / "big.txt"
            kept.write_text("an earlier record\n", encoding="utf-8")
            big.write_bytes(b"old\n" * (300 * 1024))  # 1.2 MiB
            for path in (kept, big):
                watch = FreezeWatch(DLL, path, "file-test")
                try:
                    watch.beat("a step")
                    watch.clock(6000)
                    self.assertTrue(wait_for(lambda: watch.records() == 1, 3), path.name)
                finally:
                    watch.close()
            self.assertTrue(read(kept).startswith("an earlier record\n" + RECORD), read(kept)[:200])
            self.assertTrue(read(big).startswith(RECORD), "the big file started over")
            self.assertLess(big.stat().st_size, 1024 * 1024)

    def test_a_freeze_is_recorded_while_the_process_heap_is_locked(self):
        """The frozen game thread may hold the heap's lock: the record path allocates nothing after start. Another
        thread locks the process heap (the C runtime's heap), then moves the clock past the stall; the record must be
        written before it unlocks."""
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / "freeze.txt"
            watch = FreezeWatch(DLL, path, "heap-test")
            try:
                watch.beat("before the lock")
                result = []
                holder = threading.Thread(target=lambda: result.append(watch.hold_heap(10_000, 4000)),
                                          name="heap holder")
                holder.start()
                holder.join(15)
                self.assertFalse(holder.is_alive(), "the holder came back")
                self.assertEqual(result, [1], "written while the process heap was locked")
                self.assertEqual(self.parse(complete(path))["last"], "before the lock")
            finally:
                watch.close()


@needs_freeze
class GameThreadTest(unittest.TestCase):
    """SBNet_OnGameThread: only the process's first thread is the game thread (UE4 runs its engine loop on it). The
    mod's tick asks first, because UE4SS 3.0.1 runs an ExecuteInGameThread callback on whichever thread calls
    ProcessEvent next, animation workers included."""

    def test_only_the_process_first_thread_is_the_game_thread(self):
        self.assertTrue(hasattr(DLL, "sbcoop_c_on_game_thread"), "this SBCoopNet.dll has no game thread check")
        self.assertEqual(DLL.sbcoop_c_game_thread_id(), threading.main_thread().native_id,
                         "python.exe's first thread runs the tests, as SB-Win64-Shipping.exe's first thread runs the game")
        self.assertEqual(DLL.sbcoop_c_on_game_thread(), 1)
        seen: list[int] = []
        workers = [threading.Thread(target=lambda: seen.append(DLL.sbcoop_c_on_game_thread())) for _ in range(3)]
        for worker in workers:
            worker.start()
        for worker in workers:
            worker.join()
        self.assertEqual(seen, [0, 0, 0], "every other thread is not")


class ReleaseSymbolsTest(unittest.TestCase):
    """SBCoopNet.dll is linked with a PDB (native/build/SBCoopNet.pdb) so the module+offset lines of our own frames in
    freeze.txt can be resolved later; the PDB stays on this PC."""

    def test_the_release_never_ships_a_pdb(self):
        from tools import package
        names = [name for name, _source in package.entries()]
        self.assertEqual([n for n in names if n.lower().endswith(".pdb")], [])
        self.assertEqual([n for n in names if "/Native/" in n], [package.IN_GAME + "Native/SBCoopNet.dll"])

    @unittest.skipUnless(SHIPPED.exists(), "native/build/SBCoopNet.dll not built")
    def test_the_shipped_dll_names_its_pdb_without_this_pcs_folders(self):
        data = SHIPPED.read_bytes()  # (boolean checks: a failure must not print the DLL)
        self.assertTrue(b"RSDS" in data, "linked with /DEBUG: it has a CodeView record")
        self.assertTrue(b"SBCoopNet.pdb\x00" in data, "it names SBCoopNet.pdb")
        self.assertFalse(b"\\native\\build\\" in data.lower(), "only the PDB's file name (/PDBALTPATH)")
        self.assertFalse(b":\\users\\" in data.lower(), "no local folder in the shipped DLL")


if __name__ == "__main__":
    unittest.main()
