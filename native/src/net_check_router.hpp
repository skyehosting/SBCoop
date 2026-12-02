// Where coop_netcheck runs (spec section 5): on the host socket while hosting, on the live dial socket
// while dialing by code, else on a temporary socket of its own (SocketNetCheck). SBNet_NetCheckResult
// reads the result from wherever the last check went. Any thread.
#pragma once

#include "mapping_monitor.hpp"
#include "net_client.hpp"
#include "relay_host.hpp"
#include "socket_net_check.hpp"

#include <atomic>
#include <string>

namespace sbcoop
{
    class NetCheckRouter
    {
      public:
        NetCheckRouter(RelayHost& host, NetClient& client, SocketNetCheck& own_socket);

        // SBNet_NetCheck: false with the reason.
        bool start(std::string& error);
        // SBNet_NetCheckResult.
        MappingMonitor::Report result() const;

      private:
        enum class Where : int { None, Host, Client, Socket };

        RelayHost& m_host;
        NetClient& m_client;
        SocketNetCheck& m_socket;
        std::atomic<int> m_where{static_cast<int>(Where::None)};
    };
} // namespace sbcoop
