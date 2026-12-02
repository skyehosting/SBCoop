#include "handshake_cookie.hpp"

#include <random>

namespace sbcoop
{
    namespace
    {
        // FNV-1a over the eight bytes of `v`, least significant first.
        uint64_t fnv(uint64_t h, uint64_t v)
        {
            for (int i = 0; i < 8; ++i)
            {
                h ^= (v >> (8 * i)) & 0xFF;
                h *= 1099511628211ull;
            }
            return h;
        }
    } // namespace

    HandshakeCookie HandshakeCookie::with_random_secret()
    {
        return HandshakeCookie((uint64_t(std::random_device{}()) << 32) ^ std::random_device{}());
    }

    uint64_t HandshakeCookie::bucket_at(std::chrono::steady_clock::time_point now)
    {
        return uint64_t(std::chrono::duration_cast<std::chrono::seconds>(now.time_since_epoch()).count() / kBucketSeconds);
    }

    uint32_t HandshakeCookie::issue(uint64_t key, uint32_t nonce, uint64_t bucket) const
    {
        uint64_t h = 14695981039346656037ull;
        h = fnv(h, m_secret);
        h = fnv(h, key);
        h = fnv(h, nonce);
        h = fnv(h, bucket);
        const uint32_t c = static_cast<uint32_t>(h ^ (h >> 32));
        return c ? c : 1;
    }

    bool HandshakeCookie::accepts(uint32_t cookie, uint64_t key, uint32_t nonce, uint64_t bucket) const
    {
        return cookie != 0 && (cookie == issue(key, nonce, bucket) || cookie == issue(key, nonce, bucket - 1));
    }
} // namespace sbcoop
