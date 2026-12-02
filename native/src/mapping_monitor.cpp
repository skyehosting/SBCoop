#include "mapping_monitor.hpp"

namespace sbcoop
{
    MappingMonitor::MappingMonitor(StunProbe::Send send, SecureRandom random, NetworkCheck::Config config, bool filtering_first)
        : m_probe(std::move(send), std::move(random)), m_check(m_probe, std::move(config)), m_filtering_first(filtering_first)
    {
        m_mapping.flags.lan_only = true;
    }

    void MappingMonitor::start(Clock::time_point now)
    {
        m_active = true;
        m_run = Run::First;
        m_check.start(m_filtering_first, now);
        tick(now);
    }

    void MappingMonitor::stop()
    {
        m_active = false;
        m_run = Run::None;
        m_check.cancel();
        m_probe.clear();
        m_confirm_asked.clear();
        m_confirm_due = false;
    }

    bool MappingMonitor::on_datagram(const Endpoint& from, const unsigned char* data, size_t size, Clock::time_point now)
    {
        return m_active && m_probe.on_datagram(from, data, size, now);
    }

    bool MappingMonitor::run_check(Clock::time_point now)
    {
        if (!m_active || m_run == Run::First || m_run == Run::User) return false;
        m_run = Run::User;
        m_report = Report{NetworkCheck::State::Running, "checking...", ""};
        m_check.start(true, now);
        return true;
    }

    MappingMonitor::Report MappingMonitor::report() const
    {
        if (m_run == Run::First || m_run == Run::User) return Report{NetworkCheck::State::Running, "checking...", ""};
        return m_report;
    }

    bool MappingMonitor::take_announcement()
    {
        const bool was = m_announce;
        m_announce = false;
        return was;
    }

    bool MappingMonitor::take_failure(std::string& reason)
    {
        if (!m_failure) return false;
        m_failure = false;
        reason = m_failure_reason;
        return true;
    }

    std::vector<std::pair<Endpoint, Endpoint>> MappingMonitor::answers_of_check() const
    {
        std::vector<std::pair<Endpoint, Endpoint>> out;
        for (const auto& a : m_check.answers()) out.emplace_back(m_check.config().servers[a.server].address, a.mapped);
        return out;
    }

    void MappingMonitor::tick(Clock::time_point now)
    {
        if (!m_active) return;
        m_probe.tick(now);
        if (m_run != Run::None)
        {
            m_check.tick(now);
            if (m_check.state() != NetworkCheck::State::Running) check_finished(now);
        }
        step_confirm(now);
        if (m_run == Run::None && m_first_done && now >= m_next_recheck)
        {
            m_run = Run::Recheck;
            m_confirm_rounds = 0;
            m_check.start(false, now);
        }
        if (m_keepalive && m_run == Run::None && m_first_done && !m_confirm_due && m_confirm_asked.empty() &&
            now >= m_next_keepalive)
        {
            m_next_keepalive = now + kKeepaliveEvery;
            for (const auto& s : m_check.config().servers) // its answer is folded like a confirm query's
                if (m_history.count(s.address.key()))
                {
                    const int id = m_probe.start(s.address, 0, s.address, now);
                    if (id)
                    {
                        m_confirm_rounds = 0;
                        m_confirm_asked.emplace_back(s.address.key(), id);
                    }
                    break;
                }
        }
    }

    void MappingMonitor::check_finished(Clock::time_point now)
    {
        const Run run = m_run;
        m_run = Run::None;
        m_next_recheck = now + kRecheckEvery;
        m_next_keepalive = now + kKeepaliveEvery;
        const bool done = m_check.state() == NetworkCheck::State::Done;
        if (run != Run::Recheck) m_report = Report{m_check.state(), m_check.summary(), m_check.error()};
        if (run == Run::First)
        {
            m_first_done = true;
            if (!done)
            {
                m_failure = true;
                m_failure_reason = m_check.error();
                return;
            }
        }
        if (!done) return; // a recheck or a user check without any answer changes nothing
        if (run != Run::Recheck && m_check.flags().filtering != NatFiltering::Unknown) m_filtering = m_check.flags().filtering;
        const auto answers = answers_of_check();
        if (answers.empty()) // only a change server answered: take what it saw
        {
            if (m_history.empty())
            {
                Mapping m;
                m.known = true;
                m.flags = m_check.flags();
                m.flags.filtering = m_filtering;
                m.public_endpoint = m_check.public_endpoint();
                m.servers = m_check.servers_text();
                m.at = now;
                if (!m.public_endpoint.none() &&
                    (!m_mapping.known || !(m.public_endpoint == m_mapping.public_endpoint) || !(m.flags == m_mapping.flags)))
                {
                    m_mapping = m;
                    m_announce = true;
                }
            }
            return;
        }
        const bool changed = fold(answers, run != Run::First, now);
        if (changed || run == Run::First || !(m_mapping.flags.filtering == m_filtering))
            recompute(now);
        else if (m_mapping.known)
            m_mapping.at = now; // the servers still agree with what was announced
    }

    bool MappingMonitor::fold(const std::vector<std::pair<Endpoint, Endpoint>>& answers, bool confirm, Clock::time_point now)
    {
        bool changed = false;
        for (const auto& [server, mapped] : answers)
        {
            const uint64_t key = server.key();
            const auto known = m_history.find(key);
            if (known == m_history.end() || !confirm)
            {
                if (known == m_history.end() || !(known->second == mapped)) changed = true;
                m_history[key] = mapped; // a first answer from this server needs nothing to agree with
                m_pending.erase(key);
                continue;
            }
            if (known->second == mapped)
            {
                m_pending.erase(key); // agrees with its own earlier answer (a pending change was a flap)
                continue;
            }
            const auto pending = m_pending.find(key);
            if (pending != m_pending.end() && pending->second == mapped)
            {
                known->second = mapped; // the second agreeing answer: the change is real
                m_pending.erase(pending);
                changed = true;
                continue;
            }
            m_pending[key] = mapped;
            if (!m_confirm_due && m_confirm_asked.empty() && m_confirm_rounds < kConfirmRounds)
            {
                m_confirm_due = true;
                m_confirm_at = now + kConfirmAfter;
            }
        }
        return changed;
    }

    void MappingMonitor::step_confirm(Clock::time_point now)
    {
        if (m_confirm_due && now >= m_confirm_at)
        {
            m_confirm_due = false;
            ++m_confirm_rounds;
            for (const auto& [key, unused] : m_pending)
            {
                const Endpoint server = Endpoint::from_key(key);
                const int id = m_probe.start(server, 0, server, now);
                if (id) m_confirm_asked.emplace_back(key, id);
            }
        }
        if (m_confirm_asked.empty()) return;
        for (const auto& [key, id] : m_confirm_asked)
            if (m_probe.result(id).status == StunProbe::Status::Pending) return;
        std::vector<std::pair<Endpoint, Endpoint>> answers;
        for (const auto& [key, id] : m_confirm_asked)
        {
            const auto r = m_probe.result(id);
            if (r.status == StunProbe::Status::Answered) answers.emplace_back(Endpoint::from_key(key), r.mapped);
            m_probe.forget(id);
        }
        m_confirm_asked.clear();
        if (fold(answers, true, now)) recompute(now);
    }

    void MappingMonitor::recompute(Clock::time_point now)
    {
        std::vector<std::pair<Endpoint, Endpoint>> pairs;
        std::string names;
        for (const auto& s : m_check.config().servers)
        {
            const auto h = m_history.find(s.address.key());
            if (h == m_history.end()) continue;
            pairs.emplace_back(s.address, h->second);
            const std::string name = NetworkCheck::clean_name(s.name.empty() ? ipv4::text(s.address) : s.name);
            if (!name.empty() && pairs.size() <= 3) names += (names.empty() ? "" : ",") + name;
        }
        if (pairs.empty()) return;
        const auto& config = m_check.config();
        Mapping m;
        m.known = true;
        m.flags = NetworkCheck::mapping_of(pairs, config.local_port, config.local_ips);
        m.flags.filtering = m_filtering;
        m.public_endpoint = pairs.front().second;
        m.servers = names;
        m.at = now;
        if (m_mapping.known && m.public_endpoint == m_mapping.public_endpoint && m.flags == m_mapping.flags)
        {
            m_mapping.at = now;
            return;
        }
        m_mapping = m;
        m_announce = true;
    }
} // namespace sbcoop
