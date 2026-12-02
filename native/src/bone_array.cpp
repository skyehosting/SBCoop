#include "bone_array.hpp"

#define WIN32_LEAN_AND_MEAN
#define NOMINMAX
#include <windows.h>

#include <atomic>
#include <cmath>
#include <cstring>

namespace sbcoop
{
    namespace
    {
        constexpr int kScanStart = 0x30;
        constexpr int kScanEnd = 0x2000; // UPoseableMeshComponent is well under this in UE 4.26
        constexpr int kMaxBones = 4096;

        struct ArrayHeader
        {
            void* data;
            int32_t num;
            int32_t max;
        };

        // Plain function so __try can be used (no C++ objects with destructors in scope).
        bool guarded_copy(void* destination, const void* source, size_t size)
        {
            __try
            {
                std::memcpy(destination, source, size);
                return true;
            }
            __except (EXCEPTION_EXECUTE_HANDLER)
            {
                return false;
            }
        }

        bool readable_writable(const void* address, size_t size)
        {
            MEMORY_BASIC_INFORMATION info{};
            auto p = reinterpret_cast<uintptr_t>(address);
            const uintptr_t end = p + size;
            while (p < end)
            {
                if (::VirtualQuery(reinterpret_cast<const void*>(p), &info, sizeof(info)) == 0) return false;
                if (info.State != MEM_COMMIT) return false;
                const DWORD prot = info.Protect & 0xFF;
                if (!(prot == PAGE_READWRITE || prot == PAGE_EXECUTE_READWRITE)) return false;
                if (info.Protect & PAGE_GUARD) return false;
                p = reinterpret_cast<uintptr_t>(info.BaseAddress) + info.RegionSize;
            }
            return true;
        }

        bool sane(const Xform& x)
        {
            const float len = x.q[0] * x.q[0] + x.q[1] * x.q[1] + x.q[2] * x.q[2] + x.q[3] * x.q[3];
            if (!(len > 0.98f && len < 1.02f)) return false;
            for (float v : x.t)
                if (!std::isfinite(v) || std::fabs(v) > 1.0e6f) return false;
            for (float v : x.s)
                if (!std::isfinite(v) || std::fabs(v) > 1.0e3f) return false;
            return true;
        }

        bool header_at(uintptr_t object, int offset, ArrayHeader& header)
        {
            return guarded_copy(&header, reinterpret_cast<const void*>(object + offset), sizeof(header));
        }

        bool unpack(const unsigned char* raw, Xform& x)
        {
            std::memcpy(x.q, raw, 16);
            std::memcpy(x.t, raw + 16, 12);
            std::memcpy(x.s, raw + 32, 12);
            return true;
        }

        void pack(const Xform& x, unsigned char* raw)
        {
            std::memcpy(raw, x.q, 16);
            std::memcpy(raw + 16, x.t, 12);
            std::memset(raw + 28, 0, 4);
            std::memcpy(raw + 32, x.s, 12);
            std::memset(raw + 44, 0, 4);
        }

        bool valid_header(const ArrayHeader& h, int num_bones)
        {
            if (h.num != num_bones || h.max < h.num || h.max > h.num + 4096) return false;
            const auto data = reinterpret_cast<uintptr_t>(h.data);
            return data != 0 && (data & 0xF) == 0 && data > 0x10000;
        }

        std::atomic<uint64_t> g_growths{0};

        // (1.2.28) Makes `raw` hold at least `size` bytes; only a growth past its capacity allocates (counted). Called
        // once the bone count is checked (at most kMaxBones), where the per-call buffer it replaces was allocated.
        unsigned char* fit(std::vector<unsigned char>& raw, size_t size)
        {
            if (raw.capacity() < size) g_growths.fetch_add(1, std::memory_order_relaxed);
            if (raw.size() < size) raw.resize(size);
            return raw.data();
        }
    } // namespace

    std::vector<int> BoneArray::find_candidates(uintptr_t object, int num_bones)
    {
        std::vector<int> found;
        if (object == 0 || num_bones <= 0 || num_bones > kMaxBones) return found;
        std::vector<unsigned char> raw(kStride * 4);
        for (int offset = kScanStart; offset + 16 <= kScanEnd; offset += 8)
        {
            ArrayHeader h{};
            if (!header_at(object, offset, h) || !valid_header(h, num_bones)) continue;
            if (!readable_writable(h.data, kStride * size_t(num_bones))) continue;
            // check the first few and the last element
            const int probe[4] = {0, num_bones > 1 ? 1 : 0, num_bones / 2, num_bones - 1};
            bool ok = true;
            for (int i = 0; i < 4 && ok; ++i)
            {
                const auto* src = static_cast<const unsigned char*>(h.data) + kStride * size_t(probe[i]);
                Xform x{};
                ok = guarded_copy(raw.data(), src, kStride) && unpack(raw.data(), x) && sane(x);
            }
            if (ok) found.push_back(offset);
        }
        // highest offset first
        std::vector<int> ordered(found.rbegin(), found.rend());
        return ordered;
    }

    bool BoneArray::read_raw(uintptr_t object, int offset, int num_bones, std::vector<unsigned char>& raw)
    {
        if (object == 0 || offset < 0 || offset > kScanEnd || num_bones <= 0 || num_bones > kMaxBones) return false;
        ArrayHeader h{};
        if (!header_at(object, offset, h) || !valid_header(h, num_bones)) return false;
        const size_t size = kStride * size_t(num_bones);
        return guarded_copy(fit(raw, size), h.data, size);
    }

    bool BoneArray::read(uintptr_t object, int offset, int num_bones, std::vector<Xform>& out,
                         std::vector<unsigned char>& raw)
    {
        if (!read_raw(object, offset, num_bones, raw)) return false;
        out.resize(size_t(num_bones));
        for (int i = 0; i < num_bones; ++i) unpack(raw.data() + kStride * size_t(i), out[size_t(i)]);
        return true;
    }

    Xform BoneArray::unpack_bone(const std::vector<unsigned char>& raw, int index)
    {
        Xform x{};
        unpack(raw.data() + kStride * size_t(index), x);
        return x;
    }

    bool BoneArray::holds(const std::vector<unsigned char>& raw, const std::vector<Xform>& pose)
    {
        if (raw.size() < kStride * pose.size()) return false;
        for (size_t i = 0; i < pose.size(); ++i)
        {
            const unsigned char* at = raw.data() + kStride * i;
            const Xform& x = pose[i];
            if (std::memcmp(at, x.q, 16) != 0 || std::memcmp(at + 16, x.t, 12) != 0 || std::memcmp(at + 32, x.s, 12) != 0)
                return false;
        }
        return true;
    }

    uint64_t BoneArray::growths() { return g_growths.load(std::memory_order_relaxed); }

    bool BoneArray::read_int32(uintptr_t object, int offset, int32_t& out)
    {
        if (object == 0 || offset < 0 || offset > kScanEnd - 4) return false; // no addition that can overflow
        return guarded_copy(&out, reinterpret_cast<const void*>(object + offset), sizeof(out));
    }

    bool BoneArray::read_finished(uintptr_t object, int cs_offset, int index_offset, int num_bones,
                                  std::vector<Xform>& out, std::vector<unsigned char>& raw)
    {
        if (!read_finished_raw(object, cs_offset, index_offset, num_bones, raw)) return false;
        out.resize(size_t(num_bones));
        for (int i = 0; i < num_bones; ++i) unpack(raw.data() + kStride * size_t(i), out[size_t(i)]);
        return true;
    }

    bool BoneArray::read_finished_raw(uintptr_t object, int cs_offset, int index_offset, int num_bones,
                                      std::vector<unsigned char>& raw)
    {
        // the read index, and the editable one just before it: double buffered, they are 0 and 1 in some order; a
        // part with one buffer (both 0) evaluates into the very array it reads, so it has no finished pose to send
        if (cs_offset < kScanStart || cs_offset > kScanEnd - 32) return false; // both buffers inside the scanned range
        if (index_offset < 4 || index_offset > kScanEnd - 4) return false;
        int32_t index = -1;
        int32_t editable = -1;
        if (!read_int32(object, index_offset, index) || (index != 0 && index != 1)) return false;
        if (!read_int32(object, index_offset - 4, editable) || editable != 1 - index) return false;
        return read_raw(object, cs_offset + 16 * index, num_bones, raw); // ComponentSpaceTransformsArray[index]
    }

    bool BoneArray::write(uintptr_t object, int offset, int num_bones, const std::vector<Xform>& pose,
                          std::vector<unsigned char>& raw)
    {
        if (object == 0 || offset < 0 || offset > kScanEnd || num_bones <= 0 || num_bones > kMaxBones) return false;
        if (pose.size() != size_t(num_bones)) return false;
        ArrayHeader h{};
        if (!header_at(object, offset, h) || !valid_header(h, num_bones)) return false;
        if (!readable_writable(h.data, kStride * size_t(num_bones))) return false;
        const size_t size = kStride * size_t(num_bones);
        unsigned char* packed = fit(raw, size);
        for (int i = 0; i < num_bones; ++i) pack(pose[size_t(i)], packed + kStride * size_t(i));
        return guarded_copy(h.data, packed, size);
    }
} // namespace sbcoop
