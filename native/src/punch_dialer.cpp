#include "punch_dialer.hpp"

#include "wire.hpp"

#include <algorithm>

namespace sbcoop
{
    namespace
    {
        NetworkCheck::Config check_config(const PunchDialer::Config& c)
        {
            return NetworkCheck::Config{c.stun_servers, c.change_servers, c.local_port, c.adapter_ips};
        }
    } // namespace

    PunchDialer::PunchDialer(Config config, Send send, SecureRandom random)
        : m_config(std::move(config)), m_send(std::move(send)), m_random(random),
          m_monitor([this](const Endpoint& to, const std::string& datagram) { m_send(to, datagram); }, random,
                    check_config(m_config), false)
    {
    }

    const char* PunchDialer::phase_name(Phase phase)
    {
        switch (phase)
        {
        case Phase::Idle: return "idle";
        case Phase::Stun: return "stun";
        case Phase::Dialing: return "dialing";
        case Phase::Answering: return "answering";
        case Phase::Locked: return "locked";
        case Phase::Connected: return "connected";
        case Phase::Failed: return "failed";
        }
        return "idle";
    }

    const char* PunchDialer::path_name(Path path)
    {
        switch (path)
        {
        case Path::None: return "";
        case Path::Lan: return "lan";
        case Path::Public: return "public";
        case Path::Reflexive: return "reflexive";
        }
        return "";
    }

    PunchDialer::Candidate* PunchDialer::find(const Endpoint& e)
    {
        for (auto& c : m_candidates)
            if (c.address == e) return &c;
        return nullptr;
    }

    bool PunchDialer::add(const Endpoint& e, Path kind, Clock::time_point next)
    {
        if (!ipv4::is_unicast(e) || find(e) || m_candidates.size() >= kMaxCandidates) return false;
        m_candidates.push_back(Candidate{e, kind, next});
        return true;
    }

    bool PunchDialer::host_ip(uint32_t ip) const
    {
        const auto& invite = m_config.invite;
        return ip != 0 && (ip == invite.public_endpoint.ip || ip == invite.lan.ip);
    }

    void PunchDialer::connect_to(const Endpoint& to, uint32_t cookie)
    {
        const auto& token = m_config.invite.token;
        m_send(to, udp::make_connect(m_nonce, cookie, udp::kAuthInvite, token.data(), token.size(), m_config.player));
    }

    PunchDialer::Clock::duration PunchDialer::every(Clock::time_point now) const
    {
        const auto fast = m_config.remembered ? Clock::duration(kFastRemembered) : Clock::duration(kFastTyped);
        return now - m_start < fast ? Clock::duration(kFastEvery) : Clock::duration(kSlowEvery);
    }

    void PunchDialer::start(Clock::time_point now)
    {
        if (m_started) return;
        m_started = true;
        m_start = now;
        m_nonce = m_random.nonzero_u32();
        NatFlags::from_byte(m_config.invite.flags, m_host_flags);
        const auto& invite = m_config.invite;
        add(invite.public_endpoint, Path::Public, now);
        const bool lan_only = invite.public_endpoint.none() || m_host_flags.lan_only;
        if (lan_only || ipv4::in_any(m_config.adapter_subnets, invite.lan.ip)) add(invite.lan, Path::Lan, now);
        m_monitor.start(now);
        tick(now);
    }

    void PunchDialer::fail(std::string why)
    {
        if (m_failed || m_connected) return;
        m_failed = true;
        m_error = std::move(why);
        m_monitor.stop();
    }

    void PunchDialer::cancel() { fail("cancelled"); }

    void PunchDialer::refresh_reply()
    {
        const auto& m = m_monitor.mapping();
        codes::Reply reply;
        reply.public_endpoint = m.known ? m.public_endpoint : Endpoint{};
        reply.lan = m_config.lan_ip ? Endpoint{m_config.lan_ip, m_config.local_port} : Endpoint{};
        reply.flags = m.flags.byte();
        m_reply = (reply.public_endpoint.none() && reply.lan.none()) ? std::string()
                                                                     : codes::encode_reply(reply, m_config.invite.token);
    }

    void PunchDialer::follow_monitor(Clock::time_point now)
    {
        m_monitor.tick(now);
        const auto& lan = m_config.invite.lan;
        if (m_monitor.take_announcement())
        {
            refresh_reply();
            const auto& m = m_monitor.mapping();
            if (m.known && m.public_endpoint.ip == m_config.invite.public_endpoint.ip) add(lan, Path::Lan, now); // same NAT
        }
        std::string reason;
        if (m_monitor.take_failure(reason))
        {
            refresh_reply(); // a LAN-only reply
            add(lan, Path::Lan, now);
        }
    }

    void PunchDialer::tick(Clock::time_point now)
    {
        if (!m_started || m_failed || m_connected) return;
        follow_monitor(now);
        if (now - m_start >= kGiveUp)
        {
            fail("gave up: the host did not answer in 30 minutes");
            return;
        }
        if (m_punches > 0 && !m_challenged && now - m_first_punch >= kOneWayAfter) m_one_way = true;
        if (m_locked)
        {
            if (now - m_locked_at >= kLockFor)
            {
                m_locked = false; // no ACCEPT through that source: dial every candidate again
                m_cookie = 0;
            }
            else
            {
                if (now >= m_locked_next)
                {
                    connect_to(m_locked_to, m_cookie);
                    m_locked_next = now + kLockedEvery;
                }
                return;
            }
        }
        for (auto& c : m_candidates)
        {
            if (now < c.next) continue;
            connect_to(c.address, 0);
            c.next = now + every(now);
        }
    }

    void PunchDialer::on_punch(const Endpoint& from, Clock::time_point now)
    {
        if (!host_ip(from.ip)) return; // a PUNCH from anyone else gets nothing
        if (m_punches++ == 0) m_first_punch = now;
        add(from, Path::Reflexive, now);
        if (m_locked) return;
        while (!m_reflexive_sends.empty() && now - m_reflexive_sends.front() >= std::chrono::seconds(1))
            m_reflexive_sends.pop_front();
        Candidate* c = find(from);
        if (!c || m_reflexive_sends.size() >= kReflexivePerSecond) return;
        m_reflexive_sends.push_back(now);
        connect_to(from, 0); // at once: the host's router is open toward us right now
        c->next = now + every(now);
    }

    void PunchDialer::on_challenge(const Endpoint& from, uint32_t cookie, Clock::time_point now)
    {
        if (m_locked)
        {
            if (!(from == m_locked_to)) return;
            m_cookie = cookie; // a fresh cookie (its 10 s bucket moved on): answer it at once
        }
        else
        {
            if (!find(from))
            {
                if (!host_ip(from.ip) || !add(from, Path::Reflexive, now)) return;
            }
            m_locked = true;
            m_locked_to = from;
            m_locked_kind = find(from)->kind;
            m_locked_at = now;
            m_cookie = cookie;
        }
        m_challenged = true;
        m_one_way = false;
        connect_to(m_locked_to, m_cookie);
        m_locked_next = now + kLockedEvery;
    }

    bool PunchDialer::on_datagram(const Endpoint& from, const unsigned char* data, size_t size, Clock::time_point now)
    {
        if (!m_started || !data || size == 0) return false;
        if (m_monitor.on_datagram(from, data, size, now)) return true;
        if (m_failed || m_connected) return false;
        uint32_t round = 0;
        if (udp::parse_punch(data, size, round))
        {
            on_punch(from, now);
            return true;
        }
        const uint8_t type = data[0];
        if (size < 5 || (type != udp::kChallenge && type != udp::kAccept && type != udp::kRefuse)) return false;
        if (udp::get32(data + 1) != m_nonce) return false;
        const bool known = find(from) || host_ip(from.ip);
        if (type == udp::kRefuse)
        {
            if (!known) return false;
            std::string reason(reinterpret_cast<const char*>(data + 5), std::min<size_t>(size - 5, 48));
            if (!is_clean_text(reason, 48) || reason.empty()) reason = "refused";
            fail("the host refused us: " + reason);
            return true;
        }
        if (size < 9) return false;
        const uint32_t value = udp::get32(data + 5);
        if (type == udp::kChallenge)
        {
            on_challenge(from, value, now);
            return true;
        }
        if (value == 0) return false;
        if (m_locked)
        {
            if (!(from == m_locked_to)) return false; // ACCEPT only through the lock
        }
        else
        {
            // A lock that lapsed: the host sends its ACCEPT again to a cookie-less CONNECT while the link it
            // made for our cookie lives, so take it from a candidate once we were challenged.
            const Candidate* c = find(from);
            if (!c || !m_challenged) return false;
            m_locked_to = from;
            m_locked_kind = c->kind;
        }
        m_connected = true;
        m_session = value;
        m_monitor.stop();
        return true;
    }

    PunchDialer::Info PunchDialer::info() const
    {
        Info i;
        if (!m_started)
            i.phase = Phase::Idle;
        else if (m_failed)
            i.phase = Phase::Failed;
        else if (m_connected)
            i.phase = Phase::Connected;
        else if (m_locked)
            i.phase = Phase::Locked;
        else if (m_punches > 0)
            i.phase = Phase::Answering;
        else
            i.phase = m_monitor.first_done() ? Phase::Dialing : Phase::Stun;
        i.own = m_monitor.mapping().flags;
        i.host = m_host_flags;
        i.punches = m_punches;
        i.path = (m_locked || m_connected) ? m_locked_kind : Path::None;
        i.reply_code = m_reply;
        i.host_endpoint = (m_locked || m_connected) ? m_locked_to : Endpoint{};
        i.one_way = m_one_way;
        i.error = m_error;
        i.verdict = m_monitor.mapping().known ? pair_verdict(m_host_flags, i.own) : std::string();
        i.session = m_connected ? m_session : 0;
        for (const auto& c : m_candidates) i.candidates += (i.candidates.empty() ? "" : ",") + ipv4::text(c.address);
        return i;
    }
} // namespace sbcoop
