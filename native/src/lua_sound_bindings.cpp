// SBSound_* (1.2.24): sound sharing's sending side (sound_tap.hpp) for Lua.
#include "lua_args.hpp"
#include "lua_bindings.hpp"
#include "sound_tap.hpp"

#define WIN32_LEAN_AND_MEAN
#define NOMINMAX
#include <windows.h>

#include <cstdio>
#include <string>
#include <vector>

namespace sbcoop::lua
{
    namespace
    {
        // "a,b,c" decimal addresses -> list (bad entries skipped, at most 512)
        std::vector<std::uint64_t> parse_addresses(const std::string& text)
        {
            std::vector<std::uint64_t> out;
            std::uint64_t value = 0;
            bool any = false;
            for (const char c : text + ",")
            {
                if (c >= '0' && c <= '9')
                {
                    value = value * 10 + std::uint64_t(c - '0');
                    any = true;
                }
                else
                {
                    if (any && out.size() < 512) out.push_back(value);
                    value = 0;
                    any = false;
                }
            }
            return out;
        }
    } // namespace

    // SBSound_Install(defaultAudioComponentAddress) -> ok, refusal (0 none, 1 not pinned, 2 slots, 3 bytes, 4 class, 5 protect)
    int sound_install(const Lua& lua)
    {
        LuaArgs args(lua);
        const auto cdo = static_cast<std::uintptr_t>(args.integer(0));
        const auto base = reinterpret_cast<std::uintptr_t>(::GetModuleHandleW(nullptr));
        sbcoop::sound::Refusal why = sbcoop::sound::Refusal::None;
        const bool ok = sbcoop::sound::install(base, cdo, &why);
        lua.set_bool(ok);
        lua.set_integer(static_cast<int64_t>(why));
        return 2;
    }

    // SBSound_SetMine("addr,addr,...") -> nil: your character and its parts
    int sound_set_mine(const Lua& lua)
    {
        LuaArgs args(lua);
        sbcoop::sound::set_mine(parse_addresses(args.text(16384)));
        lua.set_nil();
        return 1;
    }

    // SBSound_Take() -> "sound:attenuation:class:owner:parent:socketIndex:socketNumber:volume:pitch;..." (decimal)
    int sound_take(const Lua& lua)
    {
        std::string out;
        char line[256];
        for (const auto& e : sbcoop::sound::take())
        {
            const int n = std::snprintf(line, sizeof line, "%llu:%llu:%llu:%llu:%llu:%u:%u:%.3f:%.3f;",
                                        static_cast<unsigned long long>(e.sound), static_cast<unsigned long long>(e.attenuation),
                                        static_cast<unsigned long long>(e.sound_class), static_cast<unsigned long long>(e.owner),
                                        static_cast<unsigned long long>(e.parent), e.socket_index, e.socket_number,
                                        double(e.volume), double(e.pitch));
            if (n > 0) out.append(line, static_cast<size_t>(n));
        }
        push_text(lua, out);
        return 1;
    }

    // SBSound_Stats() -> "installed=1;plays=..;mine=..;dropped=..;faults=.."
    int sound_stats(const Lua& lua)
    {
        push_text(lua, sbcoop::sound::stats());
        return 1;
    }
} // namespace sbcoop::lua
