// What auto-accept (spec 1.2.0 section 7) looks at on the clipboard, on ClipboardWorker's helper thread:
// a reply code copied after start(), and nothing else. Each look (poll(), every 500 ms) first compares
// GetClipboardSequenceNumber with the last change it handled, so nothing is opened while nothing changed.
// A change is skipped when it holds no CF_UNICODETEXT or asks watchers to leave it alone
// (ExcludeClipboardContentFromMonitorProcessing, "Clipboard Viewer Ignore": password managers, and the
// mod's own copies), and its text is read only when GlobalSize says it is at most kMaxChars characters
// (GetClipboardData, which that size needs, already renders a text whose program supplies it only on
// demand, and Windows lends this process a block with all of it). A clipboard another program holds is
// tried again at the next look. Only a text that starts like a reply code is decoded (codes::read: kind
// reply, CRC valid; the decoder wipes its own copies); this class wipes what it read (SecureZeroMemory)
// before dropping it, so no other clipboard text ever leaves this class.
#pragma once

#include "clipboard_backend.hpp"

#include <cstddef>
#include <cstdint>
#include <string>

namespace sbcoop
{
    class ClipboardWatch
    {
      public:
        static constexpr size_t kMaxChars = 256;

        explicit ClipboardWatch(ClipboardBackend& backend) : m_backend(backend) {}

        // Watching starts: the content on the clipboard now is not looked at. (Windows counts the first
        // render of a text supplied only on demand as a change: once another program pastes such a text,
        // it is looked at as if copied then.)
        void start();
        // One look. True with the code, spelled as it is printed (SBA1-XXXXXX-...), when the clipboard
        // changed to a reply code since the last look.
        bool poll(std::string& code);

        // Overwrites `text` (SecureZeroMemory) and empties it.
        static void wipe(std::string& text);

      private:
        ClipboardBackend& m_backend;
        uint32_t m_seen = 0; // the sequence number of the last change handled
    };
} // namespace sbcoop
