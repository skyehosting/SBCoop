#include "adapter_source.hpp"

#include "winsock_setup.hpp"

#include <iphlpapi.h>

#include <algorithm>
#include <vector>

namespace sbcoop
{
    namespace
    {
        bool link_local(uint32_t ip) { return (ip >> 16) == 0xA9FE; } // 169.254/16

        // A copy of the adapter list in `buffer`; false when it cannot be read.
        bool read_adapters(std::vector<unsigned char>& buffer)
        {
            constexpr ULONG kFlags =
                GAA_FLAG_SKIP_ANYCAST | GAA_FLAG_SKIP_MULTICAST | GAA_FLAG_SKIP_DNS_SERVER | GAA_FLAG_INCLUDE_GATEWAYS;
            ULONG size = 16 * 1024;
            for (int attempt = 0; attempt < 4; ++attempt)
            {
                buffer.assign(size, 0);
                const ULONG r = ::GetAdaptersAddresses(AF_INET, kFlags, nullptr,
                                                       reinterpret_cast<IP_ADAPTER_ADDRESSES*>(buffer.data()), &size);
                if (r == NO_ERROR) return true;
                if (r != ERROR_BUFFER_OVERFLOW || size > 4 * 1024 * 1024) return false;
            }
            return false;
        }
    } // namespace

    AdapterSource::AdapterSource(Scan scan) : m_scan(std::move(scan)) {}

    Adapters AdapterSource::current() const
    {
        {
            std::lock_guard lock(m_mutex);
            if (m_fixed) return m_value;
        }
        return m_scan ? m_scan() : Adapters{};
    }

    void AdapterSource::fix(const Adapters& adapters)
    {
        std::lock_guard lock(m_mutex);
        m_fixed = true;
        m_value = adapters;
    }

    void AdapterSource::unfix()
    {
        std::lock_guard lock(m_mutex);
        m_fixed = false;
        m_value = {};
    }

    Adapters AdapterSource::scan_system()
    {
        Adapters out;
        std::vector<unsigned char> buffer;
        if (!read_adapters(buffer)) return out;
        uint32_t with_gateway = 0, any_private = 0;
        for (auto* a = reinterpret_cast<IP_ADAPTER_ADDRESSES*>(buffer.data()); a; a = a->Next)
        {
            if (a->OperStatus != IfOperStatusUp || a->IfType == IF_TYPE_SOFTWARE_LOOPBACK) continue;
            for (auto* u = a->FirstUnicastAddress; u; u = u->Next)
            {
                if (!u->Address.lpSockaddr || u->Address.lpSockaddr->sa_family != AF_INET) continue;
                const auto* in = reinterpret_cast<const sockaddr_in*>(u->Address.lpSockaddr);
                const uint32_t ip = ntohl(in->sin_addr.s_addr);
                if (ip == 0 || ipv4::is_loopback(ip) || out.ips.size() >= kMaxAddresses) continue;
                const int prefix = u->OnLinkPrefixLength <= 32 ? static_cast<int>(u->OnLinkPrefixLength) : 32;
                const Subnet net = ipv4::subnet(ip, prefix);
                if (std::find(out.subnets.begin(), out.subnets.end(), net) == out.subnets.end()) out.subnets.push_back(net);
                if (std::find(out.ips.begin(), out.ips.end(), ip) == out.ips.end()) out.ips.push_back(ip);
                if (!ipv4::is_private_lan(ip) || link_local(ip)) continue;
                if (!any_private) any_private = ip;
                if (!with_gateway && a->FirstGatewayAddress) with_gateway = ip;
            }
        }
        out.lan_ip = with_gateway ? with_gateway : any_private;
        return out;
    }
} // namespace sbcoop
