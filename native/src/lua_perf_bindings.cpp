// SBPerf_* (1.3.0): the performance recorder (perf_recorder.hpp) for Lua's PerfLog. SBPerf_Frame, SBPerf_Begin,
// SBPerf_End, SBPerf_Note and SBPerf_LuaKB run on the game thread every frame, so they read their arguments in place
// (no std::string) and return at once while no recording runs; the recorder neither allocates nor waits in them.
#include "lua_args.hpp"
#include "lua_bindings.hpp"
#include "module_state.hpp"

namespace sbcoop::lua
{
    namespace
    {
        // The section number argument (1-8), read without allocating; 0 for anything else.
        int section_of(const Lua& lua)
        {
            if (lua.get_stack_size() < 1) return 0;
            if (lua.is_integer()) return static_cast<int>(lua.get_integer());
            if (lua.is_number()) return static_cast<int>(lua.get_number());
            return 0;
        }
    } // namespace

    // SBPerf_Start(path, headerText[, seconds]) -> true | nil, why. Writes `path` (Mods/SBCoop/perflog.txt), emptied
    // first. With seconds (1 to 86400; 1.3.0 review) the writer thread stops the recording by itself when they are over,
    // whether frames come or not; without them (older callers) it has no deadline.
    int perf_start(const Lua& lua)
    {
        LuaArgs args(lua);
        const std::string path = args.text(1024);
        const std::string header = args.text(1024);
        const double seconds = args.number(0.0);
        std::string why;
        if (sbcoop::perf_start(path, header, why))
        {
            shared_perf_recorder().stop_after(seconds); // anything but 1 s to a day: no deadline
            lua.set_bool(true);
            return 1;
        }
        lua.set_nil();
        push_text(lua, why);
        return 2;
    }

    // SBPerf_Stop(): the calls stop at once; the writer thread ends the file. No result.
    int perf_stop(const Lua&)
    {
        shared_perf_recorder().stop();
        return 0;
    }

    // SBPerf_Active() -> whether a recording runs (false once stopped or at the size cap).
    int perf_active(const Lua& lua)
    {
        lua.set_bool(shared_perf_recorder().active());
        return 1;
    }

    // SBPerf_Frame(): the first thing in onFrame. No result.
    int perf_frame(const Lua&)
    {
        shared_perf_recorder().frame();
        return 0;
    }

    // SBPerf_Begin(section 1-8) / SBPerf_End(section). No result.
    int perf_begin(const Lua& lua)
    {
        PerfRecorder& recorder = shared_perf_recorder();
        if (recorder.active()) recorder.begin(section_of(lua));
        return 0;
    }

    int perf_end(const Lua& lua)
    {
        PerfRecorder& recorder = shared_perf_recorder();
        if (recorder.active()) recorder.end(section_of(lua));
        return 0;
    }

    // SBPerf_Note(text): tags the current frame (up to 80 bytes kept). No result.
    int perf_note(const Lua& lua)
    {
        PerfRecorder& recorder = shared_perf_recorder();
        if (!recorder.active() || lua.get_stack_size() < 1 || !lua.is_string()) return 0;
        // the view stays valid for this call: the caller still holds the string, and nothing here runs Lua
        recorder.note(lua.get_string());
        return 0;
    }

    // SBPerf_LuaKB(kb): the Lua heap (collectgarbage("count")), once a second. No result.
    int perf_lua_kb(const Lua& lua)
    {
        PerfRecorder& recorder = shared_perf_recorder();
        if (!recorder.active() || lua.get_stack_size() < 1 || !lua.is_number()) return 0;
        recorder.lua_kb(lua.get_number());
        return 0;
    }
} // namespace sbcoop::lua
