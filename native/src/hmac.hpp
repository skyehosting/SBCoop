// HMAC-SHA256 (RFC 2104 over SHA-256) through Windows CNG (bcrypt.lib): the CONNECT tag (keyed by the
// invite token or the host's local key) and the reply-code tag. Plus a comparison whose time does
// not depend on where two byte strings differ, for checking tags.
#pragma once

#include <array>
#include <cstddef>

namespace sbcoop
{
    using Sha256Digest = std::array<unsigned char, 32>;

    // False only when CNG fails (out is then zero). An empty key is the all-zero block, as RFC 2104 pads.
    bool hmac_sha256(const unsigned char* key, size_t key_size, const unsigned char* data, size_t size, Sha256Digest& out);

    bool constant_time_equal(const unsigned char* a, const unsigned char* b, size_t size);
} // namespace sbcoop
