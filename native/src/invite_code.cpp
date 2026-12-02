#include "invite_code.hpp"

#include "hmac.hpp"
#include "nat_flags.hpp"

#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h> // SecureZeroMemory

#include <cstring>
#include <vector>

namespace sbcoop
{
    namespace codes
    {
        namespace
        {
            constexpr char kAlphabet[] = "0123456789ABCDEFGHJKMNPQRSTVWXYZ"; // Crockford: no I L O U
            constexpr size_t kMaxText = 256;
            constexpr size_t kGroup = 6;

            int symbol_value(char c)
            {
                for (int i = 0; i < 32; ++i)
                    if (kAlphabet[i] == c) return i;
                return -1;
            }

            size_t chars_for(size_t bytes) { return (bytes * 8 + 4) / 5; }

            // Overwrites (SecureZeroMemory) what a decode made of its text when the decode ends, however it ends:
            // auto-accept's watch hands the decoders clipboard text that may be no code at all (spec section 7),
            // and no copy of that text may be left in freed memory.
            class Wiped
            {
              public:
                Wiped(void* data, size_t size) : m_data(data), m_size(size) {}
                ~Wiped()
                {
                    if (m_size) ::SecureZeroMemory(m_data, m_size);
                }
                Wiped(const Wiped&) = delete;
                Wiped& operator=(const Wiped&) = delete;

              private:
                void* m_data;
                size_t m_size;
            };

            // Case folded, O -> 0, I/L -> 1, '-' and blanks dropped. Empty when too long. Its room is reserved
            // first, so it is written once: growing would leave partial copies of the text in freed memory.
            std::string normalize(std::string_view text)
            {
                std::string out;
                if (text.size() > kMaxText) return out;
                out.reserve(text.size());
                for (char c : text)
                {
                    if (c == '-' || c == ' ' || c == '\t' || c == '\r' || c == '\n') continue;
                    if (c >= 'a' && c <= 'z') c = static_cast<char>(c - 'a' + 'A');
                    if (c == 'O') c = '0';
                    if (c == 'I' || c == 'L') c = '1';
                    out.push_back(c);
                }
                return out;
            }

            bool unbase32(std::string_view text, size_t bytes, unsigned char* out)
            {
                if (text.size() != chars_for(bytes)) return false;
                uint32_t buffer = 0;
                int bits = 0;
                size_t written = 0;
                for (const char c : text)
                {
                    const int v = symbol_value(c);
                    if (v < 0) return false;
                    buffer = (buffer << 5) | uint32_t(v);
                    bits += 5;
                    if (bits >= 8)
                    {
                        bits -= 8;
                        if (written < bytes) out[written++] = static_cast<unsigned char>((buffer >> bits) & 0xFF);
                        buffer &= (1u << bits) - 1;
                    }
                }
                return written == bytes && buffer == 0; // the padding bits must be zero
            }

            std::string grouped(std::string_view prefix, const unsigned char* data, size_t size)
            {
                const std::string body = base32(data, size);
                std::string out(prefix);
                for (size_t i = 0; i < body.size(); i += kGroup) out += "-" + body.substr(i, kGroup);
                return out;
            }

            void put_endpoint(unsigned char* p, const Endpoint& e)
            {
                p[0] = static_cast<unsigned char>(e.ip >> 24);
                p[1] = static_cast<unsigned char>(e.ip >> 16);
                p[2] = static_cast<unsigned char>(e.ip >> 8);
                p[3] = static_cast<unsigned char>(e.ip);
                p[4] = static_cast<unsigned char>(e.port >> 8);
                p[5] = static_cast<unsigned char>(e.port);
            }

            Endpoint get_endpoint(const unsigned char* p)
            {
                return {(uint32_t(p[0]) << 24) | (uint32_t(p[1]) << 16) | (uint32_t(p[2]) << 8) | uint32_t(p[3]),
                        static_cast<uint16_t>((p[4] << 8) | p[5])};
            }

            void put_crc(unsigned char* payload, size_t covered)
            {
                const uint16_t crc = crc16(payload, covered);
                payload[covered] = static_cast<unsigned char>(crc >> 8);
                payload[covered + 1] = static_cast<unsigned char>(crc & 0xFF);
            }

            bool reply_tag(const unsigned char* payload, const Token& token, unsigned char* tag4)
            {
                unsigned char message[4 + 14];
                std::memcpy(message, "SBA1", 4);
                std::memcpy(message + 4, payload, 14);
                Sha256Digest digest{};
                if (!hmac_sha256(token.data(), token.size(), message, sizeof(message), digest)) return false;
                std::memcpy(tag4, digest.data(), 4);
                return true;
            }

            bool valid_or_none(const Endpoint& e) { return e.ip == 0 ? e.port == 0 : ipv4::is_unicast(e); }

            bool addresses_ok(const Endpoint& pub, const Endpoint& lan)
            {
                return valid_or_none(pub) && valid_or_none(lan) && !(pub.none() && lan.none());
            }

            // Prefix, kind, version, payload characters, padding and CRC; the payload's kind byte last.
            Error unpack(std::string_view text, char kind, size_t bytes, unsigned char* payload)
            {
                std::string norm = normalize(text);
                const Wiped wiped(norm.data(), norm.size());
                if (norm.size() < 4 || norm[0] != 'S' || norm[1] != 'B' || (norm[2] != 'J' && norm[2] != 'A') ||
                    norm[3] < '0' || norm[3] > '9')
                    return Error::Mistyped;
                if (norm[2] != kind) return Error::WrongKind;
                if (norm[3] == '0') return Error::Mistyped;
                if (norm[3] != '1') return Error::NewerVersion;
                if (!unbase32(std::string_view(norm).substr(4), bytes, payload)) return Error::Mistyped;
                const size_t covered = bytes - 2;
                if (crc16(payload, covered) != ((uint16_t(payload[covered]) << 8) | payload[covered + 1]))
                    return Error::Mistyped;
                const unsigned char want = kind == 'J' ? kInviteKind : kReplyKind;
                const unsigned char other = kind == 'J' ? kReplyKind : kInviteKind;
                if (payload[0] == other) return Error::WrongKind;
                if (payload[0] != want || (payload[13] & 0xC0)) return Error::NewerVersion;
                return Error::None;
            }

            Error unpack_reply(std::string_view text, const Token* token, Reply& out)
            {
                unsigned char p[kReplyBytes] = {};
                const Wiped wiped(p, sizeof(p));
                const Error e = unpack(text, 'A', kReplyBytes, p);
                if (e != Error::None) return e;
                if (token)
                {
                    unsigned char tag[4] = {};
                    if (!reply_tag(p, *token, tag) || !constant_time_equal(tag, p + 14, 4)) return Error::TagMismatch;
                }
                Reply r;
                r.public_endpoint = get_endpoint(p + 1);
                r.lan = get_endpoint(p + 7);
                r.flags = p[13];
                if (!addresses_ok(r.public_endpoint, r.lan)) return Error::BadAddress;
                out = r;
                return Error::None;
            }

            std::string where(const Endpoint& e) { return ipv4::masked(e.ip) + ":" + std::to_string(e.port); }

            std::string describe(const char* what, const Endpoint& pub, const Endpoint& lan, uint8_t flags)
            {
                NatFlags f;
                NatFlags::from_byte(flags, f);
                std::string out = what;
                out += pub.none() ? std::string(" (LAN only)") : " " + where(pub);
                if (!lan.none()) out += ", LAN " + where(lan);
                return out + "; " + f.describe();
            }
        } // namespace

        const char* error_name(Error error)
        {
            switch (error)
            {
            case Error::None: return "";
            case Error::Mistyped: return "mistyped";
            case Error::NewerVersion: return "newer_version";
            case Error::WrongKind: return "wrong_kind";
            case Error::TagMismatch: return "tag_mismatch";
            case Error::BadAddress: return "bad_address";
            }
            return "mistyped";
        }

        uint16_t crc16(const unsigned char* data, size_t size)
        {
            uint16_t crc = 0xFFFF;
            for (size_t i = 0; i < size; ++i)
            {
                crc = static_cast<uint16_t>(crc ^ (uint16_t(data[i]) << 8));
                for (int bit = 0; bit < 8; ++bit)
                    crc = static_cast<uint16_t>((crc & 0x8000) ? ((crc << 1) ^ 0x1021) : (crc << 1));
            }
            return crc;
        }

        std::string base32(const unsigned char* data, size_t size)
        {
            std::string out;
            out.reserve(chars_for(size));
            uint32_t buffer = 0;
            int bits = 0;
            for (size_t i = 0; i < size; ++i)
            {
                buffer = (buffer << 8) | data[i];
                bits += 8;
                while (bits >= 5)
                {
                    bits -= 5;
                    out.push_back(kAlphabet[(buffer >> bits) & 0x1F]);
                }
                buffer &= (1u << bits) - 1;
            }
            if (bits > 0) out.push_back(kAlphabet[(buffer << (5 - bits)) & 0x1F]);
            return out;
        }

        std::string encode_invite(const Invite& invite)
        {
            unsigned char p[kInviteBytes] = {};
            p[0] = kInviteKind;
            put_endpoint(p + 1, invite.public_endpoint);
            put_endpoint(p + 7, invite.lan);
            p[13] = invite.flags;
            std::memcpy(p + 14, invite.token.data(), invite.token.size());
            put_crc(p, kInviteBytes - 2);
            return grouped("SBJ1", p, sizeof(p));
        }

        Error decode_invite(std::string_view text, Invite& out)
        {
            unsigned char p[kInviteBytes] = {};
            const Wiped wiped(p, sizeof(p));
            const Error e = unpack(text, 'J', kInviteBytes, p);
            if (e != Error::None) return e;
            Invite invite;
            invite.public_endpoint = get_endpoint(p + 1);
            invite.lan = get_endpoint(p + 7);
            invite.flags = p[13];
            std::memcpy(invite.token.data(), p + 14, invite.token.size());
            if (!addresses_ok(invite.public_endpoint, invite.lan)) return Error::BadAddress;
            out = invite;
            return Error::None;
        }

        std::string encode_reply(const Reply& reply, const Token& token)
        {
            unsigned char p[kReplyBytes] = {};
            p[0] = kReplyKind;
            put_endpoint(p + 1, reply.public_endpoint);
            put_endpoint(p + 7, reply.lan);
            p[13] = reply.flags;
            if (!reply_tag(p, token, p + 14)) return {};
            put_crc(p, kReplyBytes - 2);
            return grouped("SBA1", p, sizeof(p));
        }

        Error decode_reply(std::string_view text, const Token& token, Reply& out) { return unpack_reply(text, &token, out); }

        Error decode_reply_unverified(std::string_view text, Reply& out) { return unpack_reply(text, nullptr, out); }

        Reading read(std::string_view text)
        {
            Reading r;
            std::string norm = normalize(text);
            const Wiped wiped(norm.data(), norm.size());
            const char kind = norm.size() >= 3 && norm[0] == 'S' && norm[1] == 'B' ? norm[2] : '\0';
            if (kind == 'J')
            {
                r.kind = "invite";
                Invite invite;
                r.error = decode_invite(text, invite);
                if (r.error == Error::None) r.summary = describe("invite to", invite.public_endpoint, invite.lan, invite.flags);
            }
            else if (kind == 'A')
            {
                r.kind = "reply";
                Reply reply;
                r.error = decode_reply_unverified(text, reply);
                if (r.error == Error::None) r.summary = describe("reply from", reply.public_endpoint, reply.lan, reply.flags);
            }
            else
                r.error = Error::Mistyped;
            return r;
        }

        std::string log_form(std::string_view text)
        {
            const std::string norm = normalize(text);
            if (norm.size() < 8) return "(not a code)";
            return norm.substr(0, 4) + "-\xE2\x80\xA6-" + norm.substr(norm.size() - 4);
        }

        std::string printed(std::string_view text)
        {
            const std::string norm = normalize(text);
            if (norm.size() <= 4) return {};
            std::string out = norm.substr(0, 4);
            for (size_t i = 4; i < norm.size(); i += kGroup) out += "-" + norm.substr(i, kGroup);
            return out;
        }
    } // namespace codes
} // namespace sbcoop
