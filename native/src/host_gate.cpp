#include "host_gate.hpp"

#include <algorithm>

namespace sbcoop
{
    namespace
    {
        bool zero_player(const udp::PlayerId& p)
        {
            return std::all_of(p.begin(), p.end(), [](unsigned char b) { return b == 0; });
        }

        NetworkCheck::Config check_config(const HostGate::Config& c)
        {
            return NetworkCheck::Config{c.stun_servers, c.change_servers, c.port, c.adapter_ips};
        }

        Admission::Config admission_config(const HostGate::Config& c)
        {
            return Admission::Config{c.mode, c.token, c.local_key, c.adapter_subnets, c.trusted_ranges};
        }
    } // namespace

    HostGate::HostGate(Config config, Send send, Links links, HostEvents& events, SecureRandom random)
        : m_config(std::move(config)), m_send(std::move(send)), m_links(std::move(links)), m_events(events),
          m_random(random),
          m_monitor([this](const Endpoint& to, const std::string& datagram) { m_send(to, datagram); }, random,
                    check_config(m_config), true),
          m_admission(admission_config(m_config)),
          m_scheduler([this](const Endpoint& to, const std::string& datagram) { m_send(to, datagram); },
                      Admission::lan_subnets(m_config.adapter_subnets)),
          m_invites(m_scheduler, m_admission, m_monitor, random, m_config.token, lan_endpoint()),
          m_local_key(m_config.local_key)
    {
    }

    Endpoint HostGate::lan_endpoint() const
    {
        return m_config.lan_ip ? Endpoint{m_config.lan_ip, m_config.port} : Endpoint{};
    }

    void HostGate::start(Clock::time_point now)
    {
        if (m_started) return;
        m_started = true;
        uint64_t secret = 0;
        if (!m_random.fill(reinterpret_cast<unsigned char*>(&secret), sizeof(secret)))
            secret = (uint64_t(m_random.nonzero_u32()) << 32) | m_random.nonzero_u32();
        m_cookie = HandshakeCookie(secret);
        if (std::all_of(m_local_key.begin(), m_local_key.end(), [](unsigned char b) { return b == 0; }))
            m_random.fill(m_local_key.data(), m_local_key.size());
        m_admission.set_local_key(m_local_key);
        m_invites.ensure_token();
        m_scheduler.set_own({}, lan_endpoint());
        m_monitor.keep_alive(true);
        m_monitor.start(now);
    }

    bool HostGate::on_datagram(const Endpoint& from, const unsigned char* data, size_t size, Clock::time_point now)
    {
        if (!m_started || !data || size == 0) return false;
        if (m_monitor.on_datagram(from, data, size, now)) return true;
        if (data[0] == udp::kConnect)
        {
            on_connect(from, data, size, now);
            return true;
        }
        return data[0] == udp::kPunch; // nobody answers a PUNCH
    }

    void HostGate::on_connect(const Endpoint& from, const unsigned char* data, size_t size, Clock::time_point now)
    {
        // CONNECT is padded to 64 bytes: every answer below is smaller than the request.
        udp::Connect c;
        if (!udp::parse_connect(data, size, c)) return;
        const auto d = m_admission.decide(from, c, m_scheduler.targets(from), now);
        if (d.first_try_from_ip) m_events.tried(from.ip);
        if (d.verdict == Admission::Verdict::Silent) return;
        if (d.verdict == Admission::Verdict::RefuseInviteOnly)
        {
            m_send(from, udp::make_refuse(c.nonce, kInviteOnly));
            return;
        }
        if (c.version != udp::kVersion)
        {
            m_send(from, udp::make_refuse(c.nonce, "protocol mismatch: host speaks " + std::to_string(udp::kVersion)));
            return;
        }
        if (m_closing)
        {
            m_send(from, udp::make_refuse(c.nonce, kClosing));
            return;
        }
        uint32_t session = 0;
        if (m_links.find && m_links.find(from, c.nonce, session))
        {
            m_send(from, udp::make_accept(c.nonce, session)); // our ACCEPT was lost
            return;
        }
        const uint64_t bucket = HandshakeCookie::bucket_at(now);
        if (!m_cookie.accepts(c.cookie, from.key(), c.nonce, bucket))
        {
            m_send(from, udp::make_challenge(c.nonce, m_cookie.issue(from.key(), c.nonce, bucket)));
            return;
        }
        const int live = m_links.live_except ? m_links.live_except(from) : 0;
        if (live >= std::clamp(m_config.max_clients, 1, 200))
        {
            m_send(from, udp::make_refuse(c.nonce, kFull));
            return;
        }
        session = m_random.nonzero_u32();
        m_send(from, udp::make_accept(c.nonce, session));
        if (m_tracked.size() >= kMaxTracked && !m_tracked.count(from.key())) m_tracked.erase(m_tracked.begin());
        m_tracked[from.key()] = Tracked{c.player, d.trust, false};
        m_scheduler.link_up(from, c.player);
        if (m_links.joined) m_links.joined(Joined{from, c.nonce, session, c.player, d.trust});
    }

    void HostGate::tick(Clock::time_point now)
    {
        if (!m_started) return;
        m_monitor.tick(now);
        if (m_monitor.take_announcement())
        {
            const auto& m = m_monitor.mapping();
            m_scheduler.set_own(m.public_endpoint, lan_endpoint());
            m_events.mapping(m.flags, m.public_endpoint, m.servers);
        }
        std::string reason;
        if (m_monitor.take_failure(reason)) m_events.no_stun(reason);
        m_scheduler.tick(now);
    }

    void HostGate::greeted(const Endpoint& from, std::string_view name)
    {
        const auto it = m_tracked.find(from.key());
        if (it == m_tracked.end()) return;
        Tracked& t = it->second;
        t.greeted = true;
        if (zero_player(t.player) || t.trust == Admission::Trust::Local) return; // not the host's own client
        const Endpoint lan = ipv4::in_any(Admission::lan_subnets(m_config.adapter_subnets), from.ip)
                                 ? from
                                 : m_invites.lan_of(from, t.player);
        m_events.friend_greeted(t.player, name, from, lan);
    }

    void HostGate::link_closed(const Endpoint& from, Clock::time_point now)
    {
        const auto it = m_tracked.find(from.key());
        if (it == m_tracked.end()) return;
        const Tracked t = it->second;
        m_tracked.erase(it);
        if (zero_player(t.player) || t.trust == Admission::Trust::Local || m_closing) return;
        if (t.greeted)
            m_scheduler.link_down(from, t.player, now);
        else
            m_scheduler.link_gone(t.player, now); // undo link_up: its knocks go on
    }

    void HostGate::set_closing()
    {
        m_closing = true;
        m_scheduler.stop();
        m_monitor.stop();
    }

    HostGate::Network HostGate::network(Clock::time_point now) const
    {
        const auto& m = m_monitor.mapping();
        Network n;
        n.flags = m.flags;
        n.lan = lan_endpoint();
        if (m.known)
        {
            n.public_endpoint = m.public_endpoint;
            n.age_seconds = static_cast<int>(std::chrono::duration_cast<std::chrono::seconds>(now - m.at).count());
            if (n.age_seconds < 0) n.age_seconds = 0;
        }
        return n;
    }

    HostGate::Stats HostGate::stats() const
    {
        Stats s;
        s.links = m_tracked.size();
        s.bursts = m_scheduler.bursts();
        s.friends = m_scheduler.friends();
        s.admission = m_admission.counters();
        std::map<udp::PlayerId, int> players;
        for (const auto& [key, t] : m_tracked)
            if (!zero_player(t.player) && t.trust != Admission::Trust::Local) ++players[t.player];
        for (const auto& [player, n] : players)
            if (n > 1) ++s.duplicate_players; // two live peers with one player id: a copied Mods folder
        return s;
    }
} // namespace sbcoop
