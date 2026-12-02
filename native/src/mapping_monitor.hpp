// What the internet sees of one socket, kept current while the socket lives: the host's while it
// hosts, a joiner's dial socket while it waits. The first NetworkCheck runs at start; a mapping-only
// recheck follows every 5 minutes. Each server is compared only with its own earlier answers, and a
// changed answer is announced only once a second answer from the same server agrees (a confirm query
// goes out 2 s after the first). A full check (coop_netcheck) can be asked for at any time.
// The owner forwards every datagram of the socket through on_datagram first and calls tick.
#pragma once

#include "network_check.hpp"

#include <chrono>
#include <map>
#include <string>
#include <utility>
#include <vector>

namespace sbcoop
{
    class MappingMonitor
    {
      public:
        using Clock = std::chrono::steady_clock;

        struct Mapping
        {
            bool known = false; // a STUN server answered: public_endpoint is real
            NatFlags flags;     // lan_only until one answers
            Endpoint public_endpoint;
            std::string servers; // the servers behind it, for the M event
            Clock::time_point at{};
        };
        // The latest full check (the first one, or coop_netcheck), as SBNet_NetCheckResult reports it.
        struct Report
        {
            NetworkCheck::State state = NetworkCheck::State::Idle;
            std::string summary;
            std::string error;
        };

        static constexpr auto kRecheckEvery = std::chrono::minutes(5);
        static constexpr auto kConfirmAfter = std::chrono::seconds(2);
        static constexpr int kConfirmRounds = 2; // per recheck
        static constexpr auto kKeepaliveEvery = std::chrono::seconds(15); // keep_alive(true): the host's mapping

        // `filtering_first`: the first check also measures filtering (the host does; a joiner need not).
        MappingMonitor(StunProbe::Send send, SecureRandom random, NetworkCheck::Config config, bool filtering_first);
        MappingMonitor(const MappingMonitor&) = delete;
        MappingMonitor& operator=(const MappingMonitor&) = delete;

        void start(Clock::time_point now);
        // One plain request to a server that answered before, every kKeepaliveEvery between checks, so the
        // router keeps this socket's mapping (and its port) while nothing else goes out.
        void keep_alive(bool on) { m_keepalive = on; }
        void stop(); // no more STUN from this socket
        bool on_datagram(const Endpoint& from, const unsigned char* data, size_t size, Clock::time_point now);
        void tick(Clock::time_point now);
        // coop_netcheck: a full check now. False while another full check runs.
        bool run_check(Clock::time_point now);

        // True once after the mapping was found or changed.
        bool take_announcement();
        // True once after the first check found no STUN answer; `reason` says why.
        bool take_failure(std::string& reason);
        const Mapping& mapping() const { return m_mapping; }
        bool first_done() const { return m_first_done; }
        Report report() const;

      private:
        enum class Run { None, First, Recheck, User };

        void check_finished(Clock::time_point now);
        // Folds answers in; `confirm`: a changed answer needs a second agreeing one first.
        bool fold(const std::vector<std::pair<Endpoint, Endpoint>>& answers, bool confirm, Clock::time_point now);
        void recompute(Clock::time_point now);
        void step_confirm(Clock::time_point now);
        std::vector<std::pair<Endpoint, Endpoint>> answers_of_check() const;

        StunProbe m_probe;
        NetworkCheck m_check;
        bool m_filtering_first;
        bool m_active = false;
        Run m_run = Run::None;
        bool m_first_done = false;
        Clock::time_point m_next_recheck{};
        std::map<uint64_t, Endpoint> m_history; // server endpoint key -> its last confirmed answer
        std::map<uint64_t, Endpoint> m_pending; // server endpoint key -> a changed answer not yet confirmed
        bool m_confirm_due = false;
        Clock::time_point m_confirm_at{};
        std::vector<std::pair<uint64_t, int>> m_confirm_asked; // (server key, transaction)
        int m_confirm_rounds = 0;
        bool m_keepalive = false;
        Clock::time_point m_next_keepalive{};
        NatFiltering m_filtering = NatFiltering::Unknown;
        Mapping m_mapping;
        bool m_announce = false;
        bool m_failure = false;
        std::string m_failure_reason;
        Report m_report;
    };
} // namespace sbcoop
