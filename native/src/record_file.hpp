// The text files the DLL's own threads write (1.3.0: moved here from freeze_recorder.cpp, unchanged in what it writes,
// so the performance recorder writes the same way): a file made with NtCreateFile relative to a folder handle opened
// beforehand (CreateFileW would allocate the NT form of the path from the process heap), written through a fixed
// buffer, each line formatted on the stack. The text helpers beside it allocate nothing either; to_wide (a path as
// Lua's io.open reads it) does, so it runs at start only.
#pragma once

#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>
#include <winternl.h>

#include <algorithm>
#include <cstdarg>
#include <cstddef>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <string>
#include <string_view>

namespace sbcoop::record
{
    // UTF-16 text as printable ASCII ('?' for anything else, a space for control characters), NUL-terminated.
    inline void narrow(const wchar_t* text, size_t length, char* out, size_t room)
    {
        size_t n = 0;
        for (size_t i = 0; i < length && n + 1 < room && text[i]; ++i)
        {
            const wchar_t c = text[i];
            out[n++] = c < 0x20 ? ' ' : (c < 0x7F && c != L'"') ? static_cast<char>(c) : '?';
        }
        out[n] = 0;
    }

    // Text as it goes in the file: control characters as spaces (one step, one line), up to a NUL.
    inline void printable(std::string_view text, char* out, size_t room)
    {
        size_t n = 0;
        for (; n < text.size() && text[n] && n + 1 < room; ++n)
        {
            const unsigned char c = static_cast<unsigned char>(text[n]);
            out[n] = (c < 0x20 || c == 0x7F) ? ' ' : static_cast<char>(c);
        }
        out[n] = 0;
    }

    // A thread's name (SetThreadDescription; GetThreadDescription would allocate), or "".
    inline void thread_name(HANDLE thread, char* out, size_t room)
    {
        out[0] = 0;
        if (!thread) return;
        alignas(8) unsigned char buffer[sizeof(UNICODE_STRING) + 128 * sizeof(wchar_t)];
        ULONG length = 0;
        if (::NtQueryInformationThread(thread, ThreadNameInformation, buffer, sizeof(buffer), &length) < 0) return;
        const auto* name = reinterpret_cast<const UNICODE_STRING*>(buffer);
        const auto* chars = reinterpret_cast<const unsigned char*>(name->Buffer);
        if (!chars || chars < buffer || chars + name->Length > buffer + sizeof(buffer)) return;
        narrow(name->Buffer, name->Length / sizeof(wchar_t), out, room);
    }

    // The path as Lua's io.open reads it (the C runtime's narrow file names: the ANSI code page unless file
    // APIs were switched to OEM), or "" when it does not convert.
    inline std::wstring to_wide(std::string_view text)
    {
        if (text.empty() || text.size() > 1024) return {};
        const UINT page = ::AreFileApisANSI() ? CP_ACP : CP_OEMCP;
        const int size = static_cast<int>(text.size());
        const int wide = ::MultiByteToWideChar(page, MB_ERR_INVALID_CHARS, text.data(), size, nullptr, 0);
        if (wide <= 0) return {};
        std::wstring out(static_cast<size_t>(wide), L'\0');
        if (::MultiByteToWideChar(page, MB_ERR_INVALID_CHARS, text.data(), size, out.data(), wide) != wide) return {};
        return out;
    }

    // The record file: made (or opened) relative to the folder handle with NtCreateFile, written through a fixed
    // buffer, each line formatted on the stack. A write that fails makes close() say so.
    class RecordFile
    {
      public:
        enum class Open
        {
            Append,       // add to what is there
            StartOverBig, // add, but empty it first when it has reached max_bytes (the freeze record)
            Empty,        // start it empty (1.3.0: a new performance log)
        };

        // `name` must outlive the file (it is the caller's preallocated buffer).
        RecordFile(HANDLE folder, const UNICODE_STRING& name, int64_t max_bytes = 0)
            : m_folder(folder), m_name(name), m_max_bytes(max_bytes)
        {
        }
        ~RecordFile() { close(); }
        RecordFile(const RecordFile&) = delete;
        RecordFile& operator=(const RecordFile&) = delete;

        bool open(Open mode)
        {
            UNICODE_STRING name = m_name;
            OBJECT_ATTRIBUTES attributes;
            InitializeObjectAttributes(&attributes, &name, OBJ_CASE_INSENSITIVE, m_folder, nullptr);
            IO_STATUS_BLOCK io{};
            HANDLE file = nullptr;
            const NTSTATUS status = ::NtCreateFile(
                &file, FILE_WRITE_DATA | FILE_APPEND_DATA | FILE_READ_ATTRIBUTES | SYNCHRONIZE, &attributes, &io, nullptr,
                FILE_ATTRIBUTE_NORMAL, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, FILE_OPEN_IF,
                FILE_NON_DIRECTORY_FILE | FILE_SYNCHRONOUS_IO_NONALERT, nullptr, 0);
            if (status < 0 || !file) return false;
            m_file = file;
            LARGE_INTEGER size{}, zero{};
            const bool empty_it = mode == Open::Empty ||
                                  (mode == Open::StartOverBig && ::GetFileSizeEx(file, &size) && size.QuadPart >= m_max_bytes);
            if (empty_it)
            {
                if (!::SetFilePointerEx(file, zero, nullptr, FILE_BEGIN) || !::SetEndOfFile(file)) m_failed = true;
            }
            else if (!::SetFilePointerEx(file, zero, nullptr, FILE_END))
                m_failed = true;
            return true;
        }

        void line(const char* format, ...)
        {
            char text[640];
            va_list args;
            va_start(args, format);
            const int n = std::vsnprintf(text, sizeof(text), format, args);
            va_end(args);
            if (n < 0) return;
            put(text, std::min<size_t>(static_cast<size_t>(n), sizeof(text) - 1));
            put("\r\n", 2);
        }

        // Writes what the buffer holds now (the file stays open; nothing is forced to the disk).
        void flush()
        {
            if (!m_file || m_used == 0) return;
            DWORD written = 0;
            if (!::WriteFile(m_file, m_buffer, static_cast<DWORD>(m_used), &written, nullptr) || written != m_used)
                m_failed = true;
            m_used = 0;
        }

        // Writes what is left and closes; false when the file could not be opened or a write failed.
        bool close()
        {
            if (!m_file) return false;
            flush();
            ::FlushFileBuffers(m_file);
            ::CloseHandle(m_file);
            m_file = nullptr;
            return !m_failed;
        }

        // The bytes given to line() since open (1.3.0: the performance log's cap).
        uint64_t written() const { return m_written; }

      private:
        void put(const char* text, size_t size)
        {
            m_written += size;
            while (size > 0)
            {
                if (m_used == sizeof(m_buffer)) flush();
                const size_t n = std::min(size, sizeof(m_buffer) - m_used);
                std::memcpy(m_buffer + m_used, text, n);
                m_used += n;
                text += n;
                size -= n;
            }
        }

        HANDLE m_folder;
        const UNICODE_STRING& m_name;
        const int64_t m_max_bytes;
        HANDLE m_file = nullptr;
        bool m_failed = false;
        size_t m_used = 0;
        uint64_t m_written = 0;
        char m_buffer[4096];
    };
} // namespace sbcoop::record
