#include "dial_report.hpp"

namespace sbcoop
{
    void DialReport::begin(uint16_t port)
    {
        std::lock_guard lock(m_mutex);
        m_view.by_code = true;
        m_view.dialing = true;
        m_view.port = port;
    }

    void DialReport::publish(const PunchDialer::Info& info, bool dialing, const MappingMonitor::Report& netcheck)
    {
        std::lock_guard lock(m_mutex);
        m_view.info = info;
        m_view.dialing = dialing;
        if (!dialing && m_netcheck_wanted)
        {
            m_netcheck_wanted = false; // the socket is the host's link now: that check cannot run here
            m_view.netcheck = MappingMonitor::Report{NetworkCheck::State::Failed, "", "the dial ended before the check began"};
        }
        else if (!m_netcheck_wanted)
            m_view.netcheck = netcheck; // a check asked for but not begun yet stays "running"
    }

    void DialReport::warn(std::string text)
    {
        std::lock_guard lock(m_mutex);
        m_view.warning = std::move(text);
    }

    bool DialReport::netcheck_wanted() const
    {
        std::lock_guard lock(m_mutex);
        return m_netcheck_wanted;
    }

    void DialReport::netcheck_started()
    {
        std::lock_guard lock(m_mutex);
        m_netcheck_wanted = false;
        m_view.netcheck = MappingMonitor::Report{NetworkCheck::State::Running, "checking...", ""};
    }

    bool DialReport::ask_netcheck()
    {
        std::lock_guard lock(m_mutex);
        if (!m_view.by_code || !m_view.dialing) return false;
        m_netcheck_wanted = true;
        m_view.netcheck = MappingMonitor::Report{NetworkCheck::State::Running, "checking...", ""};
        return true;
    }

    DialReport::View DialReport::view() const
    {
        std::lock_guard lock(m_mutex);
        return m_view;
    }
} // namespace sbcoop
