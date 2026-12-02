#include "freeze_recorder.hpp"

#include "record_file.hpp"

#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>
#include <winternl.h>
// after windows.h:
#include <psapi.h>
#include <tlhelp32.h>

#include <algorithm>
#include <cerrno>
#include <chrono>
#include <cstdarg>
#include <cstdio>
#include <cstring>
#include <string>

extern "C" IMAGE_DOS_HEADER __ImageBase; // this DLL

namespace sbcoop
{
    namespace
    {
        constexpr size_t kStackBytes = 256 * 1024; // of the game thread's stack, from rsp up
        constexpr size_t kMaxFrames = 96;          // return address candidates reported
        constexpr size_t kMaxModules = 512;
        constexpr size_t kMaxThreads = 512;
        constexpr size_t kNameChars = 48;
        constexpr const char* kRecordStart = "==== SBCoop freeze record ====";
        constexpr const char* kRecordEnd = "==== end of the freeze record ====";

        // Plain functions so __try can be used (no C++ objects with destructors in scope).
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

        // the file writer and its text helpers (record_file.hpp since 1.3.0: the performance recorder writes the same way)
        using record::narrow;
        using record::printable;
        using record::RecordFile;
        using record::thread_name;
        using record::to_wide;

        // Milliseconds as seconds: "5.0" (tenths, truncated) or "5.312" (thousandths).
        void seconds(int64_t ms, bool thousandths, char* out, size_t room)
        {
            if (ms < 0) ms = 0;
            if (thousandths)
                std::snprintf(out, room, "%lld.%03lld", static_cast<long long>(ms / 1000), static_cast<long long>(ms % 1000));
            else
                std::snprintf(out, room, "%lld.%lld", static_cast<long long>(ms / 1000), static_cast<long long>(ms % 1000 / 100));
        }

        // One loaded module: its image and the executable sections in it.
        struct Module
        {
            uintptr_t base;
            uintptr_t end;
            uintptr_t code_begin[4];
            uintptr_t code_end[4];
            int code_ranges;
            char name[kNameChars];
        };

        // The modules loaded at the moment of a record, in fixed arrays (EnumProcessModules reads the loader's list
        // the way it reads another process's, so it takes no loader lock), sorted by base for lookups.
        class ModuleTable
        {
          public:
            void fill()
            {
                m_count = 0;
                const HANDLE self = ::GetCurrentProcess();
                DWORD needed = 0;
                bool listed_ok = false; // the list can change under it (a module loading): try again
                for (int attempt = 0; attempt < 3 && !listed_ok; ++attempt)
                    listed_ok = ::EnumProcessModules(self, m_handles, sizeof(m_handles), &needed) != 0;
                if (!listed_ok) return;
                const size_t listed = std::min<size_t>(needed / sizeof(HMODULE), kMaxModules);
                for (size_t i = 0; i < listed; ++i)
                {
                    MODULEINFO info{};
                    if (!::GetModuleInformation(self, m_handles[i], &info, sizeof(info))) continue;
                    Module& m = m_modules[m_count];
                    m.base = reinterpret_cast<uintptr_t>(info.lpBaseOfDll);
                    m.end = m.base + info.SizeOfImage;
                    wchar_t wide[kNameChars];
                    const DWORD length = ::GetModuleBaseNameW(self, m_handles[i], wide, static_cast<DWORD>(kNameChars));
                    narrow(wide, length, m.name, sizeof(m.name));
                    if (!m.name[0]) std::snprintf(m.name, sizeof(m.name), "module@%llx", static_cast<unsigned long long>(m.base));
                    read_code_ranges(m);
                    ++m_count;
                }
                std::sort(m_modules, m_modules + m_count, [](const Module& a, const Module& b) { return a.base < b.base; });
            }

            const Module* find(uintptr_t address) const
            {
                const Module* end = m_modules + m_count;
                const Module* after =
                    std::upper_bound(m_modules, end, address, [](uintptr_t a, const Module& m) { return a < m.base; });
                if (after == m_modules) return nullptr;
                const Module* m = after - 1;
                return address < m->end ? m : nullptr;
            }

            // The executable section of `m` holding `address`: its start, or 0.
            static uintptr_t code_start(const Module& m, uintptr_t address)
            {
                for (int i = 0; i < m.code_ranges; ++i)
                    if (address >= m.code_begin[i] && address < m.code_end[i]) return m.code_begin[i];
                return 0;
            }

            bool in_code(uintptr_t address) const
            {
                const Module* m = find(address);
                return m && code_start(*m, address) != 0;
            }

            // "name+0x1a2b", or the bare address when no module holds it.
            void describe(uintptr_t address, char* out, size_t room) const
            {
                if (const Module* m = find(address))
                    std::snprintf(out, room, "%s+0x%llx", m->name, static_cast<unsigned long long>(address - m->base));
                else
                    std::snprintf(out, room, "0x%016llx", static_cast<unsigned long long>(address));
            }

          private:
            // The executable sections from the image's own headers (the whole image when they cannot be read).
            static void read_code_ranges(Module& m)
            {
                m.code_ranges = 0;
                IMAGE_DOS_HEADER dos{};
                IMAGE_NT_HEADERS64 nt{};
                const bool headers = guarded_copy(&dos, reinterpret_cast<const void*>(m.base), sizeof(dos)) &&
                                     dos.e_magic == IMAGE_DOS_SIGNATURE && dos.e_lfanew > 0 &&
                                     m.base + dos.e_lfanew + sizeof(nt) <= m.end &&
                                     guarded_copy(&nt, reinterpret_cast<const void*>(m.base + dos.e_lfanew), sizeof(nt)) &&
                                     nt.Signature == IMAGE_NT_SIGNATURE;
                if (headers)
                {
                    const uintptr_t sections = m.base + dos.e_lfanew + offsetof(IMAGE_NT_HEADERS64, OptionalHeader) +
                                               nt.FileHeader.SizeOfOptionalHeader;
                    for (WORD i = 0; i < nt.FileHeader.NumberOfSections && i < 96; ++i)
                    {
                        IMAGE_SECTION_HEADER s{};
                        if (!guarded_copy(&s, reinterpret_cast<const void*>(sections + i * sizeof(s)), sizeof(s))) break;
                        if (!(s.Characteristics & IMAGE_SCN_MEM_EXECUTE)) continue;
                        const uintptr_t begin = m.base + s.VirtualAddress;
                        const uintptr_t end = std::min<uintptr_t>(m.end, begin + std::max<DWORD>(s.Misc.VirtualSize, s.SizeOfRawData));
                        if (begin >= end) continue;
                        if (m.code_ranges < 4)
                        {
                            m.code_begin[m.code_ranges] = begin;
                            m.code_end[m.code_ranges] = end;
                            ++m.code_ranges;
                        }
                        else
                        {
                            m.code_begin[3] = std::min(m.code_begin[3], begin);
                            m.code_end[3] = std::max(m.code_end[3], end);
                        }
                    }
                }
                if (m.code_ranges == 0)
                {
                    m.code_begin[0] = m.base;
                    m.code_end[0] = m.end;
                    m.code_ranges = 1;
                }
            }

            HMODULE m_handles[kMaxModules];
            Module m_modules[kMaxModules];
            size_t m_count = 0;
        };

        // The length of the call r/m64 (FF /2) at p, with its ModRM, SIB and displacement, when `room` bytes are known
        // to follow p; 0 when p is no such call.
        int indirect_call_length(const uint8_t* p, int room)
        {
            if (room < 2 || p[0] != 0xFF) return 0;
            const uint8_t modrm = p[1];
            if (((modrm >> 3) & 7) != 2) return 0;
            const int mod = modrm >> 6, rm = modrm & 7;
            if (mod == 3) return 2; // call reg
            int length = 2;
            if (rm == 4)
            {
                if (room < 3) return 0;
                length = 3; // SIB
                if (mod == 0 && (p[2] & 7) == 5) return length + 4;
            }
            else if (mod == 0 && rm == 5)
                return 6; // call [rip+disp32]: imports, CFG dispatch
            if (mod == 1) return length + 1;
            if (mod == 2) return length + 4;
            return length;
        }

        // Whether `address` (in executable code that starts at code_begin) directly follows a call instruction: what a
        // return address does. A direct call must also aim at code.
        bool follows_call(uintptr_t address, uintptr_t code_begin, const ModuleTable& modules)
        {
            if (address - code_begin < 7) return false;
            uint8_t b[7];
            if (!guarded_copy(b, reinterpret_cast<const void*>(address - 7), sizeof(b))) return false;
            if (b[2] == 0xE8) // call rel32
            {
                int32_t rel = 0;
                std::memcpy(&rel, b + 3, sizeof(rel));
                if (modules.in_code(address + static_cast<intptr_t>(rel))) return true;
            }
            for (int length = 2; length <= 7; ++length)
                if (indirect_call_length(b + 7 - length, length) == length) return true;
            return false;
        }

        // What a record knows of the game thread: its registers and a copy of its stack.
        struct GameThreadView
        {
            CONTEXT context;
            bool context_ok;
            const char* failed; // the step that failed, or nullptr
            DWORD error;
            uintptr_t rsp;
            size_t stack_bytes;
        };

        // Suspends the game thread only for its registers and the copy of its stack (no lock, no allocation in between).
        void capture_game_thread(HANDLE thread, uint64_t* stack, GameThreadView& view)
        {
            if (::SuspendThread(thread) == static_cast<DWORD>(-1))
            {
                view.failed = "SuspendThread";
                view.error = ::GetLastError();
                return;
            }
            view.context.ContextFlags = CONTEXT_CONTROL | CONTEXT_INTEGER;
            if (::GetThreadContext(thread, &view.context))
            {
                view.context_ok = true;
                view.rsp = static_cast<uintptr_t>(view.context.Rsp);
                MEMORY_BASIC_INFORMATION region{};
                if (::VirtualQuery(reinterpret_cast<const void*>(view.rsp), &region, sizeof(region)) && region.State == MEM_COMMIT)
                {
                    const uintptr_t top = reinterpret_cast<uintptr_t>(region.BaseAddress) + region.RegionSize;
                    const size_t bytes = std::min<size_t>(top - view.rsp, kStackBytes) & ~static_cast<size_t>(7);
                    if (guarded_copy(stack, reinterpret_cast<const void*>(view.rsp), bytes))
                        view.stack_bytes = bytes;
                    else
                        view.failed = "reading the stack";
                }
                else
                    view.failed = "VirtualQuery of the stack";
            }
            else
            {
                view.failed = "GetThreadContext";
                view.error = ::GetLastError();
            }
            ::ResumeThread(thread);
        }

        // Another thread of the process: its name and where it is (suspended only for GetThreadContext).
        struct OtherThread
        {
            uint32_t id;
            bool rip_ok;
            uint64_t rip;
            char name[kNameChars];
        };

        void look_at(OtherThread& t)
        {
            t.rip_ok = false;
            t.name[0] = 0;
            const HANDLE thread =
                ::OpenThread(THREAD_SUSPEND_RESUME | THREAD_GET_CONTEXT | THREAD_QUERY_LIMITED_INFORMATION, FALSE, t.id);
            if (!thread) return;
            thread_name(thread, t.name, sizeof(t.name));
            if (::SuspendThread(thread) != static_cast<DWORD>(-1))
            {
                CONTEXT context;
                context.ContextFlags = CONTEXT_CONTROL;
                if (::GetThreadContext(thread, &context))
                {
                    t.rip = context.Rip;
                    t.rip_ok = true;
                }
                ::ResumeThread(thread);
            }
            ::CloseHandle(thread);
        }

        // Every thread of this process but the two skipped (the watchdog, the game thread), at most `room` of them
        // looked at; `total` counts them all.
        size_t capture_other_threads(OtherThread* out, size_t room, DWORD skip_a, DWORD skip_b, size_t& total)
        {
            total = 0;
            const HANDLE snapshot = ::CreateToolhelp32Snapshot(TH32CS_SNAPTHREAD, 0);
            if (snapshot == INVALID_HANDLE_VALUE) return 0;
            const DWORD process = ::GetCurrentProcessId();
            size_t n = 0;
            THREADENTRY32 entry{};
            entry.dwSize = sizeof(entry);
            for (BOOL more = ::Thread32First(snapshot, &entry); more; more = ::Thread32Next(snapshot, &entry))
            {
                const bool whole = entry.dwSize >= offsetof(THREADENTRY32, th32OwnerProcessID) + sizeof(entry.th32OwnerProcessID);
                if (whole && entry.th32OwnerProcessID == process && entry.th32ThreadID != skip_a && entry.th32ThreadID != skip_b)
                {
                    ++total;
                    if (n < room)
                    {
                        out[n].id = entry.th32ThreadID;
                        look_at(out[n]);
                        ++n;
                    }
                }
                entry.dwSize = sizeof(entry);
            }
            ::CloseHandle(snapshot);
            return n;
        }

        // This DLL stays loaded for the rest of the process: the watchdog runs its code, and Lua's package.loadlib
        // would free it when UE4SS restarts the mods.
        void pin_this_dll()
        {
            HMODULE self = nullptr;
            ::GetModuleHandleExW(GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS | GET_MODULE_HANDLE_EX_FLAG_PIN,
                                 reinterpret_cast<LPCWSTR>(&__ImageBase), &self);
        }

        DWORD image_stamp()
        {
            const auto* dos = &__ImageBase;
            const auto* nt = reinterpret_cast<const IMAGE_NT_HEADERS64*>(reinterpret_cast<const char*>(dos) + dos->e_lfanew);
            return nt->FileHeader.TimeDateStamp;
        }
    } // namespace

    // Everything the record path uses, allocated by start(): it allocates nothing itself.
    struct FreezeRecorder::Scratch
    {
        wchar_t file_name[256];
        UNICODE_STRING name;
        char about[200];
        Step steps[kSteps];
        uint64_t stack[kStackBytes / 8];
        OtherThread threads[kMaxThreads];
        ModuleTable modules;
    };

    FreezeRecorder::FreezeRecorder(Clock clock, int check_every_ms) : m_clock(std::move(clock)), m_check_every_ms(check_every_ms)
    {
    }

    FreezeRecorder::~FreezeRecorder()
    {
        m_stop.store(true);
        if (m_wake) ::SetEvent(static_cast<HANDLE>(m_wake));
        if (m_thread.joinable()) m_thread.join();
        if (m_wake) ::CloseHandle(static_cast<HANDLE>(m_wake));
        if (m_watched) ::CloseHandle(static_cast<HANDLE>(m_watched));
        if (m_folder) ::CloseHandle(static_cast<HANDLE>(m_folder));
    }

    int64_t FreezeRecorder::steady_ms()
    {
        return std::chrono::duration_cast<std::chrono::milliseconds>(std::chrono::steady_clock::now().time_since_epoch()).count();
    }

    uint64_t FreezeRecorder::records() const { return m_records.load(); }

    bool FreezeRecorder::start(std::string_view path, std::string_view about)
    {
        std::lock_guard lock(m_start_mutex);
        if (m_running) return true;
        std::unique_ptr<Scratch> scratch;
        std::wstring where;
        try
        {
            const std::wstring wide = to_wide(path);
            const size_t cut = wide.find_last_of(L"\\/");
            const std::wstring name = cut == std::wstring::npos ? wide : wide.substr(cut + 1);
            // the folder keeps its separator: "C:\" stays the root of C:, not C:'s current folder
            where = cut == std::wstring::npos ? std::wstring(L".") : wide.substr(0, cut + 1);
            if (name.empty() || name.size() > 255 || name == L"." || name == L".." ||
                name.find_first_of(L":*?\"<>|") != std::wstring::npos)
                return false;
            scratch = std::make_unique<Scratch>();
            std::memcpy(scratch->file_name, name.data(), name.size() * sizeof(wchar_t));
            scratch->name.Buffer = scratch->file_name;
            scratch->name.Length = static_cast<USHORT>(name.size() * sizeof(wchar_t));
            scratch->name.MaximumLength = static_cast<USHORT>(sizeof(scratch->file_name));
            char clean[128];
            printable(about, clean, sizeof(clean));
            std::snprintf(scratch->about, sizeof(scratch->about), "%s (image stamp %08lx)", clean, image_stamp());
        }
        catch (...)
        {
            return false; // out of memory: nothing was kept
        }
        const HANDLE folder = ::CreateFileW(where.c_str(), FILE_LIST_DIRECTORY | FILE_TRAVERSE | SYNCHRONIZE,
                                            FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, nullptr, OPEN_EXISTING,
                                            FILE_FLAG_BACKUP_SEMANTICS, nullptr);
        if (folder == INVALID_HANDLE_VALUE) return false;
        const HANDLE wake = ::CreateEventW(nullptr, TRUE, FALSE, nullptr);
        if (!wake)
        {
            ::CloseHandle(folder);
            return false;
        }
        m_folder = folder;
        m_wake = wake;
        m_scratch = std::move(scratch);
        m_stop.store(false);
        try
        {
            m_thread = std::thread([this] {
                try
                {
                    run();
                }
                catch (...) // never out of the thread: that would end the game
                {
                }
            });
        }
        catch (...)
        {
            ::CloseHandle(folder);
            ::CloseHandle(wake);
            m_folder = m_wake = nullptr;
            m_scratch.reset();
            return false;
        }
        pin_this_dll();
        m_running = true;
        return true;
    }

    void FreezeRecorder::beat(std::string_view step)
    {
        const int64_t now = m_clock();
        const uint32_t thread = ::GetCurrentThreadId();
        size_t n = std::min(step.size(), kStepChars);
        if (n > 0)
            if (const void* nul = std::memchr(step.data(), 0, n)) n = static_cast<size_t>(static_cast<const char*>(nul) - step.data());
        {
            std::lock_guard lock(m_steps_mutex);
            Step& slot = m_steps[m_next_step];
            m_next_step = (m_next_step + 1) % kSteps;
            if (m_steps_kept < kSteps) ++m_steps_kept;
            if (n > 0) std::memcpy(slot.text, step.data(), n);
            slot.text[n] = 0;
            slot.at_ms = now;
            slot.thread = thread;
        }
        // the watchdog reads the count first: when it sees a beat, the time and the thread are already there
        const int64_t previous = m_last_ms.exchange(now);
        m_game_thread.store(thread);
        if (m_beats.fetch_add(1) > 0 && now - previous >= kStallMs) m_back_after_ms.store(now - previous);
    }

    void FreezeRecorder::run()
    {
        // The C runtime makes this thread's own data (errno lives there) when it first needs it: now, not during a
        // freeze. This DLL's C runtime is its own (/MT), and nothing in it changes the locale, so printing never
        // touches locale data later.
        errno = 0;
        char warm[64];
        std::snprintf(warm, sizeof(warm), "%s %d %u %ld %lu %lld %llx %zu %.*s", "a", 1, 2u, 3l, 4ul, 5ll, 6ull, size_t(7), 1, "b");
        while (::WaitForSingleObject(static_cast<HANDLE>(m_wake), static_cast<DWORD>(m_check_every_ms)) == WAIT_TIMEOUT)
        {
            if (m_stop.load()) break;
            check();
        }
    }

    void FreezeRecorder::watch_thread(uint32_t id)
    {
        if (id == m_watched_id) return;
        if (m_watched) ::CloseHandle(static_cast<HANDLE>(m_watched));
        m_watched_id = id;
        m_watched = ::OpenThread(SYNCHRONIZE | THREAD_SUSPEND_RESUME | THREAD_GET_CONTEXT | THREAD_QUERY_LIMITED_INFORMATION,
                                 FALSE, id);
        m_watch_error = m_watched ? 0 : ::GetLastError();
    }

    bool FreezeRecorder::game_thread_alive() const
    {
        if (!m_watched) return m_watch_error != ERROR_INVALID_PARAMETER; // no such thread any more
        return ::WaitForSingleObject(static_cast<HANDLE>(m_watched), 0) == WAIT_TIMEOUT;
    }

    void FreezeRecorder::check()
    {
        const uint64_t beats = m_beats.load();
        if (beats == 0) return; // the watch starts with the first beat
        watch_thread(m_game_thread.load());
        if (m_stall_beats != 0)
        {
            if (beats == m_stall_beats) return; // still stalled: one record per stall
            if (m_stall_recorded) came_back(m_back_after_ms.load());
            m_stall_beats = 0;
            m_stall_recorded = false;
            return;
        }
        const int64_t now = m_clock();
        const int64_t last = m_last_ms.load();
        if (now - last < kStallMs) return;
        m_stall_beats = beats;
        m_stall_recorded = game_thread_alive() && record(now, last);
    }

    size_t FreezeRecorder::take_steps(Step* out)
    {
        // Only tried: a beat holds the lock for a copy of 64 bytes, so failing for 200 ms means its thread was
        // suspended inside beat() by someone else.
        for (int attempt = 0; attempt < 200; ++attempt)
        {
            if (m_steps_mutex.try_lock())
            {
                const size_t n = m_steps_kept;
                for (size_t i = 0; i < n; ++i) out[i] = m_steps[(m_next_step + kSteps - 1 - i) % kSteps]; // newest first
                m_steps_mutex.unlock();
                return n;
            }
            ::Sleep(1);
        }
        return 0;
    }

    bool FreezeRecorder::record(int64_t now, int64_t last)
    {
        Scratch& s = *m_scratch;
        // 1. what was gathered while no thread is suspended: the steps (beat()'s lock), the names
        const size_t steps = take_steps(s.steps);
        const HANDLE game = static_cast<HANDLE>(m_watched);
        char game_name[kNameChars];
        thread_name(game, game_name, sizeof(game_name));
        // 2. the game thread, suspended for its registers and its stack; then each other thread, for its rip
        GameThreadView view{};
        if (game)
            capture_game_thread(game, s.stack, view);
        else
        {
            view.failed = "OpenThread";
            view.error = m_watch_error;
        }
        size_t total = 0;
        const size_t others = capture_other_threads(s.threads, kMaxThreads, ::GetCurrentThreadId(), m_watched_id, total);
        // 3. every thread runs again: the modules, then the file
        s.modules.fill();

        RecordFile file(static_cast<HANDLE>(m_folder), s.name, kMaxFileBytes);
        if (!file.open(RecordFile::Open::StartOverBig)) return false;
        char a[96], b[96], text[kStepChars + 1];
        file.line("%s", kRecordStart);
        file.line("%s", s.about);
        SYSTEMTIME t{};
        ::GetLocalTime(&t);
        file.line("local time %04u-%02u-%02u %02u:%02u:%02u", t.wYear, t.wMonth, t.wDay, t.wHour, t.wMinute, t.wSecond);
        seconds(now - last, false, a, sizeof(a));
        file.line("the game thread sent no beat for %s s", a);
        if (steps > 0)
        {
            printable(s.steps[0].text, text, sizeof(text));
            file.line("last step: %s", text);
        }
        else
            file.line("last step: (unknown: the step ring stayed busy)");
        file.line("steps, newest first (the last %u kept; seconds before this record):", static_cast<unsigned>(kSteps));
        for (size_t i = 0; i < steps; ++i)
        {
            const Step& step = s.steps[i];
            printable(step.text, text, sizeof(text));
            seconds(now - step.at_ms, true, a, sizeof(a));
            if (step.thread != m_watched_id)
                file.line("  %8s  %s  (from thread %lu)", a, text, static_cast<unsigned long>(step.thread));
            else
                file.line("  %8s  %s", a, text);
        }

        if (game_name[0])
            file.line("game thread %lu \"%s\":", static_cast<unsigned long>(m_watched_id), game_name);
        else
            file.line("game thread %lu:", static_cast<unsigned long>(m_watched_id));
        if (view.failed) file.line("  could not look at all of it: %s failed (error %lu)", view.failed, view.error);
        if (view.context_ok)
        {
            const CONTEXT& c = view.context;
            s.modules.describe(c.Rip, a, sizeof(a));
            file.line("  rip %s (rsp 0x%016llx)", a, static_cast<unsigned long long>(c.Rsp));
            file.line("  rax %016llx rbx %016llx rcx %016llx rdx %016llx rsi %016llx rdi %016llx rbp %016llx", c.Rax, c.Rbx,
                      c.Rcx, c.Rdx, c.Rsi, c.Rdi, c.Rbp);
            file.line("  r8  %016llx r9  %016llx r10 %016llx r11 %016llx r12 %016llx r13 %016llx r14 %016llx r15 %016llx", c.R8,
                      c.R9, c.R10, c.R11, c.R12, c.R13, c.R14, c.R15);
            file.line("  return address candidates on its stack, from rsp up (%zu bytes looked at):", view.stack_bytes);
            size_t frames = 0;
            for (size_t i = 0; i < view.stack_bytes / 8 && frames < kMaxFrames; ++i)
            {
                const uintptr_t value = static_cast<uintptr_t>(s.stack[i]);
                const Module* m = s.modules.find(value);
                const uintptr_t code = m ? ModuleTable::code_start(*m, value) : 0;
                if (!code || !follows_call(value, code, s.modules)) continue;
                s.modules.describe(value, b, sizeof(b));
                file.line("    rsp+0x%04zx  %s", i * 8, b);
                ++frames;
            }
            if (frames == 0) file.line("    (none found)");
        }

        file.line("other threads (%zu; id \"name\": rip):", total);
        for (size_t i = 0; i < others; ++i)
        {
            const OtherThread& o = s.threads[i];
            if (o.rip_ok)
                s.modules.describe(o.rip, a, sizeof(a));
            else
                std::snprintf(a, sizeof(a), "(could not look at it)");
            if (o.name[0])
                file.line("  %lu \"%s\": %s", static_cast<unsigned long>(o.id), o.name, a);
            else
                file.line("  %lu: %s", static_cast<unsigned long>(o.id), a);
        }
        if (total > others) file.line("  ... and %zu more", total - others);
        file.line("%s", kRecordEnd);
        if (!file.close()) return false;
        m_records.fetch_add(1);
        return true;
    }

    void FreezeRecorder::came_back(int64_t after_ms)
    {
        RecordFile file(static_cast<HANDLE>(m_folder), m_scratch->name);
        if (!file.open(RecordFile::Open::Append)) return; // never emptied here: the record this line belongs to is in it
        char a[48];
        seconds(after_ms, false, a, sizeof(a));
        file.line("the game thread came back after %s s", a);
        file.close();
    }
} // namespace sbcoop
