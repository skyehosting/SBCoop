// Tests only: the cross-level travel dry run (travel_probe.hpp) for tests/test_travel_probe.py. The report reads the
// module at an address the test gives (its own crafted image, or the test process's exe, which is not the game), and
// the object reads take the test's own client and world memory.
#include "travel_probe.hpp"

#include <cstdint>
#include <cstdio>
#include <cstring>
#include <string>

namespace
{
    int copy_out(const std::string& text, char* out, int capacity)
    {
        if (!out || capacity <= static_cast<int>(text.size())) return -1;
        std::memcpy(out, text.c_str(), text.size() + 1);
        return static_cast<int>(text.size());
    }
} // namespace

extern "C"
{
    // SBTravel_Probe's report for the module image at `base`: its length (copied NUL-terminated), or -1.
    __declspec(dllexport) int sbcoop_c_travel_report(uint64_t base, char* out, int capacity)
    {
        return copy_out(sbcoop::travel::report(static_cast<std::uintptr_t>(base)), out, capacity);
    }

    // read_objects on the test's memory: "client=1;guid=..;worldname=i,n;flow=..;phase=..;warpblock=..;started=..;
    // arrival=..;other=..;death=a,w;world=1;respawn=.." (fields as in report), its length, or -1.
    __declspec(dllexport) int sbcoop_c_travel_objects(uint64_t client, uint64_t world, char* out, int capacity)
    {
        const auto s = sbcoop::travel::read_objects(static_cast<std::uintptr_t>(client), static_cast<std::uintptr_t>(world));
        char text[320];
        const int n = std::snprintf(text, sizeof text,
                                    "client=%d;guid=%u;worldname=%u,%u;flow=%x;phase=%x;warpblock=%u;started=%u;arrival=%u;"
                                    "other=%u;death=%u,%u;world=%d;respawn=%x",
                                    s.client_read ? 1 : 0, s.guid, s.world_index, s.world_number, s.flow, s.phase, s.warp,
                                    s.started, s.arrival, s.other_world, s.death_asked, s.death_waits, s.world_read ? 1 : 0,
                                    s.respawn);
        return n > 0 ? copy_out(std::string(text, static_cast<size_t>(n)), out, capacity) : -1;
    }
}
