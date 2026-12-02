// The in-game host's side of the codes (spec sections 1, 3 and 6): its invite token, the invite code
// for its current mapping (SBNet_HostInvite), accepting a joiner's reply code (SBNet_HostAccept: CRC,
// then the tag, never the host's own endpoint, then an accept burst), and the remembered friends it
// knocks (SBNet_HostAllow / SBNet_HostForget). Part of HostGate; host thread only.
#pragma once

#include "admission.hpp"
#include "invite_code.hpp"
#include "mapping_monitor.hpp"
#include "punch_scheduler.hpp"
#include "secure_random.hpp"

#include <chrono>
#include <deque>
#include <string>
#include <string_view>
#include <utility>

namespace sbcoop
{
    class HostInvites
    {
      public:
        using Clock = std::chrono::steady_clock;
        struct Accepted
        {
            bool ok = false;
            // ok: "letting 203.0.x.x through for 60 s"; else a typed error: mistyped, newer_version,
            // wrong_kind, tag_mismatch, bad_address, own_endpoint, unreachable, busy, closing.
            std::string message;
            std::string verdict; // the pair verdict when it applies (nat_flags.hpp), else ""
        };

        static constexpr size_t kRememberedReplies = 32;

        HostInvites(PunchScheduler& scheduler, Admission& admission, const MappingMonitor& monitor, SecureRandom random,
                    udp::Token token, Endpoint lan);

        // A token when none was configured (all zero); true when one was made.
        bool ensure_token();
        // SBNet_HostInvite: the invite for the current mapping (LAN only until there is one). `rotate` makes
        // a new token first, so every older invite stops working. "" if no token could be made, or when
        // there is neither a public nor a LAN address to put in it.
        std::string invite(bool rotate);
        const udp::Token& token() const { return m_token; }
        Accepted accept(std::string_view code, Clock::time_point now);
        // "<playerIdHex>|<pub ip:port>|<lan ip:port>" (an endpoint may be empty or 0.0.0.0:0).
        bool allow(std::string_view record, Clock::time_point now);
        // "<playerIdHex>" or "all": how many friends were dropped (and their knocks).
        int forget(std::string_view who);
        // The LAN endpoint a joiner named (its reply or its friend record), none if unknown.
        Endpoint lan_of(const Endpoint& observed, const udp::PlayerId& player) const;

      private:
        bool rotate();

        PunchScheduler& m_scheduler;
        Admission& m_admission;
        const MappingMonitor& m_monitor;
        SecureRandom m_random;
        udp::Token m_token;
        Endpoint m_lan;
        std::deque<std::pair<Endpoint, Endpoint>> m_reply_lans; // reply's public (or LAN) endpoint -> its LAN endpoint
    };
} // namespace sbcoop
