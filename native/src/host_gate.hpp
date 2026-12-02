// Everything the in-game host does with a datagram that is not part of an established link, on its
// one UDP socket, without the socket (spec sections 1 to 3 and 5):
//   * STUN answers go to the MappingMonitor first (they start with 0x01, like DATA);
//   * a CONNECT goes through Admission, then the version, the close, a lost ACCEPT, the HandshakeCookie
//     and the capacity; the answer always goes to the observed source, which is recorded
//     (peer-reflexive); a finished handshake sends ACCEPT and hands the link to the owner (Links::joined);
//   * PUNCH is never answered; PunchScheduler's bursts and knocks go out from tick();
//   * events for the mod (HostEvents: M, U, F, T; RelayHost adds C at the end of a close).
// RelayHost owns it for one session: it calls on_datagram for every CONNECT and for any datagram from
// an address without a link, tick() every loop, greeted() and link_closed() as links change, and
// set_closing() when a close begins. Not thread-safe: calls from the game thread (invites(),
// network(), monitor()) must be serialised with the host thread by the owner.
#pragma once

#include "admission.hpp"
#include "handshake_cookie.hpp"
#include "host_events.hpp"
#include "host_invites.hpp"
#include "mapping_monitor.hpp"
#include "punch_scheduler.hpp"

#include <chrono>
#include <functional>
#include <map>
#include <string>
#include <string_view>
#include <vector>

namespace sbcoop
{
    class HostGate
    {
      public:
        using Clock = std::chrono::steady_clock;
        using Send = std::function<void(const Endpoint& to, const std::string& datagram)>;

        struct Joined
        {
            Endpoint from;
            uint32_t nonce = 0;
            uint32_t session = 0;
            udp::PlayerId player{};
            Admission::Trust trust = Admission::Trust::None;
        };
        // What the gate asks of the owner of the established links (RelayHost's peers).
        struct Links
        {
            // The session of the live link `from` opened with `nonce`: its ACCEPT was lost, send it again.
            std::function<bool(const Endpoint& from, uint32_t nonce, uint32_t& session)> find;
            // Live links, not counting one from `from` (a finished handshake from there replaces it).
            std::function<int(const Endpoint& from)> live_except;
            // A handshake finished and its ACCEPT is sent: make the link (replacing any link from `from`).
            std::function<void(const Joined& joined)> joined;
        };
        struct Config
        {
            uint16_t port = 0; // the socket's bound port
            int max_clients = 32;
            Admission::Mode mode = Admission::Mode::Invite;
            udp::Token token{};        // from the settings; all zero: start() makes one
            udp::LocalKey local_key{}; // all zero: start() makes one (hand it to the host's own client)
            std::vector<Subnet> adapter_subnets;
            std::vector<uint32_t> adapter_ips;
            uint32_t lan_ip = 0; // the LAN address invites name
            std::vector<Subnet> trusted_ranges;
            std::vector<NetworkCheck::Server> stun_servers;
            std::vector<NetworkCheck::Server> change_servers;
        };
        // SBNet_HostNetwork.
        struct Network
        {
            NatFlags flags;
            Endpoint public_endpoint; // none until a STUN server answered
            Endpoint lan;
            int age_seconds = -1; // since the last answer that confirmed the mapping; -1 = none yet
        };
        struct Stats
        {
            size_t links = 0, bursts = 0, friends = 0, duplicate_players = 0;
            Admission::Counters admission;
        };

        static constexpr const char* kInviteOnly = "this host uses invite codes: ask for one";
        static constexpr const char* kClosing = "the session is closing";
        static constexpr const char* kFull = "relay full";
        static constexpr size_t kMaxTracked = 256; // links the gate remembers (player id, trust)

        HostGate(Config config, Send send, Links links, HostEvents& events, SecureRandom random);
        HostGate(const HostGate&) = delete;
        HostGate& operator=(const HostGate&) = delete;

        // Makes the cookie secret (and the token and local key when not configured), starts STUN.
        void start(Clock::time_point now);
        // True when the datagram was the gate's (STUN, CONNECT, PUNCH); false: not for the gate (drop it).
        bool on_datagram(const Endpoint& from, const unsigned char* data, size_t size, Clock::time_point now);
        void tick(Clock::time_point now);
        // The link from `from` said hello as `name`: event F for a joiner with a player id.
        void greeted(const Endpoint& from, std::string_view name);
        // The link from `from` is gone: a greeted friend's last observed endpoint is knocked from now on.
        void link_closed(const Endpoint& from, Clock::time_point now);
        // A close began: CONNECTs get REFUSE "the session is closing"; no more punching or STUN.
        void set_closing();
        // coop_admission while hosting: the next CONNECT is decided in the new mode.
        void set_mode(Admission::Mode mode) { m_admission.set_mode(mode); }

        HostInvites& invites() { return m_invites; }
        MappingMonitor& monitor() { return m_monitor; }
        Network network(Clock::time_point now) const;
        const udp::LocalKey& local_key() const { return m_local_key; }
        Stats stats() const;

      private:
        struct Tracked
        {
            udp::PlayerId player{};
            Admission::Trust trust = Admission::Trust::None;
            bool greeted = false;
        };

        void on_connect(const Endpoint& from, const unsigned char* data, size_t size, Clock::time_point now);
        Endpoint lan_endpoint() const;

        Config m_config;
        Send m_send;
        Links m_links;
        HostEvents& m_events;
        SecureRandom m_random;
        MappingMonitor m_monitor;
        Admission m_admission;
        PunchScheduler m_scheduler;
        HostInvites m_invites;
        HandshakeCookie m_cookie{0};
        udp::LocalKey m_local_key{};
        std::map<uint64_t, Tracked> m_tracked; // by endpoint key
        bool m_started = false;
        bool m_closing = false;
    };
} // namespace sbcoop
