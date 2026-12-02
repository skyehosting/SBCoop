// The C test surface of the 1.2.0 bindings (spec section 9): each sbcoop_c_* below reaches the same
// shipping object as its SBNet_* binding (module_state.hpp), so tests/test_native_invite.py runs the real
// RelayHost, NetClient, network check and clipboard. Two exports exist for tests only:
// sbcoop_c_set_adapters fixes what this PC's adapters read as, and sbcoop_c_clipboard_timing runs a
// ClipboardWorker over a deliberately slow backend.
#include "clipboard_worker.hpp"
#include "hex_text.hpp"
#include "invite_code.hpp"
#include "module_state.hpp"

#include <chrono>
#include <cstring>
#include <memory>
#include <string>
#include <thread>

namespace
{
    int put(const std::string& text, char* buffer, int capacity)
    {
        if (!buffer || capacity <= 0 || static_cast<int64_t>(text.size()) >= capacity) return -2;
        std::memcpy(buffer, text.c_str(), text.size() + 1);
        return static_cast<int>(text.size());
    }

    std::string text_of(const char* p, size_t limit = 4096)
    {
        if (!p) return {};
        const size_t n = strnlen(p, limit + 1);
        return n > limit ? std::string() : std::string(p, n);
    }

    const char* state_name(sbcoop::NetworkCheck::State s)
    {
        switch (s)
        {
        case sbcoop::NetworkCheck::State::Idle: return "idle";
        case sbcoop::NetworkCheck::State::Running: return "running";
        case sbcoop::NetworkCheck::State::Done: return "done";
        case sbcoop::NetworkCheck::State::Failed: return "failed";
        }
        return "idle";
    }

    // A clipboard that takes its time, to show that neither copy nor paste holds the caller.
    class SlowClipboard final : public sbcoop::ClipboardBackend
    {
      public:
        SlowClipboard(int copy_ms, int paste_ms) : m_copy_ms(copy_ms), m_paste_ms(paste_ms) {}
        bool begin() override { return true; }
        bool copy(const std::string& text) override
        {
            std::this_thread::sleep_for(std::chrono::milliseconds(m_copy_ms));
            m_text = text;
            return true;
        }
        bool paste(std::string& text) override
        {
            std::this_thread::sleep_for(std::chrono::milliseconds(m_paste_ms));
            text = m_text.empty() ? std::string("SBA1-SLOW") : m_text;
            return true;
        }

      private:
        int m_copy_ms, m_paste_ms;
        std::string m_text;
    };
} // namespace

extern "C"
{
    // SBNet_Configure: 1, or 0 with the reason.
    __declspec(dllexport) int sbcoop_c_configure(const char* key, const char* value, char* error, int capacity)
    {
        std::string err;
        const bool ok = sbcoop::configure(text_of(key, 64), text_of(value, sbcoop::NetConfig::kMaxValue), err);
        put(err, error, capacity);
        return ok ? 1 : 0;
    }

    // SBNet_HostStart(port, maxClients, hostName): the port, or 0 with the reason.
    __declspec(dllexport) int sbcoop_c_host_start_named(int port, int max_clients, const char* name, char* error, int capacity)
    {
        std::string err;
        auto& host = sbcoop::shared_relay_host();
        const bool ok = host.start(static_cast<uint16_t>(port), max_clients, text_of(name, 64), err);
        put(err, error, capacity);
        return ok ? host.port() : 0;
    }

    // SBNet_HostPoll: the event's length, or -1 when there is none.
    __declspec(dllexport) int sbcoop_c_host_poll(char* out, int capacity)
    {
        std::string event;
        if (!sbcoop::shared_relay_host().events().poll(event)) return -1;
        return put(event, out, capacity);
    }

    __declspec(dllexport) int sbcoop_c_host_invite(int rotate, char* code, int code_capacity, char* token, int token_capacity,
                                                   char* error, int error_capacity)
    {
        std::string c, t, e;
        const bool ok = sbcoop::shared_relay_host().session().invite(rotate != 0, c, t, e);
        put(c, code, code_capacity);
        put(t, token, token_capacity);
        put(e, error, error_capacity);
        return ok ? 1 : 0;
    }

    __declspec(dllexport) int sbcoop_c_host_accept(const char* code, char* message, int message_capacity, char* verdict,
                                                   int verdict_capacity)
    {
        std::string m, v;
        const std::string text = text_of(code, 256);
        const bool ok = !text.empty() && sbcoop::shared_relay_host().session().accept(text, m, v);
        if (text.empty()) m = sbcoop::codes::error_name(sbcoop::codes::Error::Mistyped);
        put(m, message, message_capacity);
        put(v, verdict, verdict_capacity);
        return ok ? 1 : 0;
    }

    __declspec(dllexport) int sbcoop_c_host_allow(const char* record)
    {
        const std::string text = text_of(record, 128);
        return (!text.empty() && sbcoop::shared_relay_host().session().allow(text)) ? 1 : 0;
    }

    __declspec(dllexport) int sbcoop_c_host_forget(const char* who)
    {
        const std::string text = text_of(who, 64);
        return text.empty() ? 0 : sbcoop::shared_relay_host().session().forget(text);
    }

    // SBNet_HostNetwork: 1 while hosting (flags, public, lan and age filled in), 0 otherwise.
    __declspec(dllexport) int sbcoop_c_host_network(int* flags, char* pub, int pub_capacity, char* lan, int lan_capacity,
                                                    int* age)
    {
        int f = 0, a = -1;
        std::string p, l;
        const bool hosting = sbcoop::shared_relay_host().session().network(f, p, l, a);
        if (flags) *flags = f;
        if (age) *age = a;
        put(p, pub, pub_capacity);
        put(l, lan, lan_capacity);
        return hosting ? 1 : 0;
    }

    __declspec(dllexport) int sbcoop_c_net_check(char* error, int capacity)
    {
        std::string err;
        const bool ok = sbcoop::shared_netcheck().start(err);
        put(err, error, capacity);
        return ok ? 1 : 0;
    }

    __declspec(dllexport) int sbcoop_c_net_check_result(char* state, int state_capacity, char* summary, int summary_capacity,
                                                        char* error, int error_capacity)
    {
        const auto r = sbcoop::shared_netcheck().result();
        put(state_name(r.state), state, state_capacity);
        put(r.summary, summary, summary_capacity);
        put(r.error, error, error_capacity);
        return 1;
    }

    // SBNet_ConnectCode: 1 (message: "" or a warning), or 0 with the reason.
    __declspec(dllexport) int sbcoop_c_connect_code(const char* code, int remembered, char* message, int capacity)
    {
        std::string m;
        const std::string text = text_of(code, 256);
        const bool ok = !text.empty() && sbcoop::shared_net_client().connect_code(text, remembered != 0, m);
        if (text.empty()) m = sbcoop::codes::error_name(sbcoop::codes::Error::Mistyped);
        put(m, message, capacity);
        return ok ? 1 : 0;
    }

    // SBNet_ClientInfo: phase, flags (host << 8 | own), punches, path, reply code, host endpoint, warning.
    __declspec(dllexport) int sbcoop_c_client_info(char* phase, int phase_capacity, int* flags, int* punches, char* path,
                                                   int path_capacity, char* reply, int reply_capacity, char* host,
                                                   int host_capacity, char* warning, int warning_capacity)
    {
        const auto view = sbcoop::shared_net_client().dial_info();
        const auto& i = view.info;
        put(view.by_code ? sbcoop::PunchDialer::phase_name(i.phase) : "idle", phase, phase_capacity);
        if (flags) *flags = view.by_code ? ((int(i.host.byte()) << 8) | i.own.byte()) : 0;
        if (punches) *punches = view.by_code ? i.punches : 0;
        put(view.by_code ? sbcoop::PunchDialer::path_name(i.path) : "", path, path_capacity);
        put(view.by_code ? i.reply_code : "", reply, reply_capacity);
        put((view.by_code && !i.host_endpoint.none()) ? sbcoop::ipv4::text(i.host_endpoint) : "", host, host_capacity);
        put(view.warning, warning, warning_capacity);
        return view.by_code ? 1 : 0;
    }

    // SBNet_State's second result: the connection's last error.
    __declspec(dllexport) int sbcoop_c_state_error(char* out, int capacity)
    {
        return put(sbcoop::shared_net_client().last_error(), out, capacity);
    }

    __declspec(dllexport) int sbcoop_c_copy_text(const char* text)
    {
        return sbcoop::shared_clipboard().copy(text_of(text, sbcoop::ClipboardWorker::kMaxCopy)) ? 1 : 0;
    }

    // SBNet_PasteText: the text's length, or -1 for nil.
    __declspec(dllexport) int sbcoop_c_paste_text(char* out, int capacity)
    {
        std::string text;
        if (!sbcoop::shared_clipboard().paste(text)) return -1;
        return put(text, out, capacity);
    }

    // SBNet_ClipboardWatch(on): 1 for ok.
    __declspec(dllexport) int sbcoop_c_clipboard_watch(int on) { return sbcoop::shared_clipboard().watch(on != 0) ? 1 : 0; }

    // SBNet_ClipboardReply: the code's length, or -1 for nil.
    __declspec(dllexport) int sbcoop_c_clipboard_reply(char* out, int capacity)
    {
        std::string code;
        if (!sbcoop::shared_clipboard().reply(code)) return -1;
        return put(code, out, capacity);
    }

    // Tests only: what this PC's adapters read as from now on (comma-separated subnets and IPs, and the
    // LAN IP; "" for none), until a call with subnets NULL restores the real scan. 0 for a malformed value.
    __declspec(dllexport) int sbcoop_c_set_adapters(const char* subnets, const char* ips, const char* lan_ip)
    {
        if (!subnets)
        {
            sbcoop::shared_adapters().unfix();
            return 1;
        }
        sbcoop::Adapters a;
        const std::string lan = text_of(lan_ip, 64);
        if (!sbcoop::ipv4::parse_subnets(text_of(subnets, 1024), a.subnets) || !sbcoop::ipv4::parse_ips(text_of(ips, 1024), a.ips) ||
            (!lan.empty() && !sbcoop::ipv4::parse_ip(lan, a.lan_ip)))
            return 0;
        sbcoop::shared_adapters().fix(a);
        return 1;
    }

    // Tests only: a ClipboardWorker over a backend that takes copy_ms to copy and paste_ms to paste. How long
    // copy() and paste() held the caller go to *copy_ms_out and *paste_ms_out; the result is paste()'s text
    // length, or -1 for nil. The worker is stopped (its thread joined) before this returns.
    __declspec(dllexport) int sbcoop_c_clipboard_timing(int copy_ms, int paste_ms, int* copy_ms_out, int* paste_ms_out, char* out,
                                                        int capacity)
    {
        using Clock = std::chrono::steady_clock;
        auto ms = [](Clock::duration d) { return static_cast<int>(std::chrono::duration_cast<std::chrono::milliseconds>(d).count()); };
        int result = -1;
        {
            sbcoop::ClipboardWorker worker(std::make_unique<SlowClipboard>(copy_ms < 0 ? 0 : copy_ms, paste_ms < 0 ? 0 : paste_ms));
            auto t = Clock::now();
            worker.copy("SBJ1-TEST-CODE");
            if (copy_ms_out) *copy_ms_out = ms(Clock::now() - t);
            t = Clock::now();
            std::string text;
            if (worker.paste(text)) result = put(text, out, capacity);
            if (paste_ms_out) *paste_ms_out = ms(Clock::now() - t);
        }
        return result;
    }
}
