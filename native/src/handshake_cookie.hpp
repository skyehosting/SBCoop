// The stateless cookie of the UDP handshake (docs/PROTOCOL.md, CHALLENGE): a keyed hash of a peer's
// address, its CONNECT nonce and a 10 s time bucket. Only a sender that receives at its address
// learns the cookie, so a spoofed CONNECT gets nothing larger than itself back and makes no state.
// The secret and the bucket come from the caller (RelayHost draws one secret per session and takes
// the bucket from its own clock), so the class reads no clock and draws no randomness of its own.
#pragma once

#include <chrono>
#include <cstdint>

namespace sbcoop
{
    class HandshakeCookie
    {
      public:
        static constexpr int64_t kBucketSeconds = 10;

        explicit HandshakeCookie(uint64_t secret) : m_secret(secret) {}

        // Keyed by a fresh random secret: one per hosted session.
        static HandshakeCookie with_random_secret();
        // The bucket a moment on the steady clock falls in.
        static uint64_t bucket_at(std::chrono::steady_clock::time_point now);

        // The cookie a CHALLENGE carries for (key, nonce) in `bucket`; never 0.
        uint32_t issue(uint64_t key, uint32_t nonce, uint64_t bucket) const;
        // True when `cookie` was issued for (key, nonce) in `bucket` or in the one before, so a cookie
        // issued just before a bucket boundary still works; 0 never does.
        bool accepts(uint32_t cookie, uint64_t key, uint32_t nonce, uint64_t bucket) const;

      private:
        uint64_t m_secret;
    };
} // namespace sbcoop
