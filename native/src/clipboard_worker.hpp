// SBNet_CopyText, SBNet_PasteText, SBNet_ClipboardWatch and SBNet_ClipboardReply (spec section 7) off the
// game thread: one helper thread, started at the first use, does every clipboard call through its backend
// and serves its window's messages in between. copy() only hands the text over. paste() asks the thread to
// read the clipboard once and waits at most kPasteWait for the answer (a clipboard owner that hangs cannot
// hold the game longer); a late answer is dropped. While auto-accept watches, the thread also looks at the
// clipboard every watch_every (ClipboardWatch) and keeps the reply code a change brought; watch() and
// reply() never wait for it. The DLL's worker lives as long as the process; a test's one stops when
// destroyed.
#pragma once

#include "clipboard_backend.hpp"

#include <chrono>
#include <condition_variable>
#include <cstdint>
#include <memory>
#include <mutex>
#include <string>
#include <thread>

namespace sbcoop
{
    class ClipboardWatch;

    class ClipboardWorker
    {
      public:
        static constexpr auto kPasteWait = std::chrono::milliseconds(200);
        static constexpr auto kWatchEvery = std::chrono::milliseconds(500);
        static constexpr size_t kMaxCopy = 1024;

        explicit ClipboardWorker(std::unique_ptr<ClipboardBackend> backend,
                                 std::chrono::milliseconds watch_every = kWatchEvery);
        ~ClipboardWorker();
        ClipboardWorker(const ClipboardWorker&) = delete;
        ClipboardWorker& operator=(const ClipboardWorker&) = delete;

        // False for text that is empty, too long or holds a NUL, or when the helper thread cannot run.
        bool copy(const std::string& text);
        // The clipboard's text (printable ASCII, see ClipboardBackend::paste); false when there is none,
        // or no answer came within kPasteWait.
        bool paste(std::string& text);
        // Auto-accept's watch. On: from the thread's next turn, the changes of the clipboard are looked at;
        // what was on it before is not. Off: no more looks, and a kept code not yet taken is dropped.
        // Returns at once; false when the helper thread cannot run.
        bool watch(bool on);
        // The reply code the watch kept, once; false when there is none. Never waits.
        bool reply(std::string& code);

      private:
        bool ensure_started(); // m_mutex held
        void run();
        void wake();
        void keep(std::string& code, uint64_t generation); // the helper thread hands over what a look found

        std::unique_ptr<ClipboardBackend> m_backend;
        const std::chrono::milliseconds m_watch_every;
        std::mutex m_mutex;
        std::condition_variable m_answered;
        std::thread m_thread;
        void* m_wake = nullptr; // a Windows event: requests wake the thread without missing its messages
        bool m_started = false;
        bool m_failed = false;
        bool m_stop = false;
        bool m_copy_pending = false;
        std::string m_copy_text;
        uint64_t m_paste_asked = 0;
        uint64_t m_paste_answered = 0;
        bool m_paste_ok = false;
        std::string m_paste_text;
        bool m_watch_on = false;
        uint64_t m_watch_generation = 0; // a new one at each watch(true): the watch starts over
        std::string m_reply;             // the code the watch kept, until reply() takes it
    };
} // namespace sbcoop
