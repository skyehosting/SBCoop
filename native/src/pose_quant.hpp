// The quantised bone representation and the base64url digits shared by the pose encoder
// (pose_codec) and the receiving side (pose_track). Format: docs/BLOBS.md, "Track text".
#pragma once

#include "bone_array.hpp"

#include <cstdint>
#include <string>
#include <string_view>

namespace sbcoop
{
    constexpr int32_t kRotMax = 32767;            // 15-bit smallest-three components
    constexpr int32_t kTransOffset = 1 << 23;     // 24-bit translations, 0.01 cm
    constexpr int32_t kScaleOffset = 1 << 17;     // 18-bit scales, 1/1024
    constexpr int kMaxTrackBones = 4095;

    struct QuantizedBone
    {
        int32_t r[4]; // dropped (largest) component index, then three 15-bit components
        int32_t t[3];
        int32_t s[3];
    };

    QuantizedBone quantize(const Xform& x);
    Xform dequantize(const QuantizedBone& q);
    QuantizedBone identity_bone();

    // Appends `value` as `digits` base64url digits, most significant first.
    void put_digits(std::string& out, uint64_t value, int digits);
    // Reads `digits` digits at `pos` (advancing it); false on a short or invalid read.
    bool get_digits(std::string_view text, size_t& pos, int digits, uint64_t& value);
} // namespace sbcoop
