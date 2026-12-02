#include "pose_track.hpp"

#include <algorithm>
#include <atomic>
#include <cmath>

namespace sbcoop
{
    namespace
    {
        Xform lerp(const Xform& a, const Xform& b, float alpha)
        {
            Xform out{};
            const float dot = a.q[0] * b.q[0] + a.q[1] * b.q[1] + a.q[2] * b.q[2] + a.q[3] * b.q[3];
            const float sign = dot < 0.0f ? -1.0f : 1.0f;
            float len = 0.0f;
            for (int i = 0; i < 4; ++i)
            {
                out.q[i] = a.q[i] * (1.0f - alpha) + b.q[i] * sign * alpha;
                len += out.q[i] * out.q[i];
            }
            len = std::sqrt(len);
            if (len > 1e-6f)
                for (float& v : out.q) v /= len;
            else
                std::copy(b.q, b.q + 4, out.q);
            for (int i = 0; i < 3; ++i)
            {
                out.t[i] = a.t[i] + (b.t[i] - a.t[i]) * alpha;
                out.s[i] = a.s[i] + (b.s[i] - a.s[i]) * alpha;
            }
            return out;
        }

        std::atomic<uint64_t> g_blends{0};
    } // namespace

    uint64_t PoseTrack::blends() { return g_blends.load(std::memory_order_relaxed); }

    bool PoseTrack::decode(std::string_view text, Clock::time_point now)
    {
        if (text.size() < 3) return false;
        const char kind = text[0];
        if (kind != 'K' && kind != 'D') return false;
        const size_t colon = text.find(':');
        if (colon == std::string_view::npos || colon < 2 || colon > 6) return false;
        int n = 0;
        for (size_t i = 1; i < colon; ++i)
        {
            if (text[i] < '0' || text[i] > '9') return false;
            n = n * 10 + (text[i] - '0');
        }
        if (n <= 0 || n > kMaxTrackBones) return false;
        if (kind == 'D' && (!m_has_key || n != num_bones())) return false;

        // (1.2.28) parsed into the kept scratch (assign reuses its capacity), swapped in only once all of it parsed
        std::vector<QuantizedBone>& quant = m_quant_scratch;
        if (kind == 'K')
            quant.assign(size_t(n), identity_bone());
        else
            quant.assign(m_quant.begin(), m_quant.end());
        size_t pos = colon + 1;
        while (pos < text.size())
        {
            uint64_t flags = 0, index = 0;
            if (!get_digits(text, pos, 1, flags) || !get_digits(text, pos, 2, index) || flags == 0 || flags > 7 ||
                index >= uint64_t(n))
                return false;
            QuantizedBone& q = quant[size_t(index)];
            if (flags & 1)
            {
                uint64_t packed = 0;
                if (!get_digits(text, pos, 8, packed)) return false;
                q.r[0] = int32_t((packed >> 45) & 3);
                q.r[1] = int32_t((packed >> 30) & 0x7FFF);
                q.r[2] = int32_t((packed >> 15) & 0x7FFF);
                q.r[3] = int32_t(packed & 0x7FFF);
            }
            if (flags & 2)
                for (int a = 0; a < 3; ++a)
                {
                    uint64_t v = 0;
                    if (!get_digits(text, pos, 4, v)) return false;
                    q.t[a] = int32_t(v) - kTransOffset;
                }
            if (flags & 4)
                for (int a = 0; a < 3; ++a)
                {
                    uint64_t v = 0;
                    if (!get_digits(text, pos, 3, v)) return false;
                    q.s[a] = int32_t(v) - kScaleOffset;
                }
        }

        // What is on screen now becomes the start of the next blend. (1.2.28) Blended only once something samples it
        // (m_blend_used); until then the last pose is the start, swapped over without a copy.
        const bool same_skeleton = m_has_key && m_target.size() == size_t(n);
        if (same_skeleton && m_blend_used)
        {
            current(m_shown, now, -1.0);
            g_blends.fetch_add(1, std::memory_order_relaxed);
        }
        else if (same_skeleton)
            std::swap(m_prev, m_target); // m_target is refilled whole below
        std::swap(m_quant, quant);
        m_target.resize(size_t(n));
        for (int i = 0; i < n; ++i) m_target[size_t(i)] = dequantize(m_quant[size_t(i)]);
        if (!same_skeleton)
            m_prev = m_target;
        else if (m_blend_used)
            std::swap(m_prev, m_shown);
        if (!m_history.empty() && m_history.back().pose.size() != m_target.size()) m_history.clear(); // another skeleton
        if (!m_history.empty())
        {
            // A gap (she held still under the dead bands, nothing was sent): the last pose held until one interval
            // before this one, so the delayed draw moves only over that interval, not across the whole gap
            // (review wf_67b98c6b-ac9: the first frame of a new move was shown early, then held).
            const auto interval = std::chrono::duration_cast<Clock::duration>(
                std::chrono::duration<double, std::milli>(m_interval_ms));
            if (now - m_history.back().time > interval + interval / 2)
                m_history.push_back(Frame{now - interval, m_history.back().pose});
        }
        // (1.2.28) the oldest pose's buffer is reused for the new one when the history is full: the same poses are kept
        std::vector<Xform> pose;
        if (m_history.size() >= kHistory)
        {
            pose = std::move(m_history.front().pose);
            m_history.pop_front();
        }
        pose.assign(m_target.begin(), m_target.end());
        m_history.push_back(Frame{now, std::move(pose)});
        while (m_history.size() > kHistory) m_history.pop_front();
        if (m_has_key)
        {
            const double since = std::chrono::duration<double, std::milli>(now - m_target_time).count();
            m_interval_ms = std::clamp(m_interval_ms * 0.8 + std::clamp(since, 10.0, 300.0) * 0.2, 15.0, 250.0);
        }
        m_target_time = now;
        m_has_key = true;
        return true;
    }

    void PoseTrack::current(std::vector<Xform>& out, Clock::time_point now, double alpha) const
    {
        double a = alpha;
        if (a < 0.0)
        {
            const double since = std::chrono::duration<double, std::milli>(now - m_target_time).count();
            a = since / m_interval_ms;
        }
        a = std::clamp(a, 0.0, 1.0);
        out.resize(m_target.size());
        for (size_t i = 0; i < m_target.size(); ++i) out[i] = lerp(m_prev[i], m_target[i], float(a));
    }

    void PoseTrack::delayed(std::vector<Xform>& out, Clock::time_point render) const
    {
        if (render <= m_history.front().time)
        {
            out = m_history.front().pose;
            return;
        }
        for (size_t i = m_history.size() - 1; i > 0; --i)
        {
            const Frame& a = m_history[i - 1];
            const Frame& b = m_history[i];
            if (render < a.time) continue;
            if (render >= b.time || b.time <= a.time)
            {
                out = b.pose;
                return;
            }
            const double span = std::chrono::duration<double, std::milli>(b.time - a.time).count();
            const double into = std::chrono::duration<double, std::milli>(render - a.time).count();
            const float alpha = float(std::clamp(into / span, 0.0, 1.0));
            out.resize(b.pose.size());
            for (size_t k = 0; k < b.pose.size(); ++k) out[k] = lerp(a.pose[k], b.pose[k], alpha);
            return;
        }
        out = m_history.back().pose;
    }

    bool PoseTrack::sample_delayed(std::vector<Xform>& out, int receiver_bones, Clock::time_point now, double delay_ms) const
    {
        if (!m_has_key || m_history.empty() || receiver_bones <= 0) return false;
        if (out.size() != size_t(receiver_bones)) return false;
        const auto delay = std::chrono::duration_cast<Clock::duration>(
            std::chrono::duration<double, std::milli>(std::clamp(delay_ms, 0.0, 1000.0)));
        delayed(m_sample, now - delay); // (1.2.28) the kept scratch: no allocation per frame
        place(m_sample, out, receiver_bones);
        return true;
    }

    bool PoseTrack::sample(std::vector<Xform>& out, int receiver_bones, Clock::time_point now, double alpha) const
    {
        m_blend_used = true; // (1.2.28) from now on each decode blends from what is shown, as before
        if (!m_has_key || receiver_bones <= 0) return false;
        if (out.size() != size_t(receiver_bones)) return false;
        current(m_sample, now, alpha);
        place(m_sample, out, receiver_bones);
        return true;
    }

    void PoseTrack::place(const std::vector<Xform>& pose, std::vector<Xform>& out, int receiver_bones) const
    {
        if (m_remap.empty())
        {
            const size_t n = std::min(out.size(), pose.size());
            std::copy(pose.begin(), pose.begin() + ptrdiff_t(n), out.begin());
            return;
        }
        const size_t n = std::min(pose.size(), m_remap.size());
        for (size_t i = 0; i < n; ++i)
        {
            const int j = m_remap[i];
            if (j >= 0 && j < receiver_bones) out[size_t(j)] = pose[i];
        }
    }
} // namespace sbcoop
