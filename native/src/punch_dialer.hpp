// A joiner dialing an invite code (spec section 4), without the socket: everything that arrives on the
// dial socket before the link is made goes through on_datagram, datagrams leave through Send, time
// comes in as `now`. NetClient binds the socket (client_port), drives this until it is Connected, then
// connect()s the socket to host_endpoint and runs the usual UdpLink pump with the session.
//   * Candidates: the invite's public endpoint; its LAN endpoint when the invite is LAN only, when this
//     PC's STUN fails, when both public IPs match, or when the LAN address is in one of this PC's
//     subnets; and peer-reflexive sources: a PUNCH from the host's IP on any port adds its source and
//     gets a CONNECT at once (at most 4 a second). Nothing is ever sent anywhere else.
//   * STUN (MappingMonitor, mapping only) runs alongside from the start; dialing never waits for it.
//   * Cadence: a CONNECT (kind 1, tagged with the invite token) to every candidate every 1 s for 180 s
//     (60 s for a remembered host), then every 15 s, giving up after 30 min.
//   * The first source that answers CHALLENGE with our nonce is locked onto (5 s for its ACCEPT, else it
//     is let go); PUNCHes seen without a CHALLENGE for 10 s flag one_way.
#pragma once

#include "invite_code.hpp"
#include "mapping_monitor.hpp"
#include "udp_link.hpp"

#include <chrono>
#include <deque>
#include <functional>
#include <string>
#include <vector>

namespace sbcoop
{
    class PunchDialer
    {
      public:
        using Clock = std::chrono::steady_clock;
        using Send = std::function<void(const Endpoint& to, const std::string& datagram)>;
        enum class Phase { Idle, Stun, Dialing, Answering, Locked, Connected, Failed };
        enum class Path { None, Lan, Public, Reflexive };

        struct Config
        {
            codes::Invite invite;
            bool remembered = false; // an auto target: 60 s of fast dialing instead of 180 s
            udp::PlayerId player{};
            uint16_t local_port = 0; // the dial socket's bound port
            uint32_t lan_ip = 0;     // this PC's LAN address, for the reply code
            std::vector<Subnet> adapter_subnets;
            std::vector<uint32_t> adapter_ips;
            std::vector<NetworkCheck::Server> stun_servers;
            // RFC 5780 servers for coop_netcheck on the dial socket (the dial's own STUN never uses them)
            std::vector<NetworkCheck::Server> change_servers;
        };
        // SBNet_ClientInfo (phase, flags, punches, path, replyCode, hostEndpoint) and more.
        struct Info
        {
            Phase phase = Phase::Idle;
            NatFlags own;  // from STUN; lan_only until it answers
            NatFlags host; // from the invite
            int punches = 0;
            Path path = Path::None;
            std::string reply_code; // "" until STUN answers; a LAN-only reply when it fails
            Endpoint host_endpoint; // the locked source: once connected, the host endpoint actually used
            bool one_way = false;
            std::string error;      // Failed: why ("the host refused us: <reason>", "gave up ...", "cancelled")
            std::string verdict;    // the pair verdict once both sides' flags are known
            uint32_t session = 0;   // Connected
            std::string candidates; // "ip:port,ip:port"
        };

        static constexpr auto kFastEvery = std::chrono::seconds(1);
        static constexpr auto kSlowEvery = std::chrono::seconds(15);
        static constexpr auto kFastTyped = std::chrono::seconds(180);
        static constexpr auto kFastRemembered = std::chrono::seconds(60);
        static constexpr auto kGiveUp = std::chrono::minutes(30);
        static constexpr auto kLockedEvery = std::chrono::milliseconds(500);
        static constexpr auto kLockFor = std::chrono::seconds(5);
        static constexpr auto kOneWayAfter = std::chrono::seconds(10);
        static constexpr size_t kReflexivePerSecond = 4;
        static constexpr size_t kMaxCandidates = 8;

        PunchDialer(Config config, Send send, SecureRandom random);
        PunchDialer(const PunchDialer&) = delete;
        PunchDialer& operator=(const PunchDialer&) = delete;

        void start(Clock::time_point now); // the first CONNECTs and the STUN requests go out at once
        // True when the datagram was the dialer's (STUN, CHALLENGE, ACCEPT, REFUSE or PUNCH for it).
        bool on_datagram(const Endpoint& from, const unsigned char* data, size_t size, Clock::time_point now);
        void tick(Clock::time_point now);
        void cancel();
        Info info() const;
        MappingMonitor& monitor() { return m_monitor; } // coop_netcheck on the live dial socket

        static const char* phase_name(Phase phase);
        static const char* path_name(Path path);

      private:
        struct Candidate
        {
            Endpoint address;
            Path kind = Path::Public;
            Clock::time_point next{};
        };

        Candidate* find(const Endpoint& e);
        bool add(const Endpoint& e, Path kind, Clock::time_point next);
        bool host_ip(uint32_t ip) const;
        void connect_to(const Endpoint& to, uint32_t cookie);
        void on_punch(const Endpoint& from, Clock::time_point now);
        void on_challenge(const Endpoint& from, uint32_t cookie, Clock::time_point now);
        void fail(std::string why);
        void follow_monitor(Clock::time_point now);
        void refresh_reply();
        Clock::duration every(Clock::time_point now) const;

        Config m_config;
        Send m_send;
        SecureRandom m_random;
        MappingMonitor m_monitor;
        NatFlags m_host_flags;
        std::vector<Candidate> m_candidates;
        std::deque<Clock::time_point> m_reflexive_sends;
        uint32_t m_nonce = 0;
        bool m_started = false;
        Clock::time_point m_start{};
        bool m_locked = false;
        Endpoint m_locked_to;
        Path m_locked_kind = Path::None;
        uint32_t m_cookie = 0;
        Clock::time_point m_locked_at{}, m_locked_next{};
        bool m_connected = false;
        uint32_t m_session = 0;
        bool m_failed = false;
        std::string m_error;
        int m_punches = 0;
        Clock::time_point m_first_punch{};
        bool m_challenged = false;
        bool m_one_way = false;
        std::string m_reply;
    };
} // namespace sbcoop
