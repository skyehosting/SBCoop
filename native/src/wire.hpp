// Framing and text rules of the SBCoop wire protocol (docs/PROTOCOL.md), shared by the in-game
// relay host and the client connection.
#pragma once

#include <cstddef>
#include <cstdint>
#include <string>
#include <string_view>

namespace sbcoop
{
    constexpr int kProtocolVersion = 2;
    constexpr uint16_t kDefaultPort = 25560;
    constexpr uint32_t kMaxFrame = 256 * 1024;
    constexpr size_t kMaxAppearance = 128 * 1024;
    constexpr size_t kMaxPose = 192 * 1024; // a keyframe of a 4095-bone skeleton fits
    constexpr size_t kMaxSound = 8 * 1024;  // 1.2.24: one frame's sounds (S), a few lines of asset paths
    constexpr size_t kMaxName = 24;
    constexpr size_t kMaxLevel = 128;

    inline void append_frame(std::string& out, std::string_view text)
    {
        const auto n = static_cast<uint32_t>(text.size());
        const char header[4] = {static_cast<char>((n >> 24) & 0xFF), static_cast<char>((n >> 16) & 0xFF),
                                static_cast<char>((n >> 8) & 0xFF), static_cast<char>(n & 0xFF)};
        out.append(header, 4);
        out.append(text.data(), text.size());
    }

    // Printable ASCII without '|' and at most `limit` characters.
    inline bool is_clean_text(std::string_view text, size_t limit)
    {
        if (text.size() > limit) return false;
        for (unsigned char c : text)
        {
            if (c == '|' || c < 32 || c >= 127) return false;
        }
        return true;
    }

    // Well-formed UTF-8 (no overlongs, surrogates or code points past U+10FFFF), like Python's decode.
    inline bool is_utf8(std::string_view text)
    {
        const auto* p = reinterpret_cast<const unsigned char*>(text.data());
        const size_t n = text.size();
        size_t i = 0;
        while (i < n)
        {
            const unsigned char c = p[i];
            if (c < 0x80)
            {
                ++i;
                continue;
            }
            size_t len = 0;
            uint32_t cp = 0;
            if ((c & 0xE0) == 0xC0) { len = 2; cp = c & 0x1F; }
            else if ((c & 0xF0) == 0xE0) { len = 3; cp = c & 0x0F; }
            else if ((c & 0xF8) == 0xF0) { len = 4; cp = c & 0x07; }
            else return false;
            if (i + len > n) return false;
            for (size_t k = 1; k < len; ++k)
            {
                if ((p[i + k] & 0xC0) != 0x80) return false;
                cp = (cp << 6) | (p[i + k] & 0x3F);
            }
            if ((len == 2 && cp < 0x80) || (len == 3 && cp < 0x800) || (len == 4 && cp < 0x10000)) return false;
            if (cp > 0x10FFFF || (cp >= 0xD800 && cp <= 0xDFFF)) return false;
            i += len;
        }
        return true;
    }

    // Trims ASCII whitespace at both ends (Python's str.strip for ASCII text).
    inline std::string trim(std::string_view text)
    {
        auto space = [](char c) { return c == ' ' || c == '\t' || c == '\n' || c == '\r' || c == '\v' || c == '\f'; };
        size_t b = 0, e = text.size();
        while (b < e && space(text[b])) ++b;
        while (e > b && space(text[e - 1])) --e;
        return std::string(text.substr(b, e - b));
    }

    inline bool has_nul(std::string_view text)
    {
        return text.find('\0') != std::string_view::npos;
    }

    // Accumulates stream bytes and yields complete frames.
    class FrameReader
    {
      public:
        enum class Result { Frame, NeedMore, Invalid };

        void feed(const char* data, size_t size) { m_buffer.append(data, size); }
        // Length field of the last frame header looked at (for the "out of range" message).
        uint32_t last_length() const { return m_last_length; }

        Result next(std::string& out)
        {
            if (m_buffer.size() - m_offset < 4) return compact(Result::NeedMore);
            const auto* p = reinterpret_cast<const unsigned char*>(m_buffer.data() + m_offset);
            const uint32_t n = (uint32_t(p[0]) << 24) | (uint32_t(p[1]) << 16) | (uint32_t(p[2]) << 8) | uint32_t(p[3]);
            m_last_length = n;
            if (n == 0 || n > kMaxFrame) return Result::Invalid;
            if (m_buffer.size() - m_offset < 4 + size_t(n)) return compact(Result::NeedMore);
            out.assign(m_buffer.data() + m_offset + 4, n);
            m_offset += 4 + size_t(n);
            return Result::Frame;
        }

      private:
        Result compact(Result r)
        {
            if (m_offset > 0)
            {
                m_buffer.erase(0, m_offset);
                m_offset = 0;
            }
            return r;
        }

        std::string m_buffer;
        size_t m_offset = 0;
        uint32_t m_last_length = 0;
    };
} // namespace sbcoop
