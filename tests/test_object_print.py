"""SBPose_ObjectPrint (native/src/object_print.cpp): the header bytes of a UObject that stay the same for as long as
it lives, read without ever faulting. The mod keeps an engine object's address and print, and touches the object
again only while the print is the same (UObjects:hold/live): UE4SS's own :IsValid() reads the object's memory, which
a level change frees (the 1.2.9 crashes), and its StaticFindObject cannot find spawned actors in this game (1.2.11)."""
from __future__ import annotations

import ctypes
import struct
import unittest
from typing import Optional

from tests import native_dll

DLL = native_dll.load()
needs_print = unittest.skipIf(DLL is None or not hasattr(DLL, "sbcoop_c_object_print"),
                              "SBCoopNet.dll has no SBPose_ObjectPrint")

kernel32 = ctypes.WinDLL("kernel32", use_last_error=True)
kernel32.VirtualAlloc.restype = ctypes.c_void_p
kernel32.VirtualAlloc.argtypes = [ctypes.c_void_p, ctypes.c_size_t, ctypes.c_uint32, ctypes.c_uint32]
kernel32.VirtualFree.restype = ctypes.c_int
kernel32.VirtualFree.argtypes = [ctypes.c_void_p, ctypes.c_size_t, ctypes.c_uint32]
MEM_COMMIT, MEM_RESERVE, MEM_RELEASE = 0x1000, 0x2000, 0x8000
PAGE_NOACCESS, PAGE_READWRITE = 0x01, 0x04
PAGE = 4096
HEADER = 0x28


def header(vtable: int = 0x7FF6_0000_1000, flags: int = 1, index: int = 1234, cls: int = 0x1_2345_6780,
           name: tuple = (77, 0), outer: int = 0x1_2345_0000) -> bytes:
    """A UE 4.26 UObjectBase header: vtable, ObjectFlags, InternalIndex, ClassPrivate, NamePrivate, OuterPrivate."""
    return struct.pack("<QiiQiiQ", vtable, flags, index, cls, name[0], name[1], outer)


def print_of(address: int) -> Optional[str]:
    out = ctypes.create_string_buffer(128)
    n = DLL.sbcoop_c_object_print(address, out, len(out))
    return None if n < 0 else out.value.decode("ascii")


@needs_print
class ObjectPrintTest(unittest.TestCase):
    def setUp(self):
        # two pages reserved, only the first committed: the second is memory that is not there
        self.base = kernel32.VirtualAlloc(None, 2 * PAGE, MEM_RESERVE, PAGE_NOACCESS)
        self.assertTrue(self.base)
        self.assertTrue(kernel32.VirtualAlloc(self.base, PAGE, MEM_COMMIT, PAGE_READWRITE))

    def tearDown(self):
        if self.base:
            kernel32.VirtualFree(self.base, 0, MEM_RELEASE)

    def put(self, offset: int, data: bytes) -> int:
        ctypes.memmove(self.base + offset, data, len(data))
        return self.base + offset

    def test_the_same_live_object_prints_the_same_whatever_its_flags(self):
        address = self.put(0x100, header(flags=1))
        alive = print_of(address)
        self.assertIsNotNone(alive)
        self.assertEqual(len(alive), 2 * HEADER)
        self.assertEqual(print_of(address), alive, "read twice, the same")
        self.put(0x100, header(flags=0x4000_0000))  # ObjectFlags change while the object lives
        self.assertEqual(print_of(address), alive)

    def test_a_destroyed_freed_or_replaced_object_prints_differently(self):
        address = self.put(0x100, header())
        alive = print_of(address)
        for what, changed in (("renamed to None (BeginDestroy)", header(name=(0, 0))),
                              ("its destructors reset the vtable", header(vtable=0x7FF6_0000_2000)),
                              ("the allocator's links over its first bytes", header(vtable=0x1_5555_0000, index=0x1_5555)),
                              ("another object there: another index", header(index=999)),
                              ("another class", header(cls=0x1_2345_6790)),
                              ("another outer", header(outer=0x1_2346_0000))):
            self.put(0x100, changed)
            self.assertNotEqual(print_of(address), alive, what)

    def test_no_print_for_null_misaligned_unreadable_or_not_an_object(self):
        self.assertIsNone(print_of(0))
        self.assertIsNone(print_of(self.put(0x100, header()) + 4), "misaligned")
        self.assertIsNone(print_of(self.put(0x200, header(vtable=0))), "no vtable")
        self.assertIsNone(print_of(self.put(0x300, header(cls=0))), "no class")
        self.assertIsNone(print_of(self.base + PAGE - 0x10), "the header runs into the page that is not committed")
        self.assertIsNone(print_of(self.base + PAGE), "a page that is not committed")

    def test_a_released_page_is_a_failed_read_not_a_crash(self):
        address = self.put(0x100, header())
        self.assertIsNotNone(print_of(address))
        self.assertTrue(kernel32.VirtualFree(self.base, 0, MEM_RELEASE))
        self.base = 0
        self.assertIsNone(print_of(address))


if __name__ == "__main__":
    unittest.main()
