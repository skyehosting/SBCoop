// One measurement of what this socket's router does (spec section 5), on a StunProbe its owner
// feeds. Mapping: the configured STUN servers are asked from the same socket at once; two servers
// with different IPs that report the same address mean endpoint-independent mapping, different
// addresses endpoint-dependent; port kept when the reported port is the socket's own; no NAT when
// the reported address is one of this PC's. Filtering: on the first change server that answers a
// plain request with a usable OTHER-ADDRESS, a CHANGE-REQUEST for IP and port and one for the port
// only go out together: the first answered means independent filtering, else the second means
// address filtering, else (both unanswered) address-and-port; anything else stays unknown.
// MappingMonitor runs these and decides what to announce.
#pragma once

#include "nat_flags.hpp"
#include "stun_probe.hpp"

#include <chrono>
#include <string>
#include <utility>
#include <vector>

namespace sbcoop
{
    class NetworkCheck
    {
      public:
        using Clock = std::chrono::steady_clock;
        struct Server
        {
            Endpoint address;
            std::string name; // as configured ("stun.example.org:3478"), for texts
        };
        struct Config
        {
            std::vector<Server> servers;        // mapping servers
            std::vector<Server> change_servers; // RFC 5780 servers for the filtering test
            uint16_t local_port = 0;            // the socket's port
            std::vector<uint32_t> local_ips;    // this PC's own addresses
        };
        struct Answer
        {
            size_t server = 0; // index into Config::servers
            Endpoint mapped;
            Clock::time_point at{};
        };
        enum class State { Idle, Running, Done, Failed };

        static constexpr size_t kMaxServers = 4; // asked at once from each list

        NetworkCheck(StunProbe& probe, Config config);

        void start(bool filtering, Clock::time_point now);
        // Reads the probe's results: call it after the probe has had the datagrams and its tick.
        void tick(Clock::time_point now);
        void cancel();

        State state() const { return m_state; }
        const Config& config() const { return m_config; }
        const std::vector<Answer>& answers() const { return m_answers; } // in Config::servers order once done
        NatFlags flags() const;
        Endpoint public_endpoint() const;
        std::string servers_text() const;
        std::string summary() const;
        std::string error() const;

        // The mapping half of the flags from (server, reported address) pairs, in server order.
        static NatFlags mapping_of(const std::vector<std::pair<Endpoint, Endpoint>>& answers, uint16_t local_port,
                                   const std::vector<uint32_t>& local_ips);
        // A name fit for event texts: printable ASCII without '|' or ',', at most 64 characters.
        static std::string clean_name(const std::string& name);

      private:
        struct Asked
        {
            size_t server = 0;
            int id = 0;
        };

        void collect_mapping();
        void step_filtering(Clock::time_point now);
        void finish();

        StunProbe& m_probe;
        Config m_config;
        State m_state = State::Idle;
        std::vector<Asked> m_mapping_asked;
        std::vector<Answer> m_answers;
        bool m_mapping_done = false;
        bool m_filtering_wanted = false;
        bool m_filtering_done = false;
        std::vector<Asked> m_change_asked;
        bool m_change_started = false;
        int m_change_both = 0;
        int m_change_port = 0;
        NatFiltering m_filtering = NatFiltering::Unknown;
        Endpoint m_fallback_public; // from a change server, when no mapping server answered
        size_t m_fallback_server = 0;
    };
} // namespace sbcoop
