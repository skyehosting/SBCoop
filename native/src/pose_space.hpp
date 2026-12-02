// Component space to local (parent bone) space, as UE 4.26's FTransform::GetRelativeTransform computes it
// (TransformVectorized.h): the pose a skeletal mesh component has finished and draws (its component-space read buffer)
// turned into the local pose the codec sends, which receivers write into a poseable's BoneSpaceTransforms.
// local_i = CS_i relative to CS_parent(i) is what the engine's GetSocketTransform(bone, RTS_ParentBoneSpace) gives.
#pragma once

#include "bone_array.hpp"

#include <vector>

namespace sbcoop
{
    // Why a bone of a finished pose could not be turned into parent space (SBPose_CheckFinished says it to coop_dump).
    enum class TurnRefusal : int
    {
        None = 0,
        ParentNotNormalized = 1, // the engine would give the identity: that is no pose the game drew (a bad read)
        BadParent = 2,           // the parents do not fit the pose (sizes, an index out of range, the bone itself)
        Unreadable = 3,          // the finished pose itself could not be read (its buffers, its index)
        NotFinite = 4,           // the result is not a number (a degenerate matrix on the mirrored path)
    };

    // `child` relative to `parent`, as the engine computes it. Both scales positive (its quaternion path): scale Sc / Sp
    // (a reciprocal of 0 where |Sp| <= 1e-8), rotation Rp^-1 * Rc, translation Rp^-1 (Tc - Tp) / Sp. Either negative
    // (a mirrored bone: GetRelativeTransformUsingMatrixWithScale): the child's matrix times the parent's inverse, its
    // axes normalized and signed by the wanted scale Sc / Sp, its rotation from that matrix. False when the parent
    // rotation is not normalized (|1 - |q|^2| > 0.01) or the result is not finite: the frame is not sent.
    bool relative_transform(const Xform& child, const Xform& parent, Xform& out);

    // local[i] = cs[i] relative to cs[parents[i]]; a bone without a parent (-1) keeps its component-space transform.
    // False when the sizes differ, a parent index is out of range or the bone itself, or a bone cannot be turned; then
    // `bad` (when given) is that bone (-1 for the sizes) and `why` (when given) the reason.
    bool local_from_component(const std::vector<Xform>& cs, const std::vector<int>& parents, std::vector<Xform>& local,
                              int* bad = nullptr, TurnRefusal* why = nullptr);
} // namespace sbcoop
