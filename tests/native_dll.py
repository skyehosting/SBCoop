"""Loads native/build/SBCoopNet.dll through its plain C test surface (sbcoop_c_*).

SBCOOP_TEST_DLL=<path> loads another build instead (used to run a test red against a changed copy)."""
from __future__ import annotations

import ctypes
import math
import os
import socket
import struct
from pathlib import Path
from typing import Dict, List, Optional, Sequence, Tuple

DLL_PATH = Path(os.environ.get("SBCOOP_TEST_DLL") or
                Path(__file__).resolve().parent.parent / "native" / "build" / "SBCoopNet.dll")
STRIDE = 48

Address = Tuple[str, int]

Transform = Tuple[Tuple[float, float, float, float], Tuple[float, float, float], Tuple[float, float, float]]


def load() -> Optional[ctypes.CDLL]:
    if not DLL_PATH.exists():
        return None
    dll = ctypes.CDLL(str(DLL_PATH))
    c = ctypes
    dll.sbcoop_c_version.restype = c.c_char_p
    dll.sbcoop_c_host_start.argtypes = [c.c_int, c.c_int, c.c_char_p, c.c_int]
    if hasattr(dll, "sbcoop_c_host_info"):  # 1.2.0
        dll.sbcoop_c_lua_globals.restype = c.c_char_p
        dll.sbcoop_c_host_close.argtypes = [c.c_char_p, c.c_char_p, c.c_int]
        dll.sbcoop_c_host_info.argtypes = [c.POINTER(c.c_int)] * 3
        dll.sbcoop_c_cookie_issue.argtypes = [c.c_uint64, c.c_uint64, c.c_uint32, c.c_uint64]
        dll.sbcoop_c_cookie_issue.restype = c.c_uint32
        dll.sbcoop_c_cookie_accepts.argtypes = [c.c_uint64, c.c_uint32, c.c_uint64, c.c_uint32, c.c_uint64]
    dll.sbcoop_c_connect.argtypes = [c.c_char_p, c.c_int, c.c_char_p, c.c_int]
    dll.sbcoop_c_send.argtypes = [c.c_char_p, c.c_int]
    dll.sbcoop_c_poll.argtypes = [c.c_char_p, c.c_int]
    dll.sbcoop_c_find_arrays.argtypes = [c.c_size_t, c.c_int, c.POINTER(c.c_int), c.c_int]
    dll.sbcoop_c_encode.argtypes = [c.c_int64, c.c_size_t, c.c_int, c.c_int, c.c_int, c.c_int, c.c_int, c.c_char_p, c.c_int]
    dll.sbcoop_c_decode.argtypes = [c.c_int64, c.c_int64, c.c_char_p]
    dll.sbcoop_c_set_remap.argtypes = [c.c_int64, c.c_int64, c.POINTER(c.c_int), c.c_int]
    if hasattr(dll, "sbcoop_c_set_remap_text"):
        dll.sbcoop_c_set_remap_text.argtypes = [c.c_int64, c.c_int64, c.c_char_p]
    dll.sbcoop_c_apply.argtypes = [c.c_int64, c.c_int64, c.c_size_t, c.c_int, c.c_int, c.c_double]
    dll.sbcoop_c_forget.argtypes = [c.c_int64]
    if hasattr(dll, "sbcoop_c_apply_delayed"):  # 1.2.22: one timeline for the puppet's root and skeleton
        dll.sbcoop_c_decode_at.argtypes = [c.c_int64, c.c_int64, c.c_char_p, c.c_int64]
        dll.sbcoop_c_apply_delayed.argtypes = [c.c_int64, c.c_int64, c.c_size_t, c.c_int, c.c_int, c.c_double, c.c_int64]
    if hasattr(dll, "sbcoop_c_core_new"):  # 1.2.0 invite joining: the socket-free cores
        _declare_invite_surface(dll)
    if hasattr(dll, "sbcoop_c_configure"):  # 1.2.0 invite joining: the shipping objects' bindings
        _declare_binding_surface(dll)
    if hasattr(dll, "sbcoop_c_freeze_watch"):  # the freeze recorder (SBNet_FreezeWatch, SBNet_Beat)
        _declare_freeze_surface(dll)
    if hasattr(dll, "sbcoop_c_queues_new"):  # 1.3.0: the client's FrameQueues behind a test handle
        _declare_queues_surface(dll)
    if hasattr(dll, "sbcoop_c_rules_new"):  # 1.3.0 review: RelayRules on its own behind a test handle
        _declare_rules_surface(dll)
    if hasattr(dll, "sbcoop_c_perf_start"):  # 1.3.0: the performance recorder (SBPerf_*)
        _declare_perf_surface(dll)
    return dll


def _declare_queues_surface(dll: ctypes.CDLL) -> None:
    c = ctypes
    h = c.c_int64
    dll.sbcoop_c_queues_new.argtypes = []
    dll.sbcoop_c_queues_new.restype = h
    dll.sbcoop_c_queues_push_in.argtypes = [h, c.c_char_p]
    dll.sbcoop_c_queues_push_in.restype = None
    dll.sbcoop_c_queues_poll.argtypes = [h, c.c_char_p, c.c_int]
    dll.sbcoop_c_queues_free.argtypes = [h]
    dll.sbcoop_c_queues_free.restype = None


def _declare_rules_surface(dll: ctypes.CDLL) -> None:
    c = ctypes
    h, i, s = c.c_int64, c.c_int, c.c_char_p
    dll.sbcoop_c_rules_new.argtypes = [s]
    dll.sbcoop_c_rules_new.restype = h
    dll.sbcoop_c_rules_join.argtypes = [h, i]
    dll.sbcoop_c_rules_receive.argtypes = [h, i, s, i]
    dll.sbcoop_c_rules_refuse.argtypes = [h, i, s]
    dll.sbcoop_c_rules_leave.argtypes = [h, i]
    for name in ("sbcoop_c_rules_join", "sbcoop_c_rules_receive", "sbcoop_c_rules_refuse", "sbcoop_c_rules_leave",
                 "sbcoop_c_rules_free"):
        getattr(dll, name).restype = None
    dll.sbcoop_c_rules_poll.argtypes = [h, s, i]
    dll.sbcoop_c_rules_demand_updates.argtypes = [h]
    dll.sbcoop_c_rules_demand_updates.restype = h
    dll.sbcoop_c_rules_free.argtypes = [h]


def _declare_perf_surface(dll: ctypes.CDLL) -> None:
    c = ctypes
    s, i, h = c.c_char_p, c.c_int, c.c_int64
    # the DLL's own recorder: the cores of SBPerf_Start/Stop/Active/Frame/Begin/End/Note/LuaKB
    dll.sbcoop_c_perf_start.argtypes = [s, s, s, i]
    if hasattr(dll, "sbcoop_c_perf_start_for"):  # 1.3.0 review: SBPerf_Start's third argument, a deadline
        dll.sbcoop_c_perf_start_for.argtypes = [s, s, c.c_double, s, i]
        dll.sbcoop_c_perf_t_stop_after.argtypes = [h, c.c_double]
        dll.sbcoop_c_perf_t_stop_after.restype = None
    dll.sbcoop_c_perf_stop.argtypes = []
    dll.sbcoop_c_perf_stop.restype = None
    dll.sbcoop_c_perf_active.argtypes = []
    for name in ("sbcoop_c_perf_frame",):
        getattr(dll, name).argtypes = []
        getattr(dll, name).restype = None
    for name in ("sbcoop_c_perf_begin", "sbcoop_c_perf_end"):
        getattr(dll, name).argtypes = [i]
        getattr(dll, name).restype = None
    dll.sbcoop_c_perf_note.argtypes = [s]
    dll.sbcoop_c_perf_note.restype = None
    dll.sbcoop_c_perf_lua_kb.argtypes = [c.c_double]
    dll.sbcoop_c_perf_lua_kb.restype = None
    # a recorder of its own behind a handle, on a clock the test sets (microseconds)
    dll.sbcoop_c_perf_new.argtypes = [s, s, c.c_int64, i, s, i]
    dll.sbcoop_c_perf_new.restype = h
    dll.sbcoop_c_perf_clock.argtypes = [h, c.c_int64]
    dll.sbcoop_c_perf_clock.restype = None
    for name in ("sbcoop_c_perf_t_frame", "sbcoop_c_perf_t_stop", "sbcoop_c_perf_free"):
        getattr(dll, name).argtypes = [h]
        getattr(dll, name).restype = None
    for name in ("sbcoop_c_perf_t_begin", "sbcoop_c_perf_t_end"):
        getattr(dll, name).argtypes = [h, i]
        getattr(dll, name).restype = None
    dll.sbcoop_c_perf_t_note.argtypes = [h, s]
    dll.sbcoop_c_perf_t_note.restype = None
    dll.sbcoop_c_perf_t_active.argtypes = [h]
    dll.sbcoop_c_perf_test_hold_heap.argtypes = [h, i, i]


def _declare_freeze_surface(dll: ctypes.CDLL) -> None:
    c = ctypes
    s, h = c.c_char_p, c.c_int64
    dll.sbcoop_c_freeze_watch.argtypes = [s, s]
    dll.sbcoop_c_beat.argtypes = [s]
    dll.sbcoop_c_beat.restype = None
    dll.sbcoop_c_freeze_new.argtypes = [s, s, c.c_int]
    dll.sbcoop_c_freeze_new.restype = h
    dll.sbcoop_c_freeze_clock.argtypes = [h, c.c_int64]
    dll.sbcoop_c_freeze_clock.restype = None
    dll.sbcoop_c_freeze_beat.argtypes = [h, s]
    dll.sbcoop_c_freeze_beat.restype = None
    dll.sbcoop_c_freeze_records.argtypes = [h]
    dll.sbcoop_c_freeze_records.restype = c.c_int64
    dll.sbcoop_c_freeze_free.argtypes = [h]
    dll.sbcoop_c_freeze_free.restype = None
    dll.sbcoop_c_freeze_test_wait.argtypes = [c.c_int]
    dll.sbcoop_c_freeze_test_wait.restype = None
    dll.sbcoop_c_freeze_test_hold_heap.argtypes = [h, c.c_int64, c.c_int]
    if hasattr(dll, "sbcoop_c_on_game_thread"):  # 1.2.4: the tick's game thread check (SBNet_OnGameThread)
        dll.sbcoop_c_on_game_thread.argtypes = []
        dll.sbcoop_c_game_thread_id.argtypes = []
        dll.sbcoop_c_game_thread_id.restype = c.c_uint32
    if hasattr(dll, "sbcoop_c_object_print"):  # 1.2.12: SBPose_ObjectPrint
        dll.sbcoop_c_object_print.argtypes = [c.c_uint64, c.c_char_p, c.c_int]
        dll.sbcoop_c_object_print.restype = c.c_int
    if hasattr(dll, "sbcoop_c_encode_finished"):  # 1.2.16: the finished pose (component-space read buffer)
        floats = c.POINTER(c.c_float)
        dll.sbcoop_c_read_int32.argtypes = [c.c_size_t, c.c_int, c.POINTER(c.c_int32)]
        dll.sbcoop_c_set_parents_text.argtypes = [c.c_int64, c.c_char_p]
        dll.sbcoop_c_encode_finished.argtypes = [c.c_int64, c.c_size_t, c.c_int, c.c_int, c.c_int, c.c_int, c.c_int,
                                                 c.c_int, c.c_char_p, c.c_int]
        dll.sbcoop_c_read_finished_bone.argtypes = [c.c_size_t, c.c_int, c.c_int, c.c_int, c.c_int, c.c_int, floats]
        dll.sbcoop_c_check_finished.argtypes = [c.c_int64, c.c_size_t, c.c_int, c.c_int, c.c_int, c.POINTER(c.c_int)]
        dll.sbcoop_c_relative_transform.argtypes = [floats, floats, floats]


def _declare_invite_surface(dll: ctypes.CDLL) -> None:
    c = ctypes
    u32p, intp = c.POINTER(c.c_uint32), c.POINTER(c.c_int)
    dll.sbcoop_c_core_new.argtypes = [c.c_char_p, c.c_char_p, c.c_int64, c.c_char_p, c.c_int]
    dll.sbcoop_c_core_new.restype = c.c_int64
    dll.sbcoop_c_core_input.argtypes = [c.c_int64, c.c_uint32, c.c_int, c.c_char_p, c.c_int, c.c_int64]
    dll.sbcoop_c_core_tick.argtypes = [c.c_int64, c.c_int64]
    dll.sbcoop_c_core_output.argtypes = [c.c_int64, u32p, intp, c.c_char_p, c.c_int]
    dll.sbcoop_c_core_event.argtypes = [c.c_int64, c.c_char_p, c.c_int]
    dll.sbcoop_c_core_command.argtypes = [c.c_int64, c.c_char_p, c.c_int64, c.c_char_p, c.c_int]
    dll.sbcoop_c_core_info.argtypes = [c.c_int64, c.c_int64, c.c_char_p, c.c_int]
    dll.sbcoop_c_core_free.argtypes = [c.c_int64]
    dll.sbcoop_c_core_free.restype = None
    dll.sbcoop_c_hmac_sha256.argtypes = [c.c_char_p, c.c_int, c.c_char_p, c.c_int, c.c_char_p]
    dll.sbcoop_c_constant_time_equal.argtypes = [c.c_char_p, c.c_char_p, c.c_int]
    dll.sbcoop_c_random_hex.argtypes = [c.c_int, c.c_char_p, c.c_int]
    code = [c.c_uint32, c.c_int, c.c_uint32, c.c_int, c.c_int, c.c_char_p, c.c_char_p, c.c_int]
    dll.sbcoop_c_code_invite.argtypes = code
    dll.sbcoop_c_code_reply.argtypes = code
    dll.sbcoop_c_code_decode.argtypes = [c.c_char_p, c.c_int, c.c_char_p, u32p, intp, u32p, intp, intp, c.c_char_p]
    dll.sbcoop_c_code_error_name.argtypes = [c.c_int, c.c_char_p, c.c_int]
    dll.sbcoop_c_code_read.argtypes = [c.c_char_p, c.c_char_p, c.c_int, c.c_char_p, c.c_int, c.c_char_p, c.c_int]
    dll.sbcoop_c_code_log_form.argtypes = [c.c_char_p, c.c_char_p, c.c_int]
    dll.sbcoop_c_crc16.argtypes = [c.c_char_p, c.c_int]
    dll.sbcoop_c_crc16.restype = c.c_uint32
    dll.sbcoop_c_base32.argtypes = [c.c_char_p, c.c_int, c.c_char_p, c.c_int]
    dll.sbcoop_c_stun_request.argtypes = [c.c_char_p, c.c_int, c.c_char_p, c.c_int]
    dll.sbcoop_c_stun_parse.argtypes = [c.c_char_p, c.c_int, c.c_char_p, c.c_int]
    dll.sbcoop_c_make_connect.argtypes = [c.c_int, c.c_uint32, c.c_uint32, c.c_char_p, c.c_int, c.c_char_p, c.c_char_p,
                                          c.c_int]
    dll.sbcoop_c_connect_tag_valid.argtypes = [c.c_char_p, c.c_int, c.c_char_p, c.c_int]
    dll.sbcoop_c_make_punch.argtypes = [c.c_uint32, c.c_char_p, c.c_int]
    dll.sbcoop_c_nat_verdicts.argtypes = [c.c_int, c.c_int, c.c_char_p, c.c_int, c.c_char_p, c.c_int]
    dll.sbcoop_c_nat_describe.argtypes = [c.c_int, c.c_char_p, c.c_int]


def _declare_binding_surface(dll: ctypes.CDLL) -> None:
    c = ctypes
    s, i, intp = c.c_char_p, c.c_int, c.POINTER(c.c_int)
    dll.sbcoop_c_configure.argtypes = [s, s, s, i]
    dll.sbcoop_c_host_start_named.argtypes = [i, i, s, s, i]
    dll.sbcoop_c_host_poll.argtypes = [s, i]
    dll.sbcoop_c_host_invite.argtypes = [i, s, i, s, i, s, i]
    dll.sbcoop_c_host_accept.argtypes = [s, s, i, s, i]
    dll.sbcoop_c_host_allow.argtypes = [s]
    dll.sbcoop_c_host_forget.argtypes = [s]
    dll.sbcoop_c_host_network.argtypes = [intp, s, i, s, i, intp]
    dll.sbcoop_c_net_check.argtypes = [s, i]
    dll.sbcoop_c_net_check_result.argtypes = [s, i, s, i, s, i]
    dll.sbcoop_c_connect_code.argtypes = [s, i, s, i]
    dll.sbcoop_c_client_info.argtypes = [s, i, intp, intp, s, i, s, i, s, i, s, i]
    dll.sbcoop_c_state_error.argtypes = [s, i]
    dll.sbcoop_c_copy_text.argtypes = [s]
    dll.sbcoop_c_paste_text.argtypes = [s, i]
    dll.sbcoop_c_set_adapters.argtypes = [s, s, s]
    dll.sbcoop_c_clipboard_timing.argtypes = [i, i, intp, intp, s, i]
    if hasattr(dll, "sbcoop_c_clipboard_watch"):  # auto-accept (spec section 7)
        h = c.c_int64
        dll.sbcoop_c_clipboard_watch.argtypes = [i]
        dll.sbcoop_c_clipboard_reply.argtypes = [s, i]
        dll.sbcoop_c_fake_clipboard_new.argtypes = [i, i]
        dll.sbcoop_c_fake_clipboard_new.restype = h
        dll.sbcoop_c_fake_clipboard_put.argtypes = [h, s, i]
        dll.sbcoop_c_fake_clipboard_stage.argtypes = [h, s, i]
        dll.sbcoop_c_fake_clipboard_watch.argtypes = [h, i]
        dll.sbcoop_c_fake_clipboard_reply.argtypes = [h, s, i]
        dll.sbcoop_c_fake_clipboard_counts.argtypes = [h, intp, intp, intp]
        dll.sbcoop_c_fake_clipboard_free.argtypes = [h]
        dll.sbcoop_c_fake_clipboard_free.restype = None
        dll.sbcoop_c_heap_holds.argtypes = [s, i]


_BLACK_HOLE: List[socket.socket] = []


def black_hole_address() -> str:
    """"127.0.0.1:<port>" of a socket this process keeps open and never reads: a STUN server that never
    answers (and, being bound, never makes Windows send an ICMP error). Tests point the DLL's STUN lists at
    it, so no test ever asks the real default servers on the internet."""
    if not _BLACK_HOLE:
        s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        s.bind(("127.0.0.1", 0))
        _BLACK_HOLE.append(s)
    return "127.0.0.1:%d" % _BLACK_HOLE[0].getsockname()[1]


def keep_stun_local(dll: ctypes.CDLL) -> None:
    """Points the DLL's STUN lists (a host's start measures its router) at black_hole_address()."""
    if hasattr(dll, "sbcoop_c_configure"):
        for key in (b"stun", b"stun_change"):
            err = ctypes.create_string_buffer(256)
            if not dll.sbcoop_c_configure(key, black_hole_address().encode(), err, len(err)):
                raise RuntimeError("configure %s failed: %s" % (key.decode(), err.value.decode()))


class Bindings:
    """The 1.2.0 SBNet_* bindings of the shipping objects, in the shapes Lua gets them (spec section 9),
    through their sbcoop_c_* mirrors."""

    def __init__(self, dll: ctypes.CDLL) -> None:
        self._dll = dll

    @staticmethod
    def _buf(size: int = 512):
        return ctypes.create_string_buffer(size)

    def configure(self, key: str, value: str) -> Tuple[bool, str]:
        err = self._buf()
        ok = self._dll.sbcoop_c_configure(key.encode(), value.encode(), err, len(err))
        return bool(ok), err.value.decode()

    def host_start(self, port: int = 0, max_clients: int = 8, name: str = "") -> Tuple[int, str]:
        err = self._buf()
        port = self._dll.sbcoop_c_host_start_named(port, max_clients, name.encode(), err, len(err))
        return port, err.value.decode()

    def host_poll(self) -> Optional[str]:
        out = self._buf(1024)
        n = self._dll.sbcoop_c_host_poll(out, len(out))
        return out.value.decode() if n >= 0 else None

    def host_events(self) -> List[str]:
        out = []
        while True:
            event = self.host_poll()
            if event is None:
                return out
            out.append(event)

    def host_invite(self, rotate: bool = False) -> Tuple[str, str, str]:
        code, token, err = self._buf(), self._buf(), self._buf()
        self._dll.sbcoop_c_host_invite(int(rotate), code, len(code), token, len(token), err, len(err))
        return code.value.decode(), token.value.decode(), err.value.decode()

    def host_accept(self, code: str) -> Tuple[bool, str, str]:
        message, verdict = self._buf(), self._buf()
        ok = self._dll.sbcoop_c_host_accept(code.encode(), message, len(message), verdict, len(verdict))
        return bool(ok), message.value.decode(), verdict.value.decode()

    def host_allow(self, record: str) -> bool:
        return bool(self._dll.sbcoop_c_host_allow(record.encode()))

    def host_forget(self, who: str) -> int:
        return self._dll.sbcoop_c_host_forget(who.encode())

    def host_network(self) -> Optional[Tuple[int, str, str, int]]:
        flags, age = ctypes.c_int(0), ctypes.c_int(0)
        pub, lan = self._buf(), self._buf()
        if not self._dll.sbcoop_c_host_network(ctypes.byref(flags), pub, len(pub), lan, len(lan), ctypes.byref(age)):
            return None
        return flags.value, pub.value.decode(), lan.value.decode(), age.value

    def net_check(self) -> Tuple[bool, str]:
        err = self._buf()
        return bool(self._dll.sbcoop_c_net_check(err, len(err))), err.value.decode()

    def net_check_result(self) -> Tuple[str, str, str]:
        state, summary, err = self._buf(), self._buf(), self._buf()
        self._dll.sbcoop_c_net_check_result(state, len(state), summary, len(summary), err, len(err))
        return state.value.decode(), summary.value.decode(), err.value.decode()

    def connect_code(self, code: str, remembered: bool = False) -> Tuple[bool, str]:
        message = self._buf()
        ok = self._dll.sbcoop_c_connect_code(code.encode(), int(remembered), message, len(message))
        return bool(ok), message.value.decode()

    def client_info(self) -> Dict[str, object]:
        phase, path, reply, host, warning = self._buf(), self._buf(), self._buf(), self._buf(), self._buf()
        flags, punches = ctypes.c_int(0), ctypes.c_int(0)
        self._dll.sbcoop_c_client_info(phase, len(phase), ctypes.byref(flags), ctypes.byref(punches), path, len(path), reply,
                                       len(reply), host, len(host), warning, len(warning))
        return {"phase": phase.value.decode(), "flags": flags.value, "own": flags.value & 0xFF, "host_flags": flags.value >> 8,
                "punches": punches.value, "path": path.value.decode(), "reply": reply.value.decode(),
                "host": host.value.decode(), "warning": warning.value.decode()}

    def state(self) -> Tuple[int, str]:
        err = self._buf()
        self._dll.sbcoop_c_state_error(err, len(err))
        return self._dll.sbcoop_c_state(), err.value.decode()

    def set_adapters(self, subnets: Optional[str], ips: str = "", lan_ip: str = "") -> bool:
        if subnets is None:
            return bool(self._dll.sbcoop_c_set_adapters(None, None, None))
        return bool(self._dll.sbcoop_c_set_adapters(subnets.encode(), ips.encode(), lan_ip.encode()))

    def copy_text(self, text: str) -> bool:
        return bool(self._dll.sbcoop_c_copy_text(text.encode()))

    def paste_text(self) -> Optional[str]:
        out = self._buf(2048)
        n = self._dll.sbcoop_c_paste_text(out, len(out))
        return out.value.decode() if n >= 0 else None

    def clipboard_watch(self, on: bool) -> bool:
        return bool(self._dll.sbcoop_c_clipboard_watch(int(on)))

    def clipboard_reply(self) -> Optional[str]:
        out = self._buf(256)
        n = self._dll.sbcoop_c_clipboard_reply(out, len(out))
        return out.value.decode() if n >= 0 else None

    def read_code(self, code: str) -> Tuple[str, str, str]:
        kind, summary, err = self._buf(64), self._buf(), self._buf(64)
        self._dll.sbcoop_c_code_read(code.encode(), kind, len(kind), summary, len(summary), err, len(err))
        return kind.value.decode(), summary.value.decode(), err.value.decode()


class FakeClipboard:
    """Auto-accept's watch as the DLL runs it (a ClipboardWorker with its real helper thread, ClipboardWatch)
    over a scripted clipboard instead of this PC's (sbcoop_c_fake_clipboard_*). put() is one change of the
    content; counts() says how often the watch asked for the sequence number ("looks"), opened the clipboard
    and read its text. watch_every_ms 0 keeps the DLL's own 500 ms; delay_ms makes every clipboard call slow."""

    # the formats on it; HELD: the next open fails; DELAYED: its program renders the text only when asked
    EXCLUDE, VIEWER_IGNORE, NO_TEXT, HELD, DELAYED = 1, 2, 4, 8, 16

    def __init__(self, dll: ctypes.CDLL, watch_every_ms: int = 20, delay_ms: int = 0) -> None:
        self._dll = dll
        self.handle = dll.sbcoop_c_fake_clipboard_new(watch_every_ms, delay_ms)
        if not self.handle:
            raise RuntimeError("the fake clipboard did not start")

    def put(self, text: str, flags: int = 0) -> None:
        if not self._dll.sbcoop_c_fake_clipboard_put(self.handle, text.encode(), flags):
            raise RuntimeError("no such fake clipboard")

    def stage(self, text: str, flags: int = 0) -> None:
        """A change that lands just before the watch's next OpenClipboard (another program's copy between the
        watch's checks and its open)."""
        if not self._dll.sbcoop_c_fake_clipboard_stage(self.handle, text.encode(), flags):
            raise RuntimeError("no such fake clipboard")

    def watch(self, on: bool) -> bool:
        return bool(self._dll.sbcoop_c_fake_clipboard_watch(self.handle, int(on)))

    def reply(self) -> Optional[str]:
        out = ctypes.create_string_buffer(256)
        n = self._dll.sbcoop_c_fake_clipboard_reply(self.handle, out, len(out))
        return out.value.decode() if n >= 0 else None

    def counts(self) -> Dict[str, int]:
        looks, opens, reads = ctypes.c_int(0), ctypes.c_int(0), ctypes.c_int(0)
        self._dll.sbcoop_c_fake_clipboard_counts(self.handle, ctypes.byref(looks), ctypes.byref(opens), ctypes.byref(reads))
        return {"looks": looks.value, "opens": opens.value, "reads": reads.value}

    def close(self) -> None:
        if self.handle:
            self._dll.sbcoop_c_fake_clipboard_free(self.handle)
            self.handle = 0


class FreezeWatch:
    """A FreezeRecorder of its own behind a test handle (sbcoop_c_freeze_*), on a clock the test moves (milliseconds,
    starting at 0): the stall it watches for is 5000 of those, its watchdog looks every check_every_ms of real time.
    beat() makes the calling thread its game thread. The file path is passed in the ANSI code page, as Lua's io.open
    would read it."""

    def __init__(self, dll: ctypes.CDLL, path, mod_version: str = "test", check_every_ms: int = 10) -> None:
        self._dll = dll
        self.handle = dll.sbcoop_c_freeze_new(str(path).encode("mbcs"), mod_version.encode(), check_every_ms)
        if not self.handle:
            raise RuntimeError("the freeze recorder did not start for %s" % path)

    def clock(self, ms: int) -> None:
        self._dll.sbcoop_c_freeze_clock(self.handle, ms)

    def beat(self, step: str) -> None:
        self._dll.sbcoop_c_freeze_beat(self.handle, step.encode())

    def records(self) -> int:
        return self._dll.sbcoop_c_freeze_records(self.handle)

    def hold_heap(self, clock_ms: int, timeout_ms: int) -> int:
        """Locks the process heap, moves the clock to clock_ms and waits (at most timeout_ms) for a record to be
        written before unlocking: 1 when one was, 0 when none came while the heap was locked."""
        return self._dll.sbcoop_c_freeze_test_hold_heap(self.handle, clock_ms, timeout_ms)

    def close(self) -> None:
        if self.handle:
            self._dll.sbcoop_c_freeze_free(self.handle)
            self.handle = 0


def heap_holds(dll: ctypes.CDLL, text: str, tail: int = 24) -> Optional[bool]:
    """Whether the DLL's C runtime heap, in a block in use or a freed one, still holds the last `tail` characters of
    `text` as the code decoder spells it (upper case, O as 0, I and L as 1, no dashes or blanks); None when it cannot
    tell (sbcoop_c_heap_holds)."""
    n = dll.sbcoop_c_heap_holds(text.encode(), tail)
    return None if n < 0 else bool(n)


def ip_int(text: str) -> int:
    return struct.unpack("!I", socket.inet_aton(text))[0]


def ip_text(value: int) -> str:
    return socket.inet_ntoa(struct.pack("!I", value & 0xFFFFFFFF))


def endpoint_text(address: Address) -> str:
    return "%s:%d" % address


def parse_endpoint(text: str) -> Address:
    ip, _, port = text.rpartition(":")
    return ip, int(port)


class Core:
    """One socket-free core of the DLL behind a test handle (sbcoop_c_core_*): kind "gate" (HostGate),
    "dialer" (PunchDialer), "check" (MappingMonitor) or "admission", on a virtual millisecond clock."""

    def __init__(self, dll: ctypes.CDLL, kind: str, config: Dict[str, object], now_ms: int) -> None:
        text = "\n".join("%s=%s" % (k, v) for k, v in config.items() if v is not None)
        err = ctypes.create_string_buffer(512)
        self._dll = dll
        self.kind = kind
        self.handle = dll.sbcoop_c_core_new(kind.encode(), text.encode(), now_ms, err, len(err))
        if not self.handle:
            raise ValueError(err.value.decode())
        self._buffer = ctypes.create_string_buffer(65536)

    def input(self, source: Address, data: bytes, now_ms: int) -> bool:
        """Feeds one datagram from `source`; True when the core took it as its own."""
        r = self._dll.sbcoop_c_core_input(self.handle, ip_int(source[0]), source[1], data, len(data), now_ms)
        if r < 0:
            raise ValueError("bad core handle or datagram")
        return r == 1

    def tick(self, now_ms: int) -> None:
        self._dll.sbcoop_c_core_tick(self.handle, now_ms)

    def outputs(self) -> List[Tuple[Address, bytes]]:
        """Every datagram the core sent since the last call, in order: ((ip, port), bytes)."""
        out = []
        ip, port = ctypes.c_uint32(0), ctypes.c_int(0)
        while True:
            n = self._dll.sbcoop_c_core_output(self.handle, ctypes.byref(ip), ctypes.byref(port), self._buffer,
                                               len(self._buffer))
            if n < 0:
                return out
            out.append(((ip_text(ip.value), port.value), self._buffer.raw[:n]))

    def events(self) -> List[str]:
        out = []
        while True:
            n = self._dll.sbcoop_c_core_event(self.handle, self._buffer, len(self._buffer))
            if n < 0:
                return out
            out.append(self._buffer.value.decode("utf-8"))

    def command(self, text: str, now_ms: int) -> str:
        n = self._dll.sbcoop_c_core_command(self.handle, text.encode("utf-8"), now_ms, self._buffer, len(self._buffer))
        if n < 0:
            raise ValueError("bad core handle")
        return self._buffer.value.decode("utf-8")

    def info(self, now_ms: int) -> Dict[str, str]:
        n = self._dll.sbcoop_c_core_info(self.handle, now_ms, self._buffer, len(self._buffer))
        if n < 0:
            raise ValueError("bad core handle")
        out = {}
        for row in self._buffer.value.decode("utf-8").splitlines():
            key, _, value = row.partition("=")
            out[key] = value
        return out

    def close(self) -> None:
        if self.handle:
            self._dll.sbcoop_c_core_free(self.handle)
            self.handle = 0


def host_info(dll: ctypes.CDLL) -> Tuple[bool, int, int, bool]:
    """sbcoop_c_host_info in the shape SBNet_HostInfo returns: running, port, clients, closing."""
    port, clients, closing = ctypes.c_int(0), ctypes.c_int(0), ctypes.c_int(0)
    running = dll.sbcoop_c_host_info(ctypes.byref(port), ctypes.byref(clients), ctypes.byref(closing))
    return bool(running), port.value, clients.value, bool(closing.value)


def host_close(dll: ctypes.CDLL, reason: bytes) -> Tuple[bool, bytes]:
    """sbcoop_c_host_close in the shape SBNet_HostClose returns: ok, error text."""
    error = ctypes.create_string_buffer(512)
    return bool(dll.sbcoop_c_host_close(reason, error, len(error))), error.value


class FakeComponent:
    """Memory shaped like a component object holding a TArray<FTransform> at `offset`."""

    def __init__(self, transforms: Sequence[Transform], offset: int = 0x2A0, size: int = 0x800) -> None:
        self.offset = offset
        self.num = len(transforms)
        self._object = ctypes.create_string_buffer(size)
        raw = ctypes.create_string_buffer(STRIDE * self.num + 16)
        self._raw = raw
        self.data = (ctypes.addressof(raw) + 15) & ~15
        self.write_all(transforms)
        struct.pack_into("<Qii", self._object, offset, self.data, self.num, self.num)

    @property
    def address(self) -> int:
        return ctypes.addressof(self._object)

    def write_all(self, transforms: Sequence[Transform]) -> None:
        for i, (q, t, s) in enumerate(transforms):
            self.write(i, q, t, s)

    def write(self, index: int, q, t, s) -> None:
        blob = struct.pack("<4f3fI3fI", *q, *t, 0, *s, 0)
        ctypes.memmove(self.data + STRIDE * index, blob, STRIDE)

    def read(self, index: int) -> Transform:
        blob = ctypes.string_at(self.data + STRIDE * index, STRIDE)
        v = struct.unpack("<4f3fI3fI", blob)
        return (v[0:4], v[4:7], v[8:11])

    def read_all(self) -> List[Transform]:
        return [self.read(i) for i in range(self.num)]


class FakeSkinnedComponent:
    """Memory shaped like a USkinnedMeshComponent's finished pose: ComponentSpaceTransformsArray[2] (two TArrays of
    FTransform, 16 bytes apart, at `cs_offset`) and the int32 pair CurrentEditableComponentTransforms /
    CurrentReadComponentTransforms at `index_offset` (editable) and `index_offset + 4` (read)."""

    def __init__(self, buffers: Sequence[Sequence[Transform]], cs_offset: int = 0x6C0, index_offset: int = 0x700,
                 read: int = 1, size: int = 0x1000) -> None:
        self.cs_offset, self.index_offset = cs_offset, index_offset
        self.num = len(buffers[0])
        self._object = ctypes.create_string_buffer(size)
        self._raws, self.datas = [], []
        for k, transforms in enumerate(buffers):
            raw = ctypes.create_string_buffer(STRIDE * self.num + 16)
            self._raws.append(raw)
            data = (ctypes.addressof(raw) + 15) & ~15
            self.datas.append(data)
            struct.pack_into("<Qii", self._object, cs_offset + 16 * k, data, len(transforms), len(transforms))
            for i, (q, t, s) in enumerate(transforms):
                ctypes.memmove(data + STRIDE * i, struct.pack("<4f3fI3fI", *q, *t, 0, *s, 0), STRIDE)
        self.set_read(read)

    @property
    def address(self) -> int:
        return ctypes.addressof(self._object)

    def set_read(self, read: int, editable: Optional[int] = None) -> None:
        editable = (1 - read) if editable is None else editable
        struct.pack_into("<ii", self._object, self.index_offset, editable, read)

    def set_count(self, k: int, num: int) -> None:
        struct.pack_into("<ii", self._object, self.cs_offset + 16 * k + 8, num, max(num, self.num))


def compose(local: Transform, parent: Transform) -> Transform:
    """UE 4.26 FTransform::Multiply(local, parent): local applied first, then parent (component space of a child)."""
    lq, lt, ls = local
    pq, pt, ps = parent
    q = quat_multiply(pq, lq)
    scaled = (ps[0] * lt[0], ps[1] * lt[1], ps[2] * lt[2])
    r = quat_rotate(pq, scaled)
    return (q, (r[0] + pt[0], r[1] + pt[1], r[2] + pt[2]), (ls[0] * ps[0], ls[1] * ps[1], ls[2] * ps[2]))


def relative(child: Transform, parent: Transform) -> Transform:
    """UE 4.26 FTransform::GetRelativeTransform (its quaternion path) in double precision."""
    cq, ct, cs = child
    pq, pt, ps = parent
    recip = tuple(0.0 if abs(s) <= 1e-8 else 1.0 / s for s in ps)
    inverse = (-pq[0], -pq[1], -pq[2], pq[3])
    d = quat_rotate(inverse, (ct[0] - pt[0], ct[1] - pt[1], ct[2] - pt[2]))
    return (quat_multiply(inverse, cq), tuple(d[k] * recip[k] for k in range(3)), tuple(cs[k] * recip[k] for k in range(3)))


# ---- UE 4.26's mirrored path (a negative scale), in double precision: an independent model for the tests ----------
SMALL_NUMBER = 1e-8
KINDA_SMALL_NUMBER = 1e-4


def _negative(s) -> bool:
    return s[0] < 0 or s[1] < 0 or s[2] < 0


def ue_matrix(t: Transform):
    """FTransform::ToMatrixWithScale: row vectors, rows 0-2 the scaled axes, row 3 the translation."""
    (x, y, z, w), (tx, ty, tz), (sx, sy, sz) = t
    x2, y2, z2 = x + x, y + y, z + z
    xx2, yy2, zz2 = x * x2, y * y2, z * z2
    yz2, wx2, xy2, wz2, xz2, wy2 = y * z2, w * x2, x * y2, w * z2, x * z2, w * y2
    return [[(1 - (yy2 + zz2)) * sx, (xy2 + wz2) * sx, (xz2 - wy2) * sx, 0.0],
            [(xy2 - wz2) * sy, (1 - (xx2 + zz2)) * sy, (yz2 + wx2) * sy, 0.0],
            [(xz2 + wy2) * sz, (yz2 - wx2) * sz, (1 - (xx2 + yy2)) * sz, 0.0],
            [tx, ty, tz, 1.0]]


def ue_mat_mul(a, b):
    return [[sum(a[i][k] * b[k][j] for k in range(4)) for j in range(4)] for i in range(4)]


def ue_mat_inverse(m):
    """FMatrix::Inverse: every axis nearly zero gives zeros (M[3][3] 1), a zero determinant the identity; else a
    Gauss-Jordan inverse (another method than the DLL's cofactors)."""
    if all(abs(v) <= SMALL_NUMBER for row in m[:3] for v in row[:3]):
        z = [[0.0] * 4 for _ in range(4)]
        z[3][3] = 1.0
        return z
    a = [list(row) + [1.0 if i == j else 0.0 for j in range(4)] for i, row in enumerate(m)]
    for col in range(4):
        pivot = max(range(col, 4), key=lambda r: abs(a[r][col]))
        if abs(a[pivot][col]) < 1e-300:
            return [[1.0 if i == j else 0.0 for j in range(4)] for i in range(4)]
        a[col], a[pivot] = a[pivot], a[col]
        p = a[col][col]
        a[col] = [v / p for v in a[col]]
        for r in range(4):
            if r != col:
                f = a[r][col]
                a[r] = [v - f * w for v, w in zip(a[r], a[col])]
    return [row[4:] for row in a]


def ue_quat_from_matrix(m):
    """FQuat(const FMatrix&) (a shipping build: no unit-axes check)."""
    if any(all(abs(v) <= KINDA_SMALL_NUMBER for v in m[r][:3]) for r in range(3)):
        return (0.0, 0.0, 0.0, 1.0)
    tr = m[0][0] + m[1][1] + m[2][2]
    if tr > 0:
        inv_s = 1 / math.sqrt(tr + 1)
        s = 0.5 * inv_s
        return ((m[1][2] - m[2][1]) * s, (m[2][0] - m[0][2]) * s, (m[0][1] - m[1][0]) * s, 0.5 / inv_s)
    i = 0
    if m[1][1] > m[0][0]:
        i = 1
    if m[2][2] > m[i][i]:
        i = 2
    j, k = (1, 2, 0)[i], (1, 2, 0)[(1, 2, 0)[i]]
    s = m[i][i] - m[j][j] - m[k][k] + 1
    inv_s = 1 / math.sqrt(s)
    qt = [0.0] * 4
    qt[i] = 0.5 / inv_s
    s = 0.5 * inv_s
    qt[3] = (m[j][k] - m[k][j]) * s
    qt[j] = (m[i][j] + m[j][i]) * s
    qt[k] = (m[i][k] + m[k][i]) * s
    return tuple(qt)


def ue_construct(am, bm, desired) -> Transform:
    """FTransform::ConstructTransformFromMatrixWithDesiredScale(A, B, DesiredScale)."""
    m = ue_mat_mul(am, bm)
    for r in range(3):
        sq = m[r][0] ** 2 + m[r][1] ** 2 + m[r][2] ** 2
        f = 1 / math.sqrt(sq) if sq - SMALL_NUMBER >= 0 else 1.0
        sign = 1.0 if desired[r] >= 0 else -1.0
        m[r] = [m[r][0] * f * sign, m[r][1] * f * sign, m[r][2] * f * sign, m[r][3]]
    q = ue_quat_from_matrix(m)
    n = math.sqrt(sum(v * v for v in q))
    q = tuple(v / n for v in q) if n * n >= SMALL_NUMBER else (0.0, 0.0, 0.0, 1.0)
    return (q, (m[3][0], m[3][1], m[3][2]), tuple(desired))


def ue_multiply(local: Transform, parent: Transform) -> Transform:
    """FTransform::Multiply(local, parent) on either path: how the engine composes a child's component space."""
    if not (_negative(local[2]) or _negative(parent[2])):
        return compose(local, parent)
    return ue_construct(ue_matrix(local), ue_matrix(parent), tuple(a * b for a, b in zip(local[2], parent[2])))


def ue_relative(child: Transform, parent: Transform) -> Transform:
    """FTransform::GetRelativeTransform on either path (its parent rotation normalized)."""
    if not (_negative(child[2]) or _negative(parent[2])):
        return relative(child, parent)
    recip = tuple(0.0 if abs(s) <= SMALL_NUMBER else 1.0 / s for s in parent[2])
    return ue_construct(ue_matrix(child), ue_mat_inverse(ue_matrix(parent)), tuple(c * r for c, r in zip(child[2], recip)))


def quat_multiply(a, b):
    ax, ay, az, aw = a
    bx, by, bz, bw = b
    return (aw * bx + ax * bw + ay * bz - az * by, aw * by - ax * bz + ay * bw + az * bx,
            aw * bz + ax * by - ay * bx + az * bw, aw * bw - ax * bx - ay * by - az * bz)


def quat_rotate(q, v):
    """UE's FQuat::RotateVector: t = 2 (q.xyz x v), v' = v + w t + q.xyz x t."""
    x, y, z, w = q
    tx, ty, tz = 2 * (y * v[2] - z * v[1]), 2 * (z * v[0] - x * v[2]), 2 * (x * v[1] - y * v[0])
    return (v[0] + w * tx + (y * tz - z * ty), v[1] + w * ty + (z * tx - x * tz), v[2] + w * tz + (x * ty - y * tx))


def quat_from_axis_angle(axis, degrees: float):
    x, y, z = axis
    n = math.sqrt(x * x + y * y + z * z)
    half = math.radians(degrees) / 2
    s = math.sin(half) / n
    return (x * s, y * s, z * s, math.cos(half))


def quat_error_deg(a, b) -> float:
    """The angle between two rotations from their normalized quaternions: float32 data is never exactly unit length,
    which quat_angle_deg's acos reads as up to 0.05 degrees even for the same rotation."""
    na = math.sqrt(sum(x * x for x in a))
    nb = math.sqrt(sum(x * x for x in b))
    dot = min(1.0, abs(sum(p * q for p, q in zip(a, b))) / (na * nb))
    return math.degrees(2 * math.atan2(math.sqrt(max(0.0, 1.0 - dot * dot)), dot))


def quat_angle_deg(a, b) -> float:
    dot = abs(sum(p * q for p, q in zip(a, b)))
    return math.degrees(2 * math.acos(min(1.0, dot)))
