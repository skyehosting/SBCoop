#include "sound_tap.hpp"

#include "travel_probe.hpp"

#define WIN32_LEAN_AND_MEAN
#define NOMINMAX
#include <windows.h>

#include <algorithm>
#include <array>
#include <atomic>
#include <cstdio>
#include <cstring>
#include <mutex>

namespace sbcoop::sound
{
    namespace
    {
        using PlayFn = void(__fastcall*)(void* self, float start_time);

        constexpr unsigned char kPlayStart[] = {0x48, 0x89, 0x5c, 0x24, 0x08, 0x57, 0x48, 0x81, 0xec, 0xa0, 0x00, 0x00, 0x00};

        std::atomic<PlayFn> g_original{nullptr};
        std::atomic<bool> g_installed{false};
        std::mutex g_mutex;
        // (1.2.28) The kept events, oldest at g_head: a fixed ring, so a sound in Play never allocates and a full
        // buffer drops its oldest event by moving the head, not by shifting every event down.
        std::array<Event, kMaxEvents> g_ring{};
        size_t g_head = 0, g_count = 0;
        std::vector<std::uint64_t> g_mine; // sorted
        std::atomic<std::uint64_t> g_plays{0}, g_kept{0}, g_dropped{0}, g_faults{0};

        // Plain function: __try needs no C++ objects with destructors in scope.
        bool guarded_copy(void* destination, const void* source, size_t size)
        {
            __try
            {
                std::memcpy(destination, source, size);
                return true;
            }
            __except (EXCEPTION_EXECUTE_HANDLER)
            {
                return false;
            }
        }

        template <typename T> bool at(std::uintptr_t address, T& out)
        {
            return address >= 0x10000 && guarded_copy(&out, reinterpret_cast<const void*>(address), sizeof out);
        }

        bool read_exact(std::uintptr_t address, void* out, size_t size)
        {
            SIZE_T got = 0;
            return address != 0 &&
                   ::ReadProcessMemory(::GetCurrentProcess(), reinterpret_cast<LPCVOID>(address), out, size, &got) &&
                   got == size;
        }

        bool is_mine(std::uint64_t address)
        {
            return address != 0 && std::binary_search(g_mine.begin(), g_mine.end(), address);
        }

        void record(std::uintptr_t component)
        {
            Event e;
            e.component = component;
            if (!at(component + kOwner, e.owner) || !at(component + kAttachParent, e.parent))
            {
                g_faults.fetch_add(1);
                return;
            }
            std::lock_guard lock(g_mutex);
            if (!is_mine(e.owner) && !is_mine(e.parent)) return;
            if (!at(component + kAttachSocket, e.socket_index) || !at(component + kAttachSocket + 4, e.socket_number) ||
                !at(component + kSound, e.sound) || !at(component + kAttenuation, e.attenuation) ||
                !at(component + kSoundClass, e.sound_class) || !at(component + kVolume, e.volume) ||
                !at(component + kPitch, e.pitch))
            {
                g_faults.fetch_add(1);
                return;
            }
            if (e.sound == 0) return;
            g_kept.fetch_add(1);
            if (g_count >= kMaxEvents)
            {
                g_ring[g_head] = e; // over the oldest, which is dropped
                g_head = (g_head + 1) % kMaxEvents;
                g_dropped.fetch_add(1);
                return;
            }
            g_ring[(g_head + g_count) % kMaxEvents] = e;
            ++g_count;
        }

        void __fastcall play_tap(void* self, float start_time)
        {
            g_plays.fetch_add(1);
            try
            {
                record(reinterpret_cast<std::uintptr_t>(self));
            }
            catch (...)
            {
                g_faults.fetch_add(1);
            }
            const PlayFn original = g_original.load();
            if (original) original(self, start_time);
        }

        bool swap_slot(std::uintptr_t slot, std::uintptr_t value)
        {
            DWORD old = 0;
            if (!::VirtualProtect(reinterpret_cast<void*>(slot), sizeof(void*), PAGE_READWRITE, &old)) return false;
            ::InterlockedExchangePointer(reinterpret_cast<void* volatile*>(slot), reinterpret_cast<void*>(value));
            DWORD restored = 0;
            ::VirtualProtect(reinterpret_cast<void*>(slot), sizeof(void*), old, &restored);
            return true;
        }
    } // namespace

    bool install(std::uintptr_t base, std::uintptr_t cdo, Refusal* why)
    {
        auto refuse = [why](Refusal r) {
            if (why) *why = r;
            return false;
        };
        if (g_installed.load()) return refuse(Refusal::None), true;
        if (!travel::check_pin(base).all()) return refuse(Refusal::NotPinned);
        const std::uintptr_t play = base + kPlayRva;
        const std::uintptr_t slots[] = {base + kAudioComponentVtableRva + kPlaySlot, base + kSBSoundComponentVtableRva + kPlaySlot};
        for (const std::uintptr_t slot : slots)
        {
            std::uint64_t held = 0;
            if (!read_exact(slot, &held, sizeof held) || held != play) return refuse(Refusal::SlotsDiffer);
        }
        unsigned char start[sizeof kPlayStart] = {};
        if (!read_exact(play, start, sizeof start) || std::memcmp(start, kPlayStart, sizeof start) != 0)
            return refuse(Refusal::PlayBytes);
        std::uint64_t vtable = 0;
        if (!read_exact(cdo, &vtable, sizeof vtable) || vtable != base + kAudioComponentVtableRva)
            return refuse(Refusal::ClassVtable);
        // pinned before the slots point at play_tap: a UE4SS mod restart must never unload the code they call
        HMODULE self = nullptr;
        if (!::GetModuleHandleExW(GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS | GET_MODULE_HANDLE_EX_FLAG_PIN,
                                  reinterpret_cast<LPCWSTR>(&play_tap), &self))
            return refuse(Refusal::Protect);
        g_original.store(reinterpret_cast<PlayFn>(play));
        for (const std::uintptr_t slot : slots)
            if (!swap_slot(slot, reinterpret_cast<std::uintptr_t>(&play_tap))) return refuse(Refusal::Protect);
        g_installed.store(true);
        return refuse(Refusal::None), true;
    }

    bool installed() { return g_installed.load(); }

    void set_mine(std::vector<std::uint64_t> addresses)
    {
        std::sort(addresses.begin(), addresses.end());
        std::lock_guard lock(g_mutex);
        g_mine = std::move(addresses);
    }

    std::vector<Event> take()
    {
        std::lock_guard lock(g_mutex);
        std::vector<Event> out; // (1.2.28) allocated here, on the Lua tick, never in Play; oldest first, as kept
        if (g_count == 0) return out;
        out.reserve(g_count);
        for (size_t i = 0; i < g_count; ++i) out.push_back(g_ring[(g_head + i) % kMaxEvents]);
        g_head = 0;
        g_count = 0;
        return out;
    }

    std::string stats()
    {
        char text[160];
        const int n = std::snprintf(text, sizeof text, "installed=%d;plays=%llu;mine=%llu;dropped=%llu;faults=%llu",
                                    g_installed.load() ? 1 : 0, static_cast<unsigned long long>(g_plays.load()),
                                    static_cast<unsigned long long>(g_kept.load()),
                                    static_cast<unsigned long long>(g_dropped.load()),
                                    static_cast<unsigned long long>(g_faults.load()));
        return std::string(text, n > 0 ? static_cast<size_t>(n) : 0);
    }

    void record_for_test(std::uintptr_t component)
    {
        record(component);
    }
} // namespace sbcoop::sound
