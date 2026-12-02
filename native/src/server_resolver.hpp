// STUN server names ("stun.example.org:3478") to IPv4 endpoints, without holding anyone up: getaddrinfo
// can take seconds and cannot be interrupted, so each name is looked up on a thread of its own, answers
// are kept for 10 minutes, and a caller (the host thread, a dial thread, a network check) waits at most
// until its own deadline, then goes on with the names that resolved. Nothing here runs on the game
// thread except prefetch(), which only starts lookups.
#pragma once

#include "endpoint.hpp"
#include "network_check.hpp"

#include <atomic>
#include <chrono>
#include <functional>
#include <memory>
#include <string>
#include <vector>

namespace sbcoop
{
    class ServerResolver
    {
      public:
        using Clock = std::chrono::steady_clock;
        // Blocking: host name (or IPv4 text) and port to an IPv4 endpoint; false when it does not resolve.
        using Lookup = std::function<bool(const std::string& host, uint16_t port, Endpoint& out)>;

        static constexpr auto kKeepFor = std::chrono::minutes(10);
        static constexpr auto kRetryAfter = std::chrono::seconds(30); // a name that did not resolve

        static constexpr size_t kMaxNames = 32;

        explicit ServerResolver(Lookup lookup);

        // Starts the lookups of names that are not known or are stale; never waits.
        void prefetch(const std::vector<std::string>& names);
        // The servers among `names` that resolve, in order, each named as configured. Waits for pending
        // lookups until `deadline`, or until `cancelled` (when given) says so.
        std::vector<NetworkCheck::Server> resolve(const std::vector<std::string>& names, Clock::time_point deadline,
                                                  const std::function<bool()>& cancelled);

        // getaddrinfo, IPv4 only.
        static bool system_lookup(const std::string& host, uint16_t port, Endpoint& out);

      private:
        struct Shared;
        std::shared_ptr<Shared> m_shared; // the lookup threads hold it too: they may outlive a caller
    };
} // namespace sbcoop
