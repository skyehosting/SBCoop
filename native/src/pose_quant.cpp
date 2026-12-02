#include "pose_quant.hpp"

#include <algorithm>
#include <cmath>

namespace sbcoop
{
    namespace
    {
        constexpr char kDigits[] = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_";
        constexpr float kInvSqrt2 = 0.70710678118f;

        int digit_value(char c)
        {
            if (c >= 'A' && c <= 'Z') return c - 'A';
            if (c >= 'a' && c <= 'z') return c - 'a' + 26;
            if (c >= '0' && c <= '9') return c - '0' + 52;
            if (c == '-') return 62;
            if (c == '_') return 63;
            return -1;
        }

        int32_t clamp_round(double v, int32_t lo, int32_t hi)
        {
            if (!std::isfinite(v)) return 0;
            const double r = std::round(v);
            if (r < lo) return lo;
            if (r > hi) return hi;
            return static_cast<int32_t>(r);
        }
    } // namespace

    void put_digits(std::string& out, uint64_t value, int digits)
    {
        for (int i = digits - 1; i >= 0; --i) out.push_back(kDigits[(value >> (6 * i)) & 63]);
    }

    bool get_digits(std::string_view text, size_t& pos, int digits, uint64_t& value)
    {
        if (pos + size_t(digits) > text.size()) return false;
        value = 0;
        for (int i = 0; i < digits; ++i)
        {
            const int d = digit_value(text[pos + size_t(i)]);
            if (d < 0) return false;
            value = (value << 6) | uint64_t(d);
        }
        pos += size_t(digits);
        return true;
    }

    QuantizedBone identity_bone()
    {
        QuantizedBone q{};
        q.r[0] = 3; // W is the dropped (largest) component
        q.r[1] = q.r[2] = q.r[3] = (kRotMax + 1) / 2;
        q.s[0] = q.s[1] = q.s[2] = 1024;
        return q;
    }

    QuantizedBone quantize(const Xform& x)
    {
        QuantizedBone q{};
        float r[4] = {x.q[0], x.q[1], x.q[2], x.q[3]};
        float len = std::sqrt(r[0] * r[0] + r[1] * r[1] + r[2] * r[2] + r[3] * r[3]);
        if (!(len > 1e-6f) || !std::isfinite(len))
        {
            r[0] = r[1] = r[2] = 0.0f;
            r[3] = 1.0f;
            len = 1.0f;
        }
        int largest = 0;
        for (int i = 0; i < 4; ++i)
        {
            r[i] /= len;
            if (std::fabs(r[i]) > std::fabs(r[largest])) largest = i;
        }
        const float sign = r[largest] < 0.0f ? -1.0f : 1.0f;
        q.r[0] = largest;
        int k = 1;
        for (int i = 0; i < 4; ++i)
        {
            if (i == largest) continue;
            const double v = (double(r[i]) * sign + kInvSqrt2) / (2.0 * kInvSqrt2) * kRotMax;
            q.r[k++] = clamp_round(v, 0, kRotMax);
        }
        for (int i = 0; i < 3; ++i)
        {
            q.t[i] = clamp_round(double(x.t[i]) * 100.0, -(kTransOffset - 1), kTransOffset - 1);
            q.s[i] = clamp_round(double(x.s[i]) * 1024.0, -(kScaleOffset - 1), kScaleOffset - 1);
        }
        return q;
    }

    Xform dequantize(const QuantizedBone& q)
    {
        Xform x{};
        const int largest = std::clamp(q.r[0], 0, 3);
        float sum = 0.0f;
        int k = 1;
        for (int i = 0; i < 4; ++i)
        {
            if (i == largest) continue;
            const float v = float(q.r[k++]) / kRotMax * (2.0f * kInvSqrt2) - kInvSqrt2;
            x.q[i] = v;
            sum += v * v;
        }
        x.q[largest] = std::sqrt(std::max(0.0f, 1.0f - sum));
        for (int i = 0; i < 3; ++i)
        {
            x.t[i] = float(q.t[i]) / 100.0f;
            x.s[i] = float(q.s[i]) / 1024.0f;
        }
        return x;
    }
} // namespace sbcoop
