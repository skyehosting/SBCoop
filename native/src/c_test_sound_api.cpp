// Tests only: sound sharing's sending side (sound_tap.hpp) for tests/test_sound_tap.py: the install checks against a
// crafted image, and the per-sound reads on the test's own component memory.
#include "sound_tap.hpp"

#include <cstdint>
#include <cstdio>
#include <cstring>
#include <string>
#include <vector>

extern "C"
{
    // install's refusal for the module image at `base` with the default AudioComponent at `cdo` (0: installed). A test
    // image never passes the pin's code checks with a real game function behind it, so this stays a check of refusals
    // unless the test lays out every byte.
    __declspec(dllexport) int sbcoop_c_sound_install(uint64_t base, uint64_t cdo)
    {
        sbcoop::sound::Refusal why = sbcoop::sound::Refusal::None;
        const bool ok = sbcoop::sound::install(static_cast<std::uintptr_t>(base), static_cast<std::uintptr_t>(cdo), &why);
        return ok ? 0 : static_cast<int>(why);
    }

    __declspec(dllexport) void sbcoop_c_sound_set_mine(const uint64_t* addresses, int count)
    {
        std::vector<std::uint64_t> list;
        for (int i = 0; i < count && addresses; ++i) list.push_back(addresses[i]);
        sbcoop::sound::set_mine(std::move(list));
    }

    __declspec(dllexport) void sbcoop_c_sound_record(uint64_t component)
    {
        sbcoop::sound::record_for_test(static_cast<std::uintptr_t>(component));
    }

    // The kept events as "sound:attenuation:class:owner:parent:socketIndex:socketNumber:volume:pitch;..." (SBSound_Take),
    // its length, or -1.
    __declspec(dllexport) int sbcoop_c_sound_take(char* out, int capacity)
    {
        std::string text;
        char line[256];
        for (const auto& e : sbcoop::sound::take())
        {
            const int n = std::snprintf(line, sizeof line, "%llu:%llu:%llu:%llu:%llu:%u:%u:%.3f:%.3f;",
                                        static_cast<unsigned long long>(e.sound), static_cast<unsigned long long>(e.attenuation),
                                        static_cast<unsigned long long>(e.sound_class), static_cast<unsigned long long>(e.owner),
                                        static_cast<unsigned long long>(e.parent), e.socket_index, e.socket_number,
                                        double(e.volume), double(e.pitch));
            if (n > 0) text.append(line, static_cast<size_t>(n));
        }
        if (!out || capacity <= static_cast<int>(text.size())) return -1;
        std::memcpy(out, text.c_str(), text.size() + 1);
        return static_cast<int>(text.size());
    }
}
