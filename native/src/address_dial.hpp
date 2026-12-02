// A dial by address (connect <ip>, the host's own loopback link, a d1 last host): the name resolved,
// a socket connect()ed to the host (an ICMP "port unreachable" reads as "nobody listens there"), then
// the handshake: CONNECT, CHALLENGE, CONNECT with the cookie, ACCEPT, resent every 500 ms for 12 s.
// The host's own client presents the in-process host's local key (kind 3, spec section 1); every other
// dial sends the 1.1.0 CONNECT (kind 0, no player id: only invite joins make friends).
#pragma once

#include "client_link.hpp"
#include "secure_random.hpp"
#include "udp_link.hpp"
#include "udp_socket.hpp"

#include <cstdint>
#include <functional>
#include <string>

namespace sbcoop
{
    class AddressDial
    {
      public:
        // The local key of the host running in this process on `port`, if it is the one dialed.
        using LocalKey = std::function<bool(uint16_t port, udp::LocalKey& out)>;

        static constexpr int kTimeoutMs = 12000; // the mod reports at 10 s, then retries
        static constexpr int kResendMs = 500;

        AddressDial(std::string host, uint16_t port, LocalKey local_key, SecureRandom random);

        // True with `socket` connected to the host and the session; false with the link failed.
        bool run(ClientLink& link, UdpSocket& socket, uint32_t& session);

      private:
        bool open(ClientLink& link, UdpSocket& socket, Endpoint& host);

        std::string m_host;
        uint16_t m_port;
        LocalKey m_local_key;
        SecureRandom m_random;
    };
} // namespace sbcoop
