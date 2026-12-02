#include "admission.hpp"

#include <algorithm>

namespace sbcoop
{
    namespace
    {
        // A secret that was never made (CNG failed): it must admit nobody.
        template <size_t N>
        bool unset(const std::array<unsigned char, N>& secret)
        {
            return std::all_of(secret.begin(), secret.end(), [](unsigned char b) { return b == 0; });
        }
    } // namespace

    Admission::Admission(Config config) : m_config(std::move(config)), m_lan(lan_subnets(m_config.adapter_subnets)) {}

    std::vector<Subnet> Admission::lan_subnets(const std::vector<Subnet>& adapter_subnets)
    {
        std::vector<Subnet> out;
        for (const auto& net : adapter_subnets)
        {
            const int prefix = ipv4::prefix_length(net);
            if (prefix < 8 || prefix > 32 || ipv4::is_loopback(net.network) || !ipv4::is_private_lan(net.network)) continue;
            // the whole subnet must be private: 10.0.0.0/7 would reach past 10/8
            const uint32_t last = net.network | ~net.mask;
            if (!ipv4::is_private_lan(last)) continue;
            if (std::find(out.begin(), out.end(), net) == out.end()) out.push_back(net);
        }
        return out;
    }

    const char* Admission::trust_name(Trust trust)
    {
        switch (trust)
        {
        case Trust::None: return "none";
        case Trust::Local: return "local";
        case Trust::Lan: return "lan";
        case Trust::Range: return "range";
        case Trust::Invite: return "invite";
        case Trust::Open: return "open";
        }
        return "none";
    }

    bool Admission::Bucket::take(double rate, Clock::time_point now)
    {
        if (!started)
        {
            started = true;
            tokens = rate;
            last = now;
        }
        const double elapsed = std::chrono::duration<double>(now - last).count();
        if (elapsed > 0) tokens = std::min(rate, tokens + elapsed * rate);
        last = now;
        if (tokens < 1.0) return false;
        tokens -= 1.0;
        return true;
    }

    Admission::Counters Admission::counters() const
    {
        Counters c = m_counters;
        c.limited_endpoints = m_bad.size();
        return c;
    }

    Admission::Decision Admission::decide(const Endpoint& from, const udp::Connect& connect, bool punching_target,
                                          Clock::time_point now)
    {
        auto admit = [this](Trust trust) {
            ++m_counters.admitted;
            return Decision{Verdict::Admit, trust, false};
        };
        if (m_config.mode == Mode::Open) return admit(Trust::Open);
        // (1) trusted sources
        if (connect.kind == udp::kAuthLocal && ipv4::is_loopback(from.ip) && !unset(m_config.local_key) &&
            udp::connect_tag_valid(connect, m_config.local_key.data(), m_config.local_key.size()))
            return admit(Trust::Local);
        if (ipv4::in_any(m_lan, from.ip)) return admit(Trust::Lan);
        if (ipv4::in_any(m_config.trusted_ranges, from.ip)) return admit(Trust::Range);
        // an endpoint that sent too many bad tags is ignored for a while, unless the host punches it
        if (!punching_target)
        {
            BadTags* bad = m_bad.find(from.key());
            if (bad && bad->ignored && now < bad->ignored_until)
            {
                ++m_counters.ignored;
                return Decision{};
            }
        }
        // (2) an invite tag
        if (connect.kind == udp::kAuthInvite)
        {
            if (!punching_target && !m_tag_checks.take(kTagChecksPerSecond, now))
            {
                ++m_counters.throttled;
                return Decision{};
            }
            if (!unset(m_config.token) && udp::connect_tag_valid(connect, m_config.token.data(), m_config.token.size()))
                return admit(Trust::Invite);
            return bad_tag(from, punching_target, now);
        }
        // (3) no code at all
        if (connect.kind == udp::kAuthNone) return kind_zero(from, now);
        // (4) a local key that does not match, or a kind this host does not know
        return bad_tag(from, punching_target, now);
    }

    Admission::Decision Admission::kind_zero(const Endpoint& from, Clock::time_point now)
    {
        Decision d;
        bool new_ip = false;
        m_tried_ips.get(from.ip, &new_ip);
        d.first_try_from_ip = new_ip;
        bool new_endpoint = false;
        Clock::time_point& last = m_refused_at.get(from.key(), &new_endpoint);
        if ((new_endpoint || now - last >= kRefuseEvery) && m_refusals.take(kRefusalsPerSecond, now))
        {
            last = now;
            ++m_counters.refused;
            d.verdict = Verdict::RefuseInviteOnly;
            return d;
        }
        ++m_counters.quiet_kind0;
        return d;
    }

    Admission::Decision Admission::bad_tag(const Endpoint& from, bool punching_target, Clock::time_point now)
    {
        ++m_counters.bad_tags;
        if (punching_target) return Decision{}; // never counted toward ignoring an endpoint the host punches
        BadTags& bad = m_bad.get(from.key());
        if (bad.ignored && now >= bad.ignored_until) bad = BadTags{};
        if (bad.count == 0 || now - bad.window >= kBadTagWindow)
        {
            bad.count = 0;
            bad.window = now;
        }
        if (++bad.count >= kBadTagLimit)
        {
            bad.ignored = true;
            bad.ignored_until = now + kIgnoreFor;
            bad.count = 0;
        }
        return Decision{};
    }
} // namespace sbcoop
