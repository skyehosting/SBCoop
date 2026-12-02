#include "pose_registry.hpp"

#include "pose_space.hpp"

#include <algorithm>
#include <charconv>

namespace sbcoop
{
    PoseRegistry::Result PoseRegistry::encode(int64_t slot, uintptr_t object, int offset, int bones, bool keyframe,
                                              int rot_deadband, int trans_deadband, std::string& text)
    {
        if (!valid_track(slot)) return Result::NoTrack;
        std::lock_guard lock(m_mutex);
        if (!BoneArray::read(object, offset, bones, m_scratch, m_raw)) return Result::Unreadable;
        text = m_encoders[slot].encode(m_scratch, keyframe, rot_deadband, trans_deadband);
        return text.empty() ? Result::Unchanged : Result::Ok;
    }

    void PoseRegistry::reset_encoder(int64_t slot)
    {
        std::lock_guard lock(m_mutex);
        m_encoders.erase(slot);
    }

    bool PoseRegistry::set_parents(int64_t slot, std::vector<int> parents)
    {
        if (!valid_track(slot) || parents.size() > size_t(kMaxTrackBones)) return false;
        for (size_t i = 0; i < parents.size(); ++i)
            if (parents[i] < -1 || parents[i] >= static_cast<int>(parents.size()) || parents[i] == static_cast<int>(i))
                return false; // a parent outside the skeleton, or the bone itself
        std::lock_guard lock(m_mutex);
        m_parents[slot] = std::move(parents);
        return true;
    }

    PoseRegistry::Result PoseRegistry::encode_finished(int64_t slot, uintptr_t object, int cs_offset, int index_offset,
                                                       int bones, bool keyframe, int rot_deadband, int trans_deadband,
                                                       std::string& text)
    {
        if (!valid_track(slot)) return Result::NoTrack;
        std::lock_guard lock(m_mutex);
        const auto parents = m_parents.find(slot);
        if (parents == m_parents.end() || parents->second.size() != size_t(bones)) return Result::Unreadable;
        if (!BoneArray::read_finished(object, cs_offset, index_offset, bones, m_scratch, m_raw))
            return Result::Unreadable;
        if (!local_from_component(m_scratch, parents->second, m_local)) return Result::Unreadable;
        text = m_encoders[slot].encode(m_local, keyframe, rot_deadband, trans_deadband);
        return text.empty() ? Result::Unchanged : Result::Ok;
    }

    bool PoseRegistry::check_finished(int64_t slot, uintptr_t object, int cs_offset, int index_offset, int bones,
                                      int* bad, TurnRefusal* why)
    {
        auto refuse = [&](TurnRefusal reason) {
            if (bad) *bad = -1;
            if (why) *why = reason;
            return false;
        };
        if (!valid_track(slot)) return refuse(TurnRefusal::BadParent);
        std::lock_guard lock(m_mutex);
        const auto parents = m_parents.find(slot);
        if (parents == m_parents.end() || parents->second.size() != size_t(bones)) return refuse(TurnRefusal::BadParent);
        if (!BoneArray::read_finished(object, cs_offset, index_offset, bones, m_scratch, m_raw))
            return refuse(TurnRefusal::Unreadable);
        return local_from_component(m_scratch, parents->second, m_local, bad, why);
    }

    bool PoseRegistry::read_finished_bone(uintptr_t object, int cs_offset, int index_offset, int bones, int index,
                                          int parent, Xform& bone)
    {
        std::lock_guard lock(m_mutex);
        if (index < 0 || index >= bones || parent >= bones || parent == index) return false;
        // (1.2.28) the whole array is still copied (it fails as it did), but only these one or two bones are unpacked
        if (!BoneArray::read_finished_raw(object, cs_offset, index_offset, bones, m_raw)) return false;
        if (parent < 0)
        {
            bone = BoneArray::unpack_bone(m_raw, index); // component space (a root's parent space is the same)
            return true;
        }
        return relative_transform(BoneArray::unpack_bone(m_raw, index), BoneArray::unpack_bone(m_raw, parent), bone);
    }

    PoseTrack* PoseRegistry::track_for(int64_t peer, int64_t track, bool create)
    {
        const auto key = std::make_pair(peer, track);
        const auto it = m_tracks.find(key);
        if (it != m_tracks.end()) return &it->second;
        if (!create || m_tracks.size() >= kMaxTracks) return nullptr;
        return &m_tracks[key];
    }

    bool PoseRegistry::decode(int64_t peer, int64_t track, std::string_view text)
    {
        return decode(peer, track, text, PoseTrack::Clock::now());
    }

    bool PoseRegistry::decode(int64_t peer, int64_t track, std::string_view text, PoseTrack::Clock::time_point when)
    {
        if (!valid_track(track)) return false;
        std::lock_guard lock(m_mutex);
        PoseTrack* existing = track_for(peer, track, false);
        if (existing) return existing->decode(text, when);
        PoseTrack fresh;
        if (!fresh.decode(text, when)) return false;
        PoseTrack* slot = track_for(peer, track, true);
        if (!slot) return false;
        *slot = std::move(fresh);
        const auto pending = m_pending_remaps.find({peer, track});
        if (pending != m_pending_remaps.end())
        {
            slot->set_remap(std::move(pending->second));
            m_pending_remaps.erase(pending);
        }
        return true;
    }

    bool PoseRegistry::set_remap(int64_t peer, int64_t track, std::vector<int> remap)
    {
        if (!valid_track(track) || remap.size() > size_t(kMaxTrackBones)) return false;
        std::lock_guard lock(m_mutex);
        if (PoseTrack* t = track_for(peer, track, false))
        {
            t->set_remap(std::move(remap));
            return true;
        }
        // The puppet is often built before the first keyframe arrives: keep it for then.
        if (m_pending_remaps.size() >= kMaxTracks) return false;
        m_pending_remaps[{peer, track}] = std::move(remap);
        return true;
    }

    PoseRegistry::Result PoseRegistry::apply(int64_t peer, int64_t track, uintptr_t object, int offset, int bones,
                                             double alpha, Xform& root)
    {
        std::lock_guard lock(m_mutex);
        PoseTrack* t = track_for(peer, track, false);
        if (!t) return Result::NoTrack;
        if (!BoneArray::read(object, offset, bones, m_scratch, m_raw)) return Result::Unreadable;
        if (!t->sample(m_scratch, bones, PoseTrack::Clock::now(), alpha)) return Result::NoKeyframe;
        if (!BoneArray::write(object, offset, bones, m_scratch, m_raw)) return Result::Unwritable;
        root = m_scratch[0];
        return Result::Ok;
    }

    PoseRegistry::Result PoseRegistry::apply_delayed(int64_t peer, int64_t track, uintptr_t object, int offset, int bones,
                                                     double delay_ms, PoseTrack::Clock::time_point now, Xform& root)
    {
        std::lock_guard lock(m_mutex);
        PoseTrack* t = track_for(peer, track, false);
        if (!t) return Result::NoTrack;
        if (!BoneArray::read(object, offset, bones, m_scratch, m_raw)) return Result::Unreadable;
        if (!t->sample_delayed(m_scratch, bones, now, delay_ms)) return Result::NoKeyframe;
        // (1.2.28) m_raw still holds the bytes read above: when they are already this pose (a still copy, a sword at
        // rest), writing would put the same rotation, translation and scale back, so it is skipped
        if (BoneArray::holds(m_raw, m_scratch))
            ++m_work.same;
        else if (!BoneArray::write(object, offset, bones, m_scratch, m_raw))
            return Result::Unwritable;
        else
            ++m_work.writes;
        root = m_scratch[0];
        return Result::Ok;
    }

    bool PoseRegistry::read_bone(uintptr_t object, int offset, int bones, int index, Xform& bone)
    {
        std::lock_guard lock(m_mutex);
        // (1.2.28) the whole array is still copied (it fails as it did), but only this bone is unpacked
        if (index < 0 || index >= bones || !BoneArray::read_raw(object, offset, bones, m_raw)) return false;
        bone = BoneArray::unpack_bone(m_raw, index);
        return true;
    }

    PoseRegistry::Work PoseRegistry::work()
    {
        std::lock_guard lock(m_mutex);
        return m_work;
    }

    bool PoseRegistry::parse_remap(std::string_view text, std::vector<int>& out)
    {
        out.clear();
        if (text.empty()) return true;
        size_t pos = 0;
        while (pos <= text.size())
        {
            const size_t end = std::min(text.find(',', pos), text.size());
            const std::string_view token = text.substr(pos, end - pos);
            int value = 0;
            const auto [ptr, ec] = std::from_chars(token.data(), token.data() + token.size(), value);
            if (token.empty() || ec != std::errc() || ptr != token.data() + token.size()) return false;
            if (value < -1 || value >= kMaxTrackBones || out.size() >= size_t(kMaxTrackBones)) return false;
            out.push_back(value);
            if (end == text.size()) return true;
            pos = end + 1;
        }
        return false;
    }

    void PoseRegistry::forget(int64_t peer)
    {
        std::lock_guard lock(m_mutex);
        for (auto it = m_tracks.begin(); it != m_tracks.end();)
            it = it->first.first == peer ? m_tracks.erase(it) : std::next(it);
        for (auto it = m_pending_remaps.begin(); it != m_pending_remaps.end();)
            it = it->first.first == peer ? m_pending_remaps.erase(it) : std::next(it);
    }
} // namespace sbcoop
