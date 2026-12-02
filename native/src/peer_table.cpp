#include "peer_table.hpp"

#include <vector>

namespace sbcoop
{
    RelayPeer& PeerTable::add(const Endpoint& from, uint32_t nonce, uint32_t session, UdpLink::Send send,
                              Clock::time_point now)
    {
        const int id = m_next_id++;
        auto peer = std::make_unique<RelayPeer>(id, from, nonce, session, std::move(send), now);
        RelayPeer& out = *peer;
        m_ids[id] = from.key();
        m_peers[from.key()] = std::move(peer);
        return out;
    }

    bool PeerTable::replace(const Endpoint& from, RelayRules& rules)
    {
        const auto it = m_peers.find(from.key());
        if (it == m_peers.end()) return false;
        const bool was_live = !it->second->dead();
        if (was_live) it->second->say_bye();
        const int id = it->second->id();
        m_ids.erase(id);
        m_peers.erase(it);
        rules.leave(id);
        return was_live;
    }

    RelayPeer* PeerTable::find(const Endpoint& from)
    {
        const auto it = m_peers.find(from.key());
        return (it == m_peers.end() || it->second->dead()) ? nullptr : it->second.get();
    }

    RelayPeer* PeerTable::by_id(int id)
    {
        const auto idIt = m_ids.find(id);
        if (idIt == m_ids.end()) return nullptr;
        const auto it = m_peers.find(idIt->second);
        return it == m_peers.end() ? nullptr : it->second.get();
    }

    int PeerTable::live() const
    {
        int n = 0;
        for (const auto& [key, peer] : m_peers)
            if (!peer->dead()) ++n;
        return n;
    }

    int PeerTable::live_except(const Endpoint& from) const
    {
        int n = 0;
        for (const auto& [key, peer] : m_peers)
            if (!peer->dead() && key != from.key()) ++n;
        return n;
    }

    int PeerTable::open() const
    {
        int n = 0;
        for (const auto& [key, peer] : m_peers)
            if (!peer->dead() && !peer->closing()) ++n;
        return n;
    }

    void PeerTable::deliver(int id, const std::string& text, bool droppable)
    {
        RelayPeer* peer = by_id(id);
        if (!peer || peer->dead() || peer->closing()) return;
        const size_t backlog = peer->link().backlog();
        if (backlog > kDisconnectBacklog)
        {
            peer->kill();
            return;
        }
        if (droppable)
        {
            if (backlog <= kPoseDropBacklog) peer->link().send_unreliable(text);
            return;
        }
        std::string framed;
        append_frame(framed, text);
        peer->link().queue_reliable(framed);
    }

    void PeerTable::refuse(int id, const std::string& reason)
    {
        RelayPeer* peer = by_id(id);
        if (!peer) return;
        deliver(id, "E|" + reason, false);
        peer->begin_closing(Clock::now());
    }

    void PeerTable::pump(Clock::time_point now)
    {
        for (auto& [key, peer] : m_peers)
            if (!peer->dead()) peer->link().pump(now);
    }

    void PeerTable::close_all(Clock::time_point now)
    {
        for (auto& [key, peer] : m_peers)
            if (!peer->dead()) peer->begin_closing(now);
    }

    void PeerTable::reap(Clock::time_point now, RelayRules& rules, const Gone& gone)
    {
        for (auto& [key, peer] : m_peers)
        {
            if (peer->dead()) continue;
            UdpLink& link = peer->link();
            const auto limit = rules.greeted(peer->id()) ? Clock::duration(kIdleTimeout) : Clock::duration(kHelloTimeout);
            if (!peer->closing() && (now - link.last_heard() > limit || link.dead(now))) peer->begin_closing(now);
            if (peer->closing() && (link.backlog() == 0 || now - peer->closing_since() > kCloseGrace))
            {
                link.pump(now);
                peer->say_bye();
                peer->kill();
            }
        }
        std::vector<std::unique_ptr<RelayPeer>> removed;
        for (auto it = m_peers.begin(); it != m_peers.end();)
        {
            if (!it->second->dead())
            {
                ++it;
                continue;
            }
            m_ids.erase(it->second->id());
            removed.push_back(std::move(it->second));
            it = m_peers.erase(it);
        }
        for (const auto& peer : removed)
        {
            rules.leave(peer->id()); // tells the others on its level
            if (gone) gone(*peer);
        }
    }

    void PeerTable::bye_all()
    {
        for (auto& [key, peer] : m_peers)
            if (!peer->dead()) peer->say_bye();
        m_peers.clear();
        m_ids.clear();
    }
} // namespace sbcoop
