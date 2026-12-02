#include "host_events.hpp"

#include "hex_text.hpp"
#include "wire.hpp"

namespace sbcoop
{
    namespace
    {
        // Printable ASCII without '|', at most `limit` characters: a field that cannot break the event.
        std::string field(std::string_view text, size_t limit)
        {
            std::string out;
            for (const char c : text)
                if (c >= 0x20 && c <= 0x7E && c != '|' && out.size() < limit) out.push_back(c);
            return out;
        }
    } // namespace

    void HostEvents::push(std::string text, bool droppable)
    {
        std::lock_guard lock(m_mutex);
        if (m_events.size() >= kMaxEvents)
        {
            if (droppable) return;
            auto victim = m_events.begin();
            for (auto it = m_events.begin(); it != m_events.end(); ++it)
                if (it->second)
                {
                    victim = it; // the oldest T, if there is one
                    break;
                }
            m_events.erase(victim);
        }
        m_events.emplace_back(std::move(text), droppable);
    }

    void HostEvents::mapping(const NatFlags& flags, const Endpoint& public_endpoint, std::string_view servers)
    {
        push("M|" + std::to_string(flags.byte()) + "|" + ipv4::text(public_endpoint) + "|" + field(servers, 200), false);
    }

    void HostEvents::no_stun(std::string_view reason)
    {
        const std::string text = field(reason, 64);
        push("U|" + (text.empty() ? std::string("no STUN answer") : text), false);
    }

    void HostEvents::friend_greeted(const PlayerId& player, std::string_view name, const Endpoint& observed, const Endpoint& lan)
    {
        const std::string shown = is_clean_text(name, kMaxName) && !name.empty() ? std::string(name) : std::string("Player");
        push("F|" + hex::encode(player.data(), player.size()) + "|" + shown + "|" + ipv4::text(observed) + "|" + ipv4::text(lan),
             false);
    }

    void HostEvents::tried(uint32_t ip) { push("T|" + ipv4::masked(ip), true); }

    void HostEvents::closed(int players) { push("C|" + std::to_string(players < 0 ? 0 : players), false); }

    bool HostEvents::poll(std::string& out)
    {
        std::lock_guard lock(m_mutex);
        if (m_events.empty()) return false;
        out = std::move(m_events.front().first);
        m_events.pop_front();
        return true;
    }

    size_t HostEvents::size() const
    {
        std::lock_guard lock(m_mutex);
        return m_events.size();
    }

    void HostEvents::clear()
    {
        std::lock_guard lock(m_mutex);
        m_events.clear();
    }
} // namespace sbcoop
