#include "object_print.hpp"

#include "hex_text.hpp"

#define WIN32_LEAN_AND_MEAN
#define NOMINMAX
#include <windows.h>

#include <cstring>

namespace sbcoop
{
    std::optional<std::string> object_print(std::uintptr_t address)
    {
        if (address == 0 || address % 8 != 0) return std::nullopt;
        unsigned char header[kObjectHeaderSize];
        SIZE_T read = 0;
        if (!::ReadProcessMemory(::GetCurrentProcess(), reinterpret_cast<LPCVOID>(address), header, sizeof header, &read) ||
            read != sizeof header)
            return std::nullopt;
        std::uint64_t vtable = 0;
        std::uint64_t object_class = 0;
        std::memcpy(&vtable, header + 0x00, sizeof vtable);
        std::memcpy(&object_class, header + 0x10, sizeof object_class);
        if (vtable == 0 || object_class == 0) return std::nullopt;
        std::memset(header + 0x08, 0, 4); // ObjectFlags
        return hex::encode(header, sizeof header);
    }
} // namespace sbcoop
