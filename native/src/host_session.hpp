// One hosted session on the host thread (spec sections 1 to 3): the gate (admission, STUN, punching,
// codes, events), the established links (PeerTable) and the protocol rules (RelayRules). A CONNECT, and
// any datagram from an address without a link, goes to the gate; everything else to that address's link.
// RelayHost owns the socket and the thread and feeds this; GuardedSession serialises the game thread's
// requests (gate()) with the host thread.
#pragma once

#include "host_events.hpp"
#include "host_gate.hpp"
#include "peer_table.hpp"
#include "relay_rules.hpp"
#include "secure_random.hpp"
#include "udp_socket.hpp"

#include <chrono>
#include <string>

namespace sbcoop
{
    class HostSession
    {
      public:
        using Clock = std::chrono::steady_clock;
        struct Setup
        {
            HostGate::Config gate;
            std::string motd; // the W motd: "<hostName>'s game"
        };

        HostSession(Setup setup, UdpSocket& socket, HostEvents& events, SecureRandom random);
        HostSession(const HostSession&) = delete;
        HostSession& operator=(const HostSession&) = delete;

        void start(Clock::time_point now);
        void on_datagram(const Endpoint& from, const unsigned char* data, size_t size, Clock::time_point now);
        // The gate's timers, every link's resends and acknowledgements, then the reaping.
        void tick(Clock::time_point now);
        // A graceful close begins: Q|<reason> to every member that was not refused, greeted or not; every
        // link starts closing; the gate refuses newcomers and stops punching and STUN. Returns how many were told.
        int begin_close(const std::string& reason, Clock::time_point now);
        int live() const { return m_peers.live(); }
        // The end: BYE to every link still there.
        void end() { m_peers.bye_all(); }

        HostGate& gate() { return m_gate; }

        // "<name>'s game" for a clean name (printable ASCII without '|', trimmed, at most 24), else the
        // 1.1.0 motd.
        static std::string motd_for(const std::string& host_name);

      private:
        HostGate::Links links();
        void joined(const HostGate::Joined& joined);

        UdpSocket& m_socket;
        PeerTable m_peers;
        RelayRules m_rules;
        HostGate m_gate;
        Clock::time_point m_now{}; // when the datagram being handled arrived (a link made for it starts then)
    };
} // namespace sbcoop
