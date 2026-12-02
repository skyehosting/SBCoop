#include "clipboard_watch.hpp"

#include "invite_code.hpp"

#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>

namespace sbcoop
{
    namespace
    {
        char upper(char c) { return (c >= 'a' && c <= 'z') ? static_cast<char>(c - 'a' + 'A') : c; }

        // "SBA" in any case after leading blanks: the only texts handed to the decoder at all.
        bool starts_like_reply(const std::string& text)
        {
            const size_t at = text.find_first_not_of(' ');
            return at != std::string::npos && text.size() - at >= 3 && upper(text[at]) == 'S' &&
                   upper(text[at + 1]) == 'B' && upper(text[at + 2]) == 'A';
        }

        // Closes what the backend's open() began, however the look ends.
        class OpenScope
        {
          public:
            explicit OpenScope(ClipboardBackend& backend) : m_backend(backend) {}
            ~OpenScope() { m_backend.close(); }
            OpenScope(const OpenScope&) = delete;
            OpenScope& operator=(const OpenScope&) = delete;

          private:
            ClipboardBackend& m_backend;
        };

        // The text read from the clipboard, wiped however the look ends.
        class WipedText
        {
          public:
            WipedText() = default;
            ~WipedText() { ClipboardWatch::wipe(value); }
            WipedText(const WipedText&) = delete;
            WipedText& operator=(const WipedText&) = delete;

            std::string value;
        };
    } // namespace

    void ClipboardWatch::wipe(std::string& text)
    {
        if (!text.empty()) ::SecureZeroMemory(text.data(), text.size());
        text.clear();
    }

    void ClipboardWatch::start() { m_seen = m_backend.sequence(); }

    bool ClipboardWatch::poll(std::string& code)
    {
        code.clear();
        const uint32_t sequence = m_backend.sequence();
        if (sequence == m_seen) return false; // nothing changed: nothing is opened
        if (!m_backend.watchable())
        {
            m_seen = sequence; // no text, or it asks to be left alone
            return false;
        }
        WipedText text;
        {
            if (!m_backend.open()) return false; // another program holds it: the next look tries again
            OpenScope open(m_backend);
            // No other program can change it while it is open: it must still be the content checked above.
            if (m_backend.sequence() != sequence) return false;
            const size_t size = m_backend.text_size(); // characters, its NUL included
            const bool read = size != 0 && size <= kMaxChars + 1 && m_backend.read_text(text.value);
            // Asking for a text its program renders only on demand (GetClipboardData) renders it, and Windows
            // counts that render as a change: the number after this look still stands for what it handled.
            m_seen = m_backend.sequence();
            if (!read) return false;
        }
        if (!starts_like_reply(text.value)) return false;
        const codes::Reading reading = codes::read(text.value);
        if (reading.kind != "reply" || reading.error != codes::Error::None) return false;
        code = codes::printed(text.value);
        return !code.empty();
    }
} // namespace sbcoop
