// SBNet_* of the relay host and the connection (1.1.0, 1.2.0 phase 1, and the host name of 1.2.0).
#include "lua_args.hpp"
#include "lua_bindings.hpp"
#include "module_state.hpp"

#include <chrono>

namespace sbcoop::lua
{
    int version(const Lua& lua)
    {
        push_text(lua, sbcoop::kModuleVersion);
        return 1;
    }

    // SBNet_HostStart(port, maxClients, hostName) -> ok, error. hostName names the session in its welcome
    // ("<hostName>'s game"); an older mod that passes none gets the 1.1.0 welcome.
    int host_start(const Lua& lua)
    {
        LuaArgs args(lua);
        const uint16_t port = to_port(args.integer(sbcoop::kDefaultPort));
        const int max_clients = static_cast<int>(args.integer(32));
        const std::string host_name = args.text(64);
        std::string error;
        const bool ok = shared_relay_host().start(port, max_clients, host_name, error);
        lua.set_bool(ok);
        push_text(lua, error);
        return 2;
    }

    int host_stop(const Lua& lua)
    {
        shared_relay_host().stop();
        lua.set_nil();
        return 1;
    }

    // SBNet_HostClose(reason) -> ok, error: Q|reason to every player, then the host stops on its own
    // thread (this call never waits). Errors: "not hosting", "already closing".
    int host_close(const Lua& lua)
    {
        LuaArgs args(lua);
        const std::string reason = args.text(1024);
        std::string error;
        const bool ok = shared_relay_host().close(reason, error);
        lua.set_bool(ok);
        push_text(lua, error);
        return 2;
    }

    // SBNet_HostInfo() -> running, port, clients, closing (running stays true while closing)
    int host_info(const Lua& lua)
    {
        const auto info = shared_relay_host().info();
        lua.set_bool(info.running);
        lua.set_integer(info.port);
        lua.set_integer(info.clients);
        lua.set_bool(info.closing);
        return 4;
    }

    // SBNet_Connect(host, port) -> ok, error
    int connect(const Lua& lua)
    {
        LuaArgs args(lua);
        const std::string host = args.text();
        const uint16_t port = to_port(args.integer(sbcoop::kDefaultPort));
        std::string error;
        bool ok = false;
        if (host.empty() || host.size() > 255)
            error = "no host given";
        else
            ok = shared_net_client().connect(host, port, error);
        lua.set_bool(ok);
        push_text(lua, error);
        return 2;
    }

    int disconnect(const Lua& lua)
    {
        shared_net_client().disconnect();
        lua.set_nil();
        return 1;
    }

    // SBNet_State() -> state (0 idle, 1 connecting, 2 connected, 3 closed), last error
    int state(const Lua& lua)
    {
        auto& client = shared_net_client();
        lua.set_integer(static_cast<int64_t>(client.state()));
        push_text(lua, client.last_error());
        return 2;
    }

    // SBNet_Send(text, droppable) -> ok
    int send(const Lua& lua)
    {
        LuaArgs args(lua);
        const std::string text = args.text();
        const bool droppable = args.boolean(false);
        lua.set_bool(shared_net_client().send(text, droppable));
        return 1;
    }

    // SBNet_Poll() -> next received frame, or nil
    int poll(const Lua& lua)
    {
        std::string message;
        if (shared_net_client().poll(message))
            push_text(lua, message);
        else
            lua.set_nil();
        return 1;
    }

    int stats(const Lua& lua)
    {
        push_text(lua, shared_net_client().stats());
        return 1;
    }

    // SBNet_Now() -> milliseconds on a steady clock (os.clock is CPU time, not wall time)
    int now(const Lua& lua)
    {
        static const auto start = std::chrono::steady_clock::now();
        lua.set_number(std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now() - start).count());
        return 1;
    }
} // namespace sbcoop::lua
