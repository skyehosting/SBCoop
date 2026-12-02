// Plain C surface of SBCoopNet.dll for tests/test_native.py (ctypes). Same objects and the same
// PoseRegistry methods as the Lua bindings, so the tests exercise the shipping code paths.
// Since 1.2.0 also the invite-joining cores behind test handles (the section at the end); the 1.2.0
// bindings of the shipping objects are in c_test_invite_api.cpp.
#include "admission.hpp"
#include "frame_queues.hpp"
#include "handshake_cookie.hpp"
#include "hex_text.hpp"
#include "hmac.hpp"
#include "host_gate.hpp"
#include "invite_code.hpp"
#include "mapping_monitor.hpp"
#include "module_state.hpp"
#include "pose_space.hpp"
#include "punch_dialer.hpp"
#include "relay_rules.hpp"
#include "secure_random.hpp"
#include "stun.hpp"
#include "udp_link.hpp"

#include <chrono>
#include <cstdint>
#include <cstring>
#include <deque>
#include <map>
#include <memory>
#include <mutex>
#include <string>
#include <string_view>
#include <vector>

namespace
{
    using sbcoop::PoseRegistry;

    int copy_out(const std::string& text, char* buffer, int capacity)
    {
        if (!buffer || capacity <= 0 || static_cast<int>(text.size()) >= capacity) return -2;
        std::memcpy(buffer, text.c_str(), text.size() + 1);
        return static_cast<int>(text.size());
    }

    int code_of(PoseRegistry::Result r)
    {
        switch (r)
        {
        case PoseRegistry::Result::Ok: return 1;
        case PoseRegistry::Result::Unchanged: return 0;
        case PoseRegistry::Result::NoTrack: return -1;
        case PoseRegistry::Result::NoKeyframe: return -2;
        case PoseRegistry::Result::Unreadable: return -3;
        case PoseRegistry::Result::Unwritable: return -4;
        }
        return -5;
    }
} // namespace

extern "C"
{
    __declspec(dllexport) const char* sbcoop_c_version() { return sbcoop::kModuleVersion; }

    // The globals luaopen_SBCoopNet registers, comma-separated, from the table it registers them from.
    __declspec(dllexport) const char* sbcoop_c_lua_globals()
    {
        static const std::string names = sbcoop::lua_global_names();
        return names.c_str();
    }

    __declspec(dllexport) int sbcoop_c_host_start(int port, int max_clients, char* error, int capacity)
    {
        std::string err;
        auto& host = sbcoop::shared_relay_host();
        const bool ok = host.start(static_cast<uint16_t>(port), max_clients, "", err);
        copy_out(err, error, capacity);
        return ok ? host.port() : 0;
    }

    __declspec(dllexport) void sbcoop_c_host_stop() { sbcoop::shared_relay_host().stop(); }
    __declspec(dllexport) int sbcoop_c_host_clients() { return sbcoop::shared_relay_host().client_count(); }

    // SBNet_HostClose: 1 when a graceful close started; 0 with the error text otherwise.
    __declspec(dllexport) int sbcoop_c_host_close(const char* reason, char* error, int capacity)
    {
        std::string err;
        const bool ok = sbcoop::shared_relay_host().close(reason ? reason : "", err);
        copy_out(err, error, capacity);
        return ok ? 1 : 0;
    }

    // SBNet_HostInfo: returns running (1/0); port, clients and closing (1/0) go to the pointers.
    __declspec(dllexport) int sbcoop_c_host_info(int* port, int* clients, int* closing)
    {
        const auto info = sbcoop::shared_relay_host().info();
        if (port) *port = info.port;
        if (clients) *clients = info.clients;
        if (closing) *closing = info.closing ? 1 : 0;
        return info.running ? 1 : 0;
    }

    // HandshakeCookie with a given secret, for tests of its bucket window.
    __declspec(dllexport) uint32_t sbcoop_c_cookie_issue(uint64_t secret, uint64_t key, uint32_t nonce, uint64_t bucket)
    {
        return sbcoop::HandshakeCookie(secret).issue(key, nonce, bucket);
    }

    __declspec(dllexport) int sbcoop_c_cookie_accepts(uint64_t secret, uint32_t cookie, uint64_t key, uint32_t nonce,
                                                      uint64_t bucket)
    {
        return sbcoop::HandshakeCookie(secret).accepts(cookie, key, nonce, bucket) ? 1 : 0;
    }

    __declspec(dllexport) int sbcoop_c_connect(const char* host, int port, char* error, int capacity)
    {
        std::string err;
        const bool ok = sbcoop::shared_net_client().connect(host ? host : "", static_cast<uint16_t>(port), err);
        copy_out(err, error, capacity);
        return ok ? 1 : 0;
    }

    __declspec(dllexport) void sbcoop_c_disconnect() { sbcoop::shared_net_client().disconnect(); }
    __declspec(dllexport) int sbcoop_c_state() { return static_cast<int>(sbcoop::shared_net_client().state()); }

    __declspec(dllexport) int sbcoop_c_send(const char* text, int droppable)
    {
        return sbcoop::shared_net_client().send(text ? std::string_view(text) : std::string_view(), droppable != 0) ? 1 : 0;
    }

    __declspec(dllexport) int sbcoop_c_poll(char* buffer, int capacity)
    {
        std::string message;
        if (!sbcoop::shared_net_client().poll(message)) return -1;
        return copy_out(message, buffer, capacity);
    }

    // Pose codec over a fake "object": `object` points at memory holding a TArray header at `offset`.
    __declspec(dllexport) int sbcoop_c_find_arrays(uintptr_t object, int bones, int* out, int capacity)
    {
        int n = 0;
        for (int offset : sbcoop::BoneArray::find_candidates(object, bones))
            if (n < capacity) out[n++] = offset;
        return n;
    }

    // Returns the text length, 0 when nothing moved, -3 when unreadable.
    __declspec(dllexport) int sbcoop_c_encode(int64_t slot, uintptr_t object, int offset, int bones, int keyframe,
                                              int rot_deadband, int trans_deadband, char* buffer, int capacity)
    {
        std::string text;
        const auto r = sbcoop::shared_poses().encode(slot, object, offset, bones, keyframe != 0, rot_deadband,
                                                     trans_deadband, text);
        if (r != PoseRegistry::Result::Ok) return code_of(r);
        return copy_out(text, buffer, capacity);
    }

    __declspec(dllexport) int sbcoop_c_decode(int64_t peer, int64_t track, const char* text)
    {
        return sbcoop::shared_poses().decode(peer, track, text ? text : "") ? 1 : 0;
    }

    __declspec(dllexport) int sbcoop_c_set_remap(int64_t peer, int64_t track, const int* remap, int count)
    {
        std::vector<int> values;
        if (remap && count > 0) values.assign(remap, remap + count);
        return sbcoop::shared_poses().set_remap(peer, track, std::move(values)) ? 1 : 0;
    }

    // The text form the Lua binding SBPose_SetRemap takes, through the same parser.
    __declspec(dllexport) int sbcoop_c_set_remap_text(int64_t peer, int64_t track, const char* text)
    {
        std::vector<int> values;
        if (!PoseRegistry::parse_remap(text ? text : "", values)) return 0;
        return sbcoop::shared_poses().set_remap(peer, track, std::move(values)) ? 1 : 0;
    }

    __declspec(dllexport) int sbcoop_c_apply(int64_t peer, int64_t track, uintptr_t object, int offset, int bones,
                                             double alpha)
    {
        sbcoop::Xform root{};
        return code_of(sbcoop::shared_poses().apply(peer, track, object, offset, bones, alpha, root));
    }

    __declspec(dllexport) void sbcoop_c_forget(int64_t peer) { sbcoop::shared_poses().forget(peer); }

    // 1.2.22: decode at an arrival time and apply a delay behind a time, both in ms on the steady clock's own epoch (the
    // test's clock), so the delayed blend is checked without sleeping.
    __declspec(dllexport) int sbcoop_c_decode_at(int64_t peer, int64_t track, const char* text, int64_t at_ms)
    {
        const auto when = sbcoop::PoseTrack::Clock::time_point(std::chrono::milliseconds(at_ms));
        return sbcoop::shared_poses().decode(peer, track, text ? text : "", when) ? 1 : 0;
    }

    __declspec(dllexport) int sbcoop_c_apply_delayed(int64_t peer, int64_t track, uintptr_t object, int offset, int bones,
                                                     double delay_ms, int64_t now_ms)
    {
        sbcoop::Xform root{};
        const auto now = sbcoop::PoseTrack::Clock::time_point(std::chrono::milliseconds(now_ms));
        return code_of(sbcoop::shared_poses().apply_delayed(peer, track, object, offset, bones, delay_ms, now, root));
    }

    // 1.2.28 (hitch pass): SBPose_ReadBone's core, one bone into out[10] (qx qy qz qw tx ty tz sx sy sz). 1 or 0.
    __declspec(dllexport) int sbcoop_c_read_bone(uintptr_t object, int offset, int bones, int index, float* out)
    {
        sbcoop::Xform bone{};
        if (!sbcoop::shared_poses().read_bone(object, offset, bones, index, bone)) return 0;
        if (out)
        {
            for (int k = 0; k < 4; ++k) out[k] = bone.q[k];
            for (int k = 0; k < 3; ++k) out[4 + k] = bone.t[k];
            for (int k = 0; k < 3; ++k) out[7 + k] = bone.s[k];
        }
        return 1;
    }

    // 1.2.28: what the pose paths did since the DLL loaded, into out[0..3]: scratch growths (BoneArray::growths, each a
    // heap allocation), apply_delayed's writes, the writes it skipped as already held, decode's newest-pose blends
    // (PoseTrack::blends). Returns how many it filled.
    __declspec(dllexport) int sbcoop_c_pose_work(uint64_t* out, int capacity)
    {
        const auto work = sbcoop::shared_poses().work();
        const uint64_t values[4] = {sbcoop::BoneArray::growths(), work.writes, work.same, sbcoop::PoseTrack::blends()};
        int n = 0;
        for (; out && n < capacity && n < 4; ++n) out[n] = values[n];
        return n;
    }

    // ---- the finished pose (1.2.16): a component-space read buffer turned into local space -----------------------
    // Returns 1 and the int32 at object+offset, else 0.
    __declspec(dllexport) int sbcoop_c_read_int32(uintptr_t object, int offset, int32_t* out)
    {
        int32_t value = 0;
        if (!sbcoop::BoneArray::read_int32(object, offset, value)) return 0;
        if (out) *out = value;
        return 1;
    }

    // The text form SBPose_SetParents takes, through the same parser.
    __declspec(dllexport) int sbcoop_c_set_parents_text(int64_t slot, const char* text)
    {
        std::vector<int> values;
        if (!PoseRegistry::parse_remap(text ? text : "", values)) return 0;
        return sbcoop::shared_poses().set_parents(slot, std::move(values)) ? 1 : 0;
    }

    // Like sbcoop_c_encode: the text length, 0 when nothing moved, a negative code otherwise.
    __declspec(dllexport) int sbcoop_c_encode_finished(int64_t slot, uintptr_t object, int cs_offset, int index_offset,
                                                       int bones, int keyframe, int rot_deadband, int trans_deadband,
                                                       char* buffer, int capacity)
    {
        std::string text;
        const auto r = sbcoop::shared_poses().encode_finished(slot, object, cs_offset, index_offset, bones,
                                                              keyframe != 0, rot_deadband, trans_deadband, text);
        if (r != PoseRegistry::Result::Ok) return code_of(r);
        return copy_out(text, buffer, capacity);
    }

    // SBPose_CheckFinished's core: 1 when every bone of the finished pose turns into parent space, else 0, with the
    // first bone that does not and why (pose_space.hpp TurnRefusal) in bad[0] and bad[1] when bad is given.
    __declspec(dllexport) int sbcoop_c_check_finished(int64_t slot, uintptr_t object, int cs_offset, int index_offset,
                                                      int bones, int* bad)
    {
        int bone = -1;
        sbcoop::TurnRefusal why = sbcoop::TurnRefusal::None;
        const bool ok = sbcoop::shared_poses().check_finished(slot, object, cs_offset, index_offset, bones, &bone, &why);
        if (bad)
        {
            bad[0] = bone;
            bad[1] = static_cast<int>(why);
        }
        return ok ? 1 : 0;
    }

    // One finished bone (component space for parent < 0) into out[10]: qx qy qz qw tx ty tz sx sy sz. 1 or 0.
    __declspec(dllexport) int sbcoop_c_read_finished_bone(uintptr_t object, int cs_offset, int index_offset, int bones,
                                                          int index, int parent, float* out)
    {
        sbcoop::Xform bone{};
        if (!sbcoop::shared_poses().read_finished_bone(object, cs_offset, index_offset, bones, index, parent, bone))
            return 0;
        if (out)
        {
            for (int k = 0; k < 4; ++k) out[k] = bone.q[k];
            for (int k = 0; k < 3; ++k) out[4 + k] = bone.t[k];
            for (int k = 0; k < 3; ++k) out[7 + k] = bone.s[k];
        }
        return 1;
    }

    // relative_transform on two transforms given as qx qy qz qw tx ty tz sx sy sz; out the same. 1 or 0.
    __declspec(dllexport) int sbcoop_c_relative_transform(const float* child, const float* parent, float* out)
    {
        if (!child || !parent || !out) return 0;
        auto load = [](const float* v) {
            sbcoop::Xform x{};
            for (int k = 0; k < 4; ++k) x.q[k] = v[k];
            for (int k = 0; k < 3; ++k) x.t[k] = v[4 + k];
            for (int k = 0; k < 3; ++k) x.s[k] = v[7 + k];
            return x;
        };
        sbcoop::Xform r{};
        if (!sbcoop::relative_transform(load(child), load(parent), r)) return 0;
        for (int k = 0; k < 4; ++k) out[k] = r.q[k];
        for (int k = 0; k < 3; ++k) out[4 + k] = r.t[k];
        for (int k = 0; k < 3; ++k) out[7 + k] = r.s[k];
        return 1;
    }
}

// ---- 1.2.0 invite joining: the socket-free cores behind test handles -------------------------------
// Each core runs behind a handle on a virtual millisecond clock: "gate" (HostGate, standing in for
// RelayHost's peer table), "dialer" (PunchDialer), "check" (MappingMonitor on its own) and "admission".
// Tests feed datagrams in (from ip:port), take what the core sends (to ip:port), tick it, give it text
// commands and read its info; tests/nat_sim.py wires several of them together through routers.
// The pure parts (HMAC, random hex, codes, STUN, CONNECT and PUNCH) have plain exports.
namespace
{
    using sbcoop::Endpoint;
    using CoreClock = std::chrono::steady_clock;
    namespace ipv4 = sbcoop::ipv4;

    CoreClock::time_point at_ms(int64_t ms) { return CoreClock::time_point(std::chrono::milliseconds(ms)); }

    int put_text(const std::string& text, char* buffer, int capacity)
    {
        if (!buffer || capacity <= 0 || static_cast<int64_t>(text.size()) >= capacity) return -2;
        std::memcpy(buffer, text.c_str(), text.size() + 1);
        return static_cast<int>(text.size());
    }

    std::string line(const char* key, const std::string& value) { return std::string(key) + "=" + value + "\n"; }
    std::string line(const char* key, int64_t value) { return line(key, std::to_string(value)); }

    // A driver's configuration: "key=value" lines. Every reader records the first malformed value.
    class ConfigReader
    {
      public:
        explicit ConfigReader(std::string_view text)
        {
            if (text.size() > 65536) fail("config too long");
            while (!text.empty() && ok())
            {
                const size_t end = text.find('\n');
                std::string_view row = text.substr(0, end);
                text = end == std::string_view::npos ? std::string_view() : text.substr(end + 1);
                while (!row.empty() && (row.back() == '\r' || row.back() == ' ')) row.remove_suffix(1);
                while (!row.empty() && row.front() == ' ') row.remove_prefix(1);
                if (row.empty()) continue;
                const size_t eq = row.find('=');
                if (eq == std::string_view::npos || eq == 0)
                    fail("bad config line");
                else
                    m_values[std::string(row.substr(0, eq))] = std::string(row.substr(eq + 1));
            }
        }

        bool ok() const { return m_error.empty(); }
        const std::string& error() const { return m_error; }
        void fail(const std::string& what)
        {
            if (m_error.empty()) m_error = what;
        }

        std::string text(const char* key, const char* fallback = "") const
        {
            const auto it = m_values.find(key);
            return it == m_values.end() ? std::string(fallback) : it->second;
        }

        int64_t integer(const char* key, int64_t fallback, int64_t lo, int64_t hi)
        {
            const auto it = m_values.find(key);
            if (it == m_values.end()) return fallback;
            const std::string& v = it->second;
            int64_t value = 0;
            bool digits = !v.empty() && v.size() <= 18;
            for (const char c : v) digits = digits && c >= '0' && c <= '9';
            if (digits) value = std::stoll(v);
            if (!digits || value < lo || value > hi)
            {
                fail(std::string("bad ") + key);
                return fallback;
            }
            return value;
        }

        template <size_t N>
        std::array<unsigned char, N> bytes(const char* key)
        {
            std::array<unsigned char, N> out{};
            const auto it = m_values.find(key);
            if (it != m_values.end() && !sbcoop::hex::decode(it->second, out.data(), N)) fail(std::string("bad ") + key);
            return out;
        }

        std::vector<sbcoop::Subnet> subnets(const char* key)
        {
            std::vector<sbcoop::Subnet> out;
            if (!ipv4::parse_subnets(text(key), out)) fail(std::string("bad ") + key);
            return out;
        }

        std::vector<uint32_t> ips(const char* key)
        {
            std::vector<uint32_t> out;
            if (!ipv4::parse_ips(text(key), out)) fail(std::string("bad ") + key);
            return out;
        }

        uint32_t ip(const char* key)
        {
            const std::string v = text(key);
            uint32_t out = 0;
            if (!v.empty() && !ipv4::parse_ip(v, out)) fail(std::string("bad ") + key);
            return out;
        }

        // "ip:port" or "ip:port=name", comma-separated.
        std::vector<sbcoop::NetworkCheck::Server> servers(const char* key)
        {
            std::vector<sbcoop::NetworkCheck::Server> out;
            std::string_view rest = m_values.count(key) ? std::string_view(m_values.at(key)) : std::string_view();
            while (!rest.empty() && out.size() < 16)
            {
                const size_t comma = rest.find(',');
                const std::string_view item = rest.substr(0, comma);
                rest = comma == std::string_view::npos ? std::string_view() : rest.substr(comma + 1);
                const size_t eq = item.find('=');
                sbcoop::NetworkCheck::Server s;
                if (!ipv4::parse_endpoint(item.substr(0, eq), s.address))
                {
                    fail(std::string("bad ") + key);
                    break;
                }
                s.name = std::string(eq == std::string_view::npos ? item : item.substr(eq + 1));
                out.push_back(s);
            }
            return out;
        }

        // seed=<n>: a repeatable stream; otherwise the system source.
        sbcoop::SecureRandom random()
        {
            if (!m_values.count("seed")) return sbcoop::SecureRandom();
            return sbcoop::SecureRandom::seeded(static_cast<uint64_t>(integer("seed", 1, 0, 999999999999999999LL)));
        }

      private:
        std::map<std::string, std::string> m_values;
        std::string m_error;
    };

    struct Datagram
    {
        Endpoint to;
        std::string bytes;
    };

    // One core behind a test handle: datagrams in and out, a virtual clock, commands, info, events.
    class TestDriver
    {
      public:
        virtual ~TestDriver() = default;
        virtual void start(CoreClock::time_point now) = 0;
        // True when the core took the datagram as its own.
        virtual bool input(const Endpoint& from, const unsigned char* data, size_t size, CoreClock::time_point now) = 0;
        virtual void tick(CoreClock::time_point now) = 0;
        virtual std::string command(std::string_view verb, std::string_view args, CoreClock::time_point now) = 0;
        virtual std::string info(CoreClock::time_point now) = 0;

        bool next_output(Datagram& out)
        {
            if (m_out.empty()) return false;
            out = std::move(m_out.front());
            m_out.pop_front();
            return true;
        }
        void put_back(Datagram d) { m_out.push_front(std::move(d)); }
        bool next_event(std::string& out)
        {
            if (m_events.empty()) return false;
            out = std::move(m_events.front());
            m_events.pop_front();
            return true;
        }

      protected:
        static constexpr size_t kMaxQueued = 65536;
        void emit(const Endpoint& to, const std::string& bytes)
        {
            if (m_out.size() < kMaxQueued) m_out.push_back(Datagram{to, bytes});
        }
        void event(std::string text)
        {
            if (m_events.size() < kMaxQueued) m_events.push_back(std::move(text));
        }

      private:
        std::deque<Datagram> m_out;
        std::deque<std::string> m_events;
    };

    std::pair<std::string_view, std::string_view> split_word(std::string_view text)
    {
        const size_t space = text.find(' ');
        if (space == std::string_view::npos) return {text, {}};
        return {text.substr(0, space), text.substr(space + 1)};
    }

    // HostGate, with the driver as its peer table (RelayHost's part): "joined|<ip:port>|<session>|
    // <nonce>|<playerIdHex>|<trust>" events, the gate's own M/U/F/T/C events in between.
    class GateDriver final : public TestDriver
    {
      public:
        GateDriver(sbcoop::HostGate::Config config, sbcoop::SecureRandom random)
            : m_gate(
                  std::move(config), [this](const Endpoint& to, const std::string& b) { emit(to, b); }, links(),
                  m_host_events, std::move(random))
        {
        }

        void start(CoreClock::time_point now) override
        {
            m_gate.start(now);
            collect();
        }
        bool input(const Endpoint& from, const unsigned char* data, size_t size, CoreClock::time_point now) override
        {
            const bool mine = m_gate.on_datagram(from, data, size, now);
            collect();
            return mine;
        }
        void tick(CoreClock::time_point now) override
        {
            m_gate.tick(now);
            collect();
        }
        std::string command(std::string_view verb, std::string_view args, CoreClock::time_point now) override
        {
            const std::string out = run(verb, args, now);
            collect();
            return out;
        }
        std::string info(CoreClock::time_point now) override
        {
            const auto n = m_gate.network(now);
            const auto s = m_gate.stats();
            const auto report = m_gate.monitor().report();
            const auto& key = m_gate.local_key();
            const auto& token = m_gate.invites().token();
            return line("flags", n.flags.byte()) + line("public", ipv4::text(n.public_endpoint)) +
                   line("lan", ipv4::text(n.lan)) + line("age", n.age_seconds) + line("links", int64_t(s.links)) +
                   line("peers", int64_t(m_peers.size())) + line("bursts", int64_t(s.bursts)) +
                   line("friends", int64_t(s.friends)) + line("duplicates", int64_t(s.duplicate_players)) +
                   line("admitted", int64_t(s.admission.admitted)) + line("refused", int64_t(s.admission.refused)) +
                   line("bad_tags", int64_t(s.admission.bad_tags)) + line("ignored", int64_t(s.admission.ignored)) +
                   line("throttled", int64_t(s.admission.throttled)) +
                   line("quiet_kind0", int64_t(s.admission.quiet_kind0)) +
                   line("limited", int64_t(s.admission.limited_endpoints)) +
                   line("local_key", sbcoop::hex::encode(key.data(), key.size())) +
                   line("token", sbcoop::hex::encode(token.data(), token.size())) +
                   line("netcheck", report.state == sbcoop::NetworkCheck::State::Idle      ? "idle"
                                    : report.state == sbcoop::NetworkCheck::State::Running ? "running"
                                    : report.state == sbcoop::NetworkCheck::State::Done    ? "done"
                                                                                           : "failed") +
                   line("summary", report.summary) + line("netcheck_error", report.error);
        }

      private:
        struct Peer
        {
            uint32_t nonce = 0;
            uint32_t session = 0;
        };

        sbcoop::HostGate::Links links()
        {
            sbcoop::HostGate::Links l;
            l.find = [this](const Endpoint& from, uint32_t nonce, uint32_t& session) {
                const auto it = m_peers.find(from.key());
                if (it == m_peers.end() || it->second.nonce != nonce) return false;
                session = it->second.session;
                return true;
            };
            l.live_except = [this](const Endpoint& from) {
                return static_cast<int>(m_peers.size() - m_peers.count(from.key()));
            };
            l.joined = [this](const sbcoop::HostGate::Joined& j) {
                m_peers[j.from.key()] = Peer{j.nonce, j.session};
                event("joined|" + ipv4::text(j.from) + "|" + std::to_string(j.session) + "|" + std::to_string(j.nonce) + "|" +
                      sbcoop::hex::encode(j.player.data(), j.player.size()) + "|" + sbcoop::Admission::trust_name(j.trust));
            };
            return l;
        }

        void collect()
        {
            std::string e;
            while (!m_holding && m_host_events.poll(e)) event(std::move(e));
        }

        std::string run(std::string_view verb, std::string_view args, CoreClock::time_point now)
        {
            auto& invites = m_gate.invites();
            if (verb == "accept")
            {
                const auto r = invites.accept(args, now);
                return (r.ok ? "ok|" : "fail|") + r.message + "|" + r.verdict;
            }
            if (verb == "allow") return invites.allow(args, now) ? "1" : "0";
            if (verb == "forget") return std::to_string(invites.forget(args));
            if (verb == "invite")
            {
                const std::string code = invites.invite(args == "new");
                const auto& t = invites.token();
                return code + "|" + sbcoop::hex::encode(t.data(), t.size());
            }
            Endpoint e;
            const auto [where, rest] = split_word(args);
            if (verb == "greeted" || verb == "closed")
            {
                if (!ipv4::parse_endpoint(where, e)) return "0";
                if (verb == "greeted")
                    m_gate.greeted(e, rest);
                else
                {
                    m_peers.erase(e.key());
                    m_gate.link_closed(e, now);
                }
                return "1";
            }
            if (verb == "closing")
            {
                m_gate.set_closing();
                return "1";
            }
            if (verb == "netcheck") return m_gate.monitor().run_check(now) ? "1" : "0";
            if (verb == "close_finished")
            {
                int players = 0;
                for (const char ch : args.substr(0, 6))
                    if (ch >= '0' && ch <= '9') players = players * 10 + (ch - '0');
                m_host_events.closed(players);
                return "1";
            }
            if (verb == "hold" || verb == "release") // leave events in HostEvents (to see its bound), or not
            {
                m_holding = verb == "hold";
                return std::to_string(m_host_events.size());
            }
            return "?";
        }

        std::map<uint64_t, Peer> m_peers;
        bool m_holding = false;
        sbcoop::HostEvents m_host_events;
        sbcoop::HostGate m_gate;
    };

    class DialerDriver final : public TestDriver
    {
      public:
        DialerDriver(sbcoop::PunchDialer::Config config, sbcoop::SecureRandom random)
            : m_dialer(
                  std::move(config), [this](const Endpoint& to, const std::string& b) { emit(to, b); }, std::move(random))
        {
        }

        void start(CoreClock::time_point now) override { m_dialer.start(now); }
        bool input(const Endpoint& from, const unsigned char* data, size_t size, CoreClock::time_point now) override
        {
            return m_dialer.on_datagram(from, data, size, now);
        }
        void tick(CoreClock::time_point now) override { m_dialer.tick(now); }
        std::string command(std::string_view verb, std::string_view, CoreClock::time_point now) override
        {
            if (verb == "cancel")
            {
                m_dialer.cancel();
                return "1";
            }
            if (verb == "netcheck") return m_dialer.monitor().run_check(now) ? "1" : "0";
            return "?";
        }
        std::string info(CoreClock::time_point) override
        {
            const auto i = m_dialer.info();
            const auto report = m_dialer.monitor().report();
            return line("phase", sbcoop::PunchDialer::phase_name(i.phase)) + line("own_flags", i.own.byte()) +
                   line("host_flags", i.host.byte()) + line("flags", (int64_t(i.host.byte()) << 8) | i.own.byte()) +
                   line("punches", i.punches) + line("path", sbcoop::PunchDialer::path_name(i.path)) +
                   line("reply", i.reply_code) + line("host", i.host_endpoint.none() ? "" : ipv4::text(i.host_endpoint)) +
                   line("one_way", i.one_way ? 1 : 0) + line("error", i.error) + line("verdict", i.verdict) +
                   line("session", int64_t(i.session)) + line("candidates", i.candidates) +
                   line("summary", report.summary);
        }

      private:
        sbcoop::PunchDialer m_dialer;
    };

    // A MappingMonitor on its own: "announce|<flags>|<public ip:port>|<servers>" and "failure|<reason>".
    class CheckDriver final : public TestDriver
    {
      public:
        CheckDriver(sbcoop::NetworkCheck::Config config, bool filtering, sbcoop::SecureRandom random)
            : m_monitor([this](const Endpoint& to, const std::string& b) { emit(to, b); }, std::move(random), std::move(config),
                        filtering)
        {
        }

        void start(CoreClock::time_point now) override
        {
            m_monitor.start(now);
            follow();
        }
        bool input(const Endpoint& from, const unsigned char* data, size_t size, CoreClock::time_point now) override
        {
            const bool mine = m_monitor.on_datagram(from, data, size, now);
            ++(mine ? m_consumed : m_passed);
            return mine;
        }
        void tick(CoreClock::time_point now) override
        {
            m_monitor.tick(now);
            follow();
        }
        std::string command(std::string_view verb, std::string_view, CoreClock::time_point now) override
        {
            if (verb == "check") return m_monitor.run_check(now) ? "1" : "0";
            if (verb == "stop")
            {
                m_monitor.stop();
                return "1";
            }
            return "?";
        }
        std::string info(CoreClock::time_point) override
        {
            const auto r = m_monitor.report();
            const auto& m = m_monitor.mapping();
            const char* state = r.state == sbcoop::NetworkCheck::State::Idle      ? "idle"
                                : r.state == sbcoop::NetworkCheck::State::Running ? "running"
                                : r.state == sbcoop::NetworkCheck::State::Done    ? "done"
                                                                                  : "failed";
            return line("state", state) + line("summary", r.summary) + line("error", r.error) +
                   line("known", m.known ? 1 : 0) + line("flags", m.flags.byte()) +
                   line("public", ipv4::text(m.public_endpoint)) + line("servers", m.servers) +
                   line("first_done", m_monitor.first_done() ? 1 : 0) + line("consumed", int64_t(m_consumed)) +
                   line("passed", int64_t(m_passed));
        }

      private:
        void follow()
        {
            if (m_monitor.take_announcement())
            {
                const auto& m = m_monitor.mapping();
                event("announce|" + std::to_string(m.flags.byte()) + "|" + ipv4::text(m.public_endpoint) + "|" + m.servers);
            }
            std::string reason;
            if (m_monitor.take_failure(reason)) event("failure|" + reason);
        }

        sbcoop::MappingMonitor m_monitor;
        size_t m_consumed = 0, m_passed = 0;
    };

    // Admission alone: every CONNECT in gives "admit|<trust>|<firstTry>", "refuse|..." or "silent|...".
    class AdmissionDriver final : public TestDriver
    {
      public:
        explicit AdmissionDriver(sbcoop::Admission::Config config) : m_admission(std::move(config)) {}

        void start(CoreClock::time_point) override {}
        bool input(const Endpoint& from, const unsigned char* data, size_t size, CoreClock::time_point now) override
        {
            sbcoop::udp::Connect c;
            if (!sbcoop::udp::parse_connect(data, size, c))
            {
                event("unparsed");
                return false;
            }
            bool punched = false;
            for (const auto& e : m_punched) punched = punched || e == from;
            const auto d = m_admission.decide(from, c, punched, now);
            const char* verdict = d.verdict == sbcoop::Admission::Verdict::Admit              ? "admit"
                                  : d.verdict == sbcoop::Admission::Verdict::RefuseInviteOnly ? "refuse"
                                                                                              : "silent";
            event(std::string(verdict) + "|" + sbcoop::Admission::trust_name(d.trust) + "|" + (d.first_try_from_ip ? "1" : "0"));
            return d.verdict != sbcoop::Admission::Verdict::Silent;
        }
        void tick(CoreClock::time_point) override {}
        std::string command(std::string_view verb, std::string_view args, CoreClock::time_point) override
        {
            Endpoint e;
            if (verb == "protect" && ipv4::parse_endpoint(args, e))
            {
                m_punched.push_back(e);
                return "1";
            }
            if (verb == "token")
            {
                sbcoop::udp::Token t{};
                if (!sbcoop::hex::decode(args, t.data(), t.size())) return "0";
                m_admission.set_token(t);
                return "1";
            }
            if (verb == "mode")
            {
                m_admission.set_mode(args == "open" ? sbcoop::Admission::Mode::Open : sbcoop::Admission::Mode::Invite);
                return "1";
            }
            return "?";
        }
        std::string info(CoreClock::time_point) override
        {
            const auto c = m_admission.counters();
            return line("admitted", int64_t(c.admitted)) + line("refused", int64_t(c.refused)) +
                   line("bad_tags", int64_t(c.bad_tags)) + line("ignored", int64_t(c.ignored)) +
                   line("throttled", int64_t(c.throttled)) + line("quiet_kind0", int64_t(c.quiet_kind0)) +
                   line("limited", int64_t(c.limited_endpoints));
        }

      private:
        sbcoop::Admission m_admission;
        std::vector<Endpoint> m_punched;
    };

    sbcoop::Admission::Mode mode_of(ConfigReader& c)
    {
        const std::string mode = c.text("mode", "invite");
        if (mode != "invite" && mode != "open") c.fail("bad mode");
        return mode == "open" ? sbcoop::Admission::Mode::Open : sbcoop::Admission::Mode::Invite;
    }

    std::unique_ptr<TestDriver> make_driver(std::string_view kind, ConfigReader& c)
    {
        if (kind == "gate")
        {
            sbcoop::HostGate::Config g;
            g.port = static_cast<uint16_t>(c.integer("port", 25560, 1, 65535));
            g.max_clients = static_cast<int>(c.integer("max_clients", 32, 1, 200));
            g.mode = mode_of(c);
            g.token = c.bytes<8>("token");
            g.local_key = c.bytes<16>("local_key");
            g.adapter_subnets = c.subnets("subnets");
            g.adapter_ips = c.ips("adapter_ips");
            g.lan_ip = c.ip("lan_ip");
            g.trusted_ranges = c.subnets("trusted");
            g.stun_servers = c.servers("stun");
            g.change_servers = c.servers("stun_change");
            return std::make_unique<GateDriver>(std::move(g), c.random());
        }
        if (kind == "dialer")
        {
            sbcoop::PunchDialer::Config d;
            const auto error = sbcoop::codes::decode_invite(c.text("invite"), d.invite);
            if (error != sbcoop::codes::Error::None) c.fail(std::string("invite: ") + sbcoop::codes::error_name(error));
            d.remembered = c.integer("remembered", 0, 0, 1) != 0;
            d.player = c.bytes<8>("player");
            d.local_port = static_cast<uint16_t>(c.integer("port", 25562, 1, 65535));
            d.lan_ip = c.ip("lan_ip");
            d.adapter_subnets = c.subnets("subnets");
            d.adapter_ips = c.ips("adapter_ips");
            d.stun_servers = c.servers("stun");
            return std::make_unique<DialerDriver>(std::move(d), c.random());
        }
        if (kind == "check")
        {
            sbcoop::NetworkCheck::Config n;
            n.servers = c.servers("stun");
            n.change_servers = c.servers("stun_change");
            n.local_port = static_cast<uint16_t>(c.integer("port", 25562, 1, 65535));
            n.local_ips = c.ips("adapter_ips");
            const bool filtering = c.integer("filtering", 1, 0, 1) != 0;
            return std::make_unique<CheckDriver>(std::move(n), filtering, c.random());
        }
        if (kind == "admission")
        {
            sbcoop::Admission::Config a;
            a.mode = mode_of(c);
            a.token = c.bytes<8>("token");
            a.local_key = c.bytes<16>("local_key");
            a.adapter_subnets = c.subnets("subnets");
            a.trusted_ranges = c.subnets("trusted");
            return std::make_unique<AdmissionDriver>(std::move(a));
        }
        c.fail("unknown core kind");
        return nullptr;
    }

    // The live handles. Never destroyed (as module_state's objects); one lock for every call.
    class DriverRegistry
    {
      public:
        std::mutex& mutex() { return m_mutex; }
        int64_t add(std::unique_ptr<TestDriver> driver)
        {
            const int64_t handle = m_next++;
            m_drivers[handle] = std::move(driver);
            return handle;
        }
        TestDriver* find(int64_t handle)
        {
            const auto it = m_drivers.find(handle);
            return it == m_drivers.end() ? nullptr : it->second.get();
        }
        void remove(int64_t handle) { m_drivers.erase(handle); }

      private:
        std::mutex m_mutex;
        std::map<int64_t, std::unique_ptr<TestDriver>> m_drivers;
        int64_t m_next = 1;
    };

    DriverRegistry& drivers()
    {
        static auto* registry = new DriverRegistry();
        return *registry;
    }

    bool sized(const void* p, int size) { return size >= 0 && (size == 0 || p != nullptr); }

    sbcoop::codes::Token token_of(const unsigned char* p)
    {
        sbcoop::codes::Token t{};
        if (p) std::memcpy(t.data(), p, t.size());
        return t;
    }
} // namespace

extern "C"
{
    // A core behind a handle (kind: gate, dialer, check, admission), started at `now_ms`. 0 with the error.
    __declspec(dllexport) int64_t sbcoop_c_core_new(const char* kind, const char* config, int64_t now_ms, char* error,
                                                    int capacity)
    {
        std::lock_guard lock(drivers().mutex());
        ConfigReader reader(config ? config : "");
        auto driver = make_driver(kind ? kind : "", reader);
        if (!reader.ok() || !driver)
        {
            put_text(reader.ok() ? "unknown core kind" : reader.error(), error, capacity);
            return 0;
        }
        put_text("", error, capacity);
        driver->start(at_ms(now_ms));
        return drivers().add(std::move(driver));
    }

    // 1: the core took the datagram as its own; 0: it did not; -1: no such handle.
    __declspec(dllexport) int sbcoop_c_core_input(int64_t handle, uint32_t ip, int port, const unsigned char* data, int size,
                                                  int64_t now_ms)
    {
        std::lock_guard lock(drivers().mutex());
        TestDriver* d = drivers().find(handle);
        if (!d || !sized(data, size) || port < 0 || port > 65535) return -1;
        return d->input(Endpoint{ip, static_cast<uint16_t>(port)}, data, static_cast<size_t>(size), at_ms(now_ms)) ? 1 : 0;
    }

    __declspec(dllexport) int sbcoop_c_core_tick(int64_t handle, int64_t now_ms)
    {
        std::lock_guard lock(drivers().mutex());
        TestDriver* d = drivers().find(handle);
        if (!d) return -1;
        d->tick(at_ms(now_ms));
        return 1;
    }

    // The next datagram the core sent: its size, -1 when there is none, -2 when `capacity` is too small
    // (it stays queued), -3 for no such handle.
    __declspec(dllexport) int sbcoop_c_core_output(int64_t handle, uint32_t* ip, int* port, unsigned char* buffer, int capacity)
    {
        std::lock_guard lock(drivers().mutex());
        TestDriver* d = drivers().find(handle);
        if (!d) return -3;
        Datagram out;
        if (!d->next_output(out)) return -1;
        if (!buffer || capacity < 0 || out.bytes.size() > static_cast<size_t>(capacity))
        {
            d->put_back(std::move(out));
            return -2;
        }
        std::memcpy(buffer, out.bytes.data(), out.bytes.size());
        if (ip) *ip = out.to.ip;
        if (port) *port = out.to.port;
        return static_cast<int>(out.bytes.size());
    }

    // The next event text: its length, -1 when there is none, -2 when too small (it is dropped), -3 no handle.
    __declspec(dllexport) int sbcoop_c_core_event(int64_t handle, char* buffer, int capacity)
    {
        std::lock_guard lock(drivers().mutex());
        TestDriver* d = drivers().find(handle);
        if (!d) return -3;
        std::string text;
        if (!d->next_event(text)) return -1;
        return put_text(text, buffer, capacity);
    }

    // "verb args" (gate: accept, allow, forget, invite [new], greeted <ip:port> <name>, closed <ip:port>,
    // closing, netcheck, close_finished <n>, hold, release; dialer: cancel, netcheck; check: check, stop; admission:
    // protect <ip:port>, token <hex>, mode <invite|open>). The result text's length, or -3 for no handle.
    __declspec(dllexport) int sbcoop_c_core_command(int64_t handle, const char* command, int64_t now_ms, char* out, int capacity)
    {
        std::lock_guard lock(drivers().mutex());
        TestDriver* d = drivers().find(handle);
        if (!d) return -3;
        const std::string_view text = command ? std::string_view(command) : std::string_view();
        if (text.size() > 4096) return put_text("?", out, capacity);
        const auto [verb, args] = split_word(text);
        return put_text(d->command(verb, args, at_ms(now_ms)), out, capacity);
    }

    // "key=value" lines.
    __declspec(dllexport) int sbcoop_c_core_info(int64_t handle, int64_t now_ms, char* out, int capacity)
    {
        std::lock_guard lock(drivers().mutex());
        TestDriver* d = drivers().find(handle);
        if (!d) return -3;
        return put_text(d->info(at_ms(now_ms)), out, capacity);
    }

    __declspec(dllexport) void sbcoop_c_core_free(int64_t handle)
    {
        std::lock_guard lock(drivers().mutex());
        drivers().remove(handle);
    }

    // ---- pure parts ----------------------------------------------------------------------------------
    __declspec(dllexport) int sbcoop_c_hmac_sha256(const unsigned char* key, int key_size, const unsigned char* data, int size,
                                                   unsigned char* out32)
    {
        if (!sized(key, key_size) || !sized(data, size) || !out32) return 0;
        sbcoop::Sha256Digest digest{};
        const bool ok = sbcoop::hmac_sha256(key, static_cast<size_t>(key_size), data, static_cast<size_t>(size), digest);
        std::memcpy(out32, digest.data(), digest.size());
        return ok ? 1 : 0;
    }

    __declspec(dllexport) int sbcoop_c_constant_time_equal(const unsigned char* a, const unsigned char* b, int size)
    {
        if (!sized(a, size) || !sized(b, size)) return 0;
        return sbcoop::constant_time_equal(a, b, static_cast<size_t>(size)) ? 1 : 0;
    }

    // SBNet_RandomHex: the hex text's length ("" for bytes outside 1..32).
    __declspec(dllexport) int sbcoop_c_random_hex(int bytes, char* out, int capacity)
    {
        return put_text(sbcoop::SecureRandom::hex(bytes), out, capacity);
    }

    __declspec(dllexport) int sbcoop_c_code_invite(uint32_t pub_ip, int pub_port, uint32_t lan_ip, int lan_port, int flags,
                                                   const unsigned char* token8, char* out, int capacity)
    {
        sbcoop::codes::Invite invite;
        invite.public_endpoint = {pub_ip, static_cast<uint16_t>(pub_port)};
        invite.lan = {lan_ip, static_cast<uint16_t>(lan_port)};
        invite.flags = static_cast<uint8_t>(flags);
        invite.token = token_of(token8);
        return put_text(sbcoop::codes::encode_invite(invite), out, capacity);
    }

    __declspec(dllexport) int sbcoop_c_code_reply(uint32_t pub_ip, int pub_port, uint32_t lan_ip, int lan_port, int flags,
                                                  const unsigned char* token8, char* out, int capacity)
    {
        sbcoop::codes::Reply reply;
        reply.public_endpoint = {pub_ip, static_cast<uint16_t>(pub_port)};
        reply.lan = {lan_ip, static_cast<uint16_t>(lan_port)};
        reply.flags = static_cast<uint8_t>(flags);
        return put_text(sbcoop::codes::encode_reply(reply, token_of(token8)), out, capacity);
    }

    // kind 1: an invite (its token goes to token_out8); kind 2: a reply, its tag checked against token8
    // (nullptr: not checked). Returns the codes::Error (0 none, 1 mistyped, 2 newer_version, 3 wrong_kind,
    // 4 tag_mismatch, 5 bad_address), or -1 for bad arguments.
    __declspec(dllexport) int sbcoop_c_code_decode(const char* text, int kind, const unsigned char* token8, uint32_t* pub_ip,
                                                   int* pub_port, uint32_t* lan_ip, int* lan_port, int* flags,
                                                   unsigned char* token_out8)
    {
        if (!text || (kind != 1 && kind != 2)) return -1;
        Endpoint pub, lan;
        uint8_t f = 0;
        sbcoop::codes::Error error = sbcoop::codes::Error::None;
        if (kind == 1)
        {
            sbcoop::codes::Invite invite;
            error = sbcoop::codes::decode_invite(text, invite);
            pub = invite.public_endpoint;
            lan = invite.lan;
            f = invite.flags;
            if (token_out8 && error == sbcoop::codes::Error::None) std::memcpy(token_out8, invite.token.data(), invite.token.size());
        }
        else
        {
            sbcoop::codes::Reply reply;
            error = token8 ? sbcoop::codes::decode_reply(text, token_of(token8), reply)
                           : sbcoop::codes::decode_reply_unverified(text, reply);
            pub = reply.public_endpoint;
            lan = reply.lan;
            f = reply.flags;
        }
        if (pub_ip) *pub_ip = pub.ip;
        if (pub_port) *pub_port = pub.port;
        if (lan_ip) *lan_ip = lan.ip;
        if (lan_port) *lan_port = lan.port;
        if (flags) *flags = f;
        return static_cast<int>(error);
    }

    __declspec(dllexport) int sbcoop_c_code_error_name(int error, char* out, int capacity)
    {
        if (error < 0 || error > static_cast<int>(sbcoop::codes::Error::BadAddress)) return put_text("?", out, capacity);
        return put_text(sbcoop::codes::error_name(static_cast<sbcoop::codes::Error>(error)), out, capacity);
    }

    // SBNet_ReadCode: kind, summary and the error name; returns the codes::Error.
    __declspec(dllexport) int sbcoop_c_code_read(const char* text, char* kind, int kind_capacity, char* summary,
                                                 int summary_capacity, char* error, int error_capacity)
    {
        const auto r = sbcoop::codes::read(text ? text : "");
        put_text(r.kind, kind, kind_capacity);
        put_text(r.summary, summary, summary_capacity);
        put_text(sbcoop::codes::error_name(r.error), error, error_capacity);
        return static_cast<int>(r.error);
    }

    __declspec(dllexport) int sbcoop_c_code_log_form(const char* text, char* out, int capacity)
    {
        return put_text(sbcoop::codes::log_form(text ? text : ""), out, capacity);
    }

    __declspec(dllexport) uint32_t sbcoop_c_crc16(const unsigned char* data, int size)
    {
        if (!sized(data, size)) return 0;
        return sbcoop::codes::crc16(data, static_cast<size_t>(size));
    }

    __declspec(dllexport) int sbcoop_c_base32(const unsigned char* data, int size, char* out, int capacity)
    {
        if (!sized(data, size) || size > 4096) return -1;
        return put_text(sbcoop::codes::base32(data, static_cast<size_t>(size)), out, capacity);
    }

    // A Binding request with transaction id `txid12` (CHANGE-REQUEST `change` when not 0).
    __declspec(dllexport) int sbcoop_c_stun_request(const unsigned char* txid12, int change, unsigned char* out, int capacity)
    {
        if (!txid12 || !out) return -1;
        sbcoop::stun::TransactionId id{};
        std::memcpy(id.data(), txid12, id.size());
        const std::string request = sbcoop::stun::binding_request(id, static_cast<uint8_t>(change));
        if (static_cast<int>(request.size()) > capacity) return -2;
        std::memcpy(out, request.data(), request.size());
        return static_cast<int>(request.size());
    }

    // The parse result (0 ok, 1 not_stun, 2 malformed, 3 not_binding_response, 4 no_address, 5 bad_address)
    // and "success=<0|1> txid=<hex> mapped=<ip:port> other=<ip:port> origin=<ip:port> error=<code>".
    __declspec(dllexport) int sbcoop_c_stun_parse(const unsigned char* data, int size, char* out, int capacity)
    {
        if (!sized(data, size)) return -1;
        sbcoop::stun::Response r;
        const auto result = sbcoop::stun::parse_response(data, static_cast<size_t>(size), r);
        put_text("success=" + std::to_string(r.success ? 1 : 0) + " txid=" + sbcoop::hex::encode(r.id.data(), r.id.size()) +
                     " mapped=" + ipv4::text(r.mapped) + " other=" + ipv4::text(r.other) + " origin=" + ipv4::text(r.origin) +
                     " error=" + std::to_string(r.error_code),
                 out, capacity);
        return static_cast<int>(result);
    }

    __declspec(dllexport) int sbcoop_c_make_connect(int kind, uint32_t nonce, uint32_t cookie, const unsigned char* secret,
                                                    int secret_size, const unsigned char* player8, unsigned char* out,
                                                    int capacity)
    {
        if (!sized(secret, secret_size) || !out || capacity < static_cast<int>(sbcoop::udp::kConnectSize)) return -1;
        sbcoop::udp::PlayerId player{};
        if (player8) std::memcpy(player.data(), player8, player.size());
        const std::string c = sbcoop::udp::make_connect(nonce, cookie, static_cast<uint8_t>(kind), secret,
                                                        static_cast<size_t>(secret_size), player);
        std::memcpy(out, c.data(), c.size());
        return static_cast<int>(c.size());
    }

    // 1: the CONNECT's tag is the one `secret` makes; 0: it is not; -1: not a CONNECT.
    __declspec(dllexport) int sbcoop_c_connect_tag_valid(const unsigned char* data, int size, const unsigned char* secret,
                                                         int secret_size)
    {
        sbcoop::udp::Connect c;
        if (!sized(data, size) || !sized(secret, secret_size) || !sbcoop::udp::parse_connect(data, static_cast<size_t>(size), c))
            return -1;
        return sbcoop::udp::connect_tag_valid(c, secret, static_cast<size_t>(secret_size)) ? 1 : 0;
    }

    __declspec(dllexport) int sbcoop_c_make_punch(uint32_t round, unsigned char* out, int capacity)
    {
        const std::string p = sbcoop::udp::make_punch(round);
        if (!out || capacity < static_cast<int>(p.size())) return -1;
        std::memcpy(out, p.data(), p.size());
        return static_cast<int>(p.size());
    }

    // The pair verdict and the auto-reconnect verdict for two flags bytes ("" when none applies).
    __declspec(dllexport) int sbcoop_c_nat_verdicts(int host_flags, int joiner_flags, char* pair, int pair_capacity,
                                                    char* reconnect, int reconnect_capacity)
    {
        sbcoop::NatFlags host, joiner;
        if (!sbcoop::NatFlags::from_byte(static_cast<uint8_t>(host_flags), host) ||
            !sbcoop::NatFlags::from_byte(static_cast<uint8_t>(joiner_flags), joiner))
            return 0;
        put_text(sbcoop::pair_verdict(host, joiner), pair, pair_capacity);
        put_text(sbcoop::reconnect_verdict(host, joiner), reconnect, reconnect_capacity);
        return 1;
    }

    __declspec(dllexport) int sbcoop_c_nat_describe(int flags, char* out, int capacity)
    {
        sbcoop::NatFlags f;
        if (!sbcoop::NatFlags::from_byte(static_cast<uint8_t>(flags), f)) return -1;
        return put_text(f.describe(), out, capacity);
    }
}

// 1.3.0: the client's FrameQueues behind test handles (tests/test_native.py FrameQueuesTest): what SBNet_Poll keeps when
// the incoming queue overflows.
namespace
{
    class TestQueues
    {
      public:
        int64_t add()
        {
            std::lock_guard lock(m_mutex);
            const int64_t handle = m_next++;
            m_queues[handle] = std::make_unique<sbcoop::FrameQueues>();
            return handle;
        }
        sbcoop::FrameQueues* find(int64_t handle)
        {
            std::lock_guard lock(m_mutex);
            const auto it = m_queues.find(handle);
            return it == m_queues.end() ? nullptr : it->second.get();
        }
        void remove(int64_t handle)
        {
            std::lock_guard lock(m_mutex);
            m_queues.erase(handle);
        }

      private:
        std::mutex m_mutex;
        std::map<int64_t, std::unique_ptr<sbcoop::FrameQueues>> m_queues;
        int64_t m_next = 1;
    };

    TestQueues& test_queues()
    {
        static auto* instance = new TestQueues();
        return *instance;
    }
} // namespace

extern "C"
{
    __declspec(dllexport) int64_t sbcoop_c_queues_new() { return test_queues().add(); }

    // A frame arrives from the relay (the connection thread's push_in).
    __declspec(dllexport) void sbcoop_c_queues_push_in(int64_t handle, const char* frame)
    {
        if (sbcoop::FrameQueues* queues = test_queues().find(handle); queues && frame) queues->push_in(std::string(frame));
    }

    // The oldest kept frame (SBNet_Poll): its length, -1 when none is waiting, -2 when it does not fit.
    __declspec(dllexport) int sbcoop_c_queues_poll(int64_t handle, char* out, int capacity)
    {
        sbcoop::FrameQueues* queues = test_queues().find(handle);
        std::string frame;
        if (!queues || !queues->poll(frame)) return -1;
        return copy_out(frame, out, capacity);
    }

    __declspec(dllexport) void sbcoop_c_queues_free(int64_t handle) { test_queues().remove(handle); }
}

// 1.3.0 review: RelayRules on its own behind test handles (tests/test_native.py RelayRulesTest), without sockets: what it
// delivers and refuses, in order, and how many times it worked out every member's D.
namespace
{
    struct TestRules
    {
        std::deque<std::string> out; // "<id>|<text>" delivered, "<id>!<reason>" refused
        std::unique_ptr<sbcoop::RelayRules> rules;
    };

    class TestRulesTable
    {
      public:
        int64_t add(const char* motd)
        {
            auto test = std::make_unique<TestRules>();
            std::deque<std::string>* out = &test->out;
            test->rules = std::make_unique<sbcoop::RelayRules>(
                [out](int id, const std::string& text, bool) { out->push_back(std::to_string(id) + "|" + text); },
                [out](int id, const std::string& reason) { out->push_back(std::to_string(id) + "!" + reason); },
                std::string(motd ? motd : ""));
            std::lock_guard lock(m_mutex);
            const int64_t handle = m_next++;
            m_rules[handle] = std::move(test);
            return handle;
        }
        TestRules* find(int64_t handle)
        {
            std::lock_guard lock(m_mutex);
            const auto it = m_rules.find(handle);
            return it == m_rules.end() ? nullptr : it->second.get();
        }
        void remove(int64_t handle)
        {
            std::lock_guard lock(m_mutex);
            m_rules.erase(handle);
        }

      private:
        std::mutex m_mutex;
        std::map<int64_t, std::unique_ptr<TestRules>> m_rules;
        int64_t m_next = 1;
    };

    TestRulesTable& test_rules()
    {
        static auto* instance = new TestRulesTable();
        return *instance;
    }
} // namespace

extern "C"
{
    __declspec(dllexport) int64_t sbcoop_c_rules_new(const char* motd) { return test_rules().add(motd); }

    __declspec(dllexport) void sbcoop_c_rules_join(int64_t handle, int id)
    {
        if (TestRules* test = test_rules().find(handle)) test->rules->join(id);
    }

    // A frame from member `id`: `size` bytes (it may hold a NUL).
    __declspec(dllexport) void sbcoop_c_rules_receive(int64_t handle, int id, const char* frame, int size)
    {
        TestRules* test = test_rules().find(handle);
        if (test && frame && size >= 0) test->rules->receive(id, std::string(frame, static_cast<size_t>(size)));
    }

    __declspec(dllexport) void sbcoop_c_rules_refuse(int64_t handle, int id, const char* reason)
    {
        if (TestRules* test = test_rules().find(handle)) test->rules->refuse(id, reason ? reason : "");
    }

    __declspec(dllexport) void sbcoop_c_rules_leave(int64_t handle, int id)
    {
        if (TestRules* test = test_rules().find(handle)) test->rules->leave(id);
    }

    // The oldest output ("<id>|<text>" or "<id>!<reason>"): its length, -1 when none is waiting, -2 when it does not fit.
    __declspec(dllexport) int sbcoop_c_rules_poll(int64_t handle, char* out, int capacity)
    {
        TestRules* test = test_rules().find(handle);
        if (!test || test->out.empty()) return -1;
        const int n = copy_out(test->out.front(), out, capacity);
        if (n >= 0) test->out.pop_front();
        return n;
    }

    __declspec(dllexport) int64_t sbcoop_c_rules_demand_updates(int64_t handle)
    {
        TestRules* test = test_rules().find(handle);
        return test ? static_cast<int64_t>(test->rules->demand_updates()) : -1;
    }

    __declspec(dllexport) void sbcoop_c_rules_free(int64_t handle) { test_rules().remove(handle); }
}
