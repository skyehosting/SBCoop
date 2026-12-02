// Tests only: the performance recorder (tests/test_perf_recorder.py, 1.3.0). sbcoop_c_perf_start ... _lua_kb are the
// SBPerf_* bindings' cores on the DLL's own recorder. sbcoop_c_perf_new and the sbcoop_c_perf_t_* calls run a recorder
// of its own behind a handle, on a clock the test sets (QPF 1 MHz: a tick is a microsecond).
// sbcoop_c_perf_test_hold_heap runs the game-thread calls on another thread while this one holds the process heap's lock.
#include "module_state.hpp"
#include "perf_recorder.hpp"

#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>

#include <algorithm>
#include <atomic>
#include <cstdint>
#include <cstring>
#include <map>
#include <memory>
#include <mutex>
#include <string>
#include <string_view>

namespace
{
    std::string_view text_of(const char* p, size_t limit = 1024) { return p ? std::string_view(p, strnlen(p, limit)) : std::string_view(); }

    void put_why(const std::string& why, char* out, int capacity)
    {
        if (!out || capacity <= 0) return;
        const size_t n = std::min(why.size(), static_cast<size_t>(capacity - 1));
        std::memcpy(out, why.data(), n);
        out[n] = 0;
    }

    // A test's recorder and the clock it reads.
    struct TestPerf
    {
        std::atomic<int64_t> clock{0};
        std::unique_ptr<sbcoop::PerfRecorder> recorder;
    };

    // The live test recorders. Never destroyed (as module_state's objects); one lock for the table.
    class TestPerfs
    {
      public:
        int64_t add(std::unique_ptr<TestPerf> perf)
        {
            std::lock_guard lock(m_mutex);
            const int64_t handle = m_next++;
            m_perfs[handle] = std::move(perf);
            return handle;
        }

        TestPerf* find(int64_t handle)
        {
            std::lock_guard lock(m_mutex);
            const auto it = m_perfs.find(handle);
            return it == m_perfs.end() ? nullptr : it->second.get();
        }

        void remove(int64_t handle)
        {
            std::unique_ptr<TestPerf> gone;
            {
                std::lock_guard lock(m_mutex);
                const auto it = m_perfs.find(handle);
                if (it == m_perfs.end()) return;
                gone = std::move(it->second);
                m_perfs.erase(it);
            }
            // its writer stops (joined) outside the lock
        }

      private:
        std::mutex m_mutex;
        std::map<int64_t, std::unique_ptr<TestPerf>> m_perfs;
        int64_t m_next = 1;
    };

    TestPerfs& perfs()
    {
        static auto* instance = new TestPerfs();
        return *instance;
    }

    // What the hold-heap test's thread runs: `frames` frames of every game-thread call, the clock 10 ms a frame.
    struct HeapRun
    {
        TestPerf* perf;
        int frames;
        HANDLE ready;
        HANDLE go;
        HANDLE done;
    };

    DWORD WINAPI heap_run(void* parameter)
    {
        auto* run = static_cast<HeapRun*>(parameter);
        // started (the loader's thread notices and the C runtime's thread data are made before the heap is locked)
        ::SetEvent(run->ready);
        ::WaitForSingleObject(run->go, INFINITE);
        sbcoop::PerfRecorder& r = *run->perf->recorder;
        for (int i = 0; i < run->frames; ++i)
        {
            run->perf->clock.fetch_add(1000);
            r.begin(1);
            r.begin(5);
            r.note("copy built 120 ms");
            run->perf->clock.fetch_add(8000);
            r.end(5);
            r.end(1);
            r.lua_kb(1234.0);
            run->perf->clock.fetch_add(1000);
            r.frame();
        }
        ::SetEvent(run->done);
        return 0;
    }
} // namespace

extern "C"
{
    // ---- the DLL's own recorder (the SBPerf_* cores) ----

    // SBPerf_Start(path, header): 1, or 0 with the reason in why.
    __declspec(dllexport) int sbcoop_c_perf_start(const char* path, const char* header, char* why, int capacity)
    {
        std::string reason;
        const bool ok = sbcoop::perf_start(text_of(path), text_of(header), reason);
        put_why(ok ? std::string() : reason, why, capacity);
        return ok ? 1 : 0;
    }

    // SBPerf_Start(path, header, seconds) (1.3.0 review): the same, and the writer ends the recording `seconds` after its
    // start by itself (what the binding does with its third argument).
    __declspec(dllexport) int sbcoop_c_perf_start_for(const char* path, const char* header, double seconds, char* why,
                                                      int capacity)
    {
        std::string reason;
        const bool ok = sbcoop::perf_start(text_of(path), text_of(header), reason);
        if (ok) sbcoop::shared_perf_recorder().stop_after(seconds);
        put_why(ok ? std::string() : reason, why, capacity);
        return ok ? 1 : 0;
    }

    __declspec(dllexport) void sbcoop_c_perf_stop() { sbcoop::shared_perf_recorder().stop(); }
    __declspec(dllexport) int sbcoop_c_perf_active() { return sbcoop::shared_perf_recorder().active() ? 1 : 0; }
    __declspec(dllexport) void sbcoop_c_perf_frame() { sbcoop::shared_perf_recorder().frame(); }
    __declspec(dllexport) void sbcoop_c_perf_begin(int section) { sbcoop::shared_perf_recorder().begin(section); }
    __declspec(dllexport) void sbcoop_c_perf_end(int section) { sbcoop::shared_perf_recorder().end(section); }

    __declspec(dllexport) void sbcoop_c_perf_note(const char* text)
    {
        if (text) sbcoop::shared_perf_recorder().note(text_of(text, 256));
    }

    __declspec(dllexport) void sbcoop_c_perf_lua_kb(double kb) { sbcoop::shared_perf_recorder().lua_kb(kb); }

    // ---- a recorder of its own on the test's clock ----

    // Started on `path` with a size cap of cap_bytes, its writer looking every wake_ms: its handle, or 0 with the reason.
    __declspec(dllexport) int64_t sbcoop_c_perf_new(const char* path, const char* header, int64_t cap_bytes, int wake_ms,
                                                    char* why, int capacity)
    {
        try
        {
            auto test = std::make_unique<TestPerf>();
            std::atomic<int64_t>* clock = &test->clock;
            sbcoop::PerfRecorder::Clock fake{[clock] { return clock->load(); }, 1000000,
                                             sbcoop::PerfRecorder::system_clock().cycles};
            test->recorder = std::make_unique<sbcoop::PerfRecorder>(
                std::move(fake), cap_bytes > 0 ? static_cast<uint64_t>(cap_bytes) : sbcoop::PerfRecorder::kMaxFileBytes,
                wake_ms > 0 ? wake_ms : sbcoop::PerfRecorder::kWakeMs);
            std::string reason;
            if (!test->recorder->start(text_of(path), text_of(header, 256), reason))
            {
                put_why(reason, why, capacity);
                return 0;
            }
            return perfs().add(std::move(test));
        }
        catch (...)
        {
            put_why("out of memory", why, capacity);
            return 0;
        }
    }

    __declspec(dllexport) void sbcoop_c_perf_clock(int64_t handle, int64_t ticks)
    {
        if (TestPerf* test = perfs().find(handle)) test->clock.store(ticks);
    }

    __declspec(dllexport) void sbcoop_c_perf_t_frame(int64_t handle)
    {
        if (TestPerf* test = perfs().find(handle)) test->recorder->frame();
    }

    __declspec(dllexport) void sbcoop_c_perf_t_begin(int64_t handle, int section)
    {
        if (TestPerf* test = perfs().find(handle)) test->recorder->begin(section);
    }

    __declspec(dllexport) void sbcoop_c_perf_t_end(int64_t handle, int section)
    {
        if (TestPerf* test = perfs().find(handle)) test->recorder->end(section);
    }

    __declspec(dllexport) void sbcoop_c_perf_t_note(int64_t handle, const char* text)
    {
        TestPerf* test = perfs().find(handle);
        if (test && text) test->recorder->note(text_of(text, 256));
    }

    __declspec(dllexport) int sbcoop_c_perf_t_active(int64_t handle)
    {
        TestPerf* test = perfs().find(handle);
        return test ? (test->recorder->active() ? 1 : 0) : -1;
    }

    __declspec(dllexport) void sbcoop_c_perf_t_stop(int64_t handle)
    {
        if (TestPerf* test = perfs().find(handle)) test->recorder->stop();
    }

    // Its recording stops by itself `seconds` (on the test's clock) after its start (1.3.0 review).
    __declspec(dllexport) void sbcoop_c_perf_t_stop_after(int64_t handle, double seconds)
    {
        if (TestPerf* test = perfs().find(handle)) test->recorder->stop_after(seconds);
    }

    // Stops its writer (joined) and forgets the handle.
    __declspec(dllexport) void sbcoop_c_perf_free(int64_t handle) { perfs().remove(handle); }

    // Locks the process heap (the C runtime's heap too), lets a thread made beforehand run `frames` frames of
    // begin/note/end/lua_kb/frame calls and waits, at most timeout_ms, for it to finish before unlocking: 1 when it did,
    // 0 when it did not (a call waited for the heap), -1 for no such handle or a heap that would not lock.
    __declspec(dllexport) int sbcoop_c_perf_test_hold_heap(int64_t handle, int frames, int timeout_ms)
    {
        TestPerf* test = perfs().find(handle);
        if (!test) return -1;
        HeapRun run{test, frames, ::CreateEventW(nullptr, TRUE, FALSE, nullptr), ::CreateEventW(nullptr, TRUE, FALSE, nullptr),
                    ::CreateEventW(nullptr, TRUE, FALSE, nullptr)};
        if (!run.ready || !run.go || !run.done) return -1;
        const HANDLE thread = ::CreateThread(nullptr, 0, &heap_run, &run, 0, nullptr);
        if (!thread) return -1;
        ::WaitForSingleObject(run.ready, INFINITE);
        const HANDLE heap = ::GetProcessHeap();
        int result = -1;
        if (::HeapLock(heap))
        {
            ::SetEvent(run.go);
            result = ::WaitForSingleObject(run.done, timeout_ms > 0 ? static_cast<DWORD>(timeout_ms) : 0) == WAIT_OBJECT_0 ? 1 : 0;
            ::HeapUnlock(heap);
        }
        else
            ::SetEvent(run.go);
        ::WaitForSingleObject(thread, INFINITE);
        ::CloseHandle(thread);
        ::CloseHandle(run.ready);
        ::CloseHandle(run.go);
        ::CloseHandle(run.done);
        return result;
    }
}
