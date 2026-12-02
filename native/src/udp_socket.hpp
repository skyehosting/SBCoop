// A non-blocking IPv4 UDP socket bound to 0.0.0.0: the in-game host's, a joiner's dial socket (spec
// section 4) and a network check's. Bound with SO_EXCLUSIVEADDRUSE (nobody can share its port), with
// SIO_UDP_CONNRESET off (an ICMP "port unreachable" for an earlier send must not fail the next
// receive) and a 4 MB receive buffer. It owns the handle: moved, never copied, closed by its destructor.
#pragma once

#include "endpoint.hpp"

#include <cstddef>
#include <cstdint>
#include <string>

namespace sbcoop
{
    class UdpSocket
    {
      public:
        // Reset: an ICMP "port unreachable" came back for an earlier send (only with report_unreachable).
        enum class Receive { Datagram, Empty, Reset, Error };

        UdpSocket() = default;
        ~UdpSocket();
        UdpSocket(UdpSocket&& other) noexcept;
        UdpSocket& operator=(UdpSocket&& other) noexcept;
        UdpSocket(const UdpSocket&) = delete;
        UdpSocket& operator=(const UdpSocket&) = delete;

        // Binds 0.0.0.0:port (0: a port the OS picks). False with the error text; `busy` (when given) is
        // set when another socket holds the port. `report_unreachable` keeps SIO_UDP_CONNRESET on: a dial
        // by address to one host reads an ICMP "port unreachable" as "nobody listens there".
        bool open(uint16_t port, std::string& error, bool* busy = nullptr, bool report_unreachable = false);
        bool is_open() const;
        uint16_t port() const { return m_port; }

        // Waits up to `timeout_ms` for a datagram: true when one is waiting.
        bool wait(int timeout_ms) const;
        // One datagram: Datagram with its size and source, Empty when nothing waits, Error for a datagram
        // that could not be read (too long, or a socket error): skip it.
        Receive receive(unsigned char* buffer, size_t capacity, size_t& size, Endpoint& from);
        bool send_to(const Endpoint& to, const std::string& datagram);

        // Fixes the peer: from now on only its datagrams arrive and send() goes to it.
        bool connect_to(const Endpoint& peer);
        bool send(const std::string& datagram);
        // The raw SOCKET (for the existing link pump, which reads a connected socket).
        uintptr_t handle() const { return m_socket; }

        void close();

      private:
        uintptr_t m_socket = ~uintptr_t(0);
        uint16_t m_port = 0;
    };
} // namespace sbcoop
