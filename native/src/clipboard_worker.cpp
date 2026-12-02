#include "clipboard_worker.hpp"

#include "clipboard_watch.hpp"

#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>

#include <algorithm>

namespace sbcoop
{
    namespace
    {
        using Clock = std::chrono::steady_clock;
        constexpr DWORD kIdleWaitMs = 1000; // a turn of the thread with nothing to do
    } // namespace

    ClipboardWorker::ClipboardWorker(std::unique_ptr<ClipboardBackend> backend, std::chrono::milliseconds watch_every)
        : m_backend(std::move(backend)), m_watch_every(watch_every)
    {
    }

    ClipboardWorker::~ClipboardWorker()
    {
        {
            std::lock_guard lock(m_mutex);
            m_stop = true;
        }
        wake();
        if (m_thread.joinable()) m_thread.join();
        if (m_wake) ::CloseHandle(static_cast<HANDLE>(m_wake));
        ClipboardWatch::wipe(m_reply);
    }

    void ClipboardWorker::wake()
    {
        if (m_wake) ::SetEvent(static_cast<HANDLE>(m_wake));
    }

    bool ClipboardWorker::ensure_started()
    {
        if (m_started) return !m_failed;
        m_started = true;
        m_wake = ::CreateEventW(nullptr, FALSE, FALSE, nullptr);
        if (!m_wake || !m_backend)
        {
            m_failed = true;
            return false;
        }
        try
        {
            m_thread = std::thread([this] { run(); });
        }
        catch (...)
        {
            m_failed = true;
        }
        return !m_failed;
    }

    bool ClipboardWorker::copy(const std::string& text)
    {
        if (text.empty() || text.size() > kMaxCopy || text.find('\0') != std::string::npos) return false;
        {
            std::lock_guard lock(m_mutex);
            if (!ensure_started()) return false;
            m_copy_text = text; // a copy that has not run yet is replaced by the newer one
            m_copy_pending = true;
        }
        wake();
        return true;
    }

    bool ClipboardWorker::paste(std::string& text)
    {
        std::unique_lock lock(m_mutex);
        if (!ensure_started()) return false;
        const uint64_t ticket = ++m_paste_asked;
        lock.unlock();
        wake();
        lock.lock();
        if (!m_answered.wait_for(lock, kPasteWait, [&] { return m_paste_answered >= ticket || m_failed; })) return false;
        if (m_failed || m_paste_answered != ticket || !m_paste_ok) return false;
        text = m_paste_text;
        return !text.empty();
    }

    bool ClipboardWorker::watch(bool on)
    {
        {
            std::lock_guard lock(m_mutex);
            if (!on)
            {
                m_watch_on = false;
                ClipboardWatch::wipe(m_reply);
                if (!m_started) return true; // nothing was ever watched
            }
            else
            {
                if (!ensure_started()) return false;
                if (m_watch_on) return true; // already watching: it goes on as it is
                m_watch_on = true;
                ++m_watch_generation;
            }
        }
        wake();
        return true;
    }

    bool ClipboardWorker::reply(std::string& code)
    {
        std::lock_guard lock(m_mutex);
        if (m_reply.empty()) return false;
        code = m_reply;
        ClipboardWatch::wipe(m_reply);
        return true;
    }

    void ClipboardWorker::keep(std::string& code, uint64_t generation)
    {
        {
            std::lock_guard lock(m_mutex);
            if (m_watch_on && m_watch_generation == generation) // not stopped (or restarted) meanwhile
            {
                ClipboardWatch::wipe(m_reply);
                m_reply = code;
            }
        }
        ClipboardWatch::wipe(code);
    }

    void ClipboardWorker::run()
    {
        bool ready = false;
        try
        {
            ready = m_backend->begin();
        }
        catch (...)
        {
            ready = false;
        }
        if (!ready)
        {
            std::lock_guard lock(m_mutex);
            m_failed = true;
            m_answered.notify_all();
            return;
        }
        ClipboardWatch reply_watch(*m_backend);
        uint64_t watching = 0; // the watch generation the looks belong to; 0: not watching
        Clock::time_point next_look{};
        for (;;)
        {
            DWORD wait_ms = kIdleWaitMs;
            if (watching)
            {
                const auto left = std::chrono::duration_cast<std::chrono::milliseconds>(next_look - Clock::now()).count();
                wait_ms = left <= 0 ? 0 : static_cast<DWORD>(std::min<long long>(left, kIdleWaitMs));
            }
            // Waits for a request while serving the window's messages (a sent WM_DESTROYCLIPBOARD among them).
            HANDLE wake = static_cast<HANDLE>(m_wake);
            ::MsgWaitForMultipleObjectsEx(1, &wake, wait_ms, QS_ALLINPUT, MWMO_INPUTAVAILABLE);
            MSG msg;
            while (::PeekMessageW(&msg, nullptr, 0, 0, PM_REMOVE)) ::DispatchMessageW(&msg);
            std::string copy_text;
            bool copy_now = false;
            uint64_t ticket = 0;
            uint64_t generation = 0;
            {
                std::lock_guard lock(m_mutex);
                if (m_stop) break;
                copy_now = m_copy_pending;
                copy_text.swap(m_copy_text);
                m_copy_pending = false;
                if (m_paste_asked > m_paste_answered) ticket = m_paste_asked;
                if (m_watch_on) generation = m_watch_generation;
            }
            try
            {
                if (copy_now) m_backend->copy(copy_text);
                if (ticket)
                {
                    std::string pasted;
                    const bool ok = m_backend->paste(pasted);
                    std::lock_guard lock(m_mutex);
                    m_paste_answered = ticket;
                    m_paste_ok = ok;
                    m_paste_text = std::move(pasted);
                    m_answered.notify_all();
                }
            }
            catch (...) // nothing escapes the helper thread
            {
                std::lock_guard lock(m_mutex);
                m_paste_answered = ticket;
                m_paste_ok = false;
                m_answered.notify_all();
            }
            try
            {
                if (generation != watching) // watching started, started over, or stopped
                {
                    if (generation) reply_watch.start(); // first: a look never runs without its starting point
                    watching = generation;
                    next_look = Clock::now() + m_watch_every;
                }
                else if (watching && Clock::now() >= next_look)
                {
                    next_look = Clock::now() + m_watch_every;
                    std::string code;
                    if (reply_watch.poll(code)) keep(code, watching);
                }
            }
            catch (...) // nothing escapes the helper thread: the next look tries again
            {
            }
        }
        try
        {
            m_backend->end();
        }
        catch (...)
        {
        }
    }
} // namespace sbcoop
