// The Lua globals of SBCoopNet.dll, by feature. They are free functions because UE4SS registers plain
// function pointers (framework idiom, structure rule 3); the state behind them lives in the classes of
// module_state.hpp. module.cpp's kBindings table names every one.
#pragma once

#include "ue4ss_lua.hpp"

namespace sbcoop::lua
{
    using RC::LuaMadeSimple::Lua;

    // lua_net_bindings.cpp: the relay host and the connection (1.1.0 and 1.2.0 phase 1).
    int version(const Lua& lua);
    int host_start(const Lua& lua);
    int host_stop(const Lua& lua);
    int host_close(const Lua& lua);
    int host_info(const Lua& lua);
    int connect(const Lua& lua);
    int disconnect(const Lua& lua);
    int state(const Lua& lua);
    int send(const Lua& lua);
    int poll(const Lua& lua);
    int stats(const Lua& lua);
    int now(const Lua& lua);

    // lua_invite_bindings.cpp: invite joining (spec 1.2.0 section 9).
    int configure(const Lua& lua);
    int random_hex(const Lua& lua);
    int host_poll(const Lua& lua);
    int host_invite(const Lua& lua);
    int host_accept(const Lua& lua);
    int host_allow(const Lua& lua);
    int host_forget(const Lua& lua);
    int host_network(const Lua& lua);
    int net_check(const Lua& lua);
    int net_check_result(const Lua& lua);
    int connect_code(const Lua& lua);
    int client_info(const Lua& lua);
    int read_code(const Lua& lua);
    int copy_text(const Lua& lua);
    int paste_text(const Lua& lua);
    int clipboard_watch(const Lua& lua);
    int clipboard_reply(const Lua& lua);

    // lua_freeze_bindings.cpp: the freeze recorder (freeze_recorder.hpp) and the game thread check (game_thread.hpp).
    int freeze_watch(const Lua& lua);
    int beat(const Lua& lua);
    int on_game_thread(const Lua& lua);

    // lua_pose_bindings.cpp: pose transfer (SBPose_*) and the object print (object_print.hpp).
    int find_arrays(const Lua& lua);
    int read_bone(const Lua& lua);
    int encode(const Lua& lua);
    int reset_encoder(const Lua& lua);
    int decode(const Lua& lua);
    int set_remap(const Lua& lua);
    int apply(const Lua& lua);
    int forget(const Lua& lua);
    int object_print(const Lua& lua);
    int apply_delayed(const Lua& lua); // 1.2.22: the pose a delay behind, on the puppet root's timeline
    // the finished pose (1.2.16): what a skeletal mesh component draws, not its mid-frame local array
    int read_int32(const Lua& lua);
    int set_parents(const Lua& lua);
    int encode_finished(const Lua& lua);
    int check_finished(const Lua& lua);
    int read_finished_bone(const Lua& lua);

    // lua_travel_bindings.cpp: the cross-level travel dry run (travel_probe.hpp, 1.2.21): reads only.
    int travel_probe(const Lua& lua);

    // lua_sound_bindings.cpp: sound sharing's sending side (sound_tap.hpp, 1.2.24)
    int sound_install(const Lua& lua);
    int sound_set_mine(const Lua& lua);
    int sound_take(const Lua& lua);
    int sound_stats(const Lua& lua);

    // lua_perf_bindings.cpp: the performance log (perf_recorder.hpp, 1.3.0)
    int perf_start(const Lua& lua);
    int perf_stop(const Lua& lua);
    int perf_active(const Lua& lua);
    int perf_frame(const Lua& lua);
    int perf_begin(const Lua& lua);
    int perf_end(const Lua& lua);
    int perf_note(const Lua& lua);
    int perf_lua_kb(const Lua& lua);
} // namespace sbcoop::lua
