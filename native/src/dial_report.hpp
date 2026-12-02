// What a dial by invite code shows the game thread (SBNet_ClientInfo, spec section 9), and coop_netcheck
// on its live dial socket (spec section 5): the dial thread publishes what its PunchDialer knows every
// round, the game thread reads it and asks for a check, which the dial thread starts on its own socket.
// Thread-safe.
#pragma once

#include "mapping_monitor.hpp"
#include "punch_dialer.hpp"

#include <mutex>
#include <string>

namespace sbcoop
{
    class DialReport
    {
      public:
        struct View
        {
            bool by_code = false;   // a dial by invite code (else SBNet_ClientInfo has nothing to say)
            bool dialing = false;   // its socket still takes STUN: coop_netcheck can run on it
            PunchDialer::Info info; // kept once connected: the path and the host endpoint actually used
            std::string warning;    // e.g. the client port was busy and an OS port is used
            uint16_t port = 0;      // the dial socket's port
            MappingMonitor::Report netcheck;
        };

        // The dial thread.
        void begin(uint16_t port);
        void publish(const PunchDialer::Info& info, bool dialing, const MappingMonitor::Report& netcheck);
        void warn(std::string text);
        bool netcheck_wanted() const;
        void netcheck_started();

        // The game thread: false when no dial by code that can still run a check is under way.
        bool ask_netcheck();
        View view() const;

      private:
        mutable std::mutex m_mutex;
        View m_view;
        bool m_netcheck_wanted = false;
    };
} // namespace sbcoop
