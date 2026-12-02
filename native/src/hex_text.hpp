// Lowercase hex for player ids, invite tokens and keys (settings and the Lua contract carry them as text).
#pragma once

#include <cstddef>
#include <string>
#include <string_view>

namespace sbcoop
{
    namespace hex
    {
        inline std::string encode(const unsigned char* data, size_t size)
        {
            static constexpr char kDigits[] = "0123456789abcdef";
            std::string out;
            out.reserve(size * 2);
            for (size_t i = 0; i < size; ++i)
            {
                out.push_back(kDigits[data[i] >> 4]);
                out.push_back(kDigits[data[i] & 0x0F]);
            }
            return out;
        }

        inline int digit(char c)
        {
            if (c >= '0' && c <= '9') return c - '0';
            if (c >= 'a' && c <= 'f') return c - 'a' + 10;
            if (c >= 'A' && c <= 'F') return c - 'A' + 10;
            return -1;
        }

        // Exactly 2 * size hex digits (either case). False leaves `out` unchanged.
        inline bool decode(std::string_view text, unsigned char* out, size_t size)
        {
            if (text.size() != size * 2) return false;
            for (const char c : text)
                if (digit(c) < 0) return false;
            for (size_t i = 0; i < size; ++i)
                out[i] = static_cast<unsigned char>((digit(text[2 * i]) << 4) | digit(text[2 * i + 1]));
            return true;
        }
    } // namespace hex
} // namespace sbcoop
