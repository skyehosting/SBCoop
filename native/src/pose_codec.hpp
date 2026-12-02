// The sending side of a pose track: encodes a skeleton pose as text (docs/BLOBS.md, "Track
// text"), delta-compressed against what this encoder sent before.
#pragma once

#include "bone_array.hpp"
#include "pose_quant.hpp"

#include <string>
#include <vector>

namespace sbcoop
{
    class PoseEncoder
    {
      public:
        // Encodes `pose`; returns an empty string when nothing moved and no keyframe was asked for.
        std::string encode(const std::vector<Xform>& pose, bool keyframe, int rot_deadband, int trans_deadband);

      private:
        std::vector<QuantizedBone> m_last;
    };
} // namespace sbcoop
