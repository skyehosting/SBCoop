#include "secure_random.hpp"

#include "hex_text.hpp"

#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>

#include <bcrypt.h>

#include <climits>
#include <memory>
#include <random>

namespace sbcoop
{
    SecureRandom::SecureRandom() : m_fill(&SecureRandom::system_fill) {}

    SecureRandom::SecureRandom(Fill fill) : m_fill(std::move(fill)) {}

    SecureRandom SecureRandom::seeded(uint64_t seed)
    {
        auto state = std::make_shared<uint64_t>(seed);
        return SecureRandom([state](unsigned char* out, size_t size) {
            for (size_t i = 0; i < size; i += 8)
            {
                uint64_t z = (*state += 0x9E3779B97F4A7C15ull);
                z = (z ^ (z >> 30)) * 0xBF58476D1CE4E5B9ull;
                z = (z ^ (z >> 27)) * 0x94D049BB133111EBull;
                z ^= z >> 31;
                for (size_t k = 0; k < 8 && i + k < size; ++k) out[i + k] = static_cast<unsigned char>(z >> (8 * k));
            }
            return true;
        });
    }

    bool SecureRandom::system_fill(unsigned char* out, size_t size)
    {
        if (size == 0) return true;
        if (!out || size > ULONG_MAX) return false;
        return BCRYPT_SUCCESS(::BCryptGenRandom(nullptr, out, static_cast<ULONG>(size), BCRYPT_USE_SYSTEM_PREFERRED_RNG));
    }

    bool SecureRandom::fill(unsigned char* out, size_t size) const { return m_fill && m_fill(out, size); }

    uint32_t SecureRandom::nonzero_u32() const
    {
        for (int attempt = 0; attempt < 8; ++attempt)
        {
            unsigned char b[4] = {};
            uint32_t v = 0;
            if (fill(b, sizeof(b)))
                v = (uint32_t(b[0]) << 24) | (uint32_t(b[1]) << 16) | (uint32_t(b[2]) << 8) | uint32_t(b[3]);
            else
                v = static_cast<uint32_t>(std::random_device{}());
            if (v != 0) return v;
        }
        return 1;
    }

    std::string SecureRandom::hex(int bytes)
    {
        if (bytes < 1 || bytes > 32) return {};
        unsigned char buffer[32] = {};
        if (!system_fill(buffer, static_cast<size_t>(bytes))) return {};
        return hex::encode(buffer, static_cast<size_t>(bytes));
    }
} // namespace sbcoop
