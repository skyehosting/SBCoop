// One client connection attempt and everything it owns, shared between NetClient (the game thread)
// and the attempt's own thread, so the thread can outlive a disconnect() without touching freed state:
// its state and last error, its frame queues, what a dial by code reports, and the port a code dial's
// socket holds until the thread lets it go. The established link's pump (UdpLink on a connected socket)
// runs here, whichever dial made the link.
#pragma once

#include "dial_report.hpp"
#include "frame_queues.hpp"
#include "udp_socket.hpp"

#include <atomic>
#include <cstdint>
#include <mutex>
#include <string>

namespace sbcoop
{
    class ClientLink
    {
      public:
        enum class State : int { Idle = 0, Connecting = 1, Connected = 2, Closed = 3 };

        State state() const { return static_cast<State>(m_state.load()); }
        std::string error() const;
        // disconnect(): the attempt's thread stops at its next round (it never waits for anything long).
        void cancel() { m_stop = true; }
        bool cancelled() const { return m_stop.load(); }

        // The attempt's thread.
        void fail(const std::string& message);
        void set_connected() { m_state = static_cast<int>(State::Connected); }
        // Runs the link on connected `socket` until it ends or is cancelled; a cancel ends it with BYE
        // three times and the state idle.
        void pump(UdpSocket& socket, uint32_t session);
        // A code dial's socket: the port it holds, and (once the thread closed it) that it let it go.
        void hold_port(uint16_t port) { m_port = port; }
        void release_port() { m_released = true; }
        bool holds(uint16_t port) const { return m_port.load() == port && !m_released.load(); }

        FrameQueues& queues() { return m_queues; }
        DialReport& report() { return m_report; }

      private:
        std::atomic<bool> m_stop{false};
        std::atomic<int> m_state{static_cast<int>(State::Connecting)};
        std::atomic<uint16_t> m_port{0};
        std::atomic<bool> m_released{false};
        mutable std::mutex m_mutex; // m_error
        std::string m_error;
        FrameQueues m_queues;
        DialReport m_report;
    };
} // namespace sbcoop
