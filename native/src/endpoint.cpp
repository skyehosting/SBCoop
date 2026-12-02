#include "endpoint.hpp"

#include <charconv>

namespace sbcoop
{
    namespace ipv4
    {
        namespace
        {
            // A decimal number of at most `digits` digits, no sign, no leading zero (but "0").
            bool parse_number(std::string_view text, uint32_t max, size_t digits, uint32_t& out)
            {
                if (text.empty() || text.size() > digits) return false;
                if (text.size() > 1 && text[0] == '0') return false;
                for (const char c : text)
                    if (c < '0' || c > '9') return false;
                uint32_t value = 0;
                const auto r = std::from_chars(text.data(), text.data() + text.size(), value);
                if (r.ec != std::errc() || r.ptr != text.data() + text.size() || value > max) return false;
                out = value;
                return true;
            }

            std::string_view strip(std::string_view text)
            {
                while (!text.empty() && text.front() == ' ') text.remove_prefix(1);
                while (!text.empty() && text.back() == ' ') text.remove_suffix(1);
                return text;
            }

            template <typename T, typename Parse>
            bool parse_list(std::string_view text, std::vector<T>& out, size_t limit, Parse parse)
            {
                std::vector<T> items;
                text = strip(text);
                if (text.empty())
                {
                    out.clear();
                    return true;
                }
                if (text.size() > 4096) return false;
                while (true)
                {
                    const size_t comma = text.find(',');
                    const std::string_view item = strip(text.substr(0, comma));
                    T value{};
                    if (items.size() >= limit || !parse(item, value)) return false;
                    items.push_back(value);
                    if (comma == std::string_view::npos) break;
                    text.remove_prefix(comma + 1);
                }
                out = std::move(items);
                return true;
            }
        } // namespace

        std::string text(uint32_t ip)
        {
            return std::to_string((ip >> 24) & 0xFF) + "." + std::to_string((ip >> 16) & 0xFF) + "." +
                   std::to_string((ip >> 8) & 0xFF) + "." + std::to_string(ip & 0xFF);
        }

        std::string text(const Endpoint& e) { return text(e.ip) + ":" + std::to_string(e.port); }

        std::string masked(uint32_t ip)
        {
            return std::to_string((ip >> 24) & 0xFF) + "." + std::to_string((ip >> 16) & 0xFF) + ".x.x";
        }

        bool parse_ip(std::string_view text, uint32_t& ip)
        {
            uint32_t value = 0;
            for (int part = 0; part < 4; ++part)
            {
                const size_t dot = text.find('.');
                const bool last = part == 3;
                if (last != (dot == std::string_view::npos)) return false;
                uint32_t octet = 0;
                if (!parse_number(text.substr(0, dot), 255, 3, octet)) return false;
                value = (value << 8) | octet;
                if (!last) text.remove_prefix(dot + 1);
            }
            ip = value;
            return true;
        }

        bool parse_endpoint(std::string_view text, Endpoint& out)
        {
            const size_t colon = text.rfind(':');
            if (colon == std::string_view::npos) return false;
            uint32_t ip = 0, port = 0;
            if (!parse_ip(text.substr(0, colon), ip) || !parse_number(text.substr(colon + 1), 65535, 5, port)) return false;
            out = {ip, static_cast<uint16_t>(port)};
            return true;
        }

        Subnet subnet(uint32_t ip, int prefix)
        {
            if (prefix < 0) prefix = 0;
            if (prefix > 32) prefix = 32;
            const uint32_t mask = prefix == 0 ? 0u : (0xFFFFFFFFu << (32 - prefix));
            return {ip & mask, mask};
        }

        int prefix_length(const Subnet& net)
        {
            int n = 0;
            for (uint32_t m = net.mask; m & 0x80000000u; m <<= 1) ++n;
            return n;
        }

        bool parse_subnet(std::string_view text, Subnet& out)
        {
            const size_t slash = text.find('/');
            uint32_t ip = 0, prefix = 32;
            if (!parse_ip(text.substr(0, slash), ip)) return false;
            if (slash != std::string_view::npos && !parse_number(text.substr(slash + 1), 32, 2, prefix)) return false;
            out = subnet(ip, static_cast<int>(prefix));
            return true;
        }

        bool parse_subnets(std::string_view text, std::vector<Subnet>& out, size_t limit)
        {
            return parse_list<Subnet>(text, out, limit, [](std::string_view item, Subnet& s) { return parse_subnet(item, s); });
        }

        bool parse_ips(std::string_view text, std::vector<uint32_t>& out, size_t limit)
        {
            return parse_list<uint32_t>(text, out, limit, [](std::string_view item, uint32_t& ip) { return parse_ip(item, ip); });
        }

        bool is_loopback(uint32_t ip) { return (ip >> 24) == 127; }

        bool is_private_lan(uint32_t ip)
        {
            return (ip >> 24) == 10 || (ip >> 20) == ((172u << 4) | 1u) || (ip >> 16) == ((192u << 8) | 168u) ||
                   (ip >> 16) == ((169u << 8) | 254u);
        }

        bool is_unicast(const Endpoint& e)
        {
            const uint32_t first = e.ip >> 24;
            return e.port != 0 && first != 0 && first < 224;
        }

        bool in_any(const std::vector<Subnet>& nets, uint32_t ip)
        {
            for (const auto& net : nets)
                if (net.contains(ip)) return true;
            return false;
        }
    } // namespace ipv4
} // namespace sbcoop
