#include "net_config.hpp"

#include "hex_text.hpp"

#include <algorithm>

namespace sbcoop
{
    namespace
    {
        bool host_char(char c)
        {
            return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '.' || c == '-';
        }

        bool lower_equals(std::string_view text, std::string_view word)
        {
            if (text.size() != word.size()) return false;
            for (size_t i = 0; i < text.size(); ++i)
                if ((text[i] | 0x20) != word[i]) return false;
            return true;
        }

        template <size_t N>
        bool nonzero_hex(std::string_view text, std::array<unsigned char, N>& out)
        {
            std::array<unsigned char, N> value{};
            if (!hex::decode(text, value.data(), N)) return false;
            if (std::all_of(value.begin(), value.end(), [](unsigned char b) { return b == 0; })) return false;
            out = value;
            return true;
        }
    } // namespace

    NetConfig::NetConfig()
    {
        parse_servers(kDefaultStun, m_values.stun);
        parse_servers(kDefaultStunChange, m_values.stun_change);
    }

    bool NetConfig::split_server(std::string_view name, std::string& host, uint16_t& port)
    {
        const size_t colon = name.rfind(':');
        if (colon == std::string_view::npos || colon == 0 || colon > 253 || name.size() - colon - 1 > 5) return false;
        const std::string_view h = name.substr(0, colon), p = name.substr(colon + 1);
        if (p.empty() || !std::all_of(h.begin(), h.end(), host_char) || h.front() == '-' || h.front() == '.') return false;
        uint32_t value = 0;
        for (const char c : p)
        {
            if (c < '0' || c > '9') return false;
            value = value * 10 + uint32_t(c - '0');
        }
        if (value < 1 || value > 65535) return false;
        host.assign(h);
        port = static_cast<uint16_t>(value);
        return true;
    }

    bool NetConfig::parse_servers(std::string_view text, std::vector<std::string>& out)
    {
        if (text.size() > kMaxValue) return false;
        std::vector<std::string> list;
        while (!text.empty())
        {
            const size_t comma = text.find(',');
            std::string_view item = text.substr(0, comma);
            text = comma == std::string_view::npos ? std::string_view() : text.substr(comma + 1);
            while (!item.empty() && item.front() == ' ') item.remove_prefix(1);
            while (!item.empty() && item.back() == ' ') item.remove_suffix(1);
            std::string host;
            uint16_t port = 0;
            if (!split_server(item, host, port) || list.size() >= kMaxServers) return false;
            if (std::find(list.begin(), list.end(), std::string(item)) == list.end()) list.emplace_back(item);
        }
        out = std::move(list);
        return true;
    }

    bool NetConfig::set(std::string_view key, std::string_view value, std::string& error)
    {
        error.clear();
        if (key.size() > 32 || value.size() > kMaxValue)
        {
            error = "setting too long";
            return false;
        }
        std::lock_guard lock(m_mutex);
        Values& v = m_values;
        bool ok = false;
        if (key == "stun" || key == "stun_change")
        {
            auto& list = key == "stun" ? v.stun : v.stun_change;
            ok = parse_servers(value.empty() ? (key == "stun" ? kDefaultStun : kDefaultStunChange) : value, list);
        }
        else if (key == "admission")
        {
            ok = lower_equals(value, "invite") || lower_equals(value, "open");
            if (ok) v.mode = lower_equals(value, "open") ? Admission::Mode::Open : Admission::Mode::Invite;
        }
        else if (key == "trusted")
            ok = ipv4::parse_subnets(value, v.trusted);
        else if (key == "client_port")
        {
            uint32_t port = 0;
            ok = !value.empty() && value.size() <= 5 && std::all_of(value.begin(), value.end(), [](char c) { return c >= '0' && c <= '9'; });
            for (const char c : ok ? value : std::string_view()) port = port * 10 + uint32_t(c - '0');
            ok = ok && port >= 1024 && port <= 65535;
            if (ok) v.client_port = static_cast<uint16_t>(port);
        }
        else if (key == "player_id")
            ok = nonzero_hex(value, v.player);
        else if (key == "invite_token")
            ok = nonzero_hex(value, v.token);
        else
        {
            error = "unknown setting";
            return false;
        }
        if (!ok) error = "bad value for " + std::string(key);
        return ok;
    }

    NetConfig::Values NetConfig::snapshot() const
    {
        std::lock_guard lock(m_mutex);
        return m_values;
    }
} // namespace sbcoop
