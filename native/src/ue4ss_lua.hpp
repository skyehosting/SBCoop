// Declarations of the Lua wrapper that UE4SS.dll (v3.0.x) exports.
//
// UE4SS does not export the raw lua_* C API. It exports RC::LuaMadeSimple::Lua, whose methods we
// import by their MSVC-mangled names (see UE4SS.def). Only the signatures matter for linking; the
// object's real layout lives in UE4SS.dll, so this declaration reserves generous opaque storage and
// we only ever construct it through the imported constructor. Facts this relies on (RE-UE4SS
// v3.0.1, deps/first/LuaMadeSimple/src/LuaMadeSimple.cpp):
//   - every get_* reads the value at force_index (default 1) and REMOVES it from the stack;
//   - get_string uses lua_tostring + strlen and set_string uses lua_pushstring: NOT binary-safe,
//     so every string crossing this boundary must be NUL-free text;
//   - register_function sets a global whose trampoline passes UE4SS's own Lua for the calling state.
#pragma once

#include <cstdint>
#include <string>
#include <string_view>

struct lua_State;

namespace RC::LuaMadeSimple
{
    class __declspec(dllimport) Lua
    {
      private:
        alignas(16) unsigned char m_opaque_storage[1024];

      public:
        using LuaFunction = int (*)(const Lua&);

        Lua(lua_State* lua_state);
        ~Lua();
        Lua(const Lua&) = delete;
        Lua& operator=(const Lua&) = delete;

        auto register_function(const std::string& name, const LuaFunction& function) const -> void;
        auto get_stack_size() const -> int32_t;
        auto discard_value(int32_t force_index = 1) const -> void;
        auto set_nil() const -> void;
        auto is_nil(int32_t force_index = 1) const -> bool;
        auto is_string(int32_t force_index = 1) const -> bool;
        auto get_string(int32_t force_index = 1) const -> std::string_view;
        auto set_string(std::string_view string) const -> void;
        auto is_integer(int32_t force_index = 1) const -> bool;
        auto get_integer(int32_t force_index = 1) const -> int64_t;
        auto set_integer(int64_t number) const -> void;
        auto is_number(int32_t force_index = 1) const -> bool;
        auto get_number(int32_t force_index = 1) const -> double;
        auto set_number(double number) const -> void;
        auto is_bool(int32_t force_index = 1) const -> bool;
        auto get_bool(int32_t force_index = 1) const -> bool;
        auto set_bool(bool value) const -> void;
    };
} // namespace RC::LuaMadeSimple
