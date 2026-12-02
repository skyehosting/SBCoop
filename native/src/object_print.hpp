// A UObject's print: the bytes of its header that stay the same for as long as the object lives, read without
// ever faulting. Lua keeps an engine object's address and print, and before touching the object again asks for
// the print once more: the same print means the same live object; anything else (a failed read, other bytes)
// means it was destroyed or freed and must not be touched. UE4SS's own :IsValid() reads the object's memory, which
// a level change frees (the 1.2.9 crashes), and its StaticFindObject cannot find spawned actors in this game.
#pragma once

#include <cstddef>
#include <cstdint>
#include <optional>
#include <string>

namespace sbcoop
{
    // UObjectBase in UE 4.26, 64-bit: vtable +0x00, ObjectFlags +0x08, InternalIndex +0x0C, ClassPrivate +0x10,
    // NamePrivate +0x18 (ComparisonIndex, Number), OuterPrivate +0x20.
    constexpr size_t kObjectHeaderSize = 0x28;

    // Lowercase hex of the header with ObjectFlags zeroed (they change while the object lives), or nothing when the
    // address is null or misaligned, the memory is not readable, or the vtable or class pointer is null.
    //
    // Why it tells: destroying a UObject renames it to None first (BeginDestroy), its destructors reset the vtable
    // pointer, and freeing the block writes the allocator's own links over its first bytes or releases the page;
    // another object made there later has another index, class, name or outer. The read goes through
    // ReadProcessMemory, so a released page is a failed read and no exception handler (UE4SS's, the game's crash
    // reporter) ever sees an access violation.
    std::optional<std::string> object_print(std::uintptr_t address);
} // namespace sbcoop
