// IPv4 endpoints and networks for the invite-joining cores (HostGate, PunchDialer, the STUN probe):
// addresses in host byte order, the text forms the console and the codes use ("a.b.c.d:port", the
// masked "a.b.x.x"), the parsers for settings and test configuration (bounded, strict), and which
// addresses may be sent to at all. 1.2.0 is IPv4 only.
#pragma once

#include <cstdint>
#include <string>
#include <string_view>
#include <vector>

namespace sbcoop
{
    struct Endpoint
    {
        uint32_t ip = 0; // host byte order
        uint16_t port = 0;

        // 0.0.0.0:0, which the codes use for "no address".
        bool none() const { return ip == 0 && port == 0; }
        // The key RelayHost and HandshakeCookie use for an address: ip << 16 | port.
        uint64_t key() const { return (uint64_t(ip) << 16) | port; }
        static Endpoint from_key(uint64_t key) { return {uint32_t(key >> 16), uint16_t(key & 0xFFFF)}; }
        friend bool operator==(const Endpoint&, const Endpoint&) = default;
    };

    struct Subnet
    {
        uint32_t network = 0; // already masked
        uint32_t mask = 0;
        bool contains(uint32_t ip) const { return (ip & mask) == network; }
        friend bool operator==(const Subnet&, const Subnet&) = default;
    };

    namespace ipv4
    {
        std::string text(uint32_t ip);       // "a.b.c.d"
        std::string text(const Endpoint& e); // "a.b.c.d:port"
        std::string masked(uint32_t ip);     // "a.b.x.x": what automatic texts show of an address

        // Dotted quad, each part 0..255 in decimal without leading zeros. False leaves `ip` unchanged.
        bool parse_ip(std::string_view text, uint32_t& ip);
        // "a.b.c.d:port" with port 0..65535 (0.0.0.0:0 is the "none" endpoint).
        bool parse_endpoint(std::string_view text, Endpoint& out);
        // "a.b.c.d/n" (n 0..32) or "a.b.c.d" (/32); host bits are masked off.
        bool parse_subnet(std::string_view text, Subnet& out);
        // Comma-separated (spaces around items ignored, empty text = empty list). False, and `out`
        // untouched, when an item is malformed or there are more than `limit` items.
        bool parse_subnets(std::string_view text, std::vector<Subnet>& out, size_t limit = 32);
        bool parse_ips(std::string_view text, std::vector<uint32_t>& out, size_t limit = 32);

        Subnet subnet(uint32_t ip, int prefix);
        int prefix_length(const Subnet& net);

        bool is_loopback(uint32_t ip);    // 127/8
        bool is_private_lan(uint32_t ip); // 10/8, 172.16/12, 192.168/16, 169.254/16
        // An address a datagram may go to: not 0/8, multicast (224/4) or reserved (240/4, which holds
        // the broadcast address), and a port that is not 0.
        bool is_unicast(const Endpoint& e);
        bool in_any(const std::vector<Subnet>& nets, uint32_t ip);
    } // namespace ipv4
} // namespace sbcoop
