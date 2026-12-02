#include "game_thread.hpp"

#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>

#include <cstddef>
#include <tlhelp32.h>

namespace sbcoop
{
    namespace
    {
        // The thread of this process with the earliest creation time. A thread that ends is never the first one
        // (the first one runs the engine until the process ends), and one that cannot be opened is skipped.
        uint32_t find_first_thread()
        {
            const HANDLE snapshot = ::CreateToolhelp32Snapshot(TH32CS_SNAPTHREAD, 0);
            if (snapshot == INVALID_HANDLE_VALUE) return 0;
            const DWORD process = ::GetCurrentProcessId();
            uint32_t first = 0;
            ULONGLONG first_made = ~0ULL;
            THREADENTRY32 entry{};
            entry.dwSize = sizeof(entry);
            for (BOOL more = ::Thread32First(snapshot, &entry); more; more = ::Thread32Next(snapshot, &entry))
            {
                const bool whole = entry.dwSize >= offsetof(THREADENTRY32, th32OwnerProcessID) + sizeof(entry.th32OwnerProcessID);
                if (whole && entry.th32OwnerProcessID == process)
                {
                    if (const HANDLE thread = ::OpenThread(THREAD_QUERY_LIMITED_INFORMATION, FALSE, entry.th32ThreadID))
                    {
                        FILETIME made{}, ended{}, kernel{}, user{};
                        if (::GetThreadTimes(thread, &made, &ended, &kernel, &user))
                        {
                            const ULONGLONG at = (static_cast<ULONGLONG>(made.dwHighDateTime) << 32) | made.dwLowDateTime;
                            if (at < first_made)
                            {
                                first_made = at;
                                first = entry.th32ThreadID;
                            }
                        }
                        ::CloseHandle(thread);
                    }
                }
                entry.dwSize = sizeof(entry);
            }
            ::CloseHandle(snapshot);
            return first;
        }
    } // namespace

    uint32_t game_thread_id()
    {
        static const uint32_t id = find_first_thread(); // thread-safe once (a magic static)
        return id;
    }

    bool on_game_thread()
    {
        const uint32_t id = game_thread_id();
        return id == 0 || ::GetCurrentThreadId() == id;
    }
} // namespace sbcoop
