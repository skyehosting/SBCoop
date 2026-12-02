// Winsock includes and the few socket helpers both network classes use.
#pragma once

#ifndef FD_SETSIZE
#define FD_SETSIZE 256
#endif
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <winsock2.h>
#include <ws2tcpip.h>
#include <windows.h>

#include <algorithm>
#include <mutex>
#include <string>

namespace sbcoop
{
    inline bool winsock_ready(std::string& error)
    {
        static std::once_flag once;
        static int result = 0;
        std::call_once(once, [] {
            WSADATA data{};
            result = ::WSAStartup(MAKEWORD(2, 2), &data);
        });
        if (result != 0) error = "WSAStartup failed: " + std::to_string(result);
        return result == 0;
    }

    inline std::string socket_error_text(int code)
    {
        char* text = nullptr;
        ::FormatMessageA(FORMAT_MESSAGE_ALLOCATE_BUFFER | FORMAT_MESSAGE_FROM_SYSTEM | FORMAT_MESSAGE_IGNORE_INSERTS,
                         nullptr, static_cast<DWORD>(code), MAKELANGID(LANG_ENGLISH, SUBLANG_DEFAULT),
                         reinterpret_cast<LPSTR>(&text), 0, nullptr);
        std::string out = text ? text : ("error " + std::to_string(code));
        if (text) ::LocalFree(text);
        while (!out.empty() && (out.back() == '\n' || out.back() == '\r' || out.back() == '.')) out.pop_back();
        return out + " (" + std::to_string(code) + ")";
    }

    inline void set_nonblocking(SOCKET s)
    {
        u_long on = 1;
        ::ioctlsocket(s, FIONBIO, &on);
    }

    // Windows reports an ICMP "port unreachable" for an earlier sendto() as an error on the next
    // recvfrom() of a UDP socket; a server socket must not fail for that.
    inline void ignore_udp_connreset(SOCKET s)
    {
#ifndef SIO_UDP_CONNRESET
#define SIO_UDP_CONNRESET _WSAIOW(IOC_VENDOR, 12)
#endif
        BOOL off = FALSE;
        DWORD returned = 0;
        ::WSAIoctl(s, SIO_UDP_CONNRESET, &off, sizeof(off), nullptr, 0, &returned, nullptr, nullptr);
    }

    inline void set_nodelay(SOCKET s)
    {
        BOOL on = TRUE;
        ::setsockopt(s, IPPROTO_TCP, TCP_NODELAY, reinterpret_cast<const char*>(&on), sizeof(on));
    }
} // namespace sbcoop
