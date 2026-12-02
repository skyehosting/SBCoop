// What ClipboardWorker does the clipboard through: WindowsClipboard in the DLL, a fake in the tests (one
// that is slow on purpose, to show that the game thread never waits for the clipboard). Every call comes
// from the worker's own thread.
#pragma once

#include <cstddef>
#include <cstdint>
#include <string>

namespace sbcoop
{
    class ClipboardBackend
    {
      public:
        virtual ~ClipboardBackend() = default;
        // Before anything else, on the worker thread (WindowsClipboard makes its owner window here).
        virtual bool begin() = 0;
        // `text`: NUL-free UTF-8.
        virtual bool copy(const std::string& text) = 0;
        // The clipboard's text, made safe for Lua: printable ASCII, any other character shown as '?'.
        virtual bool paste(std::string& text) = 0;
        // The worker is ending (tests only: the DLL's worker lives as long as the process).
        virtual void end() {}

        // What auto-accept's ClipboardWatch looks through (spec section 7). A backend that cannot watch
        // keeps these defaults: nothing on it is ever watchable, so nothing of it is ever read.
        // GetClipboardSequenceNumber: a new number at every change of the content. Opens nothing.
        virtual uint32_t sequence() { return 0; }
        // The content holds CF_UNICODETEXT and does not ask programs that watch the clipboard to leave it
        // alone (the registered formats ExcludeClipboardContentFromMonitorProcessing and "Clipboard Viewer
        // Ignore", which password managers and the mod's own copies set). Opens nothing.
        virtual bool watchable() { return false; }
        // OpenClipboard, one attempt (false: another program holds it); close() ends what open() began.
        virtual bool open() { return false; }
        virtual void close() {}
        // While open: the size of CF_UNICODETEXT in characters by GlobalSize (its NUL included), its text not
        // read. Its GetClipboardData renders a text that its program supplies only on demand (Windows counts
        // that render as a change) and lends this process a block that holds all of it.
        virtual size_t text_size() { return 0; }
        // While open: that text made safe as paste() does it, into `text` (its room reserved first, so no
        // partial copy of it is left behind in freed memory).
        virtual bool read_text(std::string& text)
        {
            text.clear();
            return false;
        }
    };
} // namespace sbcoop
