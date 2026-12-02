#include "guarded_session.hpp"

#include "hex_text.hpp"

#include <algorithm>

namespace sbcoop
{
    namespace
    {
        constexpr const char* kNotHosting = "not hosting";
        constexpr const char* kStarting = "the host is starting";

        // Equal ignoring ASCII letter case (player ids are hex, "all" is a word).
        bool same_text(std::string_view a, std::string_view b)
        {
            if (a.size() != b.size()) return false;
            for (size_t i = 0; i < a.size(); ++i)
            {
                const char x = (a[i] >= 'A' && a[i] <= 'Z') ? static_cast<char>(a[i] + 32) : a[i];
                const char y = (b[i] >= 'A' && b[i] <= 'Z') ? static_cast<char>(b[i] + 32) : b[i];
                if (x != y) return false;
            }
            return true;
        }

        std::string endpoint_text(const Endpoint& e) { return e.none() ? std::string() : ipv4::text(e); }
    } // namespace

    void GuardedSession::expect()
    {
        std::lock_guard lock(m_mutex);
        m_phase = Phase::Starting;
        m_session.reset();
        m_knocks.clear();
        m_mode.reset();
    }

    void GuardedSession::install(std::unique_ptr<HostSession> session)
    {
        std::lock_guard lock(m_mutex);
        m_session = std::move(session);
        m_phase = m_session ? Phase::Running : Phase::Idle;
        if (!m_session) return;
        const auto now = Clock::now();
        if (m_mode) m_session->gate().set_mode(*m_mode);
        for (const auto& record : m_knocks) m_session->gate().invites().allow(record, now);
        m_knocks.clear();
        m_mode.reset();
    }

    std::unique_ptr<HostSession> GuardedSession::remove()
    {
        std::lock_guard lock(m_mutex);
        m_phase = Phase::Idle;
        m_knocks.clear();
        m_mode.reset();
        return std::move(m_session);
    }

    bool GuardedSession::invite(bool rotate, std::string& code, std::string& token_hex, std::string& error)
    {
        code.clear();
        token_hex.clear();
        std::lock_guard lock(m_mutex);
        if (!m_session)
        {
            error = m_phase == Phase::Starting ? kStarting : kNotHosting;
            return false;
        }
        auto& invites = m_session->gate().invites();
        code = invites.invite(rotate);
        const auto& token = invites.token();
        if (std::any_of(token.begin(), token.end(), [](unsigned char b) { return b != 0; }))
            token_hex = hex::encode(token.data(), token.size());
        if (code.empty())
        {
            error = "no address to put in an invite yet";
            return false;
        }
        error.clear();
        return true;
    }

    bool GuardedSession::accept(std::string_view code, std::string& message, std::string& verdict)
    {
        verdict.clear();
        std::lock_guard lock(m_mutex);
        if (!m_session)
        {
            message = m_phase == Phase::Starting ? kStarting : kNotHosting;
            return false;
        }
        const auto r = m_session->gate().invites().accept(code, Clock::now());
        message = r.message;
        verdict = r.verdict;
        return r.ok;
    }

    bool GuardedSession::allow(std::string_view record)
    {
        std::lock_guard lock(m_mutex);
        if (m_session) return m_session->gate().invites().allow(record, Clock::now());
        // still starting: kept (checked by the gate once it exists)
        if (m_phase != Phase::Starting || record.size() > 128 || m_knocks.size() >= kMaxQueuedKnocks) return false;
        if (std::count(record.begin(), record.end(), '|') != 2) return false;
        m_knocks.emplace_back(record);
        return true;
    }

    int GuardedSession::forget(std::string_view who)
    {
        std::lock_guard lock(m_mutex);
        if (m_session) return m_session->gate().invites().forget(who);
        while (!who.empty() && who.front() == ' ') who.remove_prefix(1);
        while (!who.empty() && who.back() == ' ') who.remove_suffix(1);
        const size_t before = m_knocks.size();
        const bool all = same_text(who, "all");
        m_knocks.erase(std::remove_if(m_knocks.begin(), m_knocks.end(),
                                      [&](const std::string& r) {
                                          return all || (!who.empty() && same_text(std::string_view(r).substr(0, r.find('|')), who));
                                      }),
                       m_knocks.end());
        return static_cast<int>(before - m_knocks.size());
    }

    bool GuardedSession::network(int& flags, std::string& public_endpoint, std::string& lan, int& age_seconds)
    {
        std::lock_guard lock(m_mutex);
        NatFlags unknown;
        unknown.lan_only = true;
        flags = unknown.byte();
        public_endpoint.clear();
        lan.clear();
        age_seconds = -1;
        if (!m_session) return m_phase == Phase::Starting;
        const auto n = m_session->gate().network(Clock::now());
        flags = n.flags.byte();
        public_endpoint = endpoint_text(n.public_endpoint);
        lan = endpoint_text(n.lan);
        age_seconds = n.age_seconds;
        return true;
    }

    bool GuardedSession::start_netcheck(std::string& error)
    {
        std::lock_guard lock(m_mutex);
        if (!m_session)
        {
            error = m_phase == Phase::Starting ? kStarting : kNotHosting;
            return false;
        }
        if (!m_session->gate().monitor().run_check(Clock::now()))
        {
            error = "a check is already running";
            return false;
        }
        error.clear();
        return true;
    }

    MappingMonitor::Report GuardedSession::netcheck_report()
    {
        std::lock_guard lock(m_mutex);
        if (!m_session) return MappingMonitor::Report{};
        return m_session->gate().monitor().report();
    }

    void GuardedSession::set_mode(Admission::Mode mode)
    {
        std::lock_guard lock(m_mutex);
        if (m_session)
            m_session->gate().set_mode(mode);
        else if (m_phase == Phase::Starting)
            m_mode = mode;
    }
} // namespace sbcoop
