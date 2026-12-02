// SBCoopNet.dll's Lua surface: networking (SBNet_*) and pose transfer (SBPose_*) for the SBCoop
// UE4SS mod. Loaded from Lua with package.loadlib(path, "luaopen_SBCoopNet"), which registers the
// globals listed in kBindings. UE4SS.dll is delay-loaded, so tests can load this exact binary
// through its C surface (c_test_api.cpp) without UE4SS.
// The bindings themselves live by feature in lua_net_bindings.cpp, lua_invite_bindings.cpp and
// lua_pose_bindings.cpp (free functions, as UE4SS registers plain function pointers).
#include "lua_bindings.hpp"
#include "module_state.hpp"

#include <string>
#include <utility>

namespace
{
    using RC::LuaMadeSimple::Lua;
    namespace bind = sbcoop::lua;

    // Every global register_all() sets. lua_global_names() lists the same table for the tests, which
    // check that each SBNet_*/SBPose_* name the mod's Lua calls is here.
    constexpr std::pair<const char*, Lua::LuaFunction> kBindings[] = {
        {"SBNet_Version", &bind::version},
        {"SBNet_HostStart", &bind::host_start},
        {"SBNet_HostStop", &bind::host_stop},
        {"SBNet_HostClose", &bind::host_close},
        {"SBNet_HostInfo", &bind::host_info},
        {"SBNet_Connect", &bind::connect},
        {"SBNet_Disconnect", &bind::disconnect},
        {"SBNet_State", &bind::state},
        {"SBNet_Send", &bind::send},
        {"SBNet_Poll", &bind::poll},
        {"SBNet_Stats", &bind::stats},
        {"SBNet_Now", &bind::now},
        // 1.2.0 invite joining (spec section 9)
        {"SBNet_Configure", &bind::configure},
        {"SBNet_RandomHex", &bind::random_hex},
        {"SBNet_HostPoll", &bind::host_poll},
        {"SBNet_HostInvite", &bind::host_invite},
        {"SBNet_HostAccept", &bind::host_accept},
        {"SBNet_HostAllow", &bind::host_allow},
        {"SBNet_HostForget", &bind::host_forget},
        {"SBNet_HostNetwork", &bind::host_network},
        {"SBNet_NetCheck", &bind::net_check},
        {"SBNet_NetCheckResult", &bind::net_check_result},
        {"SBNet_ConnectCode", &bind::connect_code},
        {"SBNet_ClientInfo", &bind::client_info},
        {"SBNet_ReadCode", &bind::read_code},
        {"SBNet_CopyText", &bind::copy_text},
        {"SBNet_PasteText", &bind::paste_text},
        {"SBNet_ClipboardWatch", &bind::clipboard_watch}, // auto-accept (spec section 7)
        {"SBNet_ClipboardReply", &bind::clipboard_reply},
        // the freeze recorder: where the game thread is stuck when the game freezes
        {"SBNet_FreezeWatch", &bind::freeze_watch},
        {"SBNet_Beat", &bind::beat},
        {"SBNet_OnGameThread", &bind::on_game_thread}, // the tick runs only on the game thread (1.2.4)
        // pose transfer
        {"SBPose_FindArrays", &bind::find_arrays},
        {"SBPose_ReadBone", &bind::read_bone},
        {"SBPose_Encode", &bind::encode},
        {"SBPose_ResetEncoder", &bind::reset_encoder},
        {"SBPose_Decode", &bind::decode},
        {"SBPose_SetRemap", &bind::set_remap},
        {"SBPose_Apply", &bind::apply},
        {"SBPose_ApplyDelayed", &bind::apply_delayed}, // 1.2.22: one timeline for the puppet's root and skeleton
        {"SBPose_Forget", &bind::forget},
        // whether a kept engine object is still the same live one (1.2.12: UObjects:hold/live)
        {"SBPose_ObjectPrint", &bind::object_print},
        // the pose a skeletal mesh component has finished and draws, sent instead of its mid-frame local array (1.2.16)
        {"SBPose_ReadInt32", &bind::read_int32},
        {"SBPose_SetParents", &bind::set_parents},
        {"SBPose_EncodeFinished", &bind::encode_finished},
        {"SBPose_CheckFinished", &bind::check_finished},
        {"SBPose_ReadFinishedBone", &bind::read_finished_bone},
        // the cross-level travel dry run (1.2.21): reads the game's travel state, calls nothing
        {"SBTravel_Probe", &bind::travel_probe},
        // sound sharing (1.2.24): the sounds the game starts on your character
        {"SBSound_Install", &bind::sound_install},
        {"SBSound_SetMine", &bind::sound_set_mine},
        {"SBSound_Take", &bind::sound_take},
        {"SBSound_Stats", &bind::sound_stats},
        // the performance log (1.3.0): frame times, the mod's share by section, the system's state
        {"SBPerf_Start", &bind::perf_start},
        {"SBPerf_Stop", &bind::perf_stop},
        {"SBPerf_Active", &bind::perf_active},
        {"SBPerf_Frame", &bind::perf_frame},
        {"SBPerf_Begin", &bind::perf_begin},
        {"SBPerf_End", &bind::perf_end},
        {"SBPerf_Note", &bind::perf_note},
        {"SBPerf_LuaKB", &bind::perf_lua_kb},
    };

    void register_all(const Lua& lua)
    {
        for (const auto& [name, fn] : kBindings) lua.register_function(name, fn);
    }
} // namespace

namespace sbcoop
{
    std::string lua_global_names()
    {
        std::string out;
        for (const auto& binding : kBindings)
        {
            if (!out.empty()) out.push_back(',');
            out += binding.first;
        }
        return out;
    }
} // namespace sbcoop

extern "C" __declspec(dllexport) int luaopen_SBCoopNet(lua_State* state)
{
    Lua lua(state);
    register_all(lua);
    return 0;
}
