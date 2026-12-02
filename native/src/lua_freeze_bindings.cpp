// SBNet_FreezeWatch and SBNet_Beat: the freeze recorder (freeze_recorder.hpp). SBNet_Beat runs many times a frame on
// the game thread, so it reads its text in place (no std::string) and the recorder neither allocates nor waits.
// SBNet_OnGameThread: whether the caller is the game thread (game_thread.hpp), asked first by every tick.
#include "game_thread.hpp"
#include "lua_args.hpp"
#include "lua_bindings.hpp"
#include "module_state.hpp"

namespace sbcoop::lua
{
    // SBNet_FreezeWatch(path, modVersion) -> ok. From the first beat on, a game thread silent for 5 s is recorded to
    // `path` (Mods/SBCoop/freeze.txt). Once it runs, later calls change nothing (and say true).
    int freeze_watch(const Lua& lua)
    {
        LuaArgs args(lua);
        const std::string path = args.text(1024);
        const std::string mod_version = args.text(64);
        lua.set_bool(sbcoop::freeze_watch(path, mod_version));
        return 1;
    }

    // SBNet_Beat(step): the game thread is at `step` (a short text; up to 63 bytes are kept). No result.
    int beat(const Lua& lua)
    {
        if (lua.get_stack_size() < 1) return 0;
        if (!lua.is_string())
        {
            lua.discard_value();
            return 0;
        }
        // the view stays valid for this call: the caller still holds the string, and nothing here runs Lua
        shared_freeze_recorder().beat(lua.get_string());
        return 0;
    }

    // SBNet_OnGameThread() -> whether the calling thread is the game thread (the process's first thread). UE4SS runs an
    // ExecuteInGameThread callback inside the next ProcessEvent call on whichever thread makes it, animation workers
    // included, so the mod's tick asks before it touches the engine. True when the game thread cannot be found.
    int on_game_thread(const Lua& lua)
    {
        lua.set_bool(sbcoop::on_game_thread());
        return 1;
    }
} // namespace sbcoop::lua
