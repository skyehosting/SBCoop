// The cross-level travel dry run (1.2.21): reads, never calls or writes, what a later travel would depend on, so it can
// be compared in game with the published reverse-engineering notes it comes from (research 2026-11-30,
// .toolkit/plans/cross-level-tp-research.md; facts only: addresses, offsets and pin bytes of Stellar Blade build
// 26123051, none of that project's code).
//   * the pin: the game's exe in memory is build 26123051 (PE TimeDateStamp, SizeOfImage, 19 code bytes), and the
//     two travel functions start with the bytes the notes give. Anything else: nothing further is read.
//   * the state: the client, world, tables and registry globals, then the client fields a travel is guarded on
//     (flow, phase, warp block, arrival, other-world, death-screen request) and the world's respawn state.
// Every read goes through ReadProcessMemory: a wrong address is a failed read, never an exception.
#pragma once

#include <cstdint>
#include <string>

namespace sbcoop::travel
{
    // Build 26123051 (Steam), image base 0x140000000: RVAs.
    constexpr std::uint32_t kTimeDateStamp = 0x6ad8eff1;
    constexpr std::uint32_t kSizeOfImage = 0x15fa3000;
    constexpr std::uint32_t kPinRva = 0x2bfd488;
    constexpr std::uint32_t kCampTravelRva = 0x1cdfbd0; // the game's fast travel (client, request)
    constexpr std::uint32_t kWarpStartRva = 0x1cdfe70;  // the game's position warp (client, record)
    constexpr std::uint32_t kClientRva = 0x70373f8;
    constexpr std::uint32_t kWorldRva = 0x70373d0;
    constexpr std::uint32_t kTablesRva = 0x70373b0;
    constexpr std::uint32_t kRegistryRva = 0x70373c8;

    struct Pin
    {
        bool header = false;      // TimeDateStamp and SizeOfImage
        bool code = false;        // the 19 pin bytes
        bool camp_travel = false; // the fast travel function's first bytes
        bool warp_start = false;  // the position warp's first bytes
        std::uint32_t stamp = 0;
        std::uint32_t image_size = 0;
        bool all() const { return header && code && camp_travel && warp_start; }
    };

    // The module whose image starts at `base` (the game's exe: GetModuleHandle(nullptr)) against the pin.
    Pin check_pin(std::uintptr_t base);

    struct State
    {
        bool globals = false; // the four globals read and plausible
        std::uintptr_t client = 0, world = 0, tables = 0, registry = 0;
        bool client_read = false;
        std::uint32_t guid = 0;                          // +0x58 the local player's GUID
        std::uint32_t world_index = 0, world_number = 0; // +0x60 the current world FName
        std::uint32_t flow = 0;                          // +0xa00 (2: in game)
        std::uint32_t phase = 0;                         // +0xb9c (0xe: playing)
        std::uint8_t warp = 0, started = 0, arrival = 0, other_world = 0; // +0xa20 +0xa21 +0xa22 +0xa26
        std::uint8_t death_asked = 0, death_waits = 0;   // +0xb60 +0xb61
        bool world_read = false;
        std::uint32_t respawn = 0; // world +0x1c4 (1 at rest, 2 and up: a respawn in flight)
    };

    // The client fields at `client` and the world's at `world` (read_state's second half; tests give their own memory).
    State read_objects(std::uintptr_t client, std::uintptr_t world);

    // The globals at `base` + their RVAs, then read_objects. Call only when check_pin(base).all().
    State read_state(std::uintptr_t base);

    // "pin=1;stamp=6ad8eff1;size=15fa3000;code=1;camp=1;warp=1;globals=1;client=...;..." for Lua. With the pin not all
    // matched, only the pin fields: nothing else is read.
    std::string report(std::uintptr_t base);

    // A plausible heap or image pointer: >= 0x10000, below the user address limit, 8-aligned.
    bool plausible(std::uintptr_t p);
} // namespace sbcoop::travel
