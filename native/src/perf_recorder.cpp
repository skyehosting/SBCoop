#include "perf_recorder.hpp"

#include "record_file.hpp"

#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>
// after windows.h:
#include <intrin.h>
#include <psapi.h>
#include <tlhelp32.h>

#include <algorithm>
#include <cstdarg>
#include <cstdio>
#include <cstring>
#include <vector>

extern "C" IMAGE_DOS_HEADER __ImageBase; // this DLL

namespace sbcoop
{
    namespace
    {
        using record::RecordFile;

        constexpr size_t kWindowFrames = 4096; // frames of one second kept for its percentiles (the rest only counted)
        constexpr size_t kNotesPerHitch = 3;
        constexpr size_t kNameChars = 48;
        constexpr size_t kLineRoom = 640 + 2; // RecordFile::line's longest line and its CRLF
        constexpr size_t kCapLineRoom = 160;  // the cap's own last line
        constexpr const char* kSectionNames[PerfRecorder::kSections] = {"tick", "send",  "copies", "enemies",
                                                                        "build", "other", "s7",     "s8"};
        constexpr uint64_t kMiB = 1024 * 1024;

        int64_t qpc()
        {
            LARGE_INTEGER now{};
            ::QueryPerformanceCounter(&now);
            return now.QuadPart;
        }

        int64_t qpf()
        {
            LARGE_INTEGER frequency{};
            ::QueryPerformanceFrequency(&frequency);
            return frequency.QuadPart;
        }

        // The writer thread runs this DLL's code: it stays loaded for the rest of the process (as the freeze recorder's
        // watchdog does; Lua's package.loadlib would free it when UE4SS restarts the mods).
        void pin_this_dll()
        {
            HMODULE self = nullptr;
            ::GetModuleHandleExW(GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS | GET_MODULE_HANDLE_EX_FLAG_PIN,
                                 reinterpret_cast<LPCWSTR>(&__ImageBase), &self);
        }

        // A thread whose CPU share each summary line reports (QueryThreadCycleTime on a handle opened once).
        struct ThreadWatch
        {
            HANDLE handle = nullptr;
            uint64_t cycles = 0;
            int64_t since = 0; // the real QPC its cycles were read at
            char name[kNameChars] = {};

            void watch(HANDLE thread, int64_t now)
            {
                handle = thread;
                ULONG64 c = 0;
                ::QueryThreadCycleTime(thread, &c);
                cycles = c;
                since = now;
            }

            // Its busy share of one core since the last read, in percent; -1 when it is not watched.
            int busy(int64_t now, double tsc_per_tick)
            {
                if (!handle || tsc_per_tick <= 0 || now <= since) return -1;
                ULONG64 c = 0;
                if (!::QueryThreadCycleTime(handle, &c)) return -1;
                const double share = static_cast<double>(c - cycles) / (tsc_per_tick * static_cast<double>(now - since));
                cycles = c;
                since = now;
                return static_cast<int>(share * 100.0 + 0.5);
            }

            ~ThreadWatch()
            {
                if (handle) ::CloseHandle(handle);
            }
        };

        // "12%" or "-"
        void percent(int value, char* out, size_t room)
        {
            if (value < 0)
                std::snprintf(out, room, "-");
            else
                std::snprintf(out, room, "%d%%", value);
        }
    } // namespace

    // Everything the writer thread uses, made by start(): the file, the second being gathered, the hitches in it.
    struct PerfRecorder::Writer
    {
        struct Hitch
        {
            FrameSlot frame;
            double median_ms;
            size_t notes;
            char note[kNotesPerHitch][kNoteChars + 1];
        };
        struct Sample
        {
            int64_t real;     // QPC
            uint64_t tsc;     // __rdtsc
            uint32_t faults;  // PageFaultCount (wraps; differences are taken in 32 bits)
            uint64_t read_bytes;
        };

        ~Writer()
        {
            file.reset();
            if (folder) ::CloseHandle(folder);
        }

        wchar_t file_name[256] = {};
        UNICODE_STRING name{};
        HANDLE folder = nullptr;
        std::unique_ptr<RecordFile> file;
        char about[480] = {};
        int64_t start_at = 0;
        bool capped = false;

        // the second being gathered (on the frame clock)
        int64_t window_end = 0;
        uint32_t frames = 0;
        double ms[kWindowFrames] = {};
        double max_ms = 0;
        int64_t mod = 0;
        int64_t sections[kSections] = {};
        Hitch hitches[kMaxHitchLines] = {};
        int hitch_count = 0;
        uint32_t extra_hitches = 0;
        double median_ms = 0; // the last second's (0: none yet)
        double sorted[kWindowFrames] = {};

        // notes drained but not yet matched with their frame
        NoteSlot pending[kNoteRing] = {};
        size_t pending_count = 0;

        uint64_t total_frames = 0, total_hitches = 0;

        // the system, sampled at each summary line (on the real clock)
        int64_t real_frequency = 0;
        Sample first{}, last{};
        ThreadWatch game, render, rhi;
    };

    PerfRecorder::Clock PerfRecorder::system_clock()
    {
        return Clock{&qpc, qpf(), [] {
                         ULONG64 cycles = 0;
                         ::QueryThreadCycleTime(::GetCurrentThread(), &cycles);
                         return static_cast<uint64_t>(cycles);
                     }};
    }

    PerfRecorder::PerfRecorder(Clock clock, uint64_t max_file_bytes, int wake_ms)
        : m_clock(std::move(clock)), m_max_file_bytes(max_file_bytes), m_wake_ms(wake_ms)
    {
    }

    PerfRecorder::~PerfRecorder()
    {
        stop();
        if (m_thread.joinable()) m_thread.join();
        if (m_wake) ::CloseHandle(static_cast<HANDLE>(m_wake));
    }

    // ---- the game thread -------------------------------------------------------------------------------------------

    bool PerfRecorder::enter()
    {
        // only tried: a second producer (never, on one game thread) drops its call rather than wait
        return !m_busy.test_and_set(std::memory_order_acquire);
    }

    void PerfRecorder::frame()
    {
        if (!m_active.load(std::memory_order_relaxed) || !enter()) return;
        const int64_t now = m_clock.ticks();
        const uint64_t cycles = m_clock.cycles();
        // sections still open (a begin whose end has not come yet) count in this frame up to now and go on in the next:
        // never a run of frames charged to the one their end falls in (1.3.0 review)
        if (m_open != 0)
        {
            for (int i = 0; i < kSections; ++i)
                if (m_open & (1u << i))
                {
                    m_sections[i] += now - m_open_at[i];
                    m_open_at[i] = now;
                }
            m_mod += now - m_mod_open_at;
            m_mod_open_at = now;
        }
        if (m_have_last)
        {
            const uint64_t head = m_frame_head.load(std::memory_order_relaxed);
            if (head - m_frame_tail.load(std::memory_order_acquire) < kFrameRing)
            {
                FrameSlot& slot = m_frames[head % kFrameRing];
                slot.seq = m_seq;
                slot.at = now;
                slot.ticks = now - m_last_at;
                slot.cycles = cycles - m_last_cycles;
                slot.mod = m_mod;
                std::memcpy(slot.sections, m_sections, sizeof(m_sections));
                m_frame_head.store(head + 1, std::memory_order_release);
            }
            else
                m_lost.fetch_add(1, std::memory_order_relaxed);
            ++m_seq;
        }
        else
            m_game_thread.store(::GetCurrentThreadId(), std::memory_order_relaxed); // the first frame starts the clock
        m_have_last = true;
        m_last_at = now;
        m_last_cycles = cycles;
        m_mod = 0;
        std::memset(m_sections, 0, sizeof(m_sections));
        leave();
    }

    void PerfRecorder::begin(int section)
    {
        if (!m_active.load(std::memory_order_relaxed)) return;
        if (section < 1 || section > kSections || !enter()) return;
        const uint32_t bit = 1u << (section - 1);
        if (!(m_open & bit))
        {
            const int64_t now = m_clock.ticks();
            if (m_open == 0) m_mod_open_at = now; // the mod's total counts nested sections once
            m_open |= bit;
            m_open_at[section - 1] = now;
        }
        leave();
    }

    void PerfRecorder::end(int section)
    {
        if (!m_active.load(std::memory_order_relaxed)) return;
        if (section < 1 || section > kSections || !enter()) return;
        const uint32_t bit = 1u << (section - 1);
        if (m_open & bit)
        {
            const int64_t now = m_clock.ticks();
            m_sections[section - 1] += now - m_open_at[section - 1];
            m_open &= ~bit;
            if (m_open == 0) m_mod += now - m_mod_open_at;
        }
        leave();
    }

    void PerfRecorder::note(std::string_view text)
    {
        if (!m_active.load(std::memory_order_relaxed) || !enter()) return;
        const uint64_t head = m_note_head.load(std::memory_order_relaxed);
        if (head - m_note_tail.load(std::memory_order_acquire) < kNoteRing)
        {
            NoteSlot& slot = m_notes[head % kNoteRing];
            size_t n = std::min(text.size(), kNoteChars);
            if (n > 0)
                if (const void* nul = std::memchr(text.data(), 0, n)) n = static_cast<size_t>(static_cast<const char*>(nul) - text.data());
            if (n > 0) std::memcpy(slot.text, text.data(), n);
            slot.text[n] = 0;
            slot.seq = m_seq;
            m_note_head.store(head + 1, std::memory_order_release);
        }
        else
            m_lost.fetch_add(1, std::memory_order_relaxed);
        leave();
    }

    void PerfRecorder::lua_kb(double kb)
    {
        if (!m_active.load(std::memory_order_relaxed)) return;
        m_lua_kb.store(kb >= 0 ? static_cast<int64_t>(kb + 0.5) : -1, std::memory_order_relaxed);
    }

    // ---- start and stop --------------------------------------------------------------------------------------------

    bool PerfRecorder::start(std::string_view path, std::string_view about, std::string& why)
    {
        std::lock_guard lock(m_start_mutex);
        if (m_active.load())
        {
            why = "already recording";
            return false;
        }
        if (m_thread.joinable()) m_thread.join(); // the last recording's writer, ending (it only writes its last lines)
        m_writer.reset();
        std::unique_ptr<Writer> w;
        std::wstring where;
        try
        {
            const std::wstring wide = record::to_wide(path);
            const size_t cut = wide.find_last_of(L"\\/");
            const std::wstring name = cut == std::wstring::npos ? wide : wide.substr(cut + 1);
            // the folder keeps its separator: "C:\" stays the root of C:, not C:'s current folder
            where = cut == std::wstring::npos ? std::wstring(L".") : wide.substr(0, cut + 1);
            if (name.empty() || name.size() > 255 || name == L"." || name == L".." ||
                name.find_first_of(L":*?\"<>|") != std::wstring::npos)
            {
                why = "not a file path";
                return false;
            }
            w = std::make_unique<Writer>();
            std::memcpy(w->file_name, name.data(), name.size() * sizeof(wchar_t));
            w->name.Buffer = w->file_name;
            w->name.Length = static_cast<USHORT>(name.size() * sizeof(wchar_t));
            w->name.MaximumLength = static_cast<USHORT>(sizeof(w->file_name));
            if (!m_frames) m_frames = std::make_unique<FrameSlot[]>(kFrameRing);
            if (!m_notes) m_notes = std::make_unique<NoteSlot[]>(kNoteRing);
        }
        catch (...)
        {
            why = "out of memory";
            return false;
        }
        w->folder = ::CreateFileW(where.c_str(), FILE_LIST_DIRECTORY | FILE_TRAVERSE | SYNCHRONIZE,
                                  FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, nullptr, OPEN_EXISTING,
                                  FILE_FLAG_BACKUP_SEMANTICS, nullptr);
        if (w->folder == INVALID_HANDLE_VALUE)
        {
            w->folder = nullptr;
            why = "cannot open its folder (error " + std::to_string(::GetLastError()) + ")";
            return false;
        }
        try
        {
            w->file = std::make_unique<RecordFile>(w->folder, w->name);
        }
        catch (...)
        {
            why = "out of memory";
            return false;
        }
        if (!w->file->open(RecordFile::Open::Empty))
        {
            why = "cannot make the file";
            return false;
        }
        record::printable(about, w->about, sizeof(w->about));
        if (!m_wake) m_wake = ::CreateEventW(nullptr, FALSE, FALSE, nullptr);
        if (!m_wake)
        {
            why = "cannot make an event (error " + std::to_string(::GetLastError()) + ")";
            return false;
        }
        ::ResetEvent(static_cast<HANDLE>(m_wake));

        // the game thread's side starts over (nothing calls in while it is off, but a call that read "on" just before
        // the last stop may still be inside: wait it out)
        while (m_busy.test_and_set(std::memory_order_acquire)) ::Sleep(0);
        m_have_last = false;
        m_last_at = 0;
        m_last_cycles = 0;
        m_seq = 0;
        m_open = 0;
        m_mod = 0;
        std::memset(m_sections, 0, sizeof(m_sections));
        m_frame_head.store(0);
        m_frame_tail.store(0);
        m_note_head.store(0);
        m_note_tail.store(0);
        m_lost.store(0);
        m_lua_kb.store(-1);
        m_game_thread.store(0);
        leave();

        w->start_at = m_clock.ticks();
        m_writer = std::move(w);
        m_stop.store(false);
        m_stop_after.store(0); // a deadline is the caller's, for this recording only
        m_active.store(true);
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
                m_active.store(false);
            });
        }
        catch (...)
        {
            m_active.store(false);
            m_writer.reset();
            why = "cannot start its thread";
            return false;
        }
        pin_this_dll();
        return true;
    }

    void PerfRecorder::stop_after(double seconds)
    {
        const bool good = seconds >= 1.0 && seconds <= 86400.0; // false for NaN too
        const int64_t frequency = m_clock.frequency > 0 ? m_clock.frequency : 1;
        m_stop_after.store(good ? static_cast<int64_t>(seconds * static_cast<double>(frequency)) : 0);
    }

    void PerfRecorder::stop()
    {
        m_active.store(false);
        m_stop.store(true);
        if (m_wake) ::SetEvent(static_cast<HANDLE>(m_wake));
    }

    // ---- the writer thread -----------------------------------------------------------------------------------------

    namespace
    {
        // The writer's lines, through the size cap: false once it is reached (the cap's line is then the last).
        class Lines
        {
          public:
            Lines(RecordFile& file, uint64_t cap, bool& capped) : m_file(file), m_cap(cap), m_capped(capped) {}

            bool operator()(const char* format, ...)
            {
                if (m_capped) return false;
                if (m_file.written() + kLineRoom + kCapLineRoom > m_cap)
                {
                    m_capped = true;
                    m_file.line("==== size cap of %llu KiB reached: recording stopped ====",
                                static_cast<unsigned long long>(m_cap / 1024));
                    return false;
                }
                char text[640];
                va_list args;
                va_start(args, format);
                const int n = std::vsnprintf(text, sizeof(text), format, args);
                va_end(args);
                if (n < 0) return true;
                m_file.line("%s", text);
                return true;
            }

          private:
            RecordFile& m_file;
            const uint64_t m_cap;
            bool& m_capped;
        };

        // The system's numbers for one summary line.
        struct SystemNow
        {
            uint32_t faults = 0;
            uint64_t read_bytes = 0;
            uint64_t working_set = 0, private_bytes = 0;
            unsigned long load = 0;
            uint64_t available = 0, paged_pool = 0;
        };

        SystemNow read_system()
        {
            SystemNow s;
            PROCESS_MEMORY_COUNTERS_EX memory{};
            if (::GetProcessMemoryInfo(::GetCurrentProcess(), reinterpret_cast<PROCESS_MEMORY_COUNTERS*>(&memory), sizeof(memory)))
            {
                s.faults = memory.PageFaultCount;
                s.working_set = memory.WorkingSetSize;
                s.private_bytes = memory.PrivateUsage;
            }
            IO_COUNTERS io{};
            if (::GetProcessIoCounters(::GetCurrentProcess(), &io)) s.read_bytes = io.ReadTransferCount;
            MEMORYSTATUSEX status{};
            status.dwLength = sizeof(status);
            if (::GlobalMemoryStatusEx(&status))
            {
                s.load = status.dwMemoryLoad;
                s.available = status.ullAvailPhys;
            }
            PERFORMANCE_INFORMATION performance{};
            if (::GetPerformanceInfo(&performance, sizeof(performance)))
                s.paged_pool = static_cast<uint64_t>(performance.KernelPaged) * performance.PageSize;
            return s;
        }

        // " copies 102.00 build 100.00": the sections with time in them (all of 1-6 with all_named)
        void section_text(const int64_t* sections, double ms_per_tick, bool all_named, char* out, size_t room)
        {
            size_t used = 0;
            out[0] = 0;
            for (int i = 0; i < PerfRecorder::kSections && used < room; ++i)
            {
                if (sections[i] == 0 && !(all_named && i < 6)) continue;
                const int n = std::snprintf(out + used, room - used, " %s %.2f", kSectionNames[i],
                                            static_cast<double>(sections[i]) * ms_per_tick);
                if (n < 0) break;
                used += static_cast<size_t>(n);
            }
        }
    } // namespace

    void PerfRecorder::run()
    {
        Writer& w = *m_writer;
        const int64_t frequency = m_clock.frequency > 0 ? m_clock.frequency : 1;
        const double ms_per_tick = 1000.0 / static_cast<double>(frequency);
        auto seconds = [&](int64_t at) { return static_cast<double>(at - w.start_at) / static_cast<double>(frequency); };
        Lines line(*w.file, m_max_file_bytes, w.capped);

        // ---- the header (once) ----
        w.real_frequency = qpf();
        w.first.real = qpc();
        w.first.tsc = __rdtsc();
        {
            const SystemNow s = read_system();
            w.first.faults = s.faults;
            w.first.read_bytes = s.read_bytes;
        }
        w.last = w.first;
        line("==== SBCoop performance log ====");
        line("%s", w.about);
        SYSTEMTIME t{};
        ::GetLocalTime(&t);
        line("started %04u-%02u-%02u %02u:%02u:%02u local time", t.wYear, t.wMonth, t.wDay, t.wHour, t.wMinute, t.wSecond);
        RTL_OSVERSIONINFOW version{};
        version.dwOSVersionInfoSize = sizeof(version);
        using GetVersionFn = LONG(WINAPI*)(RTL_OSVERSIONINFOW*);
        if (const HMODULE ntdll = ::GetModuleHandleW(L"ntdll.dll"))
            if (const auto get = reinterpret_cast<GetVersionFn>(reinterpret_cast<void*>(::GetProcAddress(ntdll, "RtlGetVersion"))))
                get(&version);
        MEMORYSTATUSEX memory{};
        memory.dwLength = sizeof(memory);
        ::GlobalMemoryStatusEx(&memory);
        line("QPF %lld Hz, Windows %lu.%lu.%lu, RAM %llu MB, %lu logical processors", static_cast<long long>(w.real_frequency),
             version.dwMajorVersion, version.dwMinorVersion, version.dwBuildNumber,
             static_cast<unsigned long long>(memory.ullTotalPhys / kMiB),
             static_cast<unsigned long>(::GetActiveProcessorCount(ALL_PROCESSOR_GROUPS)));

        // the render and RHI threads, found once by name (as the freeze recorder names threads)
        if (const HANDLE snapshot = ::CreateToolhelp32Snapshot(TH32CS_SNAPTHREAD, 0); snapshot != INVALID_HANDLE_VALUE)
        {
            const DWORD process = ::GetCurrentProcessId(), self = ::GetCurrentThreadId();
            THREADENTRY32 entry{};
            entry.dwSize = sizeof(entry);
            for (BOOL more = ::Thread32First(snapshot, &entry); more; more = ::Thread32Next(snapshot, &entry))
            {
                if (entry.th32OwnerProcessID == process && entry.th32ThreadID != self && !(w.render.handle && w.rhi.handle))
                    if (const HANDLE thread = ::OpenThread(THREAD_QUERY_LIMITED_INFORMATION, FALSE, entry.th32ThreadID))
                    {
                        char name[kNameChars];
                        record::thread_name(thread, name, sizeof(name));
                        ThreadWatch* watch = nullptr;
                        if (!w.render.handle && std::strncmp(name, "RenderThread", 12) == 0) watch = &w.render;
                        if (!w.rhi.handle && std::strncmp(name, "RHIThread", 9) == 0) watch = &w.rhi;
                        if (watch)
                        {
                            std::memcpy(watch->name, name, sizeof(name));
                            watch->watch(thread, w.first.real);
                        }
                        else
                            ::CloseHandle(thread);
                    }
                entry.dwSize = sizeof(entry);
            }
            ::CloseHandle(snapshot);
        }
        char render[kNameChars + 32], rhi[kNameChars + 32];
        std::snprintf(render, sizeof(render), w.render.handle ? "render thread \"%s\"" : "render thread: not found", w.render.name);
        std::snprintf(rhi, sizeof(rhi), w.rhi.handle ? "rhi thread \"%s\"" : "rhi thread: not found", w.rhi.name);
        line("threads: %s; %s", render, rhi);

        // the loaded modules, by file name only (never a folder: no user paths in the file)
        {
            std::vector<HMODULE> modules(1024);
            DWORD needed = 0;
            size_t count = 0;
            if (::EnumProcessModules(::GetCurrentProcess(), modules.data(), static_cast<DWORD>(modules.size() * sizeof(HMODULE)), &needed))
                count = std::min<size_t>(needed / sizeof(HMODULE), modules.size());
            char text[520];
            size_t used = static_cast<size_t>(std::snprintf(text, sizeof(text), "modules (%zu):", count));
            for (size_t i = 0; i < count; ++i)
            {
                wchar_t wide[kNameChars];
                char name[kNameChars];
                const DWORD length = ::GetModuleBaseNameW(::GetCurrentProcess(), modules[i], wide, static_cast<DWORD>(kNameChars));
                record::narrow(wide, length, name, sizeof(name));
                if (!name[0]) continue;
                if (used + std::strlen(name) + 2 >= 500)
                {
                    line("%s", text);
                    used = static_cast<size_t>(std::snprintf(text, sizeof(text), "modules (more):"));
                }
                used += static_cast<size_t>(std::snprintf(text + used, sizeof(text) - used, " %s", name));
            }
            line("%s", text);
        }
        line("columns: t = seconds since the start | frames in that second; frame ms median/p95/p99/max | busy = share "
             "of one core: game, render, RHI thread (CPU cycles / TSC rate, an estimate) | mod = the mod's ms in that "
             "second, in total and by section | pf/s = page faults a second; ws, priv = working set, private MB | "
             "load, avail = system memory; paged = kernel paged pool MB | io = reads KB/s | lua = Lua heap KB");
        line("hitch lines: a frame over max(%.0f ms, %.1f x the last second's median): its ms, the game thread's busy share, the "
             "mod's ms by section, the notes made in it, that second's page faults and available MB (at most %d a second)",
             kHitchFloorMs, kHitchTimesMedian, kMaxHitchLines);
        w.file->flush();
        w.window_end = w.start_at + frequency;

        // ---- one second's lines ----
        auto close_window = [&](double label) {
            const int64_t real_now = qpc();
            const uint64_t tsc_now = __rdtsc();
            const double tsc_per_tick =
                real_now > w.first.real ? static_cast<double>(tsc_now - w.first.tsc) / static_cast<double>(real_now - w.first.real) : 0;
            char game[16], render_busy[16], rhi_busy[16];
            percent(w.game.busy(real_now, tsc_per_tick), game, sizeof(game));
            percent(w.render.busy(real_now, tsc_per_tick), render_busy, sizeof(render_busy));
            percent(w.rhi.busy(real_now, tsc_per_tick), rhi_busy, sizeof(rhi_busy));
            const SystemNow s = read_system();
            const double dt = real_now > w.last.real
                                  ? static_cast<double>(real_now - w.last.real) / static_cast<double>(w.real_frequency)
                                  : 1.0;
            const uint32_t faults = s.faults - w.last.faults;
            const auto faults_per_second = static_cast<unsigned long long>(static_cast<double>(faults) / dt + 0.5);
            const auto read_kb = static_cast<unsigned long long>(static_cast<double>(s.read_bytes - w.last.read_bytes) / 1024.0 / dt + 0.5);
            w.last.real = real_now;
            w.last.faults = s.faults;
            w.last.read_bytes = s.read_bytes;

            char times[96];
            const size_t kept = std::min<size_t>(w.frames, kWindowFrames);
            double median = 0;
            if (kept > 0)
            {
                std::copy(w.ms, w.ms + kept, w.sorted);
                std::sort(w.sorted, w.sorted + kept);
                auto at = [&](double share) {
                    const size_t rank = static_cast<size_t>(share * static_cast<double>(kept) + 0.999999);
                    return w.sorted[std::min(kept - 1, rank > 0 ? rank - 1 : 0)];
                };
                median = w.sorted[(kept - 1) / 2];
                std::snprintf(times, sizeof(times), "med %.1f p95 %.1f p99 %.1f max %.1f", median, at(0.95), at(0.99), w.max_ms);
            }
            else
                std::snprintf(times, sizeof(times), "med - p95 - p99 - max -");
            char sections[200];
            section_text(w.sections, ms_per_tick, true, sections, sizeof(sections));
            char lua[32];
            const int64_t kb = m_lua_kb.load(std::memory_order_relaxed);
            if (kb >= 0)
                std::snprintf(lua, sizeof(lua), "%lld KB", static_cast<long long>(kb));
            else
                std::snprintf(lua, sizeof(lua), "-");
            line("t %.1f frames %u ms %s | busy game %s render %s rhi %s | mod %.2f ms%s | pf/s %llu ws %llu MB priv %llu MB | "
                 "load %lu%% avail %llu MB paged %llu MB | io %llu KB/s | lua %s",
                 label, w.frames, times, game, render_busy, rhi_busy, static_cast<double>(w.mod) * ms_per_tick, sections,
                 faults_per_second, static_cast<unsigned long long>(s.working_set / kMiB),
                 static_cast<unsigned long long>(s.private_bytes / kMiB), s.load, static_cast<unsigned long long>(s.available / kMiB),
                 static_cast<unsigned long long>(s.paged_pool / kMiB), read_kb, lua);

            for (int i = 0; i < w.hitch_count; ++i)
            {
                const Writer::Hitch& h = w.hitches[i];
                const double frame_ms = static_cast<double>(h.frame.ticks) * ms_per_tick;
                char busy[16];
                percent(tsc_per_tick > 0 && h.frame.ticks > 0
                            ? static_cast<int>(static_cast<double>(h.frame.cycles) /
                                                   (tsc_per_tick * static_cast<double>(w.real_frequency) * frame_ms / 1000.0) * 100.0 +
                                               0.5)
                            : -1,
                        busy, sizeof(busy));
                char hitch_sections[200];
                section_text(h.frame.sections, ms_per_tick, false, hitch_sections, sizeof(hitch_sections));
                char notes[kNotesPerHitch * (kNoteChars + 2) + 4];
                size_t used = 0;
                notes[0] = 0;
                for (size_t n = 0; n < h.notes; ++n)
                {
                    char clean[kNoteChars + 1];
                    record::printable(h.note[n], clean, sizeof(clean));
                    used += static_cast<size_t>(std::snprintf(notes + used, sizeof(notes) - used, n ? "; %s" : "%s", clean));
                }
                if (h.notes == 0) std::snprintf(notes, sizeof(notes), "-");
                line("HITCH t %.3f frame %.1f ms (median %.1f) game %s | mod %.2f ms%s | notes: %s | pf %u that second | avail %llu MB",
                     seconds(h.frame.at), frame_ms, h.median_ms, busy, static_cast<double>(h.frame.mod) * ms_per_tick,
                     hitch_sections, notes, faults, static_cast<unsigned long long>(s.available / kMiB));
            }
            if (w.extra_hitches > 0)
                line("HITCH t %.1f and %u more this second (at most %d lines a second)", label, w.extra_hitches, kMaxHitchLines);
            if (w.frames > 0) w.median_ms = median;
            w.frames = 0;
            w.max_ms = 0;
            w.mod = 0;
            std::memset(w.sections, 0, sizeof(w.sections));
            w.hitch_count = 0;
            w.extra_hitches = 0;
        };

        auto add_frame = [&](const FrameSlot& slot) {
            while (slot.at >= w.window_end && !w.capped)
            {
                if (w.frames == 0 && slot.at >= w.window_end + frequency) // seconds without a frame: one line for them
                    w.window_end += (slot.at - w.window_end) / frequency * frequency;
                close_window(seconds(w.window_end));
                w.window_end += frequency;
            }
            const double frame_ms = static_cast<double>(slot.ticks) * ms_per_tick;
            if (w.frames < kWindowFrames) w.ms[w.frames] = frame_ms;
            ++w.frames;
            ++w.total_frames;
            w.max_ms = std::max(w.max_ms, frame_ms);
            w.mod += slot.mod;
            for (int i = 0; i < kSections; ++i) w.sections[i] += slot.sections[i];
            if (frame_ms > std::max(kHitchFloorMs, kHitchTimesMedian * w.median_ms))
            {
                ++w.total_hitches;
                if (w.hitch_count < kMaxHitchLines)
                {
                    Writer::Hitch& h = w.hitches[w.hitch_count++];
                    h.frame = slot;
                    h.median_ms = w.median_ms;
                    h.notes = 0;
                    for (size_t n = 0; n < w.pending_count && h.notes < kNotesPerHitch; ++n)
                        if (w.pending[n].seq == slot.seq) std::memcpy(h.note[h.notes++], w.pending[n].text, kNoteChars + 1);
                }
                else
                    ++w.extra_hitches;
            }
        };

        auto drain = [&] {
            // the frames' head first: every note of those frames was published before it
            const uint64_t head = m_frame_head.load(std::memory_order_acquire);
            const uint64_t note_head = m_note_head.load(std::memory_order_acquire);
            for (uint64_t n = m_note_tail.load(std::memory_order_relaxed); n < note_head; ++n)
                if (w.pending_count < kNoteRing) w.pending[w.pending_count++] = m_notes[n % kNoteRing];
            m_note_tail.store(note_head, std::memory_order_release);
            uint64_t next_seq = 0;
            bool any = false;
            for (uint64_t f = m_frame_tail.load(std::memory_order_relaxed); f < head && !w.capped; ++f)
            {
                const FrameSlot slot = m_frames[f % kFrameRing];
                m_frame_tail.store(f + 1, std::memory_order_release);
                add_frame(slot);
                next_seq = slot.seq + 1;
                any = true;
            }
            if (any) // the notes of frames already seen are done with
            {
                size_t kept = 0;
                for (size_t n = 0; n < w.pending_count; ++n)
                    if (w.pending[n].seq >= next_seq) w.pending[kept++] = w.pending[n];
                w.pending_count = kept;
            }
        };

        // ---- the loop ----
        for (;;)
        {
            ::WaitForSingleObject(static_cast<HANDLE>(m_wake), static_cast<DWORD>(m_wake_ms));
            const bool stopping = m_stop.load();
            // its seconds are over (SBPerf_Start's third argument): the writer ends it by itself, frames or not, as
            // stop() would (1.3.0 review)
            const int64_t limit = m_stop_after.load();
            const bool over = !stopping && limit > 0 && m_clock.ticks() - w.start_at >= limit;
            if (over) m_active.store(false); // the game thread's calls stop before the last drain
            // the game thread is the one calling frame(): watched from its first frame, so the first line has its share
            const uint32_t game_id = m_game_thread.load(std::memory_order_relaxed);
            if (!w.game.handle && game_id != 0)
                if (const HANDLE thread = ::OpenThread(THREAD_QUERY_LIMITED_INFORMATION, FALSE, game_id)) w.game.watch(thread, qpc());
            drain();
            // a second with no frame at all (a menu, a loading screen, a freeze) still gets its line
            if (!w.capped && !stopping && !over && m_clock.ticks() >= w.window_end + frequency / 2)
            {
                close_window(seconds(w.window_end));
                w.window_end += frequency;
            }
            if (w.capped) break;
            if (stopping || over)
            {
                if (w.frames > 0) close_window(seconds(m_clock.ticks()));
                const uint64_t lost = m_lost.load();
                char also[64] = "";
                if (lost > 0) std::snprintf(also, sizeof(also), "; %llu frames or notes lost", static_cast<unsigned long long>(lost));
                char why[48] = "";
                if (over)
                    std::snprintf(why, sizeof(why), ": its %.0f s are over", static_cast<double>(limit) / static_cast<double>(frequency));
                line("==== stopped%s at t %.1f (%llu frames, %llu hitches%s) ====", why, seconds(m_clock.ticks()),
                     static_cast<unsigned long long>(w.total_frames), static_cast<unsigned long long>(w.total_hitches), also);
                break;
            }
            w.file->flush();
        }
        m_active.store(false);
        w.file->close();
    }
} // namespace sbcoop
