#include "pose_codec.hpp"

#include <algorithm>
#include <cstdlib>

namespace sbcoop
{
    namespace
    {
        bool differs(const int32_t* a, const int32_t* b, int n, int deadband)
        {
            for (int i = 0; i < n; ++i)
                if (std::abs(a[i] - b[i]) > deadband) return true;
            return false;
        }
    } // namespace

    std::string PoseEncoder::encode(const std::vector<Xform>& pose, bool keyframe, int rot_deadband, int trans_deadband)
    {
        const int n = static_cast<int>(pose.size());
        if (n <= 0 || n > kMaxTrackBones) return {};
        if (m_last.size() != pose.size())
        {
            m_last.assign(pose.size(), QuantizedBone{});
            keyframe = true;
        }
        std::string out;
        out.reserve(16 + size_t(n) * 12);
        out.push_back(keyframe ? 'K' : 'D');
        out += std::to_string(n);
        out.push_back(':');
        bool any = false;
        for (int i = 0; i < n; ++i)
        {
            const QuantizedBone q = quantize(pose[size_t(i)]);
            QuantizedBone& last = m_last[size_t(i)];
            int flags = 0;
            if (keyframe || q.r[0] != last.r[0] || differs(q.r + 1, last.r + 1, 3, rot_deadband)) flags |= 1;
            if (keyframe || differs(q.t, last.t, 3, trans_deadband)) flags |= 2;
            if (keyframe || differs(q.s, last.s, 3, 1)) flags |= 4;
            if (!flags) continue;
            any = true;
            put_digits(out, uint64_t(flags), 1);
            put_digits(out, uint64_t(i), 2);
            if (flags & 1)
            {
                const uint64_t packed = (uint64_t(q.r[0]) << 45) | (uint64_t(q.r[1]) << 30) | (uint64_t(q.r[2]) << 15) |
                                        uint64_t(q.r[3]);
                put_digits(out, packed, 8);
                std::copy(q.r, q.r + 4, last.r);
            }
            if (flags & 2)
            {
                for (int a = 0; a < 3; ++a) put_digits(out, uint64_t(q.t[a] + kTransOffset), 4);
                std::copy(q.t, q.t + 3, last.t);
            }
            if (flags & 4)
            {
                for (int a = 0; a < 3; ++a) put_digits(out, uint64_t(q.s[a] + kScaleOffset), 3);
                std::copy(q.s, q.s + 3, last.s);
            }
        }
        if (!any && !keyframe) return {};
        return out;
    }
} // namespace sbcoop
