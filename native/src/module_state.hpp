// The DLL's process-lifetime objects, shared by the Lua bindings (module.cpp and the lua_*_bindings.cpp
// files) and the C test surface (c_test_api.cpp, c_test_invite_api.cpp). Deliberately never destroyed: a
// thread or socket torn down from DLL unload or process exit would run under the loader lock, and the OS
// reclaims everything anyway. Each is made at its first use, with the others it depends on.
#pragma once

#include "adapter_source.hpp"
#include "clipboard_worker.hpp"
#include "freeze_recorder.hpp"
#include "net_check_router.hpp"
#include "net_client.hpp"
#include "net_config.hpp"
#include "perf_recorder.hpp"
#include "pose_registry.hpp"
#include "relay_host.hpp"
#include "server_resolver.hpp"
#include "socket_net_check.hpp"

#include <string>
#include <string_view>

namespace sbcoop
{
    constexpr const char* kModuleVersion = "SBCoopNet 1.3.0";

    NetConfig& shared_config();
    AdapterSource& shared_adapters();
    ServerResolver& shared_resolver();
    RelayHost& shared_relay_host();
    NetClient& shared_net_client();
    NetCheckRouter& shared_netcheck();
    ClipboardWorker& shared_clipboard();
    PoseRegistry& shared_poses();
    FreezeRecorder& shared_freeze_recorder();
    PerfRecorder& shared_perf_recorder(); // 1.3.0: SBPerf_*

    // SBNet_Configure: the setting is kept for the next host start or dial, and coop_admission also
    // applies at once to a session being hosted. False with the reason.
    bool configure(std::string_view key, std::string_view value, std::string& error);

    // SBNet_FreezeWatch: the DLL's freeze recorder starts writing `path` (once it runs, later calls change nothing).
    bool freeze_watch(std::string_view path, std::string_view mod_version);
    // The line naming the versions at the top of every freeze record: "SBCoop <mod_version>, SBCoopNet <x.y.z>".
    std::string freeze_about(std::string_view mod_version);

    // SBPerf_Start (1.3.0): the DLL's performance recorder starts writing `path`, headed by "<header> | SBCoopNet <x.y.z>".
    // False with the reason.
    bool perf_start(std::string_view path, std::string_view header, std::string& why);

    // The names luaopen_SBCoopNet registers, comma-separated (module.cpp; exported by c_test_api.cpp).
    std::string lua_global_names();
} // namespace sbcoop
