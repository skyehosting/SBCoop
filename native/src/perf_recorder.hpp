// The performance recorder behind SBPerf_* (1.3.0, spec section 5): coop_perflog records frame times, the mod's own
// share of them by section and the system's state, so the operator's hitches can be told apart as the mod's or the
// system's (memory pressure, page faults, other threads).
//
// The game thread only fills a preallocated ring: frame() (the first thing in each onFrame) closes one frame with its
// QPC interval and the game thread's QueryThreadCycleTime delta; begin/end(section) add QPC time to the frame's
// sections; note(text) tags the frame. None of them allocates, waits or touches a file: a producer that finds another
// one inside (never, on one game thread) or the ring full drops what it had. While off, every call is one branch.
// A writer thread (no engine calls: Win32 reads and file writes only) drains the ring into perflog.txt: a header,
// one summary line a second and a HITCH line for every frame over max(50 ms, 2.5 x the last second's median), at
// most 20 a second. It stops at the size cap, or at its deadline when it has one (stop_after, 1.3.0 review), and says so
// in the file. The file is written with record_file.hpp,
// as the freeze recorder writes freeze.txt.
#pragma once

#include <atomic>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <memory>
#include <mutex>
#include <string>
#include <string_view>
#include <thread>

namespace sbcoop
{
    class PerfRecorder
    {
      public:
        // The frame clock: ticks of a steady counter and their frequency (QPC and QPF), and the calling thread's CPU
        // cycles (QueryThreadCycleTime). Tests pass their own ticks.
        struct Clock
        {
            std::function<int64_t()> ticks;
            int64_t frequency = 0;
            std::function<uint64_t()> cycles;
        };
        static Clock system_clock();

        static constexpr int kSections = 8;        // 1 tick, 2 send, 3 copies, 4 enemies, 5 build, 6 other, 7-8 spare
        static constexpr size_t kNoteChars = 80;    // a longer note keeps its first 80 bytes
        static constexpr uint64_t kMaxFileBytes = 4 * 1024 * 1024;
        static constexpr int kWakeMs = 250;         // the writer drains the ring this often
        static constexpr size_t kFrameRing = 4096;  // frames waiting for the writer: 16 s at 250 fps
        static constexpr size_t kNoteRing = 256;
        static constexpr int kMaxHitchLines = 20;   // a second
        static constexpr double kHitchFloorMs = 50.0;
        static constexpr double kHitchTimesMedian = 2.5;

        explicit PerfRecorder(Clock clock = system_clock(), uint64_t max_file_bytes = kMaxFileBytes, int wake_ms = kWakeMs);
        // Stops the writer and waits for it (a test's recorder; the DLL's own one lives as long as the process).
        ~PerfRecorder();
        PerfRecorder(const PerfRecorder&) = delete;
        PerfRecorder& operator=(const PerfRecorder&) = delete;

        // Starts a recording into `path` (ANSI code page, as Lua's io.open reads it; its folder must exist), emptied
        // first, headed by `about` (the versions). False with the reason (`why`) when it is already recording or the
        // file cannot be made. A recording that is still finishing its file is waited for (briefly) first.
        bool start(std::string_view path, std::string_view about, std::string& why);
        // Ends the recording: the calls stop at once; the writer writes what is left and a last line, then ends.
        void stop();
        // The running recording stops by itself `seconds` after it started: the writer thread ends it, with a last
        // line saying so, even when no frame comes (SBPerf_Start's third argument; 1.3.0 review). Anything but 1 s to a
        // day (0, negative, NaN) leaves it without a deadline, as start() does.
        void stop_after(double seconds);
        bool active() const { return m_active.load(std::memory_order_relaxed); }

        // The game thread (each returns at once while off; none allocates or waits).
        void frame();
        void begin(int section);
        void end(int section);
        void note(std::string_view text);
        void lua_kb(double kb);

      private:
        struct FrameSlot
        {
            uint64_t seq;
            int64_t at;     // ticks when it ended (frame() was called)
            int64_t ticks;  // its length
            uint64_t cycles; // the game thread's cycles in it
            int64_t mod;    // ticks inside any section (nested ones counted once)
            int64_t sections[kSections];
        };
        struct NoteSlot
        {
            uint64_t seq; // the frame it tags
            char text[kNoteChars + 1];
        };
        struct Writer; // the writer thread's own state, allocated by start() (perf_recorder.cpp)

        bool enter();
        void leave() { m_busy.clear(std::memory_order_release); }
        void run();

        const Clock m_clock;
        const uint64_t m_max_file_bytes;
        const int m_wake_ms;

        // the game thread's side (under m_busy, which a producer only tries)
        std::atomic<bool> m_active{false};
        std::atomic_flag m_busy;
        bool m_have_last = false; // the first frame only starts the clock
        int64_t m_last_at = 0;
        uint64_t m_last_cycles = 0;
        uint64_t m_seq = 0;    // the frame being gathered
        uint32_t m_open = 0;   // the sections begun and not ended (bits)
        int64_t m_open_at[kSections]{};
        int64_t m_mod_open_at = 0;
        int64_t m_sections[kSections]{};
        int64_t m_mod = 0;

        // the rings (single producer, single consumer; the producer writes the head, the writer the tail)
        std::unique_ptr<FrameSlot[]> m_frames;
        std::unique_ptr<NoteSlot[]> m_notes;
        std::atomic<uint64_t> m_frame_head{0}, m_frame_tail{0};
        std::atomic<uint64_t> m_note_head{0}, m_note_tail{0};
        std::atomic<uint64_t> m_lost{0}; // frames and notes the rings had no room for
        std::atomic<int64_t> m_lua_kb{-1};
        std::atomic<uint32_t> m_game_thread{0};

        // start(), stop() and the writer's own
        std::mutex m_start_mutex;
        std::unique_ptr<Writer> m_writer;
        void* m_wake = nullptr; // HANDLE of an event: stop, or the destructor
        std::atomic<bool> m_stop{false};
        std::atomic<int64_t> m_stop_after{0}; // ticks after the start; 0: no deadline
        std::thread m_thread;
    };
} // namespace sbcoop
