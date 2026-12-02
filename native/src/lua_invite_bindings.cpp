// SBNet_* of invite joining (spec 1.2.0 section 9). None blocks the game thread: hosting and dialing run
// on their own threads, the host's requests wait for at most one batch of its thread, a paste waits at
// most 0.2 s for the clipboard's helper thread, and auto-accept's watch never waits for it. Text in is
// bounded; text out is NUL-free.
#include "invite_code.hpp"
#include "lua_args.hpp"
#include "lua_bindings.hpp"
#include "module_state.hpp"
#include "secure_random.hpp"

namespace sbcoop::lua
{
    namespace
    {
        constexpr size_t kMaxCode = 256; // a typed code with its dashes and spaces fits many times over

        void push_report(const Lua& lua, const MappingMonitor::Report& r)
        {
            const char* state = r.state == NetworkCheck::State::Idle      ? "idle"
                                : r.state == NetworkCheck::State::Running ? "running"
                                : r.state == NetworkCheck::State::Done    ? "done"
                                                                          : "failed";
            push_text(lua, state);
            push_text(lua, r.summary);
            push_text(lua, r.error);
        }
    } // namespace

    // SBNet_Configure(key, value) -> ok, error
    int configure(const Lua& lua)
    {
        LuaArgs args(lua);
        const std::string key = args.text(64);
        const std::string value = args.text(NetConfig::kMaxValue);
        std::string error;
        const bool ok = !key.empty() && sbcoop::configure(key, value, error);
        if (key.empty()) error = "no setting given";
        lua.set_bool(ok);
        push_text(lua, error);
        return 2;
    }

    // SBNet_RandomHex(bytes) -> 2*bytes lowercase hex digits (BCryptGenRandom), or nil
    int random_hex(const Lua& lua)
    {
        LuaArgs args(lua);
        const int64_t bytes = args.integer(0);
        const std::string hex = (bytes >= 1 && bytes <= 32) ? SecureRandom::hex(static_cast<int>(bytes)) : std::string();
        if (hex.empty())
            lua.set_nil();
        else
            push_text(lua, hex);
        return 1;
    }

    // SBNet_HostPoll() -> the next host event ("M|..", "U|..", "F|..", "T|..", "C|..") or nil
    int host_poll(const Lua& lua)
    {
        std::string event;
        if (shared_relay_host().events().poll(event))
            push_text(lua, event);
        else
            lua.set_nil();
        return 1;
    }

    // SBNet_HostInvite(rotate) -> code, tokenHex, error (code "" with the reason when there is none)
    int host_invite(const Lua& lua)
    {
        LuaArgs args(lua);
        const bool rotate = args.boolean(false);
        std::string code, token, error;
        shared_relay_host().session().invite(rotate, code, token, error);
        push_text(lua, code);
        push_text(lua, token);
        push_text(lua, error);
        return 3;
    }

    // SBNet_HostAccept(code) -> ok, message (the masked target, or the typed error), verdict
    int host_accept(const Lua& lua)
    {
        LuaArgs args(lua);
        const std::string code = args.text(kMaxCode);
        std::string message, verdict;
        const bool ok = !code.empty() && shared_relay_host().session().accept(code, message, verdict);
        if (code.empty()) message = codes::error_name(codes::Error::Mistyped);
        lua.set_bool(ok);
        push_text(lua, message);
        push_text(lua, verdict);
        return 3;
    }

    // SBNet_HostAllow("<playerIdHex>|<pub ip:port>|<lan ip:port>") -> ok
    int host_allow(const Lua& lua)
    {
        LuaArgs args(lua);
        const std::string record = args.text(128);
        lua.set_bool(!record.empty() && shared_relay_host().session().allow(record));
        return 1;
    }

    // SBNet_HostForget(playerIdHex | "all") -> how many friends (and their knocks) were dropped
    int host_forget(const Lua& lua)
    {
        LuaArgs args(lua);
        const std::string who = args.text(64);
        lua.set_integer(who.empty() ? 0 : shared_relay_host().session().forget(who));
        return 1;
    }

    // SBNet_HostNetwork() -> flags, public "ip:port", lan "ip:port", ageSeconds (-1: no answer yet);
    // nil when not hosting
    int host_network(const Lua& lua)
    {
        int flags = 0, age = -1;
        std::string pub, lan;
        if (!shared_relay_host().session().network(flags, pub, lan, age))
        {
            lua.set_nil();
            return 1;
        }
        lua.set_integer(flags);
        push_text(lua, pub);
        push_text(lua, lan);
        lua.set_integer(age);
        return 4;
    }

    // SBNet_NetCheck() -> ok, error
    int net_check(const Lua& lua)
    {
        std::string error;
        lua.set_bool(shared_netcheck().start(error));
        push_text(lua, error);
        return 2;
    }

    // SBNet_NetCheckResult() -> state (idle|running|done|failed), summary, error
    int net_check_result(const Lua& lua)
    {
        push_report(lua, shared_netcheck().result());
        return 3;
    }

    // SBNet_ConnectCode(code, remembered) -> ok, error (ok with a text: a warning to show)
    int connect_code(const Lua& lua)
    {
        LuaArgs args(lua);
        const std::string code = args.text(kMaxCode);
        const bool remembered = args.boolean(false);
        std::string message;
        const bool ok = !code.empty() && shared_net_client().connect_code(code, remembered, message);
        if (code.empty()) message = codes::error_name(codes::Error::Mistyped);
        lua.set_bool(ok);
        push_text(lua, message);
        return 2;
    }

    // SBNet_ClientInfo() -> phase, flags (host << 8 | own), punches, path, replyCode, hostEndpoint, warning
    int client_info(const Lua& lua)
    {
        const auto view = shared_net_client().dial_info();
        const auto& i = view.info;
        push_text(lua, view.by_code ? PunchDialer::phase_name(i.phase) : "idle");
        lua.set_integer(view.by_code ? ((int64_t(i.host.byte()) << 8) | i.own.byte()) : 0);
        lua.set_integer(view.by_code ? i.punches : 0);
        push_text(lua, view.by_code ? PunchDialer::path_name(i.path) : "");
        push_text(lua, view.by_code ? i.reply_code : "");
        push_text(lua, (view.by_code && !i.host_endpoint.none()) ? ipv4::text(i.host_endpoint) : "");
        push_text(lua, view.warning);
        return 7;
    }

    // SBNet_ReadCode(code) -> kind (invite|reply, "" when not even that is readable), summary, error
    int read_code(const Lua& lua)
    {
        LuaArgs args(lua);
        const std::string code = args.text(kMaxCode);
        const auto r = codes::read(code);
        push_text(lua, r.kind);
        push_text(lua, r.summary);
        push_text(lua, code.empty() ? codes::error_name(codes::Error::Mistyped) : codes::error_name(r.error));
        return 3;
    }

    // SBNet_CopyText(text) -> ok (the copy runs on the clipboard's helper thread)
    int copy_text(const Lua& lua)
    {
        LuaArgs args(lua);
        const std::string text = args.text(ClipboardWorker::kMaxCopy);
        lua.set_bool(shared_clipboard().copy(text));
        return 1;
    }

    // SBNet_PasteText() -> the clipboard's text, or nil
    int paste_text(const Lua& lua)
    {
        std::string text;
        if (shared_clipboard().paste(text))
            push_text(lua, text);
        else
            lua.set_nil();
        return 1;
    }

    // SBNet_ClipboardWatch(on) -> ok (auto-accept: the helper thread watches the clipboard for a reply code)
    int clipboard_watch(const Lua& lua)
    {
        LuaArgs args(lua);
        lua.set_bool(shared_clipboard().watch(args.boolean(false)));
        return 1;
    }

    // SBNet_ClipboardReply() -> the reply code copied since the watch started (each one once), or nil
    int clipboard_reply(const Lua& lua)
    {
        std::string code;
        if (shared_clipboard().reply(code))
            push_text(lua, code);
        else
            lua.set_nil();
        return 1;
    }
} // namespace sbcoop::lua
