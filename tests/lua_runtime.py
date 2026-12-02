"""Runs Lua files in Lua 5.4.4 (native/build/lua_test/lua54_test.dll, the version UE4SS embeds)."""
from __future__ import annotations

import ctypes
from pathlib import Path
from typing import Optional, Tuple

ROOT = Path(__file__).resolve().parent.parent
DLL_PATH = ROOT / "native" / "build" / "lua_test" / "lua54_test.dll"
LUA_MULTRET = -1


class LuaRuntime:
    """One lua_State with the standard libraries, driven through the C API."""

    _dll: Optional[ctypes.CDLL] = None

    @classmethod
    def available(cls) -> bool:
        return DLL_PATH.exists()

    @classmethod
    def _lib(cls) -> ctypes.CDLL:
        if cls._dll is None:
            dll = ctypes.CDLL(str(DLL_PATH))
            c = ctypes
            dll.luaL_newstate.restype = c.c_void_p
            dll.luaL_openlibs.argtypes = [c.c_void_p]
            dll.luaL_loadstring.argtypes = [c.c_void_p, c.c_char_p]
            dll.luaL_loadfilex.argtypes = [c.c_void_p, c.c_char_p, c.c_char_p]
            dll.lua_pcallk.argtypes = [c.c_void_p, c.c_int, c.c_int, c.c_int, c.c_void_p, c.c_void_p]
            dll.lua_tolstring.argtypes = [c.c_void_p, c.c_int, c.POINTER(c.c_size_t)]
            dll.lua_tolstring.restype = c.c_void_p
            dll.lua_settop.argtypes = [c.c_void_p, c.c_int]
            dll.lua_gettop.argtypes = [c.c_void_p]
            dll.lua_close.argtypes = [c.c_void_p]
            cls._dll = dll
        return cls._dll

    def __init__(self) -> None:
        self._lua = self._lib()
        self._state = self._lua.luaL_newstate()
        self._lua.luaL_openlibs(self._state)

    def _top_string(self) -> str:
        size = ctypes.c_size_t(0)
        ptr = self._lua.lua_tolstring(self._state, -1, ctypes.byref(size))
        return ctypes.string_at(ptr, size.value).decode("utf-8", "replace") if ptr else ""

    def run(self, code: str) -> Tuple[bool, str]:
        """Runs a chunk; returns (ok, first result as text or the error message)."""
        lua = self._lua
        lua.lua_settop(self._state, 0)
        if lua.luaL_loadstring(self._state, code.encode("utf-8")) != 0:
            return False, self._top_string()
        if lua.lua_pcallk(self._state, 0, 1, 0, None, None) != 0:
            return False, self._top_string()
        return True, self._top_string()

    def close(self) -> None:
        if self._state:
            self._lua.lua_close(self._state)
            self._state = None


def lua_string(text: str) -> str:
    """A Lua long-bracket literal for any text."""
    level = 0
    while ("]" + "=" * level + "]") in text:
        level += 1
    eq = "=" * level
    return "[" + eq + "[" + text + "]" + eq + "]"
