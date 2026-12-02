// A dial by invite code (spec section 4): the PunchDialer run on the dial socket (client_port, bound
// with SO_EXCLUSIVEADDRUSE and SIO_UDP_CONNRESET off; if a dial of ours still holds the port, its thread
// lets it go within a moment and this waits up to 1 s, then takes an OS port with the warning). The
// STUN server names are looked up first (at most 1 s; usually done in the background already: dialing
// never waits for a STUN answer). What SBNet_ClientInfo reports is published every round, and
// coop_netcheck runs on this socket when asked. Connected, the socket is connect()ed to the host endpoint
// the dialer locked onto, ready for the link's pump.
#pragma once

#include "adapter_source.hpp"
#include "client_link.hpp"
#include "invite_code.hpp"
#include "net_config.hpp"
#include "secure_random.hpp"
#include "server_resolver.hpp"
#include "udp_socket.hpp"

#include <chrono>
#include <memory>
#include <string>

namespace sbcoop
{
    class CodeDial
    {
      public:
        struct Plan
        {
            codes::Invite invite;
            bool remembered = false;            // an auto target: 60 s of fast dialing, not 180 s
            NetConfig::Values settings;         // client_port, player id, STUN lists
            std::shared_ptr<ClientLink> holder; // a dial of ours still holding client_port, if any
        };

        static constexpr auto kPortWait = std::chrono::seconds(1);
        static constexpr auto kResolveWait = std::chrono::seconds(1);

        CodeDial(Plan plan, AdapterSource& adapters, ServerResolver& resolver, SecureRandom random);

        // The warning when client_port is taken by another program and `fallback_port` is used instead.
        static std::string busy_warning(uint16_t client_port, uint16_t fallback_port);

        // `socket`: already bound by the caller, or closed (then client_port is bound here once the holder
        // let it go). True with `socket` connected to the host and the session; false with the link failed.
        bool run(ClientLink& link, UdpSocket& socket, uint32_t& session);

      private:
        bool bind(ClientLink& link, UdpSocket& socket);

        Plan m_plan;
        AdapterSource& m_adapters;
        ServerResolver& m_resolver;
        SecureRandom m_random;
    };
} // namespace sbcoop
