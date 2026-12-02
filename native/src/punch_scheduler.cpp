#include "punch_scheduler.hpp"

#include <algorithm>

namespace sbcoop
{
    namespace
    {
        bool zero_player(const udp::PlayerId& p)
        {
            return std::all_of(p.begin(), p.end(), [](unsigned char b) { return b == 0; });
        }

        void add_unique(std::vector<Endpoint>& list, const Endpoint& e)
        {
            if (std::find(list.begin(), list.end(), e) == list.end()) list.push_back(e);
        }
    } // namespace

    PunchScheduler::PunchScheduler(Send send, std::vector<Subnet> lan_subnets)
        : m_send(std::move(send)), m_lan(std::move(lan_subnets))
    {
    }

    void PunchScheduler::set_own(const Endpoint& public_endpoint, const Endpoint& lan)
    {
        m_own_public = public_endpoint;
        m_own_lan = lan;
    }

    bool PunchScheduler::usable(const Endpoint& e) const
    {
        if (e.none() || !ipv4::is_unicast(e) || ipv4::is_loopback(e.ip)) return false;
        if ((!m_own_public.none() && e == m_own_public) || (!m_own_lan.none() && e == m_own_lan)) return false;
        if (ipv4::in_any(m_lan, e.ip)) return e.port >= kMinLanPort; // the LAN rule
        return !ipv4::is_private_lan(e.ip); // another private network: not reachable from here
    }

    PunchScheduler::BurstResult PunchScheduler::burst(const Endpoint& public_endpoint, const Endpoint& lan,
                                                      Clock::time_point now, std::vector<Endpoint>* targets)
    {
        std::vector<Endpoint> list;
        if (usable(public_endpoint)) list.push_back(public_endpoint);
        if (usable(lan) && ipv4::in_any(m_lan, lan.ip)) add_unique(list, lan);
        if (targets) *targets = list;
        if (m_stopped) return BurstResult::Stopped;
        if (list.empty()) return BurstResult::NoTarget;
        for (auto& b : m_bursts)
            if (b.targets == list)
            {
                b.started = b.next = now; // the same reply again: 60 s from now
                return BurstResult::Restarted;
            }
        if (m_bursts.size() >= kMaxBursts) return BurstResult::Busy;
        m_bursts.push_back(Burst{list, now, now, 0});
        tick(now);
        return BurstResult::Started;
    }

    PunchScheduler::Friend* PunchScheduler::find(const udp::PlayerId& player)
    {
        for (auto& f : m_friends)
            if (f.player == player) return &f;
        return nullptr;
    }

    bool PunchScheduler::forgotten(const udp::PlayerId& player) const
    {
        return std::find(m_forgotten.begin(), m_forgotten.end(), player) != m_forgotten.end();
    }

    void PunchScheduler::unforget(const udp::PlayerId& player)
    {
        m_forgotten.erase(std::remove(m_forgotten.begin(), m_forgotten.end(), player), m_forgotten.end());
    }

    bool PunchScheduler::knock(const udp::PlayerId& player, const Endpoint& public_endpoint, const Endpoint& lan,
                               Clock::time_point now)
    {
        if (zero_player(player) || (!usable(public_endpoint) && !usable(lan))) return false;
        unforget(player); // allowed again on purpose (SBNet_HostAllow)
        Friend* f = find(player);
        if (!f)
        {
            if (m_friends.size() >= kMaxFriends) return false;
            m_friends.push_back(Friend{});
            f = &m_friends.back();
            f->player = player;
        }
        f->public_endpoint = public_endpoint;
        f->lan = lan;
        f->next = now;
        tick(now);
        return true;
    }

    int PunchScheduler::forget(const udp::PlayerId* player)
    {
        const size_t before = m_friends.size();
        const auto remember_forgotten = [this](const udp::PlayerId& p) {
            if (!zero_player(p) && !forgotten(p) && m_forgotten.size() < kMaxForgotten) m_forgotten.push_back(p);
        };
        if (!player)
        {
            for (const auto& f : m_friends) remember_forgotten(f.player);
            for (const auto& p : m_live) remember_forgotten(p);
            m_friends.clear();
        }
        else
        {
            remember_forgotten(*player);
            m_friends.erase(std::remove_if(m_friends.begin(), m_friends.end(), [&](const Friend& f) { return f.player == *player; }),
                            m_friends.end());
        }
        return static_cast<int>(before - m_friends.size());
    }

    void PunchScheduler::link_up(const Endpoint& from, const udp::PlayerId& player)
    {
        const size_t bursts = m_bursts.size();
        m_bursts.erase(std::remove_if(m_bursts.begin(), m_bursts.end(),
                                      [&](const Burst& b) {
                                          return std::find(b.targets.begin(), b.targets.end(), from) != b.targets.end();
                                      }),
                       m_bursts.end());
        if (zero_player(player)) return;
        if (m_bursts.size() != bursts) unforget(player); // let in again by a new coop_accept
        if (m_live.size() < kMaxForgotten) m_live.push_back(player);
        if (Friend* f = find(player)) f->connected = true;
    }

    void PunchScheduler::link_down(const Endpoint& observed, const udp::PlayerId& player, Clock::time_point now)
    {
        if (zero_player(player)) return;
        const auto live = std::find(m_live.begin(), m_live.end(), player);
        if (live != m_live.end()) m_live.erase(live);
        if (forgotten(player)) return; // coop_forget while connected: no knocks after the drop
        Friend* f = find(player);
        if (!f)
        {
            if (m_friends.size() >= kMaxFriends || !usable(observed)) return;
            m_friends.push_back(Friend{});
            f = &m_friends.back();
            f->player = player;
        }
        f->connected = false;
        if (usable(observed)) f->observed = observed;
        f->next = now;
    }

    void PunchScheduler::link_gone(const udp::PlayerId& player, Clock::time_point now)
    {
        if (zero_player(player)) return;
        if (Friend* f = find(player); f && f->connected)
        {
            f->connected = false;
            f->next = now;
        }
    }

    std::vector<Endpoint> PunchScheduler::knock_targets(const Friend& f) const
    {
        std::vector<Endpoint> list;
        if (usable(f.public_endpoint)) list.push_back(f.public_endpoint);
        if (usable(f.lan) && ipv4::in_any(m_lan, f.lan.ip)) add_unique(list, f.lan);
        if (usable(f.observed)) add_unique(list, f.observed);
        return list;
    }

    bool PunchScheduler::targets(const Endpoint& e) const
    {
        for (const auto& b : m_bursts)
            if (std::find(b.targets.begin(), b.targets.end(), e) != b.targets.end()) return true;
        for (const auto& f : m_friends)
        {
            const auto list = knock_targets(f);
            if (std::find(list.begin(), list.end(), e) != list.end()) return true;
        }
        return false;
    }

    Endpoint PunchScheduler::friend_lan(const udp::PlayerId& player) const
    {
        for (const auto& f : m_friends)
            if (f.player == player) return f.lan;
        return {};
    }

    void PunchScheduler::punch(const Endpoint& to, uint32_t round) { m_send(to, udp::make_punch(round)); }

    void PunchScheduler::tick(Clock::time_point now)
    {
        if (m_stopped) return;
        m_bursts.erase(std::remove_if(m_bursts.begin(), m_bursts.end(), [&](const Burst& b) { return now - b.started >= kBurstFor; }),
                       m_bursts.end());
        for (auto& b : m_bursts)
        {
            if (now < b.next) continue;
            ++b.round;
            for (const auto& to : b.targets) punch(to, b.round);
            b.next = now + kBurstEvery; // counted from the send: never two closer than 250 ms
        }
        for (auto& f : m_friends)
        {
            if (f.connected || now < f.next) continue;
            ++f.round;
            for (const auto& to : knock_targets(f)) punch(to, f.round);
            f.next = now + kKnockEvery;
        }
    }

    void PunchScheduler::stop()
    {
        m_stopped = true;
        m_bursts.clear();
    }
} // namespace sbcoop
