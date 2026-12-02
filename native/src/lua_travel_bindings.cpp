// SBTravel_Probe (1.2.21): the cross-level travel dry run's reads (travel_probe.hpp). Reads only: it never calls the
// game's travel nor writes anything.
#include "lua_args.hpp"
#include "lua_bindings.hpp"
#include "travel_probe.hpp"

#define WIN32_LEAN_AND_MEAN
#define NOMINMAX
#include <windows.h>

namespace sbcoop::lua
{
    // SBTravel_Probe() -> "pin=1;stamp=..;...": the game exe's pin and, when it matches, the travel state
    int travel_probe(const Lua& lua)
    {
        const auto base = reinterpret_cast<std::uintptr_t>(::GetModuleHandleW(nullptr));
        push_text(lua, sbcoop::travel::report(base));
        return 1;
    }
} // namespace sbcoop::lua
