#include "network_check.hpp"

#include <algorithm>

namespace sbcoop
{
    namespace
    {
        bool finished(StunProbe::Status s) { return s != StunProbe::Status::Pending; }

        bool contains(const std::vector<uint32_t>& ips, uint32_t ip)
        {
            return std::find(ips.begin(), ips.end(), ip) != ips.end();
        }
    } // namespace

    NetworkCheck::NetworkCheck(StunProbe& probe, Config config) : m_probe(probe), m_config(std::move(config)) {}

    std::string NetworkCheck::clean_name(const std::string& name)
    {
        std::string out;
        for (const char c : name)
            if (c >= 0x20 && c <= 0x7E && c != '|' && c != ',' && out.size() < 64) out.push_back(c);
        return out;
    }

    NatFlags NetworkCheck::mapping_of(const std::vector<std::pair<Endpoint, Endpoint>>& answers, uint16_t local_port,
                                      const std::vector<uint32_t>& local_ips)
    {
        NatFlags f;
        if (answers.empty()) return f;
        f.port_kept = std::all_of(answers.begin(), answers.end(), [&](const auto& a) { return a.second.port == local_port; });
        if (f.port_kept && contains(local_ips, answers.front().second.ip))
        {
            f.mapping = NatMapping::NoNat;
            return f;
        }
        for (size_t i = 0; i < answers.size(); ++i)
            for (size_t j = i + 1; j < answers.size(); ++j)
                if (answers[i].first.ip != answers[j].first.ip)
                {
                    f.mapping = answers[i].second == answers[j].second ? NatMapping::Independent : NatMapping::Dependent;
                    return f;
                }
        return f;
    }

    void NetworkCheck::cancel()
    {
        for (const auto& a : m_mapping_asked) m_probe.forget(a.id);
        for (const auto& a : m_change_asked) m_probe.forget(a.id);
        m_probe.forget(m_change_both);
        m_probe.forget(m_change_port);
        m_mapping_asked.clear();
        m_change_asked.clear();
        m_change_both = m_change_port = 0;
        if (m_state == State::Running) m_state = State::Idle;
    }

    void NetworkCheck::start(bool filtering, Clock::time_point now)
    {
        cancel();
        m_answers.clear();
        m_mapping_done = m_filtering_done = m_change_started = false;
        m_filtering_wanted = filtering;
        m_filtering = NatFiltering::Unknown;
        m_fallback_public = {};
        m_state = State::Running;
        for (size_t i = 0; i < m_config.servers.size() && m_mapping_asked.size() < kMaxServers; ++i)
        {
            const Endpoint& at = m_config.servers[i].address;
            const int id = m_probe.start(at, 0, at, now);
            if (id) m_mapping_asked.push_back({i, id});
        }
        if (filtering)
            for (size_t i = 0; i < m_config.change_servers.size() && m_change_asked.size() < kMaxServers; ++i)
            {
                const Endpoint& at = m_config.change_servers[i].address;
                const int id = m_probe.start(at, 0, at, now);
                if (id) m_change_asked.push_back({i, id});
            }
        tick(now);
    }

    void NetworkCheck::collect_mapping()
    {
        bool all_finished = true;
        for (const auto& asked : m_mapping_asked)
        {
            const auto r = m_probe.result(asked.id);
            if (!finished(r.status)) all_finished = false;
            if (r.status != StunProbe::Status::Answered) continue;
            const bool known = std::any_of(m_answers.begin(), m_answers.end(), [&](const Answer& a) { return a.server == asked.server; });
            if (!known) m_answers.push_back({asked.server, r.mapped, r.at});
        }
        bool distinct = false; // two answers from servers with different IPs settle the mapping
        for (size_t i = 0; i < m_answers.size() && !distinct; ++i)
            for (size_t j = i + 1; j < m_answers.size() && !distinct; ++j)
                distinct = m_config.servers[m_answers[i].server].address.ip != m_config.servers[m_answers[j].server].address.ip;
        if (!distinct && !all_finished) return;
        m_mapping_done = true;
        std::sort(m_answers.begin(), m_answers.end(), [](const Answer& a, const Answer& b) { return a.server < b.server; });
        for (const auto& asked : m_mapping_asked) m_probe.forget(asked.id);
        m_mapping_asked.clear();
    }

    void NetworkCheck::step_filtering(Clock::time_point now)
    {
        if (!m_change_started)
        {
            bool all_finished = true;
            for (const auto& asked : m_change_asked)
            {
                const auto r = m_probe.result(asked.id);
                if (!finished(r.status)) all_finished = false;
                if (r.status != StunProbe::Status::Answered) continue;
                if (m_fallback_public.none())
                {
                    m_fallback_public = r.mapped;
                    m_fallback_server = asked.server;
                }
                const Endpoint server = m_config.change_servers[asked.server].address;
                const Endpoint other = r.other;
                if (other.none() || other.ip == server.ip || other.port == server.port) continue; // cannot test with it
                m_change_both = m_probe.start(server, stun::kChangeIp | stun::kChangePort, other, now);
                m_change_port = m_probe.start(server, stun::kChangePort, Endpoint{server.ip, other.port}, now);
                m_change_started = true;
                if (!m_change_both || !m_change_port) m_filtering_done = true; // could not ask: unknown, never "no answer"
                break;
            }
            if (!m_change_started && all_finished) m_filtering_done = true; // no usable change server: unknown
            return;
        }
        const auto both = m_probe.result(m_change_both).status;
        const auto port = m_probe.result(m_change_port).status;
        using S = StunProbe::Status;
        if (both == S::Answered)
            m_filtering = NatFiltering::Independent;
        else if (!finished(both) || !finished(port))
            return;
        else if (port == S::Answered)
            m_filtering = NatFiltering::Address;
        else if (both == S::NoAnswer && port == S::NoAnswer)
            m_filtering = NatFiltering::AddressAndPort;
        else
            m_filtering = NatFiltering::Unknown; // the server refused or ignored a change request
        m_filtering_done = true;
    }

    void NetworkCheck::finish()
    {
        for (const auto& a : m_change_asked) m_probe.forget(a.id);
        m_probe.forget(m_change_both);
        m_probe.forget(m_change_port);
        m_change_asked.clear();
        m_change_both = m_change_port = 0;
        m_state = (!m_answers.empty() || !m_fallback_public.none()) ? State::Done : State::Failed;
    }

    void NetworkCheck::tick(Clock::time_point now)
    {
        if (m_state != State::Running) return;
        if (!m_mapping_done) collect_mapping();
        if (m_filtering_wanted && !m_filtering_done) step_filtering(now);
        if (m_mapping_done && (!m_filtering_wanted || m_filtering_done)) finish();
    }

    NatFlags NetworkCheck::flags() const
    {
        std::vector<std::pair<Endpoint, Endpoint>> pairs;
        for (const auto& a : m_answers) pairs.emplace_back(m_config.servers[a.server].address, a.mapped);
        NatFlags f;
        if (!pairs.empty())
            f = mapping_of(pairs, m_config.local_port, m_config.local_ips);
        else if (!m_fallback_public.none())
            f = mapping_of({{m_config.change_servers[m_fallback_server].address, m_fallback_public}}, m_config.local_port,
                           m_config.local_ips);
        f.lan_only = m_state == State::Failed;
        f.filtering = m_filtering;
        return f;
    }

    Endpoint NetworkCheck::public_endpoint() const
    {
        if (!m_answers.empty()) return m_answers.front().mapped;
        return m_fallback_public;
    }

    std::string NetworkCheck::servers_text() const
    {
        std::string out;
        size_t n = 0;
        auto add = [&](const Server& s) {
            const std::string name = clean_name(s.name.empty() ? ipv4::text(s.address) : s.name);
            if (name.empty() || n >= 3) return;
            if (!out.empty()) out += ",";
            out += name;
            ++n;
        };
        for (const auto& a : m_answers) add(m_config.servers[a.server]);
        if (m_answers.empty() && !m_fallback_public.none()) add(m_config.change_servers[m_fallback_server]);
        return out;
    }

    std::string NetworkCheck::summary() const
    {
        switch (m_state)
        {
        case State::Idle: return "not run yet";
        case State::Running: return "checking...";
        case State::Failed: return "no STUN server answered: codes work on your own network only";
        case State::Done: break;
        }
        const Endpoint pub = public_endpoint();
        return flags().describe() + "; public " + ipv4::masked(pub.ip) + ":" + std::to_string(pub.port) + " (" +
               servers_text() + ")";
    }

    std::string NetworkCheck::error() const
    {
        if (m_state != State::Failed) return {};
        if (m_config.servers.empty() && m_config.change_servers.empty()) return "no STUN servers configured";
        return "no STUN server answered";
    }
} // namespace sbcoop
