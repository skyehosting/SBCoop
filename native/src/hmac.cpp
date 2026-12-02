#include "hmac.hpp"

#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>

#include <bcrypt.h>

#include <climits>

namespace sbcoop
{
    namespace
    {
        // Opened once and never closed, like the module's other process-lifetime objects (nothing runs
        // under the loader lock at unload). A CNG algorithm handle may be used by several threads at once.
        BCRYPT_ALG_HANDLE hmac_provider()
        {
            static const BCRYPT_ALG_HANDLE handle = [] {
                BCRYPT_ALG_HANDLE opened = nullptr;
                if (!BCRYPT_SUCCESS(::BCryptOpenAlgorithmProvider(&opened, BCRYPT_SHA256_ALGORITHM, nullptr,
                                                                  BCRYPT_ALG_HANDLE_HMAC_FLAG)))
                    opened = nullptr;
                return opened;
            }();
            return handle;
        }
    } // namespace

    bool hmac_sha256(const unsigned char* key, size_t key_size, const unsigned char* data, size_t size, Sha256Digest& out)
    {
        out.fill(0);
        const BCRYPT_ALG_HANDLE provider = hmac_provider();
        if (!provider || key_size > ULONG_MAX || size > ULONG_MAX || (size > 0 && !data)) return false;
        static const unsigned char kZeroBlock[64] = {};
        if (key_size == 0 || !key)
        {
            key = kZeroBlock; // HMAC pads the key with zeros to the block size: the same digest
            key_size = sizeof(kZeroBlock);
        }
        BCRYPT_HASH_HANDLE hash = nullptr;
        if (!BCRYPT_SUCCESS(::BCryptCreateHash(provider, &hash, nullptr, 0, const_cast<PUCHAR>(key),
                                               static_cast<ULONG>(key_size), 0)))
            return false;
        bool ok = size == 0 || BCRYPT_SUCCESS(::BCryptHashData(hash, const_cast<PUCHAR>(data), static_cast<ULONG>(size), 0));
        ok = ok && BCRYPT_SUCCESS(::BCryptFinishHash(hash, out.data(), static_cast<ULONG>(out.size()), 0));
        ::BCryptDestroyHash(hash);
        if (!ok) out.fill(0);
        return ok;
    }

    bool constant_time_equal(const unsigned char* a, const unsigned char* b, size_t size)
    {
        volatile unsigned char difference = 0;
        for (size_t i = 0; i < size; ++i) difference = static_cast<unsigned char>(difference | (a[i] ^ b[i]));
        return difference == 0;
    }
} // namespace sbcoop
