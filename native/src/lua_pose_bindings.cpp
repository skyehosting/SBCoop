// SBPose_*: pose transfer through the PoseRegistry (moved unchanged out of module.cpp), and the object print.
#include "lua_args.hpp"
#include "lua_bindings.hpp"
#include "module_state.hpp"
#include "object_print.hpp"

#include <string>
#include <utility>
#include <vector>

namespace sbcoop::lua
{
    // SBPose_FindArrays(objectAddress, numBones) -> "off,off,..." (highest first) or ""
    int find_arrays(const Lua& lua)
    {
        LuaArgs args(lua);
        const auto object = static_cast<uintptr_t>(args.integer());
        const int bones = static_cast<int>(args.integer());
        std::string out;
        for (int offset : sbcoop::BoneArray::find_candidates(object, bones))
        {
            if (!out.empty()) out.push_back(',');
            out += std::to_string(offset);
        }
        push_text(lua, out);
        return 1;
    }

    // SBPose_ReadBone(objectAddress, offset, numBones, boneIndex) -> tx, ty, tz, qx, qy, qz, qw (or nil)
    int read_bone(const Lua& lua)
    {
        LuaArgs args(lua);
        const auto object = static_cast<uintptr_t>(args.integer());
        const int offset = static_cast<int>(args.integer(-1));
        const int bones = static_cast<int>(args.integer());
        const int index = static_cast<int>(args.integer(-1));
        Xform bone{};
        if (!shared_poses().read_bone(object, offset, bones, index, bone))
        {
            lua.set_nil();
            return 1;
        }
        for (float v : bone.t) lua.set_number(v);
        for (float v : bone.q) lua.set_number(v);
        return 7;
    }

    // SBPose_Encode(slot, objectAddress, offset, numBones, keyframe, rotDeadband, transDeadband)
    //   -> track text, or nil when unreadable / nothing moved
    int encode(const Lua& lua)
    {
        LuaArgs args(lua);
        const int64_t slot = args.integer();
        const auto object = static_cast<uintptr_t>(args.integer());
        const int offset = static_cast<int>(args.integer(-1));
        const int bones = static_cast<int>(args.integer());
        const bool keyframe = args.boolean(false);
        const int rot_deadband = static_cast<int>(args.integer(2));
        const int trans_deadband = static_cast<int>(args.integer(2));
        std::string text;
        if (shared_poses().encode(slot, object, offset, bones, keyframe, rot_deadband, trans_deadband, text) ==
            PoseRegistry::Result::Ok)
            push_text(lua, text);
        else
            lua.set_nil();
        return 1;
    }

    int reset_encoder(const Lua& lua)
    {
        LuaArgs args(lua);
        shared_poses().reset_encoder(args.integer());
        lua.set_nil();
        return 1;
    }

    // SBPose_ReadInt32(objectAddress, offset) -> the int32 there (read only), or nil when unreadable
    int read_int32(const Lua& lua)
    {
        LuaArgs args(lua);
        const auto object = static_cast<uintptr_t>(args.integer());
        const int offset = static_cast<int>(args.integer(-1));
        int32_t value = 0;
        if (BoneArray::read_int32(object, offset, value))
            lua.set_integer(value);
        else
            lua.set_nil();
        return 1;
    }

    // SBPose_SetParents(slot, "p,p,-1,...") -> ok: each bone's parent index for local track `slot`'s source
    int set_parents(const Lua& lua)
    {
        LuaArgs args(lua);
        const int64_t slot = args.integer();
        const std::string csv = args.text();
        std::vector<int> parents;
        const bool ok = PoseRegistry::parse_remap(csv, parents); // the same list form as a remap: -1 .. 4094
        lua.set_bool(ok && shared_poses().set_parents(slot, std::move(parents)));
        return 1;
    }

    // SBPose_EncodeFinished(slot, objectAddress, csOffset, indexOffset, numBones, keyframe, rotDeadband, transDeadband)
    //   -> track text; nil when nothing moved; false when its finished pose could not be read or turned into parent
    //      space (the caller sends that frame another way)
    int encode_finished(const Lua& lua)
    {
        LuaArgs args(lua);
        const int64_t slot = args.integer();
        const auto object = static_cast<uintptr_t>(args.integer());
        const int cs_offset = static_cast<int>(args.integer(-1));
        const int index_offset = static_cast<int>(args.integer(-1));
        const int bones = static_cast<int>(args.integer());
        const bool keyframe = args.boolean(false);
        const int rot_deadband = static_cast<int>(args.integer(2));
        const int trans_deadband = static_cast<int>(args.integer(2));
        std::string text;
        const auto result = shared_poses().encode_finished(slot, object, cs_offset, index_offset, bones, keyframe,
                                                           rot_deadband, trans_deadband, text);
        if (result == PoseRegistry::Result::Ok)
            push_text(lua, text);
        else if (result == PoseRegistry::Result::Unchanged)
            lua.set_nil();
        else
            lua.set_bool(false);
        return 1;
    }

    // SBPose_CheckFinished(slot, objectAddress, csOffset, indexOffset, numBones) -> ok, badBone, reason: every bone of
    //   the finished pose turns into parent space with the slot's parents (nothing is encoded); when not, the first bone
    //   that does not (-1: none in particular) and why (pose_space.hpp TurnRefusal: 1 a parent rotation not normalized,
    //   2 parents that do not fit, 3 unreadable, 4 not finite). 1.2.16 returned ok alone.
    int check_finished(const Lua& lua)
    {
        LuaArgs args(lua);
        const int64_t slot = args.integer();
        const auto object = static_cast<uintptr_t>(args.integer());
        const int cs_offset = static_cast<int>(args.integer(-1));
        const int index_offset = static_cast<int>(args.integer(-1));
        const int bones = static_cast<int>(args.integer());
        int bad = -1;
        TurnRefusal why = TurnRefusal::None;
        lua.set_bool(shared_poses().check_finished(slot, object, cs_offset, index_offset, bones, &bad, &why));
        lua.set_integer(bad);
        lua.set_integer(static_cast<int>(why));
        return 3;
    }

    // SBPose_ReadFinishedBone(objectAddress, csOffset, indexOffset, numBones, boneIndex, parentIndex)
    //   -> tx, ty, tz, qx, qy, qz, qw, sx, sy, sz of the finished pose (in component space for parentIndex < 0, else
    //      relative to that bone), or nil (1.2.16 returned the first seven)
    int read_finished_bone(const Lua& lua)
    {
        LuaArgs args(lua);
        const auto object = static_cast<uintptr_t>(args.integer());
        const int cs_offset = static_cast<int>(args.integer(-1));
        const int index_offset = static_cast<int>(args.integer(-1));
        const int bones = static_cast<int>(args.integer());
        const int index = static_cast<int>(args.integer(-1));
        const int parent = static_cast<int>(args.integer(-2));
        Xform bone{};
        if (!shared_poses().read_finished_bone(object, cs_offset, index_offset, bones, index, parent, bone))
        {
            lua.set_nil();
            return 1;
        }
        for (float v : bone.t) lua.set_number(v);
        for (float v : bone.q) lua.set_number(v);
        for (float v : bone.s) lua.set_number(v);
        return 10;
    }

    // SBPose_Decode(peer, track, text) -> ok
    int decode(const Lua& lua)
    {
        LuaArgs args(lua);
        const int64_t peer = args.integer();
        const int64_t track = args.integer();
        const std::string text = args.text();
        lua.set_bool(shared_poses().decode(peer, track, text));
        return 1;
    }

    // SBPose_SetRemap(peer, track, "i,i,-1,...") -> ok   ("" = identity)
    int set_remap(const Lua& lua)
    {
        LuaArgs args(lua);
        const int64_t peer = args.integer();
        const int64_t track = args.integer();
        const std::string csv = args.text();
        std::vector<int> remap;
        const bool ok = PoseRegistry::parse_remap(csv, remap);
        lua.set_bool(ok && shared_poses().set_remap(peer, track, std::move(remap)));
        return 1;
    }

    // SBPose_Apply(peer, track, objectAddress, offset, numBones, alpha)
    //   -> ok, rootX, rootY, rootZ (receiver bone 0 translation after the write)
    int apply(const Lua& lua)
    {
        LuaArgs args(lua);
        const int64_t peer = args.integer();
        const int64_t track = args.integer();
        const auto object = static_cast<uintptr_t>(args.integer());
        const int offset = static_cast<int>(args.integer(-1));
        const int bones = static_cast<int>(args.integer());
        const double alpha = args.number(-1.0);
        Xform root{};
        if (shared_poses().apply(peer, track, object, offset, bones, alpha, root) != PoseRegistry::Result::Ok)
        {
            lua.set_bool(false);
            return 1;
        }
        lua.set_bool(true);
        for (float v : root.t) lua.set_number(v);
        return 4;
    }

    // SBPose_ApplyDelayed(peer, track, objectAddress, offset, numBones, delayMs) (1.2.22)
    //   -> ok, rootX, rootY, rootZ: the pose as it was delayMs ago, blended between the kept poses around then
    int apply_delayed(const Lua& lua)
    {
        LuaArgs args(lua);
        const int64_t peer = args.integer();
        const int64_t track = args.integer();
        const auto object = static_cast<uintptr_t>(args.integer());
        const int offset = static_cast<int>(args.integer(-1));
        const int bones = static_cast<int>(args.integer());
        const double delay = args.number(0.0);
        Xform root{};
        if (shared_poses().apply_delayed(peer, track, object, offset, bones, delay, PoseTrack::Clock::now(), root) !=
            PoseRegistry::Result::Ok)
        {
            lua.set_bool(false);
            return 1;
        }
        lua.set_bool(true);
        for (float v : root.t) lua.set_number(v);
        return 4;
    }

    // SBPose_Forget(peer): drops every track of a peer.
    int forget(const Lua& lua)
    {
        LuaArgs args(lua);
        shared_poses().forget(args.integer());
        lua.set_nil();
        return 1;
    }

    // SBPose_ObjectPrint(objectAddress) -> the object's print (hex), or nil when no live object is readable there
    // (object_print.hpp): how the mod tells that an object it kept is still the same one before touching it.
    int object_print(const Lua& lua)
    {
        LuaArgs args(lua);
        const auto object = static_cast<uintptr_t>(args.integer());
        const auto print = sbcoop::object_print(object);
        if (print)
            push_text(lua, *print);
        else
            lua.set_nil();
        return 1;
    }
} // namespace sbcoop::lua
