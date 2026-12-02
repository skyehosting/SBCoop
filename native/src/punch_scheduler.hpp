// The in-game host's PUNCH traffic (spec section 3), which opens its own router toward a joiner:
//   * an accept burst (coop_accept with a verified reply): a PUNCH every 250 ms for 60 s to the reply's
//     public endpoint, and to its LAN endpoint when that address is inside one of the host's LAN subnets
//     and its port is 1024 or higher; at most 8 bursts at once; a burst ends early once its joiner is in;
//   * knocks: one PUNCH every 15 s to each remembered friend's endpoints while hosting (paused while that
//     friend is connected); after a friend's link drops, its last observed endpoint is knocked too, for
//     the rest of the session.
// It never punches the host's own endpoints, loopback, or addresses it cannot reach. Socket-free:
// datagrams go out through the Send callback, time comes in as `now`. Host thread only.
#pragma once

#include "endpoint.hpp"
#include "udp_link.hpp"

#include <chrono>
#include <functional>
#include <string>
#include <vector>

namespace sbcoop
{
    class PunchScheduler
    {
      public:
        using Clock = std::chrono::steady_clock;
        using Send = std::function<void(const Endpoint& to, const std::string& datagram)>;
        enum class BurstResult { Started, Restarted, Busy, NoTarget, Stopped };

        static constexpr auto kBurstEvery = std::chrono::milliseconds(250);
        static constexpr auto kBurstFor = std::chrono::seconds(60);
        static constexpr auto kKnockEvery = std::chrono::seconds(15);
        static constexpr size_t kMaxBursts = 8;
        static constexpr size_t kMaxFriends = 32;
        static constexpr size_t kMaxForgotten = 256;
        static constexpr uint16_t kMinLanPort = 1024;

        // `lan_subnets`: the host's LAN (Admission::lan_subnets of its adapters).
        PunchScheduler(Send send, std::vector<Subnet> lan_subnets);

        // The host's own endpoints, never punched (updated when its mapping changes).
        void set_own(const Endpoint& public_endpoint, const Endpoint& lan);
        // An accept burst toward a reply's endpoints; `targets` gets what will be punched.
        BurstResult burst(const Endpoint& public_endpoint, const Endpoint& lan, Clock::time_point now,
                          std::vector<Endpoint>* targets = nullptr);
        // Knocks a remembered friend (SBNet_HostAllow); the first knock goes out at once. False when there is
        // nothing usable to knock or kMaxFriends are known.
        bool knock(const udp::PlayerId& player, const Endpoint& public_endpoint, const Endpoint& lan, Clock::time_point now);
        // SBNet_HostForget: one friend (nullptr: all). Returns how many were dropped.
        int forget(const udp::PlayerId* player);
        // A link from `from` was made: a burst toward it ends, and that friend's knocks pause.
        void link_up(const Endpoint& from, const udp::PlayerId& player);
        // A friend's link dropped: knock its last observed endpoint too from now on.
        void link_down(const Endpoint& observed, const udp::PlayerId& player, Clock::time_point now);
        // A link that never said hello is gone: a known friend's knocks go on (nothing new is learnt).
        void link_gone(const udp::PlayerId& player, Clock::time_point now);
        // `e` is a live burst target or a knock target (Admission never ignores those).
        bool targets(const Endpoint& e) const;
        void tick(Clock::time_point now);
        void stop(); // the session is closing: no more punching

        size_t bursts() const { return m_bursts.size(); }
        size_t friends() const { return m_friends.size(); }
        // The friend's stored LAN endpoint, none if unknown.
        Endpoint friend_lan(const udp::PlayerId& player) const;

      private:
        struct Burst
        {
            std::vector<Endpoint> targets;
            Clock::time_point started{};
            Clock::time_point next{};
            uint32_t round = 0;
        };
        struct Friend
        {
            udp::PlayerId player{};
            Endpoint public_endpoint;
            Endpoint lan;
            Endpoint observed; // after a drop
            bool connected = false;
            Clock::time_point next{};
            uint32_t round = 0;
        };

        bool usable(const Endpoint& e) const;
        std::vector<Endpoint> knock_targets(const Friend& f) const;
        Friend* find(const udp::PlayerId& player);
        void punch(const Endpoint& to, uint32_t round);
        bool forgotten(const udp::PlayerId& player) const;
        void unforget(const udp::PlayerId& player);

        Send m_send;
        std::vector<Subnet> m_lan;
        Endpoint m_own_public;
        Endpoint m_own_lan;
        std::vector<Burst> m_bursts;
        std::vector<Friend> m_friends;
        std::vector<udp::PlayerId> m_live;      // the player id of every link that is up (one entry per link)
        std::vector<udp::PlayerId> m_forgotten; // forgotten this session: a link drop does not knock them again
        bool m_stopped = false;
    };
} // namespace sbcoop
