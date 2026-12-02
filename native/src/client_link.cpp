#include "client_link.hpp"

#include "udp_link.hpp"
#include "wire.hpp"

#include <chrono>
#include <deque>
#include <vector>

namespace sbcoop
{
    namespace
    {
        constexpr auto kSilenceLimit = std::chrono::seconds(20);
        constexpr int kByeCopies = 3; // spec section 1: BYE three times at a client disconnect
        constexpr int kWaitMs = 5;
        constexpr int kReadsPerRound = 512;
    } // namespace

    std::string ClientLink::error() const
    {
        std::lock_guard lock(m_mutex);
        return m_error;
    }

    void ClientLink::fail(const std::string& message)
    {
        std::lock_guard lock(m_mutex);
        m_error = message;
        m_state = static_cast<int>(State::Closed);
    }

    void ClientLink::pump(UdpSocket& socket, uint32_t session)
    {
        UdpLink link(
            session,
            [this, &socket](const std::string& datagram) {
                if (socket.send(datagram)) m_queues.count_sent_bytes(datagram.size());
            },
            std::chrono::steady_clock::now());
        FrameReader reader;
        std::string frame, stream;
        std::vector<std::string> messages;
        unsigned char buffer[2048];
        while (!cancelled())
        {
            {
                std::string reliable;
                std::deque<std::string> unreliable;
                m_queues.take_outgoing(reliable, unreliable);
                if (!reliable.empty()) link.queue_reliable(reliable);
                for (const auto& m : unreliable) link.send_unreliable(m);
            }
            socket.wait(kWaitMs);
            const auto now = std::chrono::steady_clock::now();
            for (int i = 0; i < kReadsPerRound; ++i)
            {
                size_t n = 0;
                Endpoint from;
                const auto r = socket.receive(buffer, sizeof(buffer), n, from);
                if (r == UdpSocket::Receive::Reset)
                {
                    fail("connection lost: the host stopped answering");
                    return;
                }
                if (r != UdpSocket::Receive::Datagram) break; // drained, or a datagram that could not be read
                m_queues.count_received_bytes(n);
                stream.clear();
                messages.clear();
                if (link.on_datagram(buffer, n, now, stream, messages) == UdpLink::Input::Bye)
                {
                    fail("the relay closed the connection");
                    return;
                }
                if (!stream.empty())
                {
                    reader.feed(stream.data(), stream.size());
                    for (;;)
                    {
                        const auto f = reader.next(frame);
                        if (f == FrameReader::Result::NeedMore) break;
                        if (f == FrameReader::Result::Invalid || has_nul(frame))
                        {
                            fail("relay sent an invalid frame");
                            return;
                        }
                        m_queues.push_in(std::move(frame));
                        frame.clear();
                    }
                }
                for (auto& m : messages)
                    if (!m.empty() && m.size() <= kMaxFrame && !has_nul(m)) m_queues.push_in(std::move(m));
            }
            link.pump(now);
            m_queues.set_link_backlog(link.backlog());
            if (link.dead(now) || now - link.last_heard() > kSilenceLimit)
            {
                fail("connection lost: no answer from the relay");
                return;
            }
        }
        for (int i = 0; i < kByeCopies; ++i) link.bye();
        m_state = static_cast<int>(State::Idle);
    }
} // namespace sbcoop
