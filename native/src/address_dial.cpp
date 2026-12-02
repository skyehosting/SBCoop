#include "address_dial.hpp"

#include "server_resolver.hpp"
#include "wire.hpp"

#include <chrono>

namespace sbcoop
{
    AddressDial::AddressDial(std::string host, uint16_t port, LocalKey local_key, SecureRandom random)
        : m_host(std::move(host)), m_port(port), m_local_key(std::move(local_key)), m_random(std::move(random))
    {
    }

    bool AddressDial::open(ClientLink& link, UdpSocket& socket, Endpoint& host)
    {
        if (!ServerResolver::system_lookup(m_host, m_port, host))
        {
            link.fail("cannot resolve '" + m_host + "'");
            return false;
        }
        std::string error;
        if (!socket.open(0, error, nullptr, true) || !socket.connect_to(host))
        {
            link.fail("cannot open a UDP socket" + (error.empty() ? std::string() : ": " + error));
            return false;
        }
        return true;
    }

    bool AddressDial::run(ClientLink& link, UdpSocket& socket, uint32_t& session)
    {
        Endpoint host;
        if (!open(link, socket, host)) return false;
        const std::string where = m_host + ":" + std::to_string(m_port);
        udp::LocalKey key{};
        const bool own_host = ipv4::is_loopback(host.ip) && m_local_key && m_local_key(m_port, key);
        const udp::PlayerId nobody{};
        const uint32_t nonce = m_random.nonzero_u32();
        uint32_t cookie = 0;
        const auto start = std::chrono::steady_clock::now();
        auto next_send = start;
        unsigned char buffer[2048];
        while (!link.cancelled())
        {
            const auto now = std::chrono::steady_clock::now();
            if (now - start > std::chrono::milliseconds(kTimeoutMs))
            {
                link.fail("cannot connect to " + where + ": timed out (no answer)");
                return false;
            }
            if (now >= next_send)
            {
                socket.send(own_host ? udp::make_connect(nonce, cookie, udp::kAuthLocal, key.data(), key.size(), nobody)
                                     : udp::make_connect(nonce, cookie));
                next_send = now + std::chrono::milliseconds(kResendMs);
            }
            if (!socket.wait(50)) continue;
            size_t n = 0;
            Endpoint from;
            const auto r = socket.receive(buffer, sizeof(buffer), n, from);
            if (r == UdpSocket::Receive::Reset) // ICMP port unreachable: the PC answered, nothing listens there
            {
                link.fail("cannot connect to " + where + ": refused (no SBCoop host on that port)");
                return false;
            }
            if (r != UdpSocket::Receive::Datagram || n < 9 || udp::get32(buffer + 1) != nonce) continue;
            if (buffer[0] == udp::kChallenge)
            {
                cookie = udp::get32(buffer + 5);
                next_send = now; // answer at once
            }
            else if (buffer[0] == udp::kAccept)
            {
                session = udp::get32(buffer + 5);
                return true;
            }
            else if (buffer[0] == udp::kRefuse)
            {
                std::string reason(reinterpret_cast<const char*>(buffer + 5), n - 5);
                if (!is_clean_text(reason, 48)) reason = "refused";
                link.fail("the host refused us: " + reason);
                return false;
            }
        }
        link.fail("cancelled");
        return false;
    }
} // namespace sbcoop
