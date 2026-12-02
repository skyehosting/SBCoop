// Every pose encoder (one per local track) and pose track (one per remote player and track),
// behind one lock, with the read-encode and sample-write sequences the bindings use. Both the Lua
// bindings (module.cpp) and the C test surface (c_test_api.cpp) go through these methods.
#pragma once

#include "bone_array.hpp"
#include "pose_space.hpp"
#include "pose_codec.hpp"
#include "pose_track.hpp"

#include <cstdint>
#include <map>
#include <mutex>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

namespace sbcoop
{
    class PoseRegistry
    {
      public:
        static constexpr int64_t kMaxTrackId = 7;          // Appearance.MAX_TRACKS - 1
        static constexpr size_t kMaxTracks = 64 * 8;       // remote players x tracks kept at once

        enum class Result { Ok, Unchanged, Unreadable, NoTrack, NoKeyframe, Unwritable };

        // Reads the pose array at object+offset and encodes it for local track `slot`.
        Result encode(int64_t slot, uintptr_t object, int offset, int bones, bool keyframe, int rot_deadband,
                      int trans_deadband, std::string& text);
        void reset_encoder(int64_t slot);

        // Each bone's parent bone index (-1: none) for local track `slot`'s source, as its skeleton says. False when
        // the slot is no track, the list is longer than a track's bones, or a parent is outside the list or the bone
        // itself.
        bool set_parents(int64_t slot, std::vector<int> parents);

        // Encodes the pose `object` has finished and draws (BoneArray::read_finished), turned into each bone's parent
        // space with the slot's parents (pose_space.hpp), for local track `slot`: the pose the owner sees in any part
        // of the frame, never an animation-only one that physics has not blended in yet. Unreadable when the array,
        // its index or the slot's parents do not fit `bones`.
        Result encode_finished(int64_t slot, uintptr_t object, int cs_offset, int index_offset, int bones, bool keyframe,
                               int rot_deadband, int trans_deadband, std::string& text);

        // Whether every bone of `object`'s finished pose turns into parent space with the slot's parents right now
        // (what encode_finished would do), without encoding anything: checked once per skeleton before its pose is
        // sent this way, since one bone the conversion refuses refuses the whole frame. When not, `bad` (when given) is
        // the first such bone (-1: none in particular) and `why` (when given) the reason (pose_space.hpp).
        bool check_finished(int64_t slot, uintptr_t object, int cs_offset, int index_offset, int bones, int* bad = nullptr,
                            TurnRefusal* why = nullptr);

        // One bone of the finished pose: in component space (parent < 0), or relative to bone `parent` as the engine's
        // GetSocketTransform(bone, RTS_ParentBoneSpace) gives it.
        bool read_finished_bone(uintptr_t object, int cs_offset, int index_offset, int bones, int index, int parent,
                                Xform& bone);

        // Applies received track text for (peer, track). Invalid text or ids leave nothing behind. `when`: its
        // arrival time (tests give their own; the game: now).
        bool decode(int64_t peer, int64_t track, std::string_view text);
        bool decode(int64_t peer, int64_t track, std::string_view text, PoseTrack::Clock::time_point when);
        bool set_remap(int64_t peer, int64_t track, std::vector<int> remap);

        // Writes (peer, track)'s interpolated pose into the array at object+offset; `root` receives
        // the receiver's bone 0 after the write.
        Result apply(int64_t peer, int64_t track, uintptr_t object, int offset, int bones, double alpha, Xform& root);

        // The same with the pose as it was `delay_ms` before `now` (PoseTrack::sample_delayed, 1.2.22): the puppet's
        // root is drawn the same delay behind, so body and skeleton share one timeline. (1.2.28) When the array already
        // holds that pose (BoneArray::holds) it is not written again: Ok, the same root.
        Result apply_delayed(int64_t peer, int64_t track, uintptr_t object, int offset, int bones, double delay_ms,
                             PoseTrack::Clock::time_point now, Xform& root);

        // Translation and rotation of one bone of the array at object+offset.
        bool read_bone(uintptr_t object, int offset, int bones, int index, Xform& bone);

        void forget(int64_t peer);

        // (1.2.28) For tests (c_test_api.cpp sbcoop_c_pose_work): apply_delayed's writes to game memory, and the
        // writes it skipped because the array already held the pose, since the DLL loaded.
        struct Work
        {
            uint64_t writes = 0, same = 0;
        };
        Work work();

        // "4,-1,0" -> {4, -1, 0}; "" -> {} (identity). False on any malformed or out-of-range entry.
        static bool parse_remap(std::string_view text, std::vector<int>& out);

      private:
        static bool valid_track(int64_t track) { return track >= 0 && track <= kMaxTrackId; }
        PoseTrack* track_for(int64_t peer, int64_t track, bool create);

        std::mutex m_mutex;
        std::map<int64_t, PoseEncoder> m_encoders;
        std::map<int64_t, std::vector<int>> m_parents;
        std::vector<Xform> m_local;
        std::map<std::pair<int64_t, int64_t>, PoseTrack> m_tracks;
        std::map<std::pair<int64_t, int64_t>, std::vector<int>> m_pending_remaps;
        std::vector<Xform> m_scratch;
        std::vector<unsigned char> m_raw; // (1.2.28) the game array's bytes for every BoneArray call: grown, kept
        Work m_work;
    };
} // namespace sbcoop
