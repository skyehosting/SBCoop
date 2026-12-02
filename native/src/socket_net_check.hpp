// coop_netcheck when this PC neither hosts nor dials by code (spec section 5): a full check (mapping and
// filtering) on a temporary socket of its own (client_port when it is free, else an OS port), on a thread
// that ends with the check. start() returns at once; report() is what SBNet_NetCheckResult reads.
#pragma once

#include "adapter_source.hpp"
#include "mapping_monitor.hpp"
#include "net_config.hpp"
#include "secure_random.hpp"
#include "server_resolver.hpp"

#include <chrono>
#include <cstdint>
#include <memory>
#include <string>

namespace sbcoop
{
    class SocketNetCheck
    {
      public:
        static constexpr auto kResolveWait = std::chrono::seconds(2);
        static constexpr auto kCheckLimit = std::chrono::seconds(15); // a check never runs longer

        SocketNetCheck(NetConfig& config, AdapterSource& adapters, ServerResolver& resolver, SecureRandom random);

        // False with the reason while a check runs, or when no socket can be had. `avoid_port`: a port this
        // process already uses (a code link on client_port): the check takes an OS port then.
        bool start(uint16_t avoid_port, std::string& error);
        MappingMonitor::Report report() const;

        struct Shared; // the check's state, shared with its thread (defined in the .cpp)

      private:
        NetConfig& m_config;
        AdapterSource& m_adapters;
        ServerResolver& m_resolver;
        SecureRandom m_random;
        std::shared_ptr<Shared> m_shared; // the check's thread holds it too
    };
} // namespace sbcoop
