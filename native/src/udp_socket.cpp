#include "udp_socket.hpp"

#include "winsock_setup.hpp"

namespace sbcoop
{
    namespace
    {
        constexpr uintptr_t kNoSocket = ~uintptr_t(0);

        sockaddr_in address_of(const Endpoint& e)
        {
            sockaddr_in a{};
            a.sin_family = AF_INET;
            a.sin_addr.s_addr = htonl(e.ip);
            a.sin_port = htons(e.port);
            return a;
        }
    } // namespace

    UdpSocket::~UdpSocket() { close(); }

    UdpSocket::UdpSocket(UdpSocket&& other) noexcept : m_socket(other.m_socket), m_port(other.m_port)
    {
        other.m_socket = kNoSocket;
        other.m_port = 0;
    }

    UdpSocket& UdpSocket::operator=(UdpSocket&& other) noexcept
    {
        if (this != &other)
        {
            close();
            m_socket = other.m_socket;
            m_port = other.m_port;
            other.m_socket = kNoSocket;
            other.m_port = 0;
        }
        return *this;
    }

    bool UdpSocket::is_open() const { return m_socket != kNoSocket; }

    bool UdpSocket::open(uint16_t port, std::string& error, bool* busy, bool report_unreachable)
    {
        close();
        if (busy) *busy = false;
        if (!winsock_ready(error)) return false;
        SOCKET s = ::socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
        if (s == INVALID_SOCKET)
        {
            error = "socket() failed: " + socket_error_text(WSAGetLastError());
            return false;
        }
        BOOL exclusive = TRUE;
        ::setsockopt(s, SOL_SOCKET, SO_EXCLUSIVEADDRUSE, reinterpret_cast<const char*>(&exclusive), sizeof(exclusive));
        int buffer = 4 * 1024 * 1024;
        ::setsockopt(s, SOL_SOCKET, SO_RCVBUF, reinterpret_cast<const char*>(&buffer), sizeof(buffer));
        const sockaddr_in addr = address_of(Endpoint{0, port});
        if (::bind(s, reinterpret_cast<const sockaddr*>(&addr), sizeof(addr)) == SOCKET_ERROR)
        {
            const int code = WSAGetLastError();
            if (busy) *busy = code == WSAEADDRINUSE || code == WSAEACCES;
            error = "cannot use UDP port " + std::to_string(port) + ": " + socket_error_text(code);
            ::closesocket(s);
            return false;
        }
        set_nonblocking(s);
        if (!report_unreachable) ignore_udp_connreset(s);
        sockaddr_in bound{};
        int len = sizeof(bound);
        ::getsockname(s, reinterpret_cast<sockaddr*>(&bound), &len);
        m_socket = s;
        m_port = ntohs(bound.sin_port);
        return true;
    }

    bool UdpSocket::wait(int timeout_ms) const
    {
        if (!is_open()) return false;
        fd_set readable;
        FD_ZERO(&readable);
        FD_SET(static_cast<SOCKET>(m_socket), &readable);
        timeval tv{timeout_ms / 1000, (timeout_ms % 1000) * 1000};
        return ::select(0, &readable, nullptr, nullptr, &tv) > 0;
    }

    UdpSocket::Receive UdpSocket::receive(unsigned char* buffer, size_t capacity, size_t& size, Endpoint& from)
    {
        size = 0;
        if (!is_open()) return Receive::Empty;
        sockaddr_in source{};
        int len = sizeof(source);
        const int n = ::recvfrom(static_cast<SOCKET>(m_socket), reinterpret_cast<char*>(buffer), static_cast<int>(capacity), 0,
                                 reinterpret_cast<sockaddr*>(&source), &len);
        if (n == SOCKET_ERROR)
        {
            const int code = WSAGetLastError();
            return code == WSAEWOULDBLOCK ? Receive::Empty : code == WSAECONNRESET ? Receive::Reset : Receive::Error;
        }
        if (n <= 0 || source.sin_family != AF_INET) return Receive::Error;
        size = static_cast<size_t>(n);
        from = Endpoint{ntohl(source.sin_addr.s_addr), ntohs(source.sin_port)};
        return Receive::Datagram;
    }

    bool UdpSocket::send_to(const Endpoint& to, const std::string& datagram)
    {
        if (!is_open()) return false;
        const sockaddr_in addr = address_of(to);
        return ::sendto(static_cast<SOCKET>(m_socket), datagram.data(), static_cast<int>(datagram.size()), 0,
                        reinterpret_cast<const sockaddr*>(&addr), sizeof(addr)) != SOCKET_ERROR;
    }

    bool UdpSocket::connect_to(const Endpoint& peer)
    {
        if (!is_open()) return false;
        const sockaddr_in addr = address_of(peer);
        return ::connect(static_cast<SOCKET>(m_socket), reinterpret_cast<const sockaddr*>(&addr), sizeof(addr)) != SOCKET_ERROR;
    }

    bool UdpSocket::send(const std::string& datagram)
    {
        if (!is_open()) return false;
        return ::send(static_cast<SOCKET>(m_socket), datagram.data(), static_cast<int>(datagram.size()), 0) != SOCKET_ERROR;
    }

    void UdpSocket::close()
    {
        if (!is_open()) return;
        ::closesocket(static_cast<SOCKET>(m_socket));
        m_socket = kNoSocket;
        m_port = 0;
    }
} // namespace sbcoop
