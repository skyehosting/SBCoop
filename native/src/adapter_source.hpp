// This PC's IPv4 networks (spec sections 2 and 4): every address of an adapter that is up, read with
// GetAdaptersAddresses (iphlpapi), and the LAN address invites and replies name. RelayHost, NetClient and
// the network check read it through AdapterSource, which tests can fix to a given answer
// (sbcoop_c_set_adapters), so a loopback test decides what counts as this PC's LAN.
#pragma once

#include "endpoint.hpp"

#include <cstdint>
#include <functional>
#include <mutex>
#include <vector>

namespace sbcoop
{
    struct Adapters
    {
        std::vector<Subnet> subnets; // each up adapter's on-link prefix (loopback left out)
        std::vector<uint32_t> ips;   // each up adapter's address (loopback left out)
        uint32_t lan_ip = 0;         // the private address invites and replies name; 0 = none
    };

    class AdapterSource
    {
      public:
        using Scan = std::function<Adapters()>;
        static constexpr size_t kMaxAddresses = 32;

        explicit AdapterSource(Scan scan);

        // The fixed answer when one is set, else a fresh scan (call it off the game thread: a scan can
        // take a few milliseconds on a PC with many virtual adapters).
        Adapters current() const;
        void fix(const Adapters& adapters);
        void unfix();

        // GetAdaptersAddresses: up adapters only; lan_ip prefers a private address on an adapter with a
        // default gateway, and is never a link-local (169.254/16) one.
        static Adapters scan_system();

      private:
        Scan m_scan;
        mutable std::mutex m_mutex;
        bool m_fixed = false;
        Adapters m_value;
    };
} // namespace sbcoop
