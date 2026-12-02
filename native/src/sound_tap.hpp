// Sound sharing, the sending side (1.2.24): notes each sound the game starts on YOUR character (footsteps, swings,
// voice), already resolved by the game for your outfit, the ground and the move, so the other players' games can play
// the same sound file on their copy of you.
//
// How: every sound Stellar Blade plays for Eve goes through an audio component's Play (UAudioComponent::Play; the
// game's USBSoundComponent shares it). Both classes' vtables hold it in one slot; the tap swaps that slot's pointer for
// its own function, which reads a few fields of the component, keeps them when the component belongs to you (its owner
// or its attach parent is one of the addresses Lua gave), and calls the game's own Play. Only a data pointer changes;
// no game code is patched. Facts from the research of 2026-12-01 (.toolkit/plans/sound-sync-research.md; another
// project's reverse-engineering notes, none of its code), all checked against the running exe before anything is
// touched: the build pin (travel_probe), both vtable slots holding the same function, its first bytes, and the
// component class's own vtable (the default AudioComponent object's first pointer) being the expected one.
// Fields are read with guarded copies: a wrong address is a skipped sound, never a fault in the game.
#pragma once

#include <cstdint>
#include <string>
#include <vector>

namespace sbcoop::sound
{
    // Build 26123051 RVAs (image base 0x140000000).
    constexpr std::uint32_t kAudioComponentVtableRva = 0x63dadb0;
    constexpr std::uint32_t kSBSoundComponentVtableRva = 0x5d078d8;
    constexpr std::uint32_t kPlaySlot = 0x570;        // UAudioComponent::Play(float StartTime)
    constexpr std::uint32_t kPlayRva = 0x40925f0;
    // UAudioComponent / USceneComponent / UActorComponent fields in this build
    constexpr std::uint32_t kOwner = 0xb0;
    constexpr std::uint32_t kAttachParent = 0xd8;
    constexpr std::uint32_t kAttachSocket = 0xe0;     // FName: ComparisonIndex, Number
    constexpr std::uint32_t kSound = 0x260;
    constexpr std::uint32_t kSoundClass = 0x278;
    constexpr std::uint32_t kVolume = 0x2a4;
    constexpr std::uint32_t kPitch = 0x2c0;
    constexpr std::uint32_t kAttenuation = 0x2d0;

    struct Event
    {
        std::uint64_t component = 0, owner = 0, parent = 0, sound = 0, attenuation = 0, sound_class = 0;
        std::uint32_t socket_index = 0, socket_number = 0;
        float volume = 1.0f, pitch = 1.0f;
    };

    // Why install() refused (or None once it is in).
    enum class Refusal : int
    {
        None = 0,
        NotPinned = 1,      // another build of the game
        SlotsDiffer = 2,    // the two vtable slots do not hold the expected Play
        PlayBytes = 3,      // Play does not start with the expected bytes
        ClassVtable = 4,    // the default AudioComponent's vtable is not the expected one
        Protect = 5,        // the slot's page could not be made writable
    };

    // Installs the tap in the module at `base` (the game's exe). `cdo` is the address of the default AudioComponent
    // object (UE4SS: StaticFindObject("/Script/Engine.Default__AudioComponent")), whose vtable must be the expected one.
    // Idempotent: true when already in.
    bool install(std::uintptr_t base, std::uintptr_t cdo, Refusal* why);
    bool installed();

    // The addresses that are you: your character and its parts. A sound counts when its owner or attach parent is one.
    void set_mine(std::vector<std::uint64_t> addresses);

    // The events kept since the last take (at most kMaxEvents; older ones are dropped, counted).
    std::vector<Event> take();
    constexpr size_t kMaxEvents = 256;

    // "plays=..;mine=..;dropped=..;faults=.." since install.
    std::string stats();

    // Tests: records what the tap would for a component at `component` (the same reads and checks as in the game).
    void record_for_test(std::uintptr_t component);
} // namespace sbcoop::sound
