// The freeze recorder behind SBNet_FreezeWatch and SBNet_Beat: when the game freezes, freeze.txt says where its
// game thread is stuck. The mod's tick and its risky engine calls beat (beat(step): a short constant text, on the
// game thread); a watchdog thread looks every check_every_ms. Once beats have started and none came for kStallMs, it
// records ONE freeze: the last steps with their ages, the game thread's registers and the return addresses found on
// its stack (module+offset; the thread is suspended only while they are copied), and every other thread's name and
// instruction pointer. When beats come back it appends after how long (a long hitch, not a freeze) and watches again.
// A stall whose game thread has ended (the process is going away, or a test's thread) is not recorded.
//
// The frozen thread may hold the heap's lock, so the record path allocates nothing: start() allocates what it will
// need, the file is made with NtCreateFile relative to a handle of its folder opened at start (CreateFileW would
// allocate the NT form of the path from the process heap), and the text is formatted into fixed buffers on the
// watchdog's stack. While a thread is suspended the watchdog takes no lock and calls nothing that may take one.
// beat() never waits for the watchdog: they share one small lock, which the watchdog only tries.
#pragma once

#include <atomic>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <memory>
#include <mutex>
#include <string_view>
#include <thread>

namespace sbcoop
{
    class FreezeRecorder
    {
      public:
        using Clock = std::function<int64_t()>; // milliseconds on a steady clock; tests pass their own
        static constexpr int64_t kStallMs = 5000;
        static constexpr int kCheckEveryMs = 500;
        static constexpr size_t kStepChars = 63; // a longer step keeps its first 63 bytes
        static constexpr size_t kSteps = 32;     // the ring of the last steps
        static constexpr int64_t kMaxFileBytes = 1024 * 1024; // a record finding the file this big starts it over

        explicit FreezeRecorder(Clock clock = &FreezeRecorder::steady_ms, int check_every_ms = kCheckEveryMs);
        // Stops the watchdog (a test's recorder; the DLL's own one lives as long as the process).
        ~FreezeRecorder();
        FreezeRecorder(const FreezeRecorder&) = delete;
        FreezeRecorder& operator=(const FreezeRecorder&) = delete;

        // Starts the watch: records go to `path` (ANSI code page, as Lua's io.open reads it; its folder must exist), each
        // headed by `about` (the versions). Once it runs, later calls change nothing and return true. False when the
        // path is unusable or the watchdog cannot start (a later call may try again).
        bool start(std::string_view path, std::string_view about);
        // The calling thread (the game thread) is at `step`: up to kStepChars bytes are kept, up to a NUL. Never
        // allocates and never waits for the watchdog.
        void beat(std::string_view step);
        // How many records were written whole.
        uint64_t records() const;

        static int64_t steady_ms();

      private:
        struct Step
        {
            char text[kStepChars + 1];
            int64_t at_ms;
            uint32_t thread;
        };
        struct Scratch; // what the record path uses, allocated by start() (freeze_recorder.cpp)

        void run();
        void check();
        void watch_thread(uint32_t id);
        bool game_thread_alive() const;
        size_t take_steps(Step* out);
        bool record(int64_t now, int64_t last);
        void came_back(int64_t after_ms);

        const Clock m_clock;
        const int m_check_every_ms;

        // beat()'s side
        std::mutex m_steps_mutex;
        Step m_steps[kSteps]{};
        size_t m_next_step = 0;
        size_t m_steps_kept = 0;
        std::atomic<int64_t> m_last_ms{0};
        std::atomic<uint32_t> m_game_thread{0};
        std::atomic<uint64_t> m_beats{0};
        std::atomic<int64_t> m_back_after_ms{0}; // the gap a beat ended, when it was a stall

        // start() and the watchdog's own
        std::mutex m_start_mutex;
        bool m_running = false;
        std::unique_ptr<Scratch> m_scratch;
        void* m_folder = nullptr; // HANDLE of the record file's folder
        void* m_wake = nullptr;   // HANDLE of an event: stop
        std::atomic<bool> m_stop{false};
        std::thread m_thread;
        uint32_t m_watched_id = 0;
        void* m_watched = nullptr; // HANDLE of the game thread (held, so its id cannot be reused)
        unsigned long m_watch_error = 0;
        uint64_t m_stall_beats = 0; // the beat count a stall was handled at; 0 while none is
        bool m_stall_recorded = false;
        std::atomic<uint64_t> m_records{0};
    };
} // namespace sbcoop
