// Which thread is the game thread. UE4SS 3.0.1's ExecuteInGameThread runs its callback inside the next ProcessEvent
// call, on whichever thread makes that call, and in Stellar Blade animation workers make some (a TaskGraph worker
// evaluating an animation blueprint: the 1.2.3 freeze record caught the mod's tick there). Engine work from such a
// thread is unsafe, so the mod's tick asks on_game_thread() first (SBNet_OnGameThread) and does nothing elsewhere.
// The freezes themselves were UE4SS's lock against the animation workers (Lua AnimationThreading, 1.2.5).
//
// In UE4 on Windows the engine loop runs on the process's first thread (WinMain calls GuardedMain, which ticks the
// engine on it until the game exits), so the game thread is the thread made first.
#pragma once

#include <cstdint>

namespace sbcoop
{
    // The id of this process's first thread: found once, on the first call. 0 when it cannot be found.
    uint32_t game_thread_id();

    // Whether the calling thread is the game thread. True when it cannot be told, which is what every tick did
    // before this check.
    bool on_game_thread();
} // namespace sbcoop
