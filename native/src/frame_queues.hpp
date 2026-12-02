// The frames of one client connection waiting between the game thread and the connection's thread,
// both ways, bounded: outgoing reliable bytes (refused past 8 MiB of backlog), outgoing poses (unreliable,
// at most 128, refused once 2 MiB of reliable data backs up), and incoming frames for SBNet_Poll (at most
// 8192 and 16 MiB: on overflow the oldest pose goes first, so joins, leaves and appearances are kept).
// Thread-safe.
#pragma once

#include <atomic>
#include <cstddef>
#include <cstdint>
#include <deque>
#include <mutex>
#include <string>
#include <string_view>

namespace sbcoop
{
    class FrameQueues
    {
      public:
        static constexpr size_t kMaxInFrames = 8192;
        static constexpr size_t kMaxInBytes = 16 * 1024 * 1024;
        static constexpr size_t kMaxOutBacklog = 2 * 1024 * 1024; // droppable messages are refused beyond this
        static constexpr size_t kHardOutBacklog = 8 * 1024 * 1024;
        static constexpr size_t kMaxUnreliableQueue = 128;

        // The game thread: `connected` says whether poses may go (they wait for no handshake).
        bool send(std::string_view text, bool droppable, bool connected);
        bool poll(std::string& out);
        std::string stats() const;

        // The connection's thread.
        void push_in(std::string frame);
        void take_outgoing(std::string& reliable, std::deque<std::string>& unreliable);
        void set_link_backlog(size_t bytes) { m_link_backlog = bytes; }
        void count_sent_bytes(size_t bytes);
        void count_received_bytes(size_t bytes);

      private:
        mutable std::mutex m_mutex;
        std::atomic<size_t> m_link_backlog{0};
        std::string m_out;                       // framed reliable bytes waiting to be sent
        std::deque<std::string> m_out_unreliable; // whole messages (poses) waiting to be sent
        std::deque<std::string> m_in;             // received messages waiting for Lua
        size_t m_in_bytes = 0;
        uint64_t m_sent_frames = 0, m_recv_frames = 0, m_dropped_out = 0, m_dropped_in = 0, m_sent_bytes = 0,
                 m_recv_bytes = 0;
    };
} // namespace sbcoop
