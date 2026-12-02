#include "frame_queues.hpp"

#include "wire.hpp"

namespace sbcoop
{
    bool FrameQueues::send(std::string_view text, bool droppable, bool connected)
    {
        if (text.empty() || text.size() > kMaxFrame || has_nul(text)) return false;
        std::lock_guard lock(m_mutex);
        const size_t backlog = m_out.size() + m_link_backlog.load();
        if (droppable)
        {
            // poses go unreliable: dropped (not queued) when the reliable side is backed up
            if (backlog > kMaxOutBacklog || !connected)
            {
                ++m_dropped_out;
                return false;
            }
            if (m_out_unreliable.size() >= kMaxUnreliableQueue)
            {
                m_out_unreliable.pop_front();
                ++m_dropped_out;
            }
            m_out_unreliable.emplace_back(text);
            ++m_sent_frames;
            return true;
        }
        if (backlog > kHardOutBacklog)
        {
            ++m_dropped_out;
            return false;
        }
        append_frame(m_out, text);
        ++m_sent_frames;
        return true;
    }

    bool FrameQueues::poll(std::string& out)
    {
        std::lock_guard lock(m_mutex);
        if (m_in.empty()) return false;
        out = std::move(m_in.front());
        m_in.pop_front();
        m_in_bytes -= out.size();
        return true;
    }

    void FrameQueues::push_in(std::string frame)
    {
        std::lock_guard lock(m_mutex);
        ++m_recv_frames;
        while (!m_in.empty() && (m_in.size() >= kMaxInFrames || m_in_bytes + frame.size() > kMaxInBytes))
        {
            // drop the oldest pose if there is one (a player's P or, 1.3.0, an enemy's N: both are resent many times a
            // second), else the oldest message
            auto victim = m_in.begin();
            for (auto it = m_in.begin(); it != m_in.end(); ++it)
                if (!it->empty() && ((*it)[0] == 'P' || (*it)[0] == 'N'))
                {
                    victim = it;
                    break;
                }
            m_in_bytes -= victim->size();
            m_in.erase(victim);
            ++m_dropped_in;
        }
        m_in_bytes += frame.size();
        m_in.push_back(std::move(frame));
    }

    void FrameQueues::take_outgoing(std::string& reliable, std::deque<std::string>& unreliable)
    {
        std::lock_guard lock(m_mutex);
        reliable.swap(m_out);
        unreliable.swap(m_out_unreliable);
    }

    void FrameQueues::count_sent_bytes(size_t bytes)
    {
        std::lock_guard lock(m_mutex);
        m_sent_bytes += bytes;
    }

    void FrameQueues::count_received_bytes(size_t bytes)
    {
        std::lock_guard lock(m_mutex);
        m_recv_bytes += bytes;
    }

    std::string FrameQueues::stats() const
    {
        std::lock_guard lock(m_mutex);
        return "sent=" + std::to_string(m_sent_frames) + " (" + std::to_string(m_sent_bytes / 1024) + " KiB) recv=" +
               std::to_string(m_recv_frames) + " (" + std::to_string(m_recv_bytes / 1024) + " KiB) dropped_out=" +
               std::to_string(m_dropped_out) + " dropped_in=" + std::to_string(m_dropped_in) +
               " backlog=" + std::to_string(m_out.size() + m_link_backlog.load()) + "B queue=" + std::to_string(m_in.size());
    }
} // namespace sbcoop
