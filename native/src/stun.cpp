#include "stun.hpp"

#include <cstring>

namespace sbcoop
{
    namespace stun
    {
        namespace
        {
            uint16_t get16(const unsigned char* p) { return static_cast<uint16_t>((p[0] << 8) | p[1]); }

            uint32_t get32(const unsigned char* p)
            {
                return (uint32_t(p[0]) << 24) | (uint32_t(p[1]) << 16) | (uint32_t(p[2]) << 8) | uint32_t(p[3]);
            }

            void put16(std::string& out, uint16_t v)
            {
                out.push_back(static_cast<char>((v >> 8) & 0xFF));
                out.push_back(static_cast<char>(v & 0xFF));
            }

            void put32(std::string& out, uint32_t v)
            {
                put16(out, static_cast<uint16_t>(v >> 16));
                put16(out, static_cast<uint16_t>(v & 0xFFFF));
            }

            enum class Address { Ok, Skip, Malformed };

            // MAPPED-ADDRESS layout (and its XOR form): reserved, family, port, address.
            Address read_address(const unsigned char* value, size_t length, bool xored, Endpoint& out)
            {
                if (length < 4) return Address::Malformed;
                const uint8_t family = value[1];
                if (family == 0x02) return length == 20 ? Address::Skip : Address::Malformed; // IPv6: not in 1.2.0
                if (family != 0x01 || length != 8) return Address::Malformed;
                uint16_t port = get16(value + 2);
                uint32_t ip = get32(value + 4);
                if (xored)
                {
                    port = static_cast<uint16_t>(port ^ (kMagicCookie >> 16));
                    ip ^= kMagicCookie;
                }
                out = {ip, port};
                return Address::Ok;
            }

            struct Attributes
            {
                bool has_xor = false, has_mapped = false, has_other = false, has_changed = false, has_origin = false;
                Endpoint xor_mapped, mapped, other, changed, origin;
                int error_code = 0;
            };

            // One address attribute: the first of each kind counts, later copies are ignored.
            bool take_address(const unsigned char* value, size_t length, bool xored, bool& seen, Endpoint& slot)
            {
                Endpoint e;
                const Address r = read_address(value, length, xored, e);
                if (r == Address::Malformed) return false;
                if (r == Address::Ok && !seen)
                {
                    seen = true;
                    slot = e;
                }
                return true;
            }
        } // namespace

        std::string binding_request(const TransactionId& id, uint8_t change)
        {
            std::string out;
            put16(out, kBindingRequest);
            put16(out, static_cast<uint16_t>(change ? 8 : 0));
            put32(out, kMagicCookie);
            out.append(reinterpret_cast<const char*>(id.data()), id.size());
            if (change)
            {
                put16(out, kChangeRequest);
                put16(out, 4);
                put32(out, change & (kChangeIp | kChangePort));
            }
            return out;
        }

        bool has_header(const unsigned char* data, size_t size)
        {
            if (!data || size < kHeaderSize || size > kMaxMessage) return false;
            if ((data[0] & 0xC0) != 0 || get32(data + 4) != kMagicCookie) return false;
            const size_t length = get16(data + 2);
            return length == size - kHeaderSize && length % 4 == 0;
        }

        const char* parse_name(Parse result)
        {
            switch (result)
            {
            case Parse::Ok: return "ok";
            case Parse::NotStun: return "not_stun";
            case Parse::Malformed: return "malformed";
            case Parse::NotBindingResponse: return "not_binding_response";
            case Parse::NoAddress: return "no_address";
            case Parse::BadAddress: return "bad_address";
            }
            return "?";
        }

        Parse parse_response(const unsigned char* data, size_t size, Response& out)
        {
            out = Response{};
            if (!has_header(data, size)) return Parse::NotStun;
            const uint16_t type = get16(data);
            if (type != kBindingSuccess && type != kBindingError) return Parse::NotBindingResponse;
            out.success = type == kBindingSuccess;
            std::memcpy(out.id.data(), data + 8, out.id.size());

            Attributes a;
            size_t offset = kHeaderSize;
            while (offset < size)
            {
                if (size - offset < 4) return Parse::Malformed;
                const uint16_t attribute = get16(data + offset);
                const size_t length = get16(data + offset + 2);
                const size_t padded = (length + 3) & ~size_t(3);
                if (padded > size - offset - 4) return Parse::Malformed;
                const unsigned char* value = data + offset + 4;
                bool ok = true;
                switch (attribute)
                {
                case kXorMappedAddress: ok = take_address(value, length, true, a.has_xor, a.xor_mapped); break;
                case kMappedAddress: ok = take_address(value, length, false, a.has_mapped, a.mapped); break;
                case kOtherAddress: ok = take_address(value, length, false, a.has_other, a.other); break;
                case kChangedAddress: ok = take_address(value, length, false, a.has_changed, a.changed); break;
                case kResponseOrigin: ok = take_address(value, length, false, a.has_origin, a.origin); break;
                case kErrorCode:
                    if (length < 4) return Parse::Malformed;
                    if (a.error_code == 0) a.error_code = (value[2] & 0x07) * 100 + value[3];
                    break;
                default: break; // unknown attributes carry nothing we use
                }
                if (!ok) return Parse::Malformed;
                offset += 4 + padded;
            }

            const Endpoint other = a.has_other ? a.other : (a.has_changed ? a.changed : Endpoint{});
            out.other = ipv4::is_unicast(other) ? other : Endpoint{};
            out.origin = a.has_origin && ipv4::is_unicast(a.origin) ? a.origin : Endpoint{};
            out.error_code = a.error_code;
            if (!out.success) return Parse::Ok;
            if (!a.has_xor && !a.has_mapped) return Parse::NoAddress;
            out.mapped = a.has_xor ? a.xor_mapped : a.mapped;
            if (!ipv4::is_unicast(out.mapped))
            {
                out.mapped = {};
                return Parse::BadAddress;
            }
            return Parse::Ok;
        }
    } // namespace stun
} // namespace sbcoop
