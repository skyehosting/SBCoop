#include "net_check_router.hpp"

namespace sbcoop
{
    NetCheckRouter::NetCheckRouter(RelayHost& host, NetClient& client, SocketNetCheck& own_socket)
        : m_host(host), m_client(client), m_socket(own_socket)
    {
    }

    bool NetCheckRouter::start(std::string& error)
    {
        const auto host = m_host.info();
        if (host.closing)
        {
            error = "your session is closing";
            return false;
        }
        if (host.running)
        {
            if (!m_host.session().start_netcheck(error)) return false;
            m_where = static_cast<int>(Where::Host);
            return true;
        }
        if (m_client.request_netcheck())
        {
            m_where = static_cast<int>(Where::Client);
            error.clear();
            return true;
        }
        const auto dial = m_client.dial_info();
        const bool code_link = dial.by_code && m_client.state() == NetClient::State::Connected;
        if (!m_socket.start(code_link ? dial.port : 0, error)) return false;
        m_where = static_cast<int>(Where::Socket);
        return true;
    }

    MappingMonitor::Report NetCheckRouter::result() const
    {
        switch (static_cast<Where>(m_where.load()))
        {
        case Where::Host: return m_host.session().netcheck_report();
        case Where::Client: return m_client.dial_info().netcheck;
        case Where::Socket: return m_socket.report();
        case Where::None: break;
        }
        return MappingMonitor::Report{};
    }
} // namespace sbcoop
