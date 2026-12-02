// The invite ("SBJ1-") and reply ("SBA1-") codes players pass each other (spec section 1, "Codes"):
// a fixed payload in Crockford Base32, groups of 6 joined by "-", guarded by CRC-16/CCITT-FALSE;
// the reply also carries a tag keyed by the invite's token, so a host knows the reply answers its
// own invite. Decoding is bounded and returns a typed error. Pure functions: no state.
#pragma once

#include "endpoint.hpp"

#include <array>
#include <cstddef>
#include <cstdint>
#include <string>
#include <string_view>

namespace sbcoop
{
    namespace codes
    {
        using Token = std::array<unsigned char, 8>;

        enum class Error { None, Mistyped, NewerVersion, WrongKind, TagMismatch, BadAddress };
        // "mistyped", "newer_version", "wrong_kind", "tag_mismatch", "bad_address" ("" for None).
        const char* error_name(Error error);

        constexpr size_t kInviteBytes = 24, kReplyBytes = 20;
        constexpr unsigned char kInviteKind = 0x11, kReplyKind = 0x12;

        struct Invite
        {
            Endpoint public_endpoint; // none: LAN only
            Endpoint lan;
            uint8_t flags = 0; // NatFlags::byte() of the host
            Token token{};
        };

        struct Reply
        {
            Endpoint public_endpoint; // none: the joiner's STUN found nothing
            Endpoint lan;
            uint8_t flags = 0; // NatFlags::byte() of the joiner
        };

        std::string encode_invite(const Invite& invite);
        Error decode_invite(std::string_view text, Invite& out);

        std::string encode_reply(const Reply& reply, const Token& token);
        // CRC, kind, version, then the tag against `token`, then the addresses.
        Error decode_reply(std::string_view text, const Token& token, Reply& out);
        // The same without the tag check (SBNet_ReadCode does not know which invite a reply answers).
        Error decode_reply_unverified(std::string_view text, Reply& out);

        // SBNet_ReadCode: kind "invite" or "reply" ("" when not even that is readable), a one-line
        // summary with masked addresses, and the typed error.
        struct Reading
        {
            std::string kind;
            std::string summary;
            Error error = Error::None;
        };
        Reading read(std::string_view text);

        // What a log line may show of a code: "SBJ1-…-XXXX" (its last 4 characters).
        std::string log_form(std::string_view text);

        // A code spelled as encode_* prints it (upper case, O/I/L as 0/1, groups of 6 after the prefix),
        // from any spelling the decoders accept. Only the spelling changes: nothing is checked.
        std::string printed(std::string_view text);

        uint16_t crc16(const unsigned char* data, size_t size); // CRC-16/CCITT-FALSE
        std::string base32(const unsigned char* data, size_t size); // Crockford, ungrouped
    } // namespace codes
} // namespace sbcoop
