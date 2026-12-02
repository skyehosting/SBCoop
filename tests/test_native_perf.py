"""1.2.28 hitch pass: native tests (the work tests fail against the 1.2.27 DLL; the identity tests pass on both).

Hitch items 14, 15, 18 (the write-skip half), 23 and 24 (.toolkit hitch audit): the pose registry's per-frame paths reuse
their scratch buffers instead of allocating, decode skips the newest-pose blend nothing samples, an apply that would
write the bytes the array already holds skips the write, single-bone reads unpack one bone, and the sound tap keeps a
fixed ring. Nothing players see or hear may change: the byte-identical tests run one fixed scenario and compare every
output byte with what the 1.2.27 DLL gave (GOLDEN_*), so a change in how something is computed shows up as a new hash.

SBCOOP_TEST_DLL=<path> runs these against another build (the 1.2.27 copy: the identity tests pass, the others fail).
"""
from __future__ import annotations

import ctypes
import hashlib
import struct
import unittest

from tests import native_dll
from tests.native_dll import FakeComponent, FakeSkinnedComponent, STRIDE, quat_from_axis_angle
from tests.test_native import chain_parents, component_space, random_pose, scaled_pose

DLL = native_dll.load()
needs_dll = unittest.skipIf(DLL is None, "native/build/SBCoopNet.dll not built")

# sha256 of every output byte of the scenarios below, from the 1.2.27 DLL (before the 1.2.28 changes).
GOLDEN_POSE = "58d861b278085f811ffd7b2c54b8c8e64ec43a62e03e2a7f7a4f432a93393c11"
GOLDEN_SOUND = "ea2726b65526a81b701e61225d1982f967e5eb948824688c09cad32e56e0d8b6"

if DLL is not None and hasattr(DLL, "sbcoop_c_pose_work"):  # 1.2.28
    DLL.sbcoop_c_pose_work.argtypes = [ctypes.POINTER(ctypes.c_uint64), ctypes.c_int]
if DLL is not None and hasattr(DLL, "sbcoop_c_read_bone"):  # 1.2.28: SBPose_ReadBone's core
    DLL.sbcoop_c_read_bone.argtypes = [ctypes.c_size_t, ctypes.c_int, ctypes.c_int, ctypes.c_int,
                                       ctypes.POINTER(ctypes.c_float)]
if DLL is not None and hasattr(DLL, "sbcoop_c_sound_record"):
    DLL.sbcoop_c_sound_set_mine.argtypes = [ctypes.POINTER(ctypes.c_uint64), ctypes.c_int]
    DLL.sbcoop_c_sound_record.argtypes = [ctypes.c_uint64]
    DLL.sbcoop_c_sound_take.argtypes = [ctypes.c_char_p, ctypes.c_int]

PEER = 9100  # peers of these tests only (forgotten at the end of each)


def work():
    """(scratch growths, game-memory writes, writes skipped as already held, newest-pose blends) since the DLL loaded."""
    if not hasattr(DLL, "sbcoop_c_pose_work"):
        raise AssertionError("no work counters (sbcoop_c_pose_work): a DLL before 1.2.28")
    out = (ctypes.c_uint64 * 4)()
    assert DLL.sbcoop_c_pose_work(out, 4) == 4
    return tuple(out)


def encode(slot, comp, keyframe, rot_db=2, trans_db=2):
    buf = ctypes.create_string_buffer(64 * 1024)
    n = DLL.sbcoop_c_encode(slot, comp.address, comp.offset, comp.num, int(keyframe), rot_db, trans_db, buf, len(buf))
    return n, buf.value


def raw_bytes(comp):
    return ctypes.string_at(comp.data, STRIDE * comp.num)


def moved(pose, seed, every=3):
    """`pose` with every `every`-th bone turned and shifted (seeded)."""
    out = list(pose)
    for i in range(seed % every, len(out), every):
        q, t, s = out[i]
        out[i] = (quat_from_axis_angle((0.3, 1, 0.2), 7 * seed + i), (t[0] + seed, t[1] - 0.5 * seed, t[2]), s)
    return out


def pose_scenario():
    """Every output of the pose paths the hitch pass touches, on fixed inputs and fixed times: encode (keyframe and
    deltas), decode at arrival times with a gap and a skeleton change, apply_delayed (identity and remapped, a part of
    the receiver left as it was, the same pose twice), apply after an apply (the newest-pose blend), the finished pose
    (encode, check, single bones). Returns the bytes."""
    out = bytearray()
    n = 60
    base = random_pose(n, 501)
    sender = FakeComponent(base)
    texts = []
    for k in range(6):
        sender.write_all(moved(base, k) if k else base)
        code, text = encode(6, sender, k == 0)
        out += struct.pack("<i", code) + text + b"|"
        if code > 0:
            texts.append(text)
    times = [0, 17, 33, 50, 400, 417]  # the gap before 400 adds a held frame
    receiver = FakeComponent(random_pose(n, 502))
    bigger = FakeComponent(random_pose(n + 8, 503))
    out += struct.pack("<i", DLL.sbcoop_c_set_remap_text(PEER, 1, b",".join(b"%d" % (i + 3) for i in range(n - 10))))
    for i, text in enumerate(texts):
        out += struct.pack("<ii", DLL.sbcoop_c_decode_at(PEER, 0, text, times[i]),
                           DLL.sbcoop_c_decode_at(PEER, 1, text, times[i]))
        for now, delay in ((times[i], 0.0), (times[i] + 8, 25.0), (times[i] + 8, 25.0), (times[i] + 5, 600.0)):
            out += struct.pack("<i", DLL.sbcoop_c_apply_delayed(PEER, 0, receiver.address, receiver.offset, n, delay, now))
            out += raw_bytes(receiver)
            out += struct.pack("<i", DLL.sbcoop_c_apply_delayed(PEER, 1, bigger.address, bigger.offset, n + 8, delay, now))
            out += raw_bytes(bigger)
    # a wrong bone count and a missing track write nothing
    out += struct.pack("<ii", DLL.sbcoop_c_apply_delayed(PEER, 0, receiver.address, receiver.offset, n - 1, 0.0, 500),
                       DLL.sbcoop_c_apply_delayed(PEER, 5, receiver.address, receiver.offset, n, 0.0, 500))
    # another skeleton on the same track: the history starts over
    small = random_pose(12, 504)
    code, text = encode(7, FakeComponent(small), True)
    out += struct.pack("<ii", code, DLL.sbcoop_c_decode_at(PEER, 0, text, 600))
    tiny = FakeComponent(random_pose(12, 505))
    out += struct.pack("<i", DLL.sbcoop_c_apply_delayed(PEER, 0, tiny.address, tiny.offset, 12, 10.0, 620)) + raw_bytes(tiny)
    # the newest-pose blend (SBPose_Apply): applied before the next decodes, so each decode blends from what was shown
    blend = FakeComponent(random_pose(n, 506))
    out += struct.pack("<i", DLL.sbcoop_c_decode_at(PEER + 1, 0, texts[0], 0))
    out += struct.pack("<i", DLL.sbcoop_c_apply(PEER + 1, 0, blend.address, blend.offset, n, 1.0)) + raw_bytes(blend)
    for i, text in enumerate(texts[1:], 1):
        out += struct.pack("<i", DLL.sbcoop_c_decode_at(PEER + 1, 0, text, 9 * i))
        for alpha in (0.0, 0.25, 0.5, 1.0):
            out += struct.pack("<i", DLL.sbcoop_c_apply(PEER + 1, 0, blend.address, blend.offset, n, alpha))
            out += raw_bytes(blend)
    # the finished pose
    local = scaled_pose(40, 507)
    parents = chain_parents(40, 507)
    skinned = FakeSkinnedComponent([component_space(random_pose(40, 508), parents), component_space(local, parents)],
                                   read=1)
    out += struct.pack("<i", DLL.sbcoop_c_set_parents_text(5, ",".join(str(p) for p in parents).encode()))
    buf = ctypes.create_string_buffer(64 * 1024)
    code = DLL.sbcoop_c_encode_finished(5, skinned.address, skinned.cs_offset, skinned.index_offset + 4, 40, 1, 2, 2,
                                        buf, len(buf))
    out += struct.pack("<i", code) + buf.value
    bad = (ctypes.c_int * 2)(-9, -9)
    out += struct.pack("<iii", DLL.sbcoop_c_check_finished(5, skinned.address, skinned.cs_offset,
                                                           skinned.index_offset + 4, 40, bad), bad[0], bad[1])
    floats = (ctypes.c_float * 10)()
    for index, parent in ((0, -1), (7, -1), (7, parents[7]), (39, parents[39]), (40, -1), (3, 3)):
        ok = DLL.sbcoop_c_read_finished_bone(skinned.address, skinned.cs_offset, skinned.index_offset + 4, 40, index,
                                             parent, floats)
        out += struct.pack("<i", ok) + bytes(floats)
    DLL.sbcoop_c_forget(PEER)
    DLL.sbcoop_c_forget(PEER + 1)
    return bytes(out)


def sound_component(owner, sound, volume):
    mem = (ctypes.c_uint8 * 0x300)()
    a = ctypes.addressof(mem)
    for off, fmt, val in ((0xB0, "<Q", owner), (0xD8, "<Q", 0), (0xE0, "<II", (sound & 0xFF, 1)), (0x260, "<Q", sound),
                          (0x278, "<Q", 0x44), (0x2A4, "<f", volume), (0x2C0, "<f", 1.0), (0x2D0, "<Q", 0x66)):
        data = struct.pack(fmt, *val) if isinstance(val, tuple) else struct.pack(fmt, val)
        ctypes.memmove(a + off, data, len(data))
    return mem, a


def sound_take():
    out = ctypes.create_string_buffer(256 * 1024)
    n = DLL.sbcoop_c_sound_take(out, len(out))
    assert n >= 0
    return out.value


def sound_mine(*addresses):
    arr = (ctypes.c_uint64 * max(1, len(addresses)))(*addresses)
    DLL.sbcoop_c_sound_set_mine(arr, len(addresses))


def sound_scenario():
    """What take() gives over a run that fills the buffer, overflows it (oldest dropped) and wraps the ring several
    times, with takes in between."""
    sound_mine(0x7100)
    sound_take()
    out = bytearray()
    comps = [sound_component(0x7100, 0x1000 + i, 0.5 + (i % 7) / 10) for i in range(64)]
    serial = 0

    def record(count):
        nonlocal serial
        for _ in range(count):
            DLL.sbcoop_c_sound_record(comps[serial % len(comps)][1])
            serial += 1

    for count in (3, 256, 257, 300, 0, 1, 255, 600, 12):
        record(count)
        out += sound_take() + b"#"
    sound_mine()
    return bytes(out)


@needs_dll
class ByteIdenticalTest(unittest.TestCase):
    """The same inputs give the same bytes as the 1.2.27 DLL: in game memory, in the encoded text, in every result."""

    @unittest.skipUnless(DLL is not None and hasattr(DLL, "sbcoop_c_apply_delayed"), "a DLL before 1.2.22")
    def test_pose_paths_give_the_bytes_1_2_27_gave(self):
        first = pose_scenario()
        self.assertEqual(hashlib.sha256(first).hexdigest(), GOLDEN_POSE)
        self.assertEqual(pose_scenario(), first, "the same again (scratch buffers carry nothing over)")

    @unittest.skipUnless(DLL is not None and hasattr(DLL, "sbcoop_c_sound_record"), "a DLL before 1.2.24")
    def test_sound_tap_keeps_what_1_2_27_kept(self):
        self.assertEqual(hashlib.sha256(sound_scenario()).hexdigest(), GOLDEN_SOUND)


@needs_dll
class PoseWorkTest(unittest.TestCase):
    """What the per-frame pose paths do, counted (sbcoop_c_pose_work, 1.2.28)."""
    N = 250

    def tearDown(self):
        DLL.sbcoop_c_forget(PEER + 10)

    def stream(self, peer, frames):
        """Decodes `frames` moving poses on (peer, 0), one every 16 ms from 0; returns the sender's last pose."""
        base = random_pose(self.N, 520)
        sender = FakeComponent(base)
        for k in range(frames):
            pose = moved(base, k + 1, every=5) if k else base
            sender.write_all(pose)
            code, text = encode(4, sender, k == 0)
            self.assertGreater(code, 0)
            self.assertEqual(DLL.sbcoop_c_decode_at(peer, 0, text, 16 * k), 1)
        return pose

    def test_14_the_per_frame_bone_write_allocates_nothing(self):
        self.stream(PEER + 10, 12)
        receiver = FakeComponent(random_pose(self.N, 521))
        sender = FakeComponent(random_pose(self.N, 522))
        apply = lambda now: DLL.sbcoop_c_apply_delayed(PEER + 10, 0, receiver.address, receiver.offset, self.N, 20.0, now)
        self.assertEqual(apply(0), 1)  # the scratch buffers grow once, to the largest skeleton
        encode(4, sender, True)
        grows, writes, _, _ = work()
        for now in range(8, 200, 4):
            self.assertEqual(apply(now), 1)
            encode(4, sender, False)
        after = work()
        self.assertEqual(after[0], grows, "no buffer grew: nothing was allocated for the reads and writes")
        self.assertGreater(after[1], writes, "the moving pose was written")

    def test_15_decode_skips_the_blend_nothing_samples(self):
        _, _, _, blends = work()
        self.stream(PEER + 10, 10)
        receiver = FakeComponent(random_pose(self.N, 523))
        self.assertEqual(DLL.sbcoop_c_apply_delayed(PEER + 10, 0, receiver.address, receiver.offset, self.N, 20.0, 100), 1)
        self.assertEqual(work()[3], blends, "the game draws through the delayed sample: no newest-pose blend was made")
        # once something samples the newest-pose blend (SBPose_Apply), each decode makes it again, as before
        self.assertEqual(DLL.sbcoop_c_apply(PEER + 10, 0, receiver.address, receiver.offset, self.N, 1.0), 1)
        sender = FakeComponent(moved(random_pose(self.N, 520), 40))
        code, text = encode(4, sender, True)
        self.assertEqual(DLL.sbcoop_c_decode_at(PEER + 10, 0, text, 200), 1)
        self.assertEqual(work()[3], blends + 1)

    def test_18_a_pose_the_array_already_holds_is_not_written_again(self):
        self.stream(PEER + 10, 3)
        receiver = FakeComponent(random_pose(self.N, 524))
        apply = lambda: DLL.sbcoop_c_apply_delayed(PEER + 10, 0, receiver.address, receiver.offset, self.N, 0.0, 500)
        self.assertEqual(apply(), 1)
        held = raw_bytes(receiver)
        # mark the padding after bone 9's translation: a write packs it as zero, a skipped write leaves it
        marker = receiver.data + STRIDE * 9 + 28
        ctypes.memmove(marker, b"\xab\xab\xab\xab", 4)
        self.assertEqual(apply(), 1)
        self.assertEqual(ctypes.string_at(marker, 4), b"\xab\xab\xab\xab", "the same pose was not written again")
        # a bone the engine changed in between is put back: the whole pose is written, as before
        q, t, s = receiver.read(17)
        receiver.write(17, q, (t[0] + 1.0, t[1], t[2]), s)
        self.assertEqual(apply(), 1)
        self.assertEqual(raw_bytes(receiver), held)
        # counted: a skip, then a write
        _, writes, same, _ = work()
        self.assertEqual(apply(), 1)
        self.assertEqual(work()[1:3], (writes, same + 1))
        receiver.write(17, q, (t[0] + 2.0, t[1], t[2]), s)
        self.assertEqual(apply(), 1)
        self.assertEqual(work()[1:3], (writes + 1, same + 1))

    def test_23_a_single_bone_read_gives_the_arrays_bytes_and_allocates_nothing(self):
        self.assertTrue(hasattr(DLL, "sbcoop_c_read_bone"), "no SBPose_ReadBone test surface: a DLL before 1.2.28")
        comp = FakeComponent(random_pose(self.N, 525))
        floats = (ctypes.c_float * 10)()
        self.assertEqual(DLL.sbcoop_c_read_bone(comp.address, comp.offset, self.N, 0, floats), 1)
        grows = work()[0]
        for index in (0, 1, 77, self.N - 1):
            self.assertEqual(DLL.sbcoop_c_read_bone(comp.address, comp.offset, self.N, index, floats), 1)
            blob = ctypes.string_at(comp.data + STRIDE * index, STRIDE)
            self.assertEqual(bytes(floats), blob[0:28] + blob[32:44], "bone %d" % index)
        self.assertEqual(work()[0], grows)
        for index, bones in ((self.N, self.N), (-1, self.N), (0, self.N + 1)):
            self.assertEqual(DLL.sbcoop_c_read_bone(comp.address, comp.offset, bones, index, floats), 0)
        self.assertEqual(DLL.sbcoop_c_read_bone(0x1234, 0x10, self.N, 0, floats), 0)


if __name__ == "__main__":
    unittest.main()
