// Guarded access to a UPoseableMeshComponent's local bone pose (its TArray<FTransform>
// BoneSpaceTransforms), found inside the component object by scanning, then confirmed by Lua with
// a write probe (see mod/SBCoop/Scripts/PoseArrayLocator.lua). Every read and write of game memory
// goes through structured exception handling, so a wrong address fails the call instead of the game.
#pragma once

#include <cstdint>
#include <vector>

namespace sbcoop
{
    // One UE4 FTransform as laid out in memory (float, 16-byte aligned, 48 bytes).
    struct Xform
    {
        float q[4]; // rotation quaternion X Y Z W
        float t[3]; // translation
        float s[3]; // scale
    };

    class BoneArray
    {
      public:
        static constexpr size_t kStride = 48;

        // Offsets inside the object at `object` where a TArray of `num_bones` sane FTransforms
        // lives, highest offset first (BoneSpaceTransforms is the poseable's own, last member).
        static std::vector<int> find_candidates(uintptr_t object, int num_bones);

        // (1.2.28) `raw` in the calls below is the caller's scratch for the array's bytes: grown when short, never
        // shrunk, so a caller that keeps one (PoseRegistry, under its lock) allocates nothing per frame.

        // Copies the array at object+offset into `out`; false if it is not `num_bones` long.
        static bool read(uintptr_t object, int offset, int num_bones, std::vector<Xform>& out,
                         std::vector<unsigned char>& raw);

        // The same checks and the same guarded copy of the whole array into `raw`, left packed (unpack_bone): one bone
        // read this way fails exactly when the whole read would.
        static bool read_raw(uintptr_t object, int offset, int num_bones, std::vector<unsigned char>& raw);

        // Bone `index` of an array read_raw or read_finished_raw copied into `raw`.
        static Xform unpack_bone(const std::vector<unsigned char>& raw, int index);

        // Whether `raw` (a read_raw copy) already holds `pose` bit for bit in every bone's rotation, translation and
        // scale. The padding after translation and scale, which write packs as zero, is not compared: nothing reads it.
        static bool holds(const std::vector<unsigned char>& raw, const std::vector<Xform>& pose);

        // Writes `pose` into the array at object+offset; false if it is not `num_bones` long.
        static bool write(uintptr_t object, int offset, int num_bones, const std::vector<Xform>& pose,
                          std::vector<unsigned char>& raw);

        // (1.2.28) How many times a `raw` scratch had to grow (each one a heap allocation) since the DLL loaded: tests.
        static uint64_t growths();

        // The int32 at object+offset (read only, guarded); false when unreadable or out of the scanned range.
        static bool read_int32(uintptr_t object, int offset, int32_t& out);

        // The component-space pose a skinned mesh component has finished and draws: its
        // ComponentSpaceTransformsArray[CurrentReadComponentTransforms]. The int32 at object+index_offset must be 0 or 1
        // and the one before it (CurrentEditableComponentTransforms) the other; the array is the TArray<FTransform> at
        // object+cs_offset+16*index and must be `num_bones` long. Read only.
        static bool read_finished(uintptr_t object, int cs_offset, int index_offset, int num_bones,
                                  std::vector<Xform>& out, std::vector<unsigned char>& raw);
        // The same, left packed in `raw` (unpack_bone).
        static bool read_finished_raw(uintptr_t object, int cs_offset, int index_offset, int num_bones,
                                      std::vector<unsigned char>& raw);
    };
} // namespace sbcoop
