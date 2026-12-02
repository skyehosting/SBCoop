// The receiving side of a pose track: applies received track text (docs/BLOBS.md), blends from
// the pose on screen to the newest one over the measured send interval, and maps sender bones to
// the receiver's skeleton. Since 1.2.22 it also keeps the last kHistory decoded poses with their arrival times, so the
// copy can be drawn a short delay behind on one timeline with its root (sample_delayed): network jitter then never
// stalls or jumps the animation, and a quick turn's frames all show.
#pragma once

#include "bone_array.hpp"
#include "pose_quant.hpp"

#include <chrono>
#include <deque>
#include <string_view>
#include <vector>

namespace sbcoop
{
    class PoseTrack
    {
      public:
        using Clock = std::chrono::steady_clock;

        // Applies a received track blob. Deltas before the first keyframe are ignored.
        bool decode(std::string_view text, Clock::time_point now);

        // Sender bone i is written to receiver bone remap[i] (-1 = skip). Empty = identity.
        void set_remap(std::vector<int> remap) { m_remap = std::move(remap); }

        // Fills `out` (receiver layout, `receiver_bones` long, pre-filled with the current pose) with
        // the pose interpolated at `now` (or at `alpha` when alpha >= 0). False before a keyframe.
        bool sample(std::vector<Xform>& out, int receiver_bones, Clock::time_point now, double alpha) const;

        // The same, with the pose as it was `delay_ms` before `now`: blended between the two kept poses that arrived
        // around then; before the oldest, the oldest; past the newest, the newest. False before a keyframe.
        bool sample_delayed(std::vector<Xform>& out, int receiver_bones, Clock::time_point now, double delay_ms) const;

        static constexpr size_t kHistory = 16; // 16 poses: over 250 ms at 60 a second

        int num_bones() const { return static_cast<int>(m_target.size()); }

        // (1.2.28) How many newest-pose blends decode has made since the DLL loaded (every track): tests.
        static uint64_t blends();

      private:
        void current(std::vector<Xform>& out, Clock::time_point now, double alpha) const;
        void delayed(std::vector<Xform>& out, Clock::time_point render) const;
        void place(const std::vector<Xform>& pose, std::vector<Xform>& out, int receiver_bones) const;

        struct Frame
        {
            Clock::time_point time;
            std::vector<Xform> pose;
        };
        std::deque<Frame> m_history; // oldest first

        std::vector<Xform> m_prev, m_target;
        std::vector<QuantizedBone> m_quant;
        std::vector<int> m_remap;
        bool m_has_key = false;
        // (1.2.28 hitch pass) Scratch kept between calls so decode and the per-frame sample allocate nothing: the
        // delta's working copy (swapped in only when the whole text parsed), the blend shown at a decode, the sampled
        // pose. All of a PoseTrack is used under PoseRegistry's lock only.
        std::vector<QuantizedBone> m_quant_scratch;
        std::vector<Xform> m_shown;
        mutable std::vector<Xform> m_sample;
        // Whether anything sampled the newest-pose blend (sample: SBPose_Apply, which the mod uses only with a DLL
        // older than 1.2.22). Until then decode keeps the last pose as the blend's start instead of blending every
        // bone for nothing: the game draws through sample_delayed, which reads only m_history.
        mutable bool m_blend_used = false;
        Clock::time_point m_target_time{};
        double m_interval_ms = 50.0;
    };
} // namespace sbcoop
