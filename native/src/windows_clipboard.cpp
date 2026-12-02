#include "windows_clipboard.hpp"

#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>

#include <chrono>
#include <cstring>
#include <thread>

extern "C" IMAGE_DOS_HEADER __ImageBase; // this DLL's own module (its window class is registered under it)

namespace sbcoop
{
    namespace
    {
        constexpr wchar_t kWindowClass[] = L"SBCoopClipboardOwner";
        constexpr int kOpenAttempts = 10; // another program may hold the clipboard for a moment
        constexpr auto kOpenRetry = std::chrono::milliseconds(10);

        // A movable global block holding `size` bytes of `data` (what SetClipboardData takes).
        HGLOBAL global_copy(const void* data, size_t size)
        {
            HGLOBAL block = ::GlobalAlloc(GMEM_MOVEABLE, size);
            if (!block) return nullptr;
            void* p = ::GlobalLock(block);
            if (!p)
            {
                ::GlobalFree(block);
                return nullptr;
            }
            std::memcpy(p, data, size);
            ::GlobalUnlock(block);
            return block;
        }

        // UTF-16 as Lua may get it, appended to `out` (until it holds `limit` characters, or a NUL): printable
        // ASCII; tab, CR and LF as spaces; anything else '?'.
        void append_safe(const wchar_t* text, size_t length, size_t limit, std::string& out)
        {
            for (size_t i = 0; i < length && out.size() < limit; ++i)
            {
                const wchar_t c = text[i];
                if (c == 0) break;
                if (c == L'\t' || c == L'\r' || c == L'\n')
                    out.push_back(' ');
                else if (c >= 0x20 && c <= 0x7E)
                    out.push_back(static_cast<char>(c));
                else
                    out.push_back('?');
            }
        }

        // SetClipboardData owns the block once it succeeds; otherwise it is ours to free.
        bool place(UINT format, const void* data, size_t size)
        {
            if (format == 0) return false;
            HGLOBAL block = global_copy(data, size);
            if (!block) return false;
            if (::SetClipboardData(format, block)) return true;
            ::GlobalFree(block);
            return false;
        }
    } // namespace

    std::string WindowsClipboard::lua_safe(const wchar_t* text, size_t length)
    {
        std::string out;
        append_safe(text, length, kMaxPaste, out);
        return out;
    }

    bool WindowsClipboard::begin()
    {
        HINSTANCE instance = reinterpret_cast<HINSTANCE>(&__ImageBase);
        WNDCLASSEXW wc{};
        wc.cbSize = sizeof(wc);
        wc.lpfnWndProc = ::DefWindowProcW;
        wc.hInstance = instance;
        wc.lpszClassName = kWindowClass;
        ::RegisterClassExW(&wc); // fails harmlessly when the class exists already
        m_window = ::CreateWindowExW(0, kWindowClass, L"", 0, 0, 0, 0, 0, HWND_MESSAGE, nullptr, instance, nullptr);
        m_exclude = ::RegisterClipboardFormatW(L"ExcludeClipboardContentFromMonitorProcessing");
        m_viewer_ignore = ::RegisterClipboardFormatW(L"Clipboard Viewer Ignore");
        return m_window != nullptr;
    }

    void WindowsClipboard::end()
    {
        if (m_window) ::DestroyWindow(static_cast<HWND>(m_window));
        m_window = nullptr;
    }

    bool WindowsClipboard::open_clipboard()
    {
        for (int attempt = 0; attempt < kOpenAttempts; ++attempt)
        {
            if (::OpenClipboard(static_cast<HWND>(m_window))) return true;
            std::this_thread::sleep_for(kOpenRetry);
        }
        return false;
    }

    bool WindowsClipboard::copy(const std::string& text)
    {
        if (!m_window || text.size() > 4096) return false;
        const int wide = ::MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, text.data(), static_cast<int>(text.size()),
                                               nullptr, 0);
        if (wide <= 0 && !text.empty()) return false;
        std::wstring w(static_cast<size_t>(wide), L'\0');
        if (wide > 0)
            ::MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, text.data(), static_cast<int>(text.size()), w.data(), wide);
        if (!open_clipboard()) return false;
        bool ok = ::EmptyClipboard() != FALSE;
        ok = ok && place(CF_UNICODETEXT, w.c_str(), (w.size() + 1) * sizeof(wchar_t));
        const DWORD no = 0;
        if (ok)
        {
            // keep the code out of the clipboard history (Win+V) and the cloud clipboard
            place(::RegisterClipboardFormatW(L"ExcludeClipboardContentFromMonitorProcessing"), &no, sizeof(no));
            place(::RegisterClipboardFormatW(L"CanIncludeInClipboardHistory"), &no, sizeof(no));
            place(::RegisterClipboardFormatW(L"CanUploadToCloudClipboard"), &no, sizeof(no));
        }
        ::CloseClipboard();
        return ok;
    }

    bool WindowsClipboard::paste(std::string& text)
    {
        text.clear();
        if (!m_window || !::IsClipboardFormatAvailable(CF_UNICODETEXT) || !open_clipboard()) return false;
        bool ok = false;
        if (HANDLE data = ::GetClipboardData(CF_UNICODETEXT))
        {
            const size_t bytes = ::GlobalSize(data);
            if (const auto* p = static_cast<const wchar_t*>(::GlobalLock(data)))
            {
                text = lua_safe(p, bytes / sizeof(wchar_t));
                ::GlobalUnlock(data);
                ok = true;
            }
        }
        ::CloseClipboard();
        return ok;
    }

    // ---- auto-accept's watch (ClipboardWatch decides what is read; these only ask Windows) -------------
    uint32_t WindowsClipboard::sequence() { return ::GetClipboardSequenceNumber(); }

    bool WindowsClipboard::watchable()
    {
        if (!m_exclude || !m_viewer_ignore) return false; // what the content asks cannot be told: never read
        return ::IsClipboardFormatAvailable(CF_UNICODETEXT) && !::IsClipboardFormatAvailable(m_exclude) &&
               !::IsClipboardFormatAvailable(m_viewer_ignore);
    }

    bool WindowsClipboard::open() { return m_window && ::OpenClipboard(static_cast<HWND>(m_window)); }

    void WindowsClipboard::close() { ::CloseClipboard(); }

    size_t WindowsClipboard::text_size()
    {
        HANDLE data = ::GetClipboardData(CF_UNICODETEXT);
        return data ? ::GlobalSize(data) / sizeof(wchar_t) : 0;
    }

    bool WindowsClipboard::read_text(std::string& text)
    {
        text.clear();
        HANDLE data = ::GetClipboardData(CF_UNICODETEXT);
        if (!data) return false;
        size_t length = ::GlobalSize(data) / sizeof(wchar_t);
        if (length > kMaxPaste) length = kMaxPaste;
        text.reserve(length); // before the lock: the text is then written once, into this room
        const auto* p = static_cast<const wchar_t*>(::GlobalLock(data));
        if (!p) return false;
        append_safe(p, length, length, text);
        ::GlobalUnlock(data);
        return true;
    }
} // namespace sbcoop
