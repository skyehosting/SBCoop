// The Windows clipboard (spec section 7) for ClipboardWorker's thread. OpenClipboard needs an owner
// window for SetClipboardData to work, so this makes a hidden message-only window on that thread (the
// worker serves its messages: another program emptying the clipboard sends it WM_DESTROYCLIPBOARD and
// must not hang). A copy also places the registered formats that keep the code out of the clipboard
// history and the cloud clipboard: ExcludeClipboardContentFromMonitorProcessing (any data), and
// CanIncludeInClipboardHistory and CanUploadToCloudClipboard, each a DWORD 0. A paste reads
// CF_UNICODETEXT once. Auto-accept's watch looks through the thin Win32 calls of ClipboardBackend
// (ClipboardWatch decides what is read).
#pragma once

#include "clipboard_backend.hpp"

#include <string>

namespace sbcoop
{
    class WindowsClipboard final : public ClipboardBackend
    {
      public:
        static constexpr size_t kMaxPaste = 1024; // characters read from the clipboard

        bool begin() override;
        bool copy(const std::string& text) override;
        bool paste(std::string& text) override;
        void end() override;

        uint32_t sequence() override;
        bool watchable() override;
        bool open() override;
        void close() override;
        size_t text_size() override;
        bool read_text(std::string& text) override;

        // UTF-16 to what Lua may get: printable ASCII; tab, CR and LF as spaces; anything else '?'.
        static std::string lua_safe(const wchar_t* text, size_t length);

      private:
        bool open_clipboard();

        void* m_window = nullptr; // HWND
        unsigned m_exclude = 0;   // the registered formats that ask watchers to skip the content
        unsigned m_viewer_ignore = 0;
    };
} // namespace sbcoop
