// Who may start a handshake with the in-game host (spec section 2). Every CONNECT is decided in this
// order, before its version, the close, the cookie or the capacity are looked at:
//   1. a trusted source: the host's own loopback client presenting kind 3 with the local key
//      (127.0.0.1 is not trusted by address), a source inside one of the host's own LAN subnets, or
//      inside an opt-in trusted range from the settings;
//   2. kind 1 with a valid tag for the current invite token;
//   3. kind 0 from an untrusted source: the invite-codes REFUSE (at most one per source endpoint per
//      10 s), and the first try from each IP is reported (event T);
//   4. anything else (a bad tag): silent, counted per source endpoint; 8 in 60 s ignore that endpoint
//      for 60 s, never one the host is punching (a live accept burst or knock).
// Open mode (1.1.0 behaviour) admits everything. The limiters hold at most 512 entries each (LRU).
// An all-zero token or local key (never made) admits nobody. Not thread-safe: HostGate calls it on
// the host thread.
#pragma once

#include "endpoint.hpp"
#include "endpoint_lru.hpp"
#include "udp_link.hpp"

#include <chrono>
#include <vector>

namespace sbcoop
{
    class Admission
    {
      public:
        using Clock = std::chrono::steady_clock;
        enum class Mode { Invite, Open };
        enum class Trust { None, Local, Lan, Range, Invite, Open };
        enum class Verdict { Admit, RefuseInviteOnly, Silent };
        struct Decision
        {
            Verdict verdict = Verdict::Silent;
            Trust trust = Trust::None;
            bool first_try_from_ip = false; // kind 0 from an untrusted IP not seen before: event T
        };
        struct Config
        {
            Mode mode = Mode::Invite;
            udp::Token token{};
            udp::LocalKey local_key{};
            std::vector<Subnet> adapter_subnets; // the host's own; only private LAN ones are trusted
            std::vector<Subnet> trusted_ranges;  // opt-in, from the settings
        };
        struct Counters
        {
            uint64_t admitted = 0, refused = 0, bad_tags = 0, ignored = 0, throttled = 0, quiet_kind0 = 0;
            size_t limited_endpoints = 0;
        };

        static constexpr int kBadTagLimit = 8;
        static constexpr auto kBadTagWindow = std::chrono::seconds(60);
        static constexpr auto kIgnoreFor = std::chrono::seconds(60);
        static constexpr auto kRefuseEvery = std::chrono::seconds(10);
        static constexpr size_t kMaxEntries = 512;
        static constexpr double kRefusalsPerSecond = 20;  // invite-codes REFUSEs, all sources together
        static constexpr double kTagChecksPerSecond = 2000; // HMAC checks for sources the host is not punching

        explicit Admission(Config config);

        Decision decide(const Endpoint& from, const udp::Connect& connect, bool punching_target, Clock::time_point now);
        void set_token(const udp::Token& token) { m_config.token = token; }
        void set_local_key(const udp::LocalKey& key) { m_config.local_key = key; }
        void set_mode(Mode mode) { m_config.mode = mode; }
        Mode mode() const { return m_config.mode; }
        Counters counters() const;

        // The adapter subnets that count as the host's LAN: private ranges (10/8, 172.16/12, 192.168/16,
        // 169.254/16) with a prefix of at least 8; loopback, VPN and public networks are left out.
        static std::vector<Subnet> lan_subnets(const std::vector<Subnet>& adapter_subnets);
        static const char* trust_name(Trust trust);

      private:
        struct BadTags
        {
            int count = 0;
            Clock::time_point window{};
            bool ignored = false;
            Clock::time_point ignored_until{};
        };
        struct Bucket
        {
            double tokens = 0;
            bool started = false;
            Clock::time_point last{};
            bool take(double rate, Clock::time_point now);
        };

        Decision bad_tag(const Endpoint& from, bool punching_target, Clock::time_point now);
        Decision kind_zero(const Endpoint& from, Clock::time_point now);

        Config m_config;
        std::vector<Subnet> m_lan;
        EndpointLru<BadTags> m_bad{kMaxEntries};
        EndpointLru<Clock::time_point> m_refused_at{kMaxEntries};
        EndpointLru<char> m_tried_ips{kMaxEntries};
        Bucket m_refusals;
        Bucket m_tag_checks;
        Counters m_counters;
    };
} // namespace sbcoop
