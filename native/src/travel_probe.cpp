#include "travel_probe.hpp"

#define WIN32_LEAN_AND_MEAN
#define NOMINMAX
#include <windows.h>

#include <cstdio>
#include <cstring>

namespace sbcoop::travel
{
    namespace
    {
        // Build 26123051's pin bytes and the first bytes of its two travel functions (the published notes' values).
        constexpr unsigned char kPinBytes[] = {0x0f, 0x57, 0xc0, 0x48, 0x8d, 0x55, 0x90, 0x33, 0xc9, 0x0f,
                                               0x11, 0x45, 0x90, 0xff, 0x15, 0xdd, 0x74, 0x9b, 0x02};
        constexpr unsigned char kCampTravelStart[] = {0x48, 0x89, 0x5c, 0x24, 0x08, 0x48, 0x89, 0x74, 0x24,
                                                      0x20, 0x57, 0x41, 0x54, 0x41, 0x55, 0x41, 0x56, 0x41,
                                                      0x57, 0x48, 0x81, 0xec, 0xa0, 0x00, 0x00, 0x00};
        constexpr unsigned char kWarpStartStart[] = {0x40, 0x56, 0x57, 0x41, 0x56, 0x48, 0x83, 0xec, 0x30, 0x48, 0x8b, 0xf2};

        bool read(std::uintptr_t address, void* out, size_t size)
        {
            if (address == 0) return false;
            SIZE_T got = 0;
            return ::ReadProcessMemory(::GetCurrentProcess(), reinterpret_cast<LPCVOID>(address), out, size, &got) &&
                   got == size;
        }

        template <typename T> bool read_as(std::uintptr_t address, T& out)
        {
            return read(address, &out, sizeof out);
        }

        bool same_bytes(std::uintptr_t address, const unsigned char* want, size_t size)
        {
            unsigned char got[64];
            if (size > sizeof got || !read(address, got, size)) return false;
            return std::memcmp(got, want, size) == 0;
        }
    } // namespace

    bool plausible(std::uintptr_t p)
    {
        return p >= 0x10000 && p < 0x7fffffff0000ull && p % 8 == 0;
    }

    Pin check_pin(std::uintptr_t base)
    {
        Pin pin;
        std::uint16_t mz = 0;
        std::uint32_t pe_offset = 0, signature = 0;
        if (!read_as(base, mz) || mz != 0x5a4d || !read_as(base + 0x3c, pe_offset) || pe_offset > 0x1000 ||
            !read_as(base + pe_offset, signature) || signature != 0x00004550)
            return pin;
        read_as(base + pe_offset + 8, pin.stamp);           // IMAGE_FILE_HEADER.TimeDateStamp
        read_as(base + pe_offset + 24 + 56, pin.image_size); // IMAGE_OPTIONAL_HEADER64.SizeOfImage
        pin.header = pin.stamp == kTimeDateStamp && pin.image_size == kSizeOfImage;
        if (!pin.header) return pin; // another build: none of its code addresses mean anything
        pin.code = same_bytes(base + kPinRva, kPinBytes, sizeof kPinBytes);
        pin.camp_travel = same_bytes(base + kCampTravelRva, kCampTravelStart, sizeof kCampTravelStart);
        pin.warp_start = same_bytes(base + kWarpStartRva, kWarpStartStart, sizeof kWarpStartStart);
        return pin;
    }

    State read_objects(std::uintptr_t client, std::uintptr_t world)
    {
        State s;
        s.client = client;
        s.world = world;
        if (plausible(client))
        {
            s.client_read = read_as(client + 0x58, s.guid) && read_as(client + 0x60, s.world_index) &&
                            read_as(client + 0x64, s.world_number) && read_as(client + 0xa00, s.flow) &&
                            read_as(client + 0xb9c, s.phase) && read_as(client + 0xa20, s.warp) &&
                            read_as(client + 0xa21, s.started) && read_as(client + 0xa22, s.arrival) &&
                            read_as(client + 0xa26, s.other_world) && read_as(client + 0xb60, s.death_asked) &&
                            read_as(client + 0xb61, s.death_waits);
        }
        if (plausible(world)) s.world_read = read_as(world + 0x1c4, s.respawn);
        return s;
    }

    State read_state(std::uintptr_t base)
    {
        std::uint64_t client = 0, world = 0, tables = 0, registry = 0;
        const bool got = read_as(base + kClientRva, client) && read_as(base + kWorldRva, world) &&
                         read_as(base + kTablesRva, tables) && read_as(base + kRegistryRva, registry);
        State s = read_objects(static_cast<std::uintptr_t>(client), static_cast<std::uintptr_t>(world));
        s.tables = static_cast<std::uintptr_t>(tables);
        s.registry = static_cast<std::uintptr_t>(registry);
        s.globals = got && plausible(s.client) && plausible(s.world) && plausible(s.tables) && plausible(s.registry);
        return s;
    }

    std::string report(std::uintptr_t base)
    {
        const Pin pin = check_pin(base);
        char text[640];
        int n = std::snprintf(text, sizeof text, "pin=%d;stamp=%x;size=%x;header=%d;code=%d;camp=%d;warp=%d", pin.all() ? 1 : 0,
                              pin.stamp, pin.image_size, pin.header ? 1 : 0, pin.code ? 1 : 0, pin.camp_travel ? 1 : 0,
                              pin.warp_start ? 1 : 0);
        std::string out(text, n > 0 ? static_cast<size_t>(n) : 0);
        if (!pin.all()) return out;
        const State s = read_state(base);
        n = std::snprintf(text, sizeof text,
                          ";globals=%d;client=%d;world=%d;guid=%u;worldname=%u,%u;flow=%x;phase=%x;warpblock=%u;started=%u;"
                          "arrival=%u;other=%u;death=%u,%u;respawn=%x",
                          s.globals ? 1 : 0, s.client_read ? 1 : 0, s.world_read ? 1 : 0, s.guid, s.world_index,
                          s.world_number, s.flow, s.phase, s.warp, s.started, s.arrival, s.other_world, s.death_asked,
                          s.death_waits, s.respawn);
        if (n > 0) out.append(text, static_cast<size_t>(n));
        return out;
    }
} // namespace sbcoop::travel
