// Tests only: auto-accept's clipboard watch as the DLL runs it (a ClipboardWorker with its real helper
// thread, and its ClipboardWatch) over a scripted clipboard instead of this PC's, so
// tests/test_native_invite.py can show what the watch opens, reads and keeps. Each fake lives behind a
// handle (tests/native_dll.py FakeClipboard). sbcoop_c_heap_holds shows that a text the watch read and
// dropped left no copy behind in the heap.
#include "clipboard_worker.hpp"

#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>

#include <malloc.h>

#include <algorithm>
#include <chrono>
#include <cstddef>
#include <cstring>
#include <map>
#include <memory>
#include <mutex>
#include <optional>
#include <string>
#include <thread>

namespace
{
    // A clipboard whose content the test sets, each put() one change. flags: kExclude
    // (ExcludeClipboardContentFromMonitorProcessing on it), kViewerIgnore ("Clipboard Viewer Ignore"),
    // kNoText (no CF_UNICODETEXT: an image), kHeld (another program holds it at the next open), kDelayed (its
    // program renders the text only when asked: the first GetClipboardData of it renders it, and Windows
    // counts that render as a change). As on Windows, a put while the watch holds it open lands when the
    // watch closes it; stage() lands a change just before the next open (another program's copy between the
    // watch's checks and its OpenClipboard). Counts the sequence-number reads ("looks"), the opens and the
    // reads; every call but text_size takes delay_ms when asked to.
    class ScriptedClipboard final : public sbcoop::ClipboardBackend
    {
      public:
        static constexpr int kExclude = 1, kViewerIgnore = 2, kNoText = 4, kHeld = 8, kDelayed = 16;

        explicit ScriptedClipboard(int delay_ms) : m_delay_ms(delay_ms) {}

        void put(const std::string& text, int flags)
        {
            std::lock_guard lock(m_mutex);
            if (m_open)
                m_after_close = Content{text, flags};
            else
                change(Content{text, flags});
        }

        void stage(const std::string& text, int flags)
        {
            std::lock_guard lock(m_mutex);
            m_before_open = Content{text, flags};
        }

        void counts(int& looks, int& opens, int& reads)
        {
            std::lock_guard lock(m_mutex);
            looks = m_looks;
            opens = m_opens;
            reads = m_reads;
        }

        bool begin() override { return true; }
        bool copy(const std::string&) override { return false; }
        bool paste(std::string&) override { return false; }

        uint32_t sequence() override
        {
            slow();
            std::lock_guard lock(m_mutex);
            ++m_looks;
            return m_sequence;
        }

        bool watchable() override
        {
            slow();
            std::lock_guard lock(m_mutex);
            return (m_content.flags & (kExclude | kViewerIgnore | kNoText)) == 0;
        }

        bool open() override
        {
            slow();
            std::lock_guard lock(m_mutex);
            if (m_before_open)
            {
                change(*m_before_open);
                m_before_open.reset();
            }
            ++m_opens;
            if (m_content.flags & kHeld)
            {
                m_content.flags &= ~kHeld; // held this once
                return false;
            }
            m_open = true;
            return true;
        }

        void close() override
        {
            slow();
            std::lock_guard lock(m_mutex);
            m_open = false;
            if (m_after_close)
            {
                change(*m_after_close);
                m_after_close.reset();
            }
        }

        size_t text_size() override
        {
            std::lock_guard lock(m_mutex);
            if (!m_open) return 0;
            render();
            return m_content.text.size() + 1;
        }

        bool read_text(std::string& text) override
        {
            slow();
            std::lock_guard lock(m_mutex);
            text.clear();
            if (!m_open) return false;
            render();
            ++m_reads;
            text.reserve(m_content.text.size());
            text.assign(m_content.text);
            return true;
        }

      private:
        struct Content
        {
            std::string text;
            int flags = 0;
        };

        void slow() const
        {
            if (m_delay_ms > 0) std::this_thread::sleep_for(std::chrono::milliseconds(m_delay_ms));
        }

        void change(const Content& content) // m_mutex held
        {
            m_content = content;
            m_rendered = false;
            ++m_sequence;
        }

        void render() // m_mutex held: the owner renders a delayed text, which Windows counts as a change
        {
            if (!(m_content.flags & kDelayed) || m_rendered) return;
            m_rendered = true;
            ++m_sequence;
        }

        const int m_delay_ms;
        std::mutex m_mutex;
        Content m_content;
        std::optional<Content> m_after_close; // a put while open
        std::optional<Content> m_before_open; // stage()
        uint32_t m_sequence = 1;
        bool m_open = false;
        bool m_rendered = false;
        int m_looks = 0, m_opens = 0, m_reads = 0;
    };

    // One fake: the worker owns the scripted clipboard, the test reaches it through `clipboard`.
    struct FakeWatch
    {
        ScriptedClipboard* clipboard = nullptr;
        std::unique_ptr<sbcoop::ClipboardWorker> worker;
    };

    // The live fakes. Never destroyed (as module_state's objects); one lock for the table.
    class FakeWatches
    {
      public:
        int64_t add(std::unique_ptr<FakeWatch> fake)
        {
            std::lock_guard lock(m_mutex);
            const int64_t handle = m_next++;
            m_fakes[handle] = std::move(fake);
            return handle;
        }

        FakeWatch* find(int64_t handle)
        {
            std::lock_guard lock(m_mutex);
            const auto it = m_fakes.find(handle);
            return it == m_fakes.end() ? nullptr : it->second.get();
        }

        void remove(int64_t handle)
        {
            std::unique_ptr<FakeWatch> gone;
            {
                std::lock_guard lock(m_mutex);
                const auto it = m_fakes.find(handle);
                if (it == m_fakes.end()) return;
                gone = std::move(it->second);
                m_fakes.erase(it);
            }
            // the worker stops (its thread joined) outside the lock
        }

      private:
        std::mutex m_mutex;
        std::map<int64_t, std::unique_ptr<FakeWatch>> m_fakes;
        int64_t m_next = 1;
    };

    FakeWatches& fakes()
    {
        static auto* instance = new FakeWatches();
        return *instance;
    }

    // `text` as the code decoder spells it (upper case, O as 0, I and L as 1, '-' and blanks dropped), into
    // `out`. Its length.
    size_t spelled(const char* text, char* out, size_t room)
    {
        size_t n = 0;
        for (const char* p = text; *p && n < room; ++p)
        {
            char c = *p;
            if (c == '-' || c == ' ' || c == '\t' || c == '\r' || c == '\n') continue;
            if (c >= 'a' && c <= 'z') c = static_cast<char>(c - 'a' + 'A');
            if (c == 'O') c = '0';
            if (c == 'I' || c == 'L') c = '1';
            out[n++] = c;
        }
        return n;
    }

    // Looks for a needle in committed, readable memory only (VirtualQuery), remembering the last range it
    // asked about.
    class MemorySearch
    {
      public:
        MemorySearch(const char* needle, size_t size) : m_needle(needle), m_size(size) {}

        bool holds(const char* begin, const char* end)
        {
            for (const char* p = begin; p < end;)
            {
                if (p < m_known_begin || p >= m_known_end)
                {
                    MEMORY_BASIC_INFORMATION info{};
                    if (!::VirtualQuery(p, &info, sizeof(info))) return false;
                    constexpr DWORD kReadable = PAGE_READONLY | PAGE_READWRITE | PAGE_WRITECOPY | PAGE_EXECUTE_READ |
                                                PAGE_EXECUTE_READWRITE | PAGE_EXECUTE_WRITECOPY;
                    m_known_begin = static_cast<const char*>(info.BaseAddress);
                    m_known_end = m_known_begin + info.RegionSize;
                    m_known_readable =
                        info.State == MEM_COMMIT && (info.Protect & kReadable) != 0 && (info.Protect & PAGE_GUARD) == 0;
                }
                const char* stop = std::min(end, m_known_end);
                if (m_known_readable && find(p, stop)) return true;
                p = stop;
            }
            return false;
        }

      private:
        bool find(const char* at, const char* stop) const
        {
            while (stop - at >= static_cast<ptrdiff_t>(m_size))
            {
                at = static_cast<const char*>(std::memchr(at, m_needle[0], static_cast<size_t>(stop - at) - m_size + 1));
                if (!at) return false;
                if (std::memcmp(at, m_needle, m_size) == 0) return true;
                ++at;
            }
            return false;
        }

        const char* m_needle;
        size_t m_size;
        const char* m_known_begin = nullptr;
        const char* m_known_end = nullptr;
        bool m_known_readable = false;
    };
} // namespace

extern "C"
{
    // A fake whose watch looks every watch_every_ms (0 or less: the DLL's own 500 ms), every clipboard call
    // taking delay_ms. Its handle, or 0.
    __declspec(dllexport) int64_t sbcoop_c_fake_clipboard_new(int watch_every_ms, int delay_ms)
    {
        try
        {
            auto board = std::make_unique<ScriptedClipboard>(delay_ms < 0 ? 0 : delay_ms);
            auto fake = std::make_unique<FakeWatch>();
            fake->clipboard = board.get();
            const auto every = watch_every_ms > 0 ? std::chrono::milliseconds(watch_every_ms)
                                                  : std::chrono::milliseconds(sbcoop::ClipboardWorker::kWatchEvery);
            fake->worker = std::make_unique<sbcoop::ClipboardWorker>(std::move(board), every);
            return fakes().add(std::move(fake));
        }
        catch (...)
        {
            return 0;
        }
    }

    // One change of the content (flags: see ScriptedClipboard). 0 for no such handle.
    __declspec(dllexport) int sbcoop_c_fake_clipboard_put(int64_t handle, const char* text, int flags)
    {
        FakeWatch* fake = fakes().find(handle);
        if (!fake || !text) return 0;
        fake->clipboard->put(std::string(text, strnlen(text, 4096)), flags);
        return 1;
    }

    // A change that lands just before the fake's next open (flags as for put). 0 for no such handle.
    __declspec(dllexport) int sbcoop_c_fake_clipboard_stage(int64_t handle, const char* text, int flags)
    {
        FakeWatch* fake = fakes().find(handle);
        if (!fake || !text) return 0;
        fake->clipboard->stage(std::string(text, strnlen(text, 4096)), flags);
        return 1;
    }

    // SBNet_ClipboardWatch(on) of this fake: 1 for ok.
    __declspec(dllexport) int sbcoop_c_fake_clipboard_watch(int64_t handle, int on)
    {
        FakeWatch* fake = fakes().find(handle);
        return fake && fake->worker->watch(on != 0) ? 1 : 0;
    }

    // SBNet_ClipboardReply of this fake: the code's length, -1 for nil (or no such handle), -2 too small.
    __declspec(dllexport) int sbcoop_c_fake_clipboard_reply(int64_t handle, char* out, int capacity)
    {
        FakeWatch* fake = fakes().find(handle);
        std::string code;
        if (!fake || !fake->worker->reply(code)) return -1;
        if (!out || capacity <= 0 || static_cast<int64_t>(code.size()) >= capacity) return -2;
        std::memcpy(out, code.c_str(), code.size() + 1);
        return static_cast<int>(code.size());
    }

    // How often the watch read the sequence number, opened the clipboard and read its text. 0 for no handle.
    __declspec(dllexport) int sbcoop_c_fake_clipboard_counts(int64_t handle, int* looks, int* opens, int* reads)
    {
        FakeWatch* fake = fakes().find(handle);
        if (!fake) return 0;
        int l = 0, o = 0, r = 0;
        fake->clipboard->counts(l, o, r);
        if (looks) *looks = l;
        if (opens) *opens = o;
        if (reads) *reads = r;
        return 1;
    }

    // Stops the fake's worker (its thread joined) and forgets the handle.
    __declspec(dllexport) void sbcoop_c_fake_clipboard_free(int64_t handle) { fakes().remove(handle); }

    // Whether the C runtime's heap (its blocks in use and its freed ones) holds the last `tail` characters
    // (at most 64) of `text` as the code decoder spells it: 1 yes, 0 no, -1 when it cannot tell. The needle
    // lives on this stack only, and nothing is allocated while the heap is walked.
    __declspec(dllexport) int sbcoop_c_heap_holds(const char* text, int tail)
    {
        if (!text || tail <= 0 || tail > 64) return -1;
        char spelling[257];
        const size_t length = spelled(text, spelling, sizeof(spelling));
        if (length < static_cast<size_t>(tail)) return -1;
        MemorySearch search(spelling + length - tail, static_cast<size_t>(tail));
        HANDLE heap = reinterpret_cast<HANDLE>(_get_heap_handle());
        if (!heap || !::HeapLock(heap)) return -1;
        int found = 0;
        PROCESS_HEAP_ENTRY entry{};
        while (!found && ::HeapWalk(heap, &entry))
        {
            if (entry.wFlags & (PROCESS_HEAP_REGION | PROCESS_HEAP_UNCOMMITTED_RANGE)) continue;
            const char* data = static_cast<const char*>(entry.lpData);
            if (search.holds(data, data + entry.cbData)) found = 1;
        }
        const bool walked = found || ::GetLastError() == ERROR_NO_MORE_ITEMS;
        ::HeapUnlock(heap);
        ::SecureZeroMemory(spelling, sizeof(spelling));
        return walked ? found : -1;
    }
}
