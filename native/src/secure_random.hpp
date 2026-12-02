// The randomness the invite-joining cores use (tokens, keys, nonces, sessions, STUN transaction ids):
// Windows CNG (BCryptGenRandom, the system-preferred RNG) by default, or an injected source so the
// test drivers replay a run exactly. A small value type: copies share the same source.
#pragma once

#include <cstddef>
#include <cstdint>
#include <functional>
#include <string>

namespace sbcoop
{
    class SecureRandom
    {
      public:
        // Fills `size` bytes; false when the source failed.
        using Fill = std::function<bool(unsigned char* out, size_t size)>;

        SecureRandom();                   // BCryptGenRandom
        explicit SecureRandom(Fill fill); // an injected source

        // A repeatable stream (splitmix64) for the test drivers in c_test_api.cpp only: not secret.
        static SecureRandom seeded(uint64_t seed);

        bool fill(unsigned char* out, size_t size) const;
        // Never 0. If the source fails (never expected) it falls back to std::random_device.
        uint32_t nonzero_u32() const;

        static bool system_fill(unsigned char* out, size_t size);
        // SBNet_RandomHex: `bytes` (1..32) system-random bytes as lowercase hex; "" when out of range or failed.
        static std::string hex(int bytes);

      private:
        Fill m_fill;
    };
} // namespace sbcoop
