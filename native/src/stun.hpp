// STUN (RFC 5389 messages, RFC 5780 attributes): the Binding request the probe sends and a bounded
// parser for the answers. IPv4 only in 1.2.0. A STUN Binding success starts with 0x01, like a DATA
// packet, so the probe decides what is STUN (stun_probe.hpp) before anything reaches UdpLink.
#pragma once

#include "endpoint.hpp"

#include <array>
#include <cstddef>
#include <cstdint>
#include <string>

namespace sbcoop
{
    namespace stun
    {
        constexpr uint32_t kMagicCookie = 0x2112A442;
        constexpr uint16_t kBindingRequest = 0x0001, kBindingSuccess = 0x0101, kBindingError = 0x0111;
        constexpr uint16_t kMappedAddress = 0x0001, kChangeRequest = 0x0003, kChangedAddress = 0x0005,
                           kErrorCode = 0x0009, kXorMappedAddress = 0x0020, kResponseOrigin = 0x802B,
                           kOtherAddress = 0x802C;
        constexpr uint8_t kChangeIp = 0x04, kChangePort = 0x02; // CHANGE-REQUEST flags
        constexpr size_t kHeaderSize = 20;
        constexpr size_t kMaxMessage = 548; // longer datagrams are never STUN for us

        using TransactionId = std::array<unsigned char, 12>;

        // 20 bytes, or 28 with a CHANGE-REQUEST attribute when `change` is not 0.
        std::string binding_request(const TransactionId& id, uint8_t change = 0);

        // The fixed header of a STUN message: at most kMaxMessage bytes, the top two bits zero, the magic
        // cookie at offset 4, and a length field that matches the datagram (a multiple of 4).
        bool has_header(const unsigned char* data, size_t size);

        enum class Parse { Ok, NotStun, Malformed, NotBindingResponse, NoAddress, BadAddress };
        const char* parse_name(Parse result);

        struct Response
        {
            bool success = false; // a Binding success; otherwise a Binding error
            TransactionId id{};
            Endpoint mapped; // success: XOR-MAPPED-ADDRESS, else MAPPED-ADDRESS (always unicast)
            Endpoint other;  // OTHER-ADDRESS (or RFC 3489 CHANGED-ADDRESS); none if absent or not unicast
            Endpoint origin; // RESPONSE-ORIGIN; none if absent or not unicast
            int error_code = 0; // Binding error: ERROR-CODE as class * 100 + number, 0 if absent
        };

        // A Binding success or error. Unknown and IPv6 attributes are skipped; an attribute running past
        // the message is Malformed; a success without a usable mapped address is NoAddress or BadAddress
        // (0.0.0.0/8, multicast, broadcast and port 0 are rejected).
        Parse parse_response(const unsigned char* data, size_t size, Response& out);
    } // namespace stun
} // namespace sbcoop
