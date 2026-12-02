#include "host_invites.hpp"

#include "hex_text.hpp"

#include <algorithm>

namespace sbcoop
{
    namespace
    {
        bool all_zero(const unsigned char* p, size_t n)
        {
            return std::all_of(p, p + n, [](unsigned char b) { return b == 0; });
        }

        // "" and "0.0.0.0:0" are "none"; anything else must parse.
        bool endpoint_field(std::string_view text, Endpoint& out)
        {
            if (text.empty())
            {
                out = {};
                return true;
            }
            return ipv4::parse_endpoint(text, out);
        }
    } // namespace

    HostInvites::HostInvites(PunchScheduler& scheduler, Admission& admission, const MappingMonitor& monitor,
                             SecureRandom random, udp::Token token, Endpoint lan)
        : m_scheduler(scheduler), m_admission(admission), m_monitor(monitor), m_random(std::move(random)), m_token(token),
          m_lan(lan)
    {
    }

    bool HostInvites::rotate()
    {
        udp::Token fresh{};
        for (int attempt = 0; attempt < 4; ++attempt)
            if (m_random.fill(fresh.data(), fresh.size()) && !all_zero(fresh.data(), fresh.size()))
            {
                m_token = fresh;
                m_admission.set_token(m_token);
                return true;
            }
        return false;
    }

    bool HostInvites::ensure_token()
    {
        m_admission.set_token(m_token);
        return all_zero(m_token.data(), m_token.size()) && rotate();
    }

    std::string HostInvites::invite(bool rotate_token)
    {
        if ((rotate_token || all_zero(m_token.data(), m_token.size())) && !rotate()) return {};
        const auto& mapping = m_monitor.mapping();
        codes::Invite invite;
        invite.public_endpoint = mapping.known ? mapping.public_endpoint : Endpoint{};
        invite.lan = m_lan;
        invite.flags = mapping.flags.byte();
        invite.token = m_token;
        if (invite.public_endpoint.none() && invite.lan.none()) return {}; // nothing anyone could dial
        return codes::encode_invite(invite);
    }

    HostInvites::Accepted HostInvites::accept(std::string_view code, Clock::time_point now)
    {
        Accepted out;
        codes::Reply reply;
        const codes::Error error = codes::decode_reply(code, m_token, reply);
        if (error != codes::Error::None)
        {
            out.message = codes::error_name(error);
            return out;
        }
        const auto& own = m_monitor.mapping();
        const bool own_public = own.known && !reply.public_endpoint.none() && reply.public_endpoint == own.public_endpoint;
        const bool own_lan = reply.public_endpoint.none() && !m_lan.none() && reply.lan == m_lan;
        if (own_public || own_lan)
        {
            out.message = "own_endpoint";
            return out;
        }
        std::vector<Endpoint> targets;
        switch (m_scheduler.burst(reply.public_endpoint, reply.lan, now, &targets))
        {
        case PunchScheduler::BurstResult::NoTarget: out.message = "unreachable"; return out;
        case PunchScheduler::BurstResult::Busy: out.message = "busy"; return out;
        case PunchScheduler::BurstResult::Stopped: out.message = "closing"; return out;
        case PunchScheduler::BurstResult::Started:
        case PunchScheduler::BurstResult::Restarted: break;
        }
        const Endpoint key = reply.public_endpoint.none() ? reply.lan : reply.public_endpoint;
        m_reply_lans.erase(std::remove_if(m_reply_lans.begin(), m_reply_lans.end(), [&](const auto& p) { return p.first == key; }),
                           m_reply_lans.end());
        m_reply_lans.emplace_back(key, reply.lan);
        while (m_reply_lans.size() > kRememberedReplies) m_reply_lans.pop_front();
        NatFlags joiner;
        NatFlags::from_byte(reply.flags, joiner);
        out.ok = true;
        out.message = "letting " + ipv4::masked(targets.front().ip) + " through for 60 s";
        out.verdict = pair_verdict(own.flags, joiner);
        return out;
    }

    bool HostInvites::allow(std::string_view record, Clock::time_point now)
    {
        if (record.size() > 128) return false;
        const size_t a = record.find('|');
        if (a == std::string_view::npos) return false;
        const size_t b = record.find('|', a + 1);
        if (b == std::string_view::npos || record.find('|', b + 1) != std::string_view::npos) return false;
        udp::PlayerId player{};
        Endpoint pub, lan;
        if (!hex::decode(record.substr(0, a), player.data(), player.size()) || all_zero(player.data(), player.size()) ||
            !endpoint_field(record.substr(a + 1, b - a - 1), pub) || !endpoint_field(record.substr(b + 1), lan))
            return false;
        return m_scheduler.knock(player, pub, lan, now);
    }

    int HostInvites::forget(std::string_view who)
    {
        while (!who.empty() && who.front() == ' ') who.remove_prefix(1);
        while (!who.empty() && who.back() == ' ') who.remove_suffix(1);
        if (who.size() == 3 && (who[0] | 0x20) == 'a' && (who[1] | 0x20) == 'l' && (who[2] | 0x20) == 'l')
            return m_scheduler.forget(nullptr);
        udp::PlayerId player{};
        if (!hex::decode(who, player.data(), player.size())) return 0;
        return m_scheduler.forget(&player);
    }

    Endpoint HostInvites::lan_of(const Endpoint& observed, const udp::PlayerId& player) const
    {
        for (const auto& [key, lan] : m_reply_lans)
            if (key == observed) return lan;
        return m_scheduler.friend_lan(player);
    }
} // namespace sbcoop
