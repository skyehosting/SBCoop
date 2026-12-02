#include "nat_flags.hpp"

namespace sbcoop
{
    uint8_t NatFlags::byte() const
    {
        return static_cast<uint8_t>(static_cast<uint8_t>(mapping) | (port_kept ? 0x04 : 0) | (lan_only ? 0x08 : 0) |
                                    (static_cast<uint8_t>(filtering) << 4));
    }

    bool NatFlags::from_byte(uint8_t value, NatFlags& out)
    {
        if (value & 0xC0) return false;
        out.mapping = static_cast<NatMapping>(value & 0x03);
        out.port_kept = (value & 0x04) != 0;
        out.lan_only = (value & 0x08) != 0;
        out.filtering = static_cast<NatFiltering>((value >> 4) & 0x03);
        return true;
    }

    const char* mapping_name(NatMapping mapping)
    {
        switch (mapping)
        {
        case NatMapping::Unknown: return "unknown";
        case NatMapping::Independent: return "endpoint-independent";
        case NatMapping::Dependent: return "endpoint-dependent";
        case NatMapping::NoNat: return "no NAT";
        }
        return "unknown";
    }

    const char* filtering_name(NatFiltering filtering)
    {
        switch (filtering)
        {
        case NatFiltering::Unknown: return "unknown";
        case NatFiltering::Independent: return "independent";
        case NatFiltering::Address: return "address";
        case NatFiltering::AddressAndPort: return "address and port";
        }
        return "unknown";
    }

    std::string NatFlags::describe() const
    {
        std::string out = lan_only ? "LAN only (no STUN answer), " : "";
        out += std::string("mapping ") + mapping_name(mapping);
        out += port_kept ? ", port kept" : ", port not kept";
        out += std::string(", filtering ") + filtering_name(filtering);
        return out;
    }

    std::string pair_verdict(const NatFlags& host, const NatFlags& joiner)
    {
        if (host.filtering == NatFiltering::AddressAndPort && joiner.mapping == NatMapping::Dependent) return kPairWillFail;
        return {};
    }

    std::string reconnect_verdict(const NatFlags& host, const NatFlags& joiner)
    {
        // Same reading as the mod's NatVerdict.reconnect: a side without a measured mapping tells nothing.
        if (host.lan_only || joiner.lan_only || host.mapping == NatMapping::Unknown || joiner.mapping == NatMapping::Unknown)
            return {};
        const auto kept = [](const NatFlags& f) { return f.port_kept || f.mapping == NatMapping::NoNat; };
        if (kept(host) && kept(joiner)) return kReconnectWorks;
        if (host.filtering == NatFiltering::Independent || host.filtering == NatFiltering::Address) return kReconnectWorks;
        return kReconnectNeedsCode;
    }
} // namespace sbcoop
