// What a router does to this PC's UDP traffic, as the flags byte of the invite and reply codes
// (spec section 1): bits 0-1 mapping, bit 2 port kept, bit 3 LAN only (no STUN answer), bits 4-5
// filtering, bits 6-7 zero. Plus the verdicts printed once both sides are known (spec section 5).
#pragma once

#include <cstdint>
#include <string>

namespace sbcoop
{
    enum class NatMapping : uint8_t { Unknown = 0, Independent = 1, Dependent = 2, NoNat = 3 };
    enum class NatFiltering : uint8_t { Unknown = 0, Independent = 1, Address = 2, AddressAndPort = 3 };

    struct NatFlags
    {
        NatMapping mapping = NatMapping::Unknown;
        bool port_kept = false;
        bool lan_only = false;
        NatFiltering filtering = NatFiltering::Unknown;

        uint8_t byte() const;
        // False when bits 6-7 are set (a newer layout).
        static bool from_byte(uint8_t value, NatFlags& out);
        // "mapping endpoint-independent, port kept, filtering address and port" (or "LAN only, ...").
        std::string describe() const;
        friend bool operator==(const NatFlags&, const NatFlags&) = default;
    };

    const char* mapping_name(NatMapping mapping);
    const char* filtering_name(NatFiltering filtering);

    // Given once both are known: the host filters by address and port and the joiner's mapping depends
    // on the destination, so no packet of the joiner can match what the host opened.
    constexpr const char* kPairWillFail =
        "a direct link will not work for this pair: try another network, let the other one host, or use a VPN";
    constexpr const char* kReconnectWorks = "auto-reconnect should work next session";
    constexpr const char* kReconnectNeedsCode = "each session needs a reply code";

    // kPairWillFail, or "" (fine, or not known yet).
    std::string pair_verdict(const NatFlags& host, const NatFlags& joiner);
    // kReconnectWorks when both sides keep ports or the host filters by address or less,
    // kReconnectNeedsCode otherwise, "" while a side's mapping is not measured (the mod's
    // NatVerdict.reconnect reads the flags the same way).
    std::string reconnect_verdict(const NatFlags& host, const NatFlags& joiner);
} // namespace sbcoop
