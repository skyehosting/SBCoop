"""Runs the mod's Lua (mod/SBCoop/Scripts) under Lua 5.4.4 against fake UE4SS (tests/lua/*)."""
from __future__ import annotations

import unittest
from pathlib import Path

from tests.lua_runtime import LuaRuntime, lua_string

ROOT = Path(__file__).resolve().parent.parent
SCRIPTS = (ROOT / "mod" / "SBCoop" / "Scripts").as_posix() + "/"
LUA_TESTS = (ROOT / "tests" / "lua").as_posix() + "/"


def run_lua_file(name: str) -> str:
    runtime = LuaRuntime()
    try:
        prelude = (
            "package.path = %s .. '?.lua;' .. %s .. '?.lua;' .. package.path\n"
            "SBCOOP_MOD_SCRIPTS = %s\n"
            "local runner = dofile(%s .. 'runner.lua')\n"
            "dofile(%s .. %s)\n"
            "return run_all()\n"
        ) % (lua_string(SCRIPTS), lua_string(LUA_TESTS), lua_string(SCRIPTS), lua_string(LUA_TESTS),
             lua_string(LUA_TESTS), lua_string(name))
        ok, report = runtime.run(prelude)
        return report if ok else "FAIL load\n" + report
    finally:
        runtime.close()


@unittest.skipUnless(LuaRuntime.available(), "Lua test runtime not built (python tools/build_native.py)")
class LuaModTest(unittest.TestCase):
    def check(self, name: str) -> None:
        report = run_lua_file(name)
        self.assertTrue(report.startswith("PASS"), "\n" + report)

    def test_pure_modules(self):
        self.check("test_pure.lua")

    def test_sessions_end_to_end(self):
        self.check("test_session.lua")

    def test_units(self):
        self.check("test_units.lua")

    def test_main_entry_point(self):
        self.check("test_main.lua")

    def test_freeze_breadcrumbs(self):
        self.check("test_freeze.lua")

    def test_perf_look(self):
        self.check("test_perf_look.lua")

    def test_perf_pose(self):
        self.check("test_perf_pose.lua")

    def test_perf_capture(self):
        self.check("test_perf_capture.lua")

    def test_perf_tick(self):
        self.check("test_perf_tick.lua")

    def test_perf_copies(self):
        self.check("test_perf_copies.lua")

    def test_enemy_stream(self):
        self.check("test_enemy_stream.lua")

    def test_enemy_watch(self):
        self.check("test_enemy_watch.lua")

    def test_perf_lua(self):
        self.check("test_perf_lua.lua")

    def test_enemy_probe2(self):
        self.check("test_enemy_probe2.lua")


if __name__ == "__main__":
    unittest.main()
