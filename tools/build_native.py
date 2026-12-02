"""Builds native/build/SBCoopNet.dll with MSVC, without vcvars or any .bat/.cmd/.ps1 script.

    python tools/build_native.py            # build (generates native/UE4SS.def on first run)
    python tools/build_native.py --regen-def --ue4ss "<path to UE4SS.dll>"

The DLL links against the RC::LuaMadeSimple::Lua methods that UE4SS.dll exports. native/UE4SS.def
lists exactly the symbols the module imports; it is generated once from a real UE4SS.dll (v3.0.x)
and committed, so a build does not need the game installed.
"""
from __future__ import annotations

import argparse
import glob
import os
import re
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
NATIVE = ROOT / "native"
SRC = NATIVE / "src"
BUILD = NATIVE / "build"
DEF_FILE = NATIVE / "UE4SS.def"
DEFAULT_UE4SS = Path(r"C:\Program Files (x86)\Steam\steamapps\common\StellarBlade\SB\Binaries\Win64\ue4ss\UE4SS.dll")

# Methods of RC::LuaMadeSimple::Lua that native/src/ue4ss_lua.hpp declares.
WANTED = [
    r"^\?\?0Lua@LuaMadeSimple@RC@@QEAA@PEAUlua_State@@@Z$",
    r"^\?\?1Lua@LuaMadeSimple@RC@@QEAA@XZ$",
    r"^\?register_function@Lua@LuaMadeSimple@RC@@",
    r"^\?(get_stack_size|discard_value|set_nil|is_nil|is_string|get_string|set_string|is_integer|get_integer|"
    r"set_integer|is_number|get_number|set_number|is_bool|get_bool|set_bool)@Lua@LuaMadeSimple@RC@@QEBA",
]
SOURCES = ["module.cpp", "module_state.cpp", "c_test_api.cpp", "relay_host.cpp", "handshake_cookie.cpp", "relay_rules.cpp",
           "udp_link.cpp", "net_client.cpp", "bone_array.cpp",
           "pose_quant.cpp", "pose_codec.cpp", "pose_track.cpp", "pose_registry.cpp",
           # 1.2.0 invite joining: the socket-free cores (RelayHost and NetClient drive them)
           "endpoint.cpp", "hmac.cpp", "secure_random.cpp", "stun.cpp", "nat_flags.cpp", "invite_code.cpp",
           "stun_probe.cpp", "network_check.cpp", "mapping_monitor.cpp", "admission.cpp", "punch_scheduler.cpp",
           "host_events.cpp", "host_invites.cpp", "host_gate.cpp", "punch_dialer.cpp",
           # 1.2.0 wiring: the host's session and links, the dials, settings, adapters, STUN names, clipboard
           "udp_socket.cpp", "net_config.cpp", "adapter_source.cpp", "server_resolver.cpp",
           "relay_peer.cpp", "peer_table.cpp", "host_session.cpp", "guarded_session.cpp",
           "frame_queues.cpp", "dial_report.cpp", "client_link.cpp", "address_dial.cpp", "code_dial.cpp",
           "socket_net_check.cpp", "net_check_router.cpp", "windows_clipboard.cpp", "clipboard_worker.cpp",
           "clipboard_watch.cpp",
           "lua_net_bindings.cpp", "lua_invite_bindings.cpp", "lua_pose_bindings.cpp", "c_test_invite_api.cpp",
           "c_test_clipboard_api.cpp",
           # the freeze recorder (SBNet_FreezeWatch, SBNet_Beat) and the game thread check (SBNet_OnGameThread)
           "freeze_recorder.cpp", "lua_freeze_bindings.cpp", "c_test_freeze_api.cpp", "game_thread.cpp",
           # 1.2.12: whether a kept engine object is still the same live one (SBPose_ObjectPrint)
           "object_print.cpp", "travel_probe.cpp", "lua_travel_bindings.cpp", "c_test_travel_api.cpp",
           # 1.2.24: sound sharing's sending side
           "sound_tap.cpp", "lua_sound_bindings.cpp", "c_test_sound_api.cpp",
           # 1.3.0: the performance log (SBPerf_*)
           "perf_recorder.cpp", "lua_perf_bindings.cpp", "c_test_perf_api.cpp",
           # 1.2.16: the finished pose turned from component space into each bone's parent space
           "pose_space.cpp"]
# Windows system libraries only (spec: bcrypt for HMAC-SHA256 and BCryptGenRandom, iphlpapi for the
# adapter subnets, user32 for the clipboard's message-only window; ntdll for the freeze recorder's NtCreateFile,
# which makes its file without allocating, and the thread names).
SYSTEM_LIBS = ["ws2_32.lib", "bcrypt.lib", "iphlpapi.lib", "user32.lib", "ntdll.lib"]
PDB = BUILD / "SBCoopNet.pdb"  # stays on this PC (git-ignored, never packaged): resolves our frames in freeze.txt


class Toolchain:
    """Locates cl.exe/link.exe/lib.exe and the Windows SDK, and builds the process environment."""

    def __init__(self) -> None:
        self.msvc = self._find_msvc()
        self.sdk_root, self.sdk_version = self._find_sdk()

    @staticmethod
    def _find_msvc() -> Path:
        patterns = [
            r"C:\Program Files\Microsoft Visual Studio\2022\*\VC\Tools\MSVC\*",
            r"C:\Program Files\Microsoft Visual Studio\18\*\VC\Tools\MSVC\*",
            r"C:\Program Files (x86)\Microsoft Visual Studio\2019\*\VC\Tools\MSVC\*",
        ]
        for pattern in patterns:
            found = sorted(p for p in glob.glob(pattern) if (Path(p) / "bin/Hostx64/x64/cl.exe").exists())
            if found:
                return Path(found[-1])
        raise SystemExit("MSVC (Visual Studio C++ build tools) not found")

    @staticmethod
    def _find_sdk():
        root = Path(r"C:\Program Files (x86)\Windows Kits\10")
        versions = sorted(p.name for p in (root / "Include").glob("10.*") if (p / "um" / "windows.h").exists())
        if not versions:
            raise SystemExit("Windows 10/11 SDK not found")
        return root, versions[-1]

    def tool(self, name: str) -> str:
        return str(self.msvc / "bin/Hostx64/x64" / name)

    def env(self) -> dict:
        sdk_inc = self.sdk_root / "Include" / self.sdk_version
        sdk_lib = self.sdk_root / "Lib" / self.sdk_version
        env = dict(os.environ)
        env["INCLUDE"] = ";".join(str(p) for p in [
            self.msvc / "include", sdk_inc / "ucrt", sdk_inc / "um", sdk_inc / "shared"])
        env["LIB"] = ";".join(str(p) for p in [
            self.msvc / "lib/x64", sdk_lib / "ucrt/x64", sdk_lib / "um/x64"])
        env["PATH"] = str(self.msvc / "bin/Hostx64/x64") + os.pathsep + env.get("PATH", "")
        return env


def read_exports(dll: Path):
    import pefile  # dev-only dependency
    pe = pefile.PE(str(dll), fast_load=True)
    pe.parse_data_directories(directories=[pefile.DIRECTORY_ENTRY["IMAGE_DIRECTORY_ENTRY_EXPORT"]])
    return [s.name.decode() for s in pe.DIRECTORY_ENTRY_EXPORT.symbols if s.name]


def generate_def(dll: Path) -> None:
    names = [n for n in read_exports(dll) if any(re.search(w, n) for w in WANTED)]
    if len(names) != 19:
        raise SystemExit("expected 19 LuaMadeSimple exports, matched %d in %s; is it UE4SS v3?" % (len(names), dll))
    DEF_FILE.write_text("LIBRARY UE4SS.dll\nEXPORTS\n" + "".join("    %s\n" % n for n in sorted(names)), encoding="ascii")
    print("wrote %s (%d symbols)" % (DEF_FILE, len(names)))


def run(cmd, env, cwd) -> None:
    print(">", " ".join(Path(c).name if i == 0 else c for i, c in enumerate(cmd)))
    result = subprocess.run(cmd, env=env, cwd=str(cwd), capture_output=True, text=True)
    out = (result.stdout + result.stderr).strip()
    if out:
        print(out)
    if result.returncode != 0:
        raise SystemExit("build step failed (%d)" % result.returncode)


def build(toolchain: Toolchain) -> Path:
    BUILD.mkdir(parents=True, exist_ok=True)
    env = toolchain.env()
    run([toolchain.tool("lib.exe"), "/nologo", "/machine:x64", "/def:" + str(DEF_FILE),
         "/out:" + str(BUILD / "UE4SS.lib")], env, BUILD)
    # /Zi and /DEBUG: a PDB for our own frames (the code is optimised the same; /DEBUG would turn /OPT:REF and
    # /OPT:ICF off, so both are named). /PDBALTPATH keeps only the PDB's file name in the DLL, not this PC's folders.
    cl = [toolchain.tool("cl.exe"), "/nologo", "/std:c++20", "/O2", "/MT", "/EHsc", "/W4", "/WX", "/permissive-",
          "/wd4324", "/DNDEBUG", "/D_WIN32_WINNT=0x0A00", "/utf-8", "/Zi", "/LD"]
    cl += [str(SRC / s) for s in SOURCES]
    cl += ["/Fe:" + str(BUILD / "SBCoopNet.dll"), "/link", "/NOLOGO", "/DLL", "/DEBUG", "/PDB:" + str(PDB),
           "/PDBALTPATH:%_PDB%", "/OPT:REF", "/OPT:ICF",
           str(BUILD / "UE4SS.lib")] + SYSTEM_LIBS + ["delayimp.lib", "/DELAYLOAD:UE4SS.dll"]
    run(cl, env, BUILD)
    dll = BUILD / "SBCoopNet.dll"
    print("built", dll, dll.stat().st_size, "bytes, symbols in", PDB)
    return dll


def build_lua_test(toolchain: Toolchain) -> Path:
    """Dev-only: Lua 5.4.4 (the version UE4SS embeds) as a DLL, so tests can run the mod's Lua."""
    lua = ROOT / "tools" / "lua54"
    out = BUILD / "lua_test"
    out.mkdir(parents=True, exist_ok=True)
    cl = [toolchain.tool("cl.exe"), "/nologo", "/O2", "/MT", "/W3", "/DLUA_BUILD_AS_DLL", "/DNDEBUG", "/LD",
          "/I" + str(lua / "include")]
    cl += sorted(str(c) for c in (lua / "src").glob("*.c"))
    cl += ["/Fe:" + str(out / "lua54_test.dll"), "/link", "/NOLOGO", "/DLL"]
    run(cl, toolchain.env(), out)
    return out / "lua54_test.dll"


def main(argv=None) -> None:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--regen-def", action="store_true", help="regenerate native/UE4SS.def from a UE4SS.dll")
    parser.add_argument("--ue4ss", type=Path, default=DEFAULT_UE4SS, help="path to UE4SS.dll for --regen-def")
    parser.add_argument("--no-lua-test", action="store_true", help="skip the dev-only Lua test runtime")
    args = parser.parse_args(argv)
    if args.regen_def or not DEF_FILE.exists():
        generate_def(args.ue4ss)
    toolchain = Toolchain()
    build(toolchain)
    if not args.no_lua_test:
        if (ROOT / "tools" / "lua54" / "src").is_dir():
            build_lua_test(toolchain)
        else:
            print("tools/lua54 not present: skipping the dev-only Lua test runtime")


if __name__ == "__main__":
    sys.exit(main())
