// One player's link on the in-game host: its UdpLink, the frames it is assembling, and how it ends
// (closing: flush what is queued, then BYE; dead: gone at the next reap). What its frames mean is
// RelayRules' job; who it is to the gate is HostGate's. Host thread only.
#pragma once

#include "endpoint.hpp"
#include "relay_rules.hpp"
#include "udp_link.hpp"
#include "wire.hpp"

#include <chrono>
#include <cstdint>

namespace sbcoop
{
    class RelayPeer
    {
      public:
        using Clock = std::chrono::steady_clock;
        static constexpr int kByeCopies = 3; // spec section 1: BYE three times

        RelayPeer(int id, const Endpoint& address, uint32_t nonce, uint32_t session, UdpLink::Send send, Clock::time_point now);

        int id() const { return m_id; }
        const Endpoint& address() const { return m_address; }
        uint32_t nonce() const { return m_nonce; }
        UdpLink& link() { return m_link; }
        const UdpLink& link() const { return m_link; }

        bool dead() const { return m_dead; }
        void kill() { m_dead = true; }
        bool closing() const { return m_closing; }
        void begin_closing(Clock::time_point now);
        Clock::time_point closing_since() const { return m_closing_since; }

        // Hands one datagram to the link and every frame or message it completes to `rules`. A BYE kills
        // the peer; while closing, what arrives is acknowledged but not acted on.
        void on_datagram(const unsigned char* data, size_t size, Clock::time_point now, RelayRules& rules);
        // The link's last word: BYE kByeCopies times.
        void say_bye();

      private:
        int m_id;
        Endpoint m_address;
        uint32_t m_nonce;
        UdpLink m_link;
        FrameReader m_reader;
        bool m_closing = false;
        Clock::time_point m_closing_since{};
        bool m_dead = false;
    };
} // namespace sbcoop
