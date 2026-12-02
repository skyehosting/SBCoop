"""SBTravel_Probe (native/src/travel_probe.cpp, 1.2.21): the cross-level travel dry run. It reads, and never calls or
writes, what a travel would depend on: the game exe's build pin (Stellar Blade build 26123051), then the client and
world globals and the travel-guard fields. Tested on a crafted image laid out like the game's (only the pages that
matter are committed), the test process's own exe (not the game), and memory that is not there."""
from __future__ import annotations

import ctypes
import struct
import unittest

from tests import native_dll

DLL = native_dll.load()
needs_probe = unittest.skipIf(DLL is None or not hasattr(DLL, "sbcoop_c_travel_report"),
                              "SBCoopNet.dll has no SBTravel_Probe")

kernel32 = ctypes.WinDLL("kernel32", use_last_error=True)
kernel32.VirtualAlloc.restype = ctypes.c_void_p
kernel32.VirtualAlloc.argtypes = [ctypes.c_void_p, ctypes.c_size_t, ctypes.c_uint32, ctypes.c_uint32]
kernel32.VirtualFree.restype = ctypes.c_int
kernel32.VirtualFree.argtypes = [ctypes.c_void_p, ctypes.c_size_t, ctypes.c_uint32]
kernel32.GetModuleHandleW.restype = ctypes.c_void_p
kernel32.GetModuleHandleW.argtypes = [ctypes.c_wchar_p]
MEM_COMMIT, MEM_RESERVE, MEM_RELEASE = 0x1000, 0x2000, 0x8000
PAGE_NOACCESS, PAGE_READWRITE = 0x01, 0x04
PAGE = 4096

STAMP, SIZE = 0x6AD8EFF1, 0x15FA3000
PIN_RVA, CAMP_RVA, WARP_RVA = 0x2BFD488, 0x1CDFBD0, 0x1CDFE70
CLIENT_RVA, WORLD_RVA, TABLES_RVA, REGISTRY_RVA = 0x70373F8, 0x70373D0, 0x70373B0, 0x70373C8
PIN = bytes.fromhex("0f57c0488d559033c90f114590ff15dd749b02")
CAMP = bytes.fromhex("48895c24084889742420574154415541564157" "4881eca0000000")
WARP = bytes.fromhex("40565741564883ec30488bf2")
IMAGE = 0x7040000  # covers the globals


def report(base: int) -> str:
    out = ctypes.create_string_buffer(1024)
    n = DLL.sbcoop_c_travel_report(ctypes.c_uint64(base), out, len(out))
    assert n >= 0
    return out.value.decode("ascii")


def fields(text: str) -> dict:
    return dict(part.split("=", 1) for part in text.split(";"))


@needs_probe
class TravelProbeTest(unittest.TestCase):
    def setUp(self):
        self.base = kernel32.VirtualAlloc(None, IMAGE, MEM_RESERVE, PAGE_NOACCESS)
        self.assertTrue(self.base)
        for rva in (0, PIN_RVA, CAMP_RVA, WARP_RVA, TABLES_RVA):
            page = (rva // PAGE) * PAGE
            self.assertTrue(kernel32.VirtualAlloc(self.base + page, 2 * PAGE, MEM_COMMIT, PAGE_READWRITE))
        # a PE header: MZ, e_lfanew 0x80, PE\0\0, TimeDateStamp, SizeOfImage
        self.put(0, b"MZ")
        self.put(0x3C, struct.pack("<I", 0x80))
        self.put(0x80, b"PE\0\0")
        self.put(0x88, struct.pack("<I", STAMP))
        self.put(0x80 + 24 + 56, struct.pack("<I", SIZE))
        self.put(PIN_RVA, PIN)
        self.put(CAMP_RVA, CAMP)
        self.put(WARP_RVA, WARP)
        # the game's client and world objects, and two other plausible pointers for tables and registry
        self.client = (ctypes.c_uint64 * (0xC00 // 8))()
        self.world = (ctypes.c_uint64 * (0x200 // 8))()
        self.other = (ctypes.c_uint64 * 8)()
        c, w = ctypes.addressof(self.client), ctypes.addressof(self.world)
        ctypes.memmove(c + 0x58, struct.pack("<I", 4242), 4)
        ctypes.memmove(c + 0x60, struct.pack("<II", 777, 0), 8)
        ctypes.memmove(c + 0xA00, struct.pack("<I", 2), 4)
        ctypes.memmove(c + 0xB9C, struct.pack("<I", 0xE), 4)
        ctypes.memmove(w + 0x1C4, struct.pack("<I", 1), 4)
        self.globals(c, w, ctypes.addressof(self.other), ctypes.addressof(self.other) + 8)

    def tearDown(self):
        kernel32.VirtualFree(self.base, 0, MEM_RELEASE)

    def put(self, rva: int, data: bytes) -> None:
        ctypes.memmove(self.base + rva, data, len(data))

    def globals(self, client: int, world: int, tables: int, registry: int) -> None:
        self.put(CLIENT_RVA, struct.pack("<Q", client))
        self.put(WORLD_RVA, struct.pack("<Q", world))
        self.put(TABLES_RVA, struct.pack("<Q", tables))
        self.put(REGISTRY_RVA, struct.pack("<Q", registry))

    def test_build_26123051_reads_the_travel_state(self):
        f = fields(report(self.base))
        self.assertEqual((f["pin"], f["header"], f["code"], f["camp"], f["warp"]), ("1", "1", "1", "1", "1"))
        self.assertEqual((f["stamp"], f["size"]), ("6ad8eff1", "15fa3000"))
        self.assertEqual((f["globals"], f["client"], f["world"]), ("1", "1", "1"))
        self.assertEqual(f["guid"], "4242")
        self.assertEqual(f["worldname"], "777,0")
        self.assertEqual((f["flow"], f["phase"], f["warpblock"], f["respawn"]), ("2", "e", "0", "1"))
        self.assertEqual((f["started"], f["arrival"], f["other"], f["death"]), ("0", "0", "0", "0,0"))
        ctypes.memmove(ctypes.addressof(self.client) + 0xA20, b"\x01\x01\x01", 3)
        ctypes.memmove(ctypes.addressof(self.client) + 0xB60, b"\x01\x01", 2)
        f = fields(report(self.base))
        self.assertEqual((f["warpblock"], f["started"], f["arrival"], f["death"]), ("1", "1", "1", "1,1"))

    def test_another_build_reads_nothing_past_its_header(self):
        self.put(0x88, struct.pack("<I", STAMP + 1))
        text = report(self.base)
        f = fields(text)
        self.assertEqual((f["pin"], f["header"], f["code"], f["camp"], f["warp"]), ("0", "0", "0", "0", "0"))
        self.assertNotIn("globals", f, text)

    def test_one_changed_byte_in_the_code_stops_it(self):
        for rva, data, key in ((PIN_RVA, PIN, "code"), (CAMP_RVA, CAMP, "camp"), (WARP_RVA, WARP, "warp")):
            with self.subTest(key=key):
                self.put(rva + 3, bytes([data[3] ^ 0xFF]))
                f = fields(report(self.base))
                self.assertEqual((f["pin"], f[key]), ("0", "0"))
                self.assertNotIn("globals", f)
                self.put(rva, data)
        self.assertEqual(fields(report(self.base))["pin"], "1")

    def test_unset_or_implausible_globals_are_said_and_not_followed(self):
        self.globals(0, 0, 0, 0)  # the title screen before a save loads
        f = fields(report(self.base))
        self.assertEqual((f["pin"], f["globals"], f["client"], f["world"]), ("1", "0", "0", "0"))
        self.globals(0x12345, ctypes.addressof(self.world), 0x10000, 0x10000)  # misaligned client
        f = fields(report(self.base))
        self.assertEqual((f["globals"], f["client"], f["world"]), ("0", "0", "1"))

    def test_a_pointer_to_memory_that_is_not_there_is_a_failed_read(self):
        gone = kernel32.VirtualAlloc(None, PAGE, MEM_RESERVE, PAGE_NOACCESS)
        try:
            self.globals(gone, gone, gone, gone)
            f = fields(report(self.base))
            self.assertEqual((f["globals"], f["client"], f["world"]), ("1", "0", "0"))
        finally:
            kernel32.VirtualFree(gone, 0, MEM_RELEASE)

    def test_not_the_game_and_no_module_at_all(self):
        own = kernel32.GetModuleHandleW(None)  # python.exe
        f = fields(report(own))
        self.assertEqual(f["pin"], "0")
        self.assertNotIn("globals", f)
        empty = kernel32.VirtualAlloc(None, PAGE, MEM_RESERVE, PAGE_NOACCESS)
        try:
            self.assertEqual(fields(report(empty))["pin"], "0")
            self.assertEqual(fields(report(0))["pin"], "0")
        finally:
            kernel32.VirtualFree(empty, 0, MEM_RELEASE)

    def test_object_reads_on_their_own(self):
        out = ctypes.create_string_buffer(512)
        n = DLL.sbcoop_c_travel_objects(ctypes.c_uint64(ctypes.addressof(self.client)),
                                        ctypes.c_uint64(ctypes.addressof(self.world)), out, len(out))
        self.assertGreater(n, 0)
        f = fields(out.value.decode("ascii"))
        self.assertEqual((f["client"], f["guid"], f["world"], f["respawn"]), ("1", "4242", "1", "1"))
        n = DLL.sbcoop_c_travel_objects(ctypes.c_uint64(0), ctypes.c_uint64(0), out, len(out))
        f = fields(out.value.decode("ascii"))
        self.assertEqual((f["client"], f["world"]), ("0", "0"))


if __name__ == "__main__":
    unittest.main()
