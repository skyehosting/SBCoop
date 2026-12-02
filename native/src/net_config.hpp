// What the mod hands the DLL through SBNet_Configure(key, value) (spec section 9) before it hosts or
// dials: the STUN server lists, the admission mode, the trusted ranges, the client port, the player id
// and the invite token. Every value is checked here (bounded, strict); a bad one is refused with a
// reason that never echoes it. Thread-safe: the game thread sets, the host and dial threads read a
// snapshot when they start.
#pragma once

#include "admission.hpp"
#include "endpoint.hpp"
#include "udp_link.hpp"

#include <cstdint>
#include <mutex>
#include <string>
#include <string_view>
#include <vector>

namespace sbcoop
{
    class NetConfig
    {
      public:
        struct Values
        {
            Admission::Mode mode = Admission::Mode::Invite;
            std::vector<Subnet> trusted;
            std::vector<std::string> stun;        // "host:port" names, resolved by ServerResolver
            std::vector<std::string> stun_change; // RFC 5780 servers for the filtering test
            uint16_t client_port = 25562;
            udp::PlayerId player{}; // all zero: none
            udp::Token token{};     // all zero: the host makes one
        };

        // Two operators, so two IPs (stun1.l.google.com shares stun.l.google.com's address).
        static constexpr const char* kDefaultStun = "stun.l.google.com:19302,stun.cloudflare.com:3478";
        static constexpr const char* kDefaultStunChange = "stun.sip.us:3478,stun.pure-ip.com:3478,stun.freeswitch.org:3478";
        static constexpr size_t kMaxServers = 8;
        static constexpr size_t kMaxValue = 512;

        NetConfig();

        // SBNet_Configure: keys stun, stun_change, admission, trusted, client_port, player_id, invite_token.
        // "" for stun or stun_change restores the DLL's own list. False with the reason.
        bool set(std::string_view key, std::string_view value, std::string& error);
        Values snapshot() const;

        // "host:port,host:port": host names or IPv4 addresses, ports 1..65535; false when malformed.
        static bool parse_servers(std::string_view text, std::vector<std::string>& out);
        static bool split_server(std::string_view name, std::string& host, uint16_t& port);

      private:
        mutable std::mutex m_mutex;
        Values m_values;
    };
} // namespace sbcoop
