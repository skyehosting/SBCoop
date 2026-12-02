// The in-game host's established links (RelayPeer), by address and by relay id: what RelayRules'
// deliver and refuse callbacks reach, backpressure (poses dropped over 1 MiB of backlog, the link closed
// over 4 MiB), and the reaping of links that timed out (hello 10 s, idle 20 s), died or finished closing
// (flushed, or 2 s past their close). Host thread only.
#pragma once

#include "relay_peer.hpp"

#include <chrono>
#include <functional>
#include <map>
#include <memory>
#include <string>

namespace sbcoop
{
    class PeerTable
    {
      public:
        using Clock = std::chrono::steady_clock;
        using Gone = std::function<void(const RelayPeer& peer)>;

        static constexpr auto kHelloTimeout = std::chrono::seconds(10);
        static constexpr auto kIdleTimeout = std::chrono::seconds(20);
        static constexpr auto kCloseGrace = std::chrono::seconds(2);
        static constexpr size_t kPoseDropBacklog = 1 * 1024 * 1024;
        static constexpr size_t kDisconnectBacklog = 4 * 1024 * 1024;

        // A new link for a finished handshake (any link from that address must be gone already: replace()).
        RelayPeer& add(const Endpoint& from, uint32_t nonce, uint32_t session, UdpLink::Send send, Clock::time_point now);
        // The live link from `from` ends at once (the same address made a new one): BYE, then RelayRules
        // forgets it. Returns whether there was one.
        bool replace(const Endpoint& from, RelayRules& rules);
        RelayPeer* find(const Endpoint& from); // a live link only
        int live() const;
        int live_except(const Endpoint& from) const;
        int open() const; // live and not closing

        // RelayRules' callbacks.
        void deliver(int id, const std::string& text, bool droppable);
        void refuse(int id, const std::string& reason);

        void pump(Clock::time_point now);
        // Starts closing every live link (a session close): each says BYE once flushed, or after 2 s.
        void close_all(Clock::time_point now);
        // Timeouts, closings and dead links: BYE, then gone (RelayRules::leave tells the others; `gone`
        // is told about each, after its BYE).
        void reap(Clock::time_point now, RelayRules& rules, const Gone& gone);
        // The end of the session: BYE to every live link, and nothing is left.
        void bye_all();

      private:
        RelayPeer* by_id(int id);
        uint64_t key_of(const RelayPeer& peer) const { return peer.address().key(); }

        std::map<uint64_t, std::unique_ptr<RelayPeer>> m_peers; // by address key (ip << 16 | port)
        std::map<int, uint64_t> m_ids;                          // relay id -> address key
        int m_next_id = 1;
    };
} // namespace sbcoop
