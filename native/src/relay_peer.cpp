#include "relay_peer.hpp"

#include <string>
#include <vector>

namespace sbcoop
{
    RelayPeer::RelayPeer(int id, const Endpoint& address, uint32_t nonce, uint32_t session, UdpLink::Send send,
                         Clock::time_point now)
        : m_id(id), m_address(address), m_nonce(nonce), m_link(session, std::move(send), now)
    {
    }

    void RelayPeer::begin_closing(Clock::time_point now)
    {
        if (m_closing) return;
        m_closing = true;
        m_closing_since = now;
    }

    void RelayPeer::say_bye()
    {
        for (int i = 0; i < kByeCopies; ++i) m_link.bye();
    }

    void RelayPeer::on_datagram(const unsigned char* data, size_t size, Clock::time_point now, RelayRules& rules)
    {
        std::string stream;
        std::vector<std::string> messages;
        if (m_link.on_datagram(data, size, now, stream, messages) == UdpLink::Input::Bye)
        {
            m_dead = true;
            return;
        }
        if (m_closing) return;
        if (!stream.empty())
        {
            m_reader.feed(stream.data(), stream.size());
            std::string frame;
            for (;;)
            {
                const auto r = m_reader.next(frame);
                if (r == FrameReader::Result::NeedMore) break;
                if (r == FrameReader::Result::Invalid)
                {
                    rules.refuse(m_id, "frame size " + std::to_string(m_reader.last_length()) + " out of range");
                    return;
                }
                rules.receive(m_id, frame);
                if (m_closing || m_dead) return;
            }
        }
        for (const auto& message : messages)
        {
            if (message.size() > kMaxFrame) continue;
            rules.receive(m_id, message);
            if (m_closing || m_dead) return;
        }
    }
} // namespace sbcoop
