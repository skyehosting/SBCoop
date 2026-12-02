// Tests only: the freeze recorder (tests/test_freeze_recorder.py). sbcoop_c_freeze_watch and sbcoop_c_beat are
// SBNet_FreezeWatch and SBNet_Beat on the DLL's own recorder. sbcoop_c_freeze_* run a recorder of their own behind a
// handle, on a clock the test sets. sbcoop_c_freeze_test_wait blocks its caller in WaitForSingleObject called from
// inside this DLL (a game thread stuck in a wait); sbcoop_c_freeze_test_hold_heap holds the process heap's lock while a
// record falls due. sbcoop_c_object_print is SBPose_ObjectPrint (tests/test_object_print.py).
#include "freeze_recorder.hpp"
#include "game_thread.hpp"
#include "module_state.hpp"
#include "object_print.hpp"

#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>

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

    // A test's recorder and the clock it reads.
    struct TestRecorder
    {
        std::atomic<int64_t> clock{0};
        std::unique_ptr<sbcoop::FreezeRecorder> recorder;
    };

    // The live test recorders. Never destroyed (as module_state's objects); one lock for the table.
    class TestRecorders
    {
      public:
        int64_t add(std::unique_ptr<TestRecorder> recorder)
        {
            std::lock_guard lock(m_mutex);
            const int64_t handle = m_next++;
            m_recorders[handle] = std::move(recorder);
            return handle;
        }

        TestRecorder* find(int64_t handle)
        {
            std::lock_guard lock(m_mutex);
            const auto it = m_recorders.find(handle);
            return it == m_recorders.end() ? nullptr : it->second.get();
        }

        void remove(int64_t handle)
        {
            std::unique_ptr<TestRecorder> gone;
            {
                std::lock_guard lock(m_mutex);
                const auto it = m_recorders.find(handle);
                if (it == m_recorders.end()) return;
                gone = std::move(it->second);
                m_recorders.erase(it);
            }
            // its watchdog stops (joined) outside the lock
        }

      private:
        std::mutex m_mutex;
        std::map<int64_t, std::unique_ptr<TestRecorder>> m_recorders;
        int64_t m_next = 1;
    };

    TestRecorders& recorders()
    {
        static auto* instance = new TestRecorders();
        return *instance;
    }
} // namespace

extern "C"
{
    // SBNet_FreezeWatch(path, modVersion): 1 for ok.
    __declspec(dllexport) int sbcoop_c_freeze_watch(const char* path, const char* mod_version)
    {
        return sbcoop::freeze_watch(text_of(path), text_of(mod_version, 64)) ? 1 : 0;
    }

    // SBNet_Beat(step) from the calling thread.
    __declspec(dllexport) void sbcoop_c_beat(const char* step)
    {
        if (step) sbcoop::shared_freeze_recorder().beat(text_of(step, 256));
    }

    // SBNet_OnGameThread() from the calling thread: 1 on the process's first thread, else 0.
    __declspec(dllexport) int sbcoop_c_on_game_thread() { return sbcoop::on_game_thread() ? 1 : 0; }

    // The id SBNet_OnGameThread compares with (0: not found).
    __declspec(dllexport) uint32_t sbcoop_c_game_thread_id() { return sbcoop::game_thread_id(); }

    // SBPose_ObjectPrint(address): the print's length (copied NUL-terminated into out), or -1 when there is none.
    __declspec(dllexport) int sbcoop_c_object_print(uint64_t address, char* out, int capacity)
    {
        const auto print = sbcoop::object_print(static_cast<std::uintptr_t>(address));
        if (!print || !out || capacity <= static_cast<int>(print->size())) return -1;
        std::memcpy(out, print->c_str(), print->size() + 1);
        return static_cast<int>(print->size());
    }

    // A recorder of its own on a clock at 0 that the test moves (sbcoop_c_freeze_clock); its watchdog looks every
    // check_every_ms (0 or less: the DLL's own 500 ms). Its handle, or 0 when it did not start.
    __declspec(dllexport) int64_t sbcoop_c_freeze_new(const char* path, const char* mod_version, int check_every_ms)
    {
        try
        {
            auto test = std::make_unique<TestRecorder>();
            std::atomic<int64_t>* clock = &test->clock;
            test->recorder = std::make_unique<sbcoop::FreezeRecorder>(
                [clock] { return clock->load(); }, check_every_ms > 0 ? check_every_ms : sbcoop::FreezeRecorder::kCheckEveryMs);
            if (!test->recorder->start(text_of(path), sbcoop::freeze_about(text_of(mod_version, 64)))) return 0;
            return recorders().add(std::move(test));
        }
        catch (...)
        {
            return 0;
        }
    }

    __declspec(dllexport) void sbcoop_c_freeze_clock(int64_t handle, int64_t ms)
    {
        if (TestRecorder* test = recorders().find(handle)) test->clock.store(ms);
    }

    __declspec(dllexport) void sbcoop_c_freeze_beat(int64_t handle, const char* step)
    {
        TestRecorder* test = recorders().find(handle);
        if (test && step) test->recorder->beat(text_of(step, 256));
    }

    // How many records it wrote whole; -1 for no such handle.
    __declspec(dllexport) int64_t sbcoop_c_freeze_records(int64_t handle)
    {
        TestRecorder* test = recorders().find(handle);
        return test ? static_cast<int64_t>(test->recorder->records()) : -1;
    }

    // Stops its watchdog (joined) and forgets the handle.
    __declspec(dllexport) void sbcoop_c_freeze_free(int64_t handle) { recorders().remove(handle); }

    // Blocks the calling thread for `ms` in WaitForSingleObject, called from here (so this DLL is on its stack).
    __declspec(dllexport) void sbcoop_c_freeze_test_wait(int ms)
    {
        const HANDLE never = ::CreateEventW(nullptr, TRUE, FALSE, nullptr);
        if (!never) return;
        ::WaitForSingleObject(never, ms > 0 ? static_cast<DWORD>(ms) : 0);
        ::CloseHandle(never);
    }

    // Locks the process heap (the C runtime's heap too), moves the recorder's clock to clock_ms and waits, at most
    // timeout_ms, for a record to be written before unlocking: 1 when one was, 0 when none came, -1 for no such handle
    // or a heap that would not lock. Nothing in here allocates while the heap is locked.
    __declspec(dllexport) int sbcoop_c_freeze_test_hold_heap(int64_t handle, int64_t clock_ms, int timeout_ms)
    {
        TestRecorder* test = recorders().find(handle);
        if (!test) return -1;
        const HANDLE heap = ::GetProcessHeap();
        const uint64_t before = test->recorder->records();
        if (!::HeapLock(heap)) return -1;
        test->clock.store(clock_ms);
        const ULONGLONG until = ::GetTickCount64() + static_cast<ULONGLONG>(timeout_ms > 0 ? timeout_ms : 0);
        while (test->recorder->records() == before && ::GetTickCount64() < until) ::Sleep(2);
        const int written = test->recorder->records() != before ? 1 : 0;
        ::HeapUnlock(heap);
        return written;
    }
}
