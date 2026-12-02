"""Sound sharing's sending side (native/src/sound_tap.cpp, 1.2.24): the reads the tap does on each audio component the
game plays, and what it keeps (only sounds on your character or its parts), on the test's own memory; and the install's
refusals anywhere but Stellar Blade build 26123051."""
from __future__ import annotations

import ctypes
import struct
import unittest

from tests import native_dll

DLL = native_dll.load()
needs_tap = unittest.skipIf(DLL is None or not hasattr(DLL, "sbcoop_c_sound_record"), "SBCoopNet.dll has no sound tap")

if DLL is not None and hasattr(DLL, "sbcoop_c_sound_record"):
    DLL.sbcoop_c_sound_install.argtypes = [ctypes.c_uint64, ctypes.c_uint64]
    DLL.sbcoop_c_sound_set_mine.argtypes = [ctypes.POINTER(ctypes.c_uint64), ctypes.c_int]
    DLL.sbcoop_c_sound_record.argtypes = [ctypes.c_uint64]
    DLL.sbcoop_c_sound_take.argtypes = [ctypes.c_char_p, ctypes.c_int]

kernel32 = ctypes.WinDLL("kernel32", use_last_error=True)
kernel32.GetModuleHandleW.restype = ctypes.c_void_p
kernel32.GetModuleHandleW.argtypes = [ctypes.c_wchar_p]

OWNER, PARENT, SOCKET, SOUND, CLASS, VOLUME, PITCH, ATTEN = 0xB0, 0xD8, 0xE0, 0x260, 0x278, 0x2A4, 0x2C0, 0x2D0


def component(owner=0, parent=0, socket=(0, 0), sound=0, atten=0, klass=0, volume=1.0, pitch=1.0):
    mem = (ctypes.c_uint8 * 0x300)()
    a = ctypes.addressof(mem)
    for off, fmt, val in ((OWNER, "<Q", owner), (PARENT, "<Q", parent), (SOCKET, "<II", socket), (SOUND, "<Q", sound),
                          (CLASS, "<Q", klass), (VOLUME, "<f", volume), (PITCH, "<f", pitch), (ATTEN, "<Q", atten)):
        data = struct.pack(fmt, *val) if isinstance(val, tuple) else struct.pack(fmt, val)
        ctypes.memmove(a + off, data, len(data))
    return mem, a


def take():
    out = ctypes.create_string_buffer(64 * 1024)
    n = DLL.sbcoop_c_sound_take(out, len(out))
    assert n >= 0
    return [e.split(":") for e in out.value.decode("ascii").split(";") if e]


def mine(*addresses):
    arr = (ctypes.c_uint64 * len(addresses))(*addresses)
    DLL.sbcoop_c_sound_set_mine(arr, len(addresses))


@needs_tap
class SoundTapTest(unittest.TestCase):
    def setUp(self):
        mine()
        take()

    def test_keeps_a_sound_owned_by_you_or_attached_to_your_part(self):
        mine(0x7000, 0x8000)  # your character, one of your meshes
        keep = []
        m1, a1 = component(owner=0x7000, parent=0x9999, socket=(321, 0), sound=0x5555, atten=0x6666, klass=0x4444,
                           volume=0.8, pitch=1.1)
        m2, a2 = component(owner=0x1234, parent=0x8000, socket=(77, 2), sound=0x5556)
        m3, a3 = component(owner=0x1234, parent=0x2345, sound=0x5557)  # an enemy's sound: not yours
        m4, a4 = component(owner=0x7000, parent=0, sound=0)  # yours, but no sound set yet: nothing to share
        for a in (a1, a2, a3, a4):
            DLL.sbcoop_c_sound_record(a)
        events = take()
        self.assertEqual(len(events), 2, events)
        sound, atten, klass, owner, parent, sidx, snum, vol, pitch = events[0]
        self.assertEqual((int(sound), int(atten), int(klass), int(owner), int(parent)), (0x5555, 0x6666, 0x4444, 0x7000, 0x9999))
        self.assertEqual((int(sidx), int(snum)), (321, 0))
        self.assertAlmostEqual(float(vol), 0.8, places=3)
        self.assertAlmostEqual(float(pitch), 1.1, places=3)
        self.assertEqual((int(events[1][0]), int(events[1][4]), int(events[1][5]), int(events[1][6])), (0x5556, 0x8000, 77, 2))
        self.assertEqual(take(), [], "taken once")
        keep.extend((m1, m2, m3, m4))

    def test_nothing_is_kept_before_your_addresses_are_known_and_a_bad_address_is_skipped(self):
        m, a = component(owner=0x7000, sound=0x5555)
        DLL.sbcoop_c_sound_record(a)
        self.assertEqual(take(), [], "no addresses given yet")
        mine(0x7000)
        DLL.sbcoop_c_sound_record(0x10)  # not readable: skipped, no fault in the caller
        DLL.sbcoop_c_sound_record(0)
        self.assertEqual(take(), [])
        DLL.sbcoop_c_sound_record(a)
        self.assertEqual(len(take()), 1)
        del m

    def test_keeps_at_most_256_newest(self):
        mine(0x7000)
        m, a = component(owner=0x7000, sound=0x5555)
        for _ in range(300):
            DLL.sbcoop_c_sound_record(a)
        self.assertEqual(len(take()), 256)
        del m

    def test_install_refuses_anything_but_the_game(self):
        own = kernel32.GetModuleHandleW(None)  # python.exe: not build 26123051
        self.assertEqual(DLL.sbcoop_c_sound_install(own, 0), 1, "not pinned: nothing touched")
        self.assertEqual(DLL.sbcoop_c_sound_install(0, 0), 1)


if __name__ == "__main__":
    unittest.main()
