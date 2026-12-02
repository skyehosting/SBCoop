// The in-game host's events for the mod (SBNet_HostPoll, spec section 9), in their exact texts:
//   "M|<flags>|<public ip:port>|<servers>"  mapping found or changed (flags: the decimal flags byte)
//   "U|<reason>"                            no STUN answer
//   "F|<playerIdHex>|<name>|<observed ip:port>|<lan ip:port>"  a greeted joiner with a player id
//   "T|<masked ip>"                         someone tried without a code (once per IP)
//   "C|<n>"                                 a close finished
// Thread-safe and bounded: the host thread pushes, the game thread polls. When it is full, a T is
// dropped first (they can come from spoofed sources); the other kinds are rare.
#pragma once

#include "endpoint.hpp"
#include "nat_flags.hpp"

#include <array>
#include <deque>
#include <mutex>
#include <string>
#include <string_view>

namespace sbcoop
{
    class HostEvents
    {
      public:
        static constexpr size_t kMaxEvents = 64;
        using PlayerId = std::array<unsigned char, 8>;

        void mapping(const NatFlags& flags, const Endpoint& public_endpoint, std::string_view servers);
        void no_stun(std::string_view reason);
        // `name` that is not printable ASCII without '|' (at most 24) becomes "Player".
        void friend_greeted(const PlayerId& player, std::string_view name, const Endpoint& observed, const Endpoint& lan);
        void tried(uint32_t ip);
        void closed(int players);

        // The oldest event, removed; false when there is none.
        bool poll(std::string& out);
        size_t size() const;
        void clear();

      private:
        void push(std::string text, bool droppable);

        mutable std::mutex m_mutex;
        std::deque<std::pair<std::string, bool>> m_events; // text, droppable (T)
    };
} // namespace sbcoop
