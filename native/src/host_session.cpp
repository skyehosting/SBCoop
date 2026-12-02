#include "host_session.hpp"

#include "wire.hpp"

namespace sbcoop
{
    namespace
    {
        constexpr const char* kPlainMotd = "SBCoop in-game host";
    } // namespace

    std::string HostSession::motd_for(const std::string& host_name)
    {
        const std::string name = trim(host_name);
        if (name.empty() || !is_clean_text(name, kMaxName)) return kPlainMotd;
        return name + "'s game";
    }

    HostSession::HostSession(Setup setup, UdpSocket& socket, HostEvents& events, SecureRandom random)
        : m_socket(socket),
          m_rules([this](int id, const std::string& text, bool droppable) { m_peers.deliver(id, text, droppable); },
                  [this](int id, const std::string& reason) { m_peers.refuse(id, reason); }, std::move(setup.motd)),
          m_gate(
              std::move(setup.gate), [this](const Endpoint& to, const std::string& datagram) { m_socket.send_to(to, datagram); },
              links(), events, std::move(random))
    {
    }

    HostGate::Links HostSession::links()
    {
        HostGate::Links l;
        l.find = [this](const Endpoint& from, uint32_t nonce, uint32_t& session) {
            const RelayPeer* peer = m_peers.find(from);
            if (!peer || peer->nonce() != nonce) return false;
            session = peer->link().session();
            return true;
        };
        l.live_except = [this](const Endpoint& from) { return m_peers.live_except(from); };
        l.joined = [this](const HostGate::Joined& j) { joined(j); };
        return l;
    }

    void HostSession::joined(const HostGate::Joined& j)
    {
        m_peers.replace(j.from, m_rules); // the same address reconnecting: its old link is over
        const Endpoint to = j.from;
        RelayPeer& peer = m_peers.add(
            j.from, j.nonce, j.session, [this, to](const std::string& datagram) { m_socket.send_to(to, datagram); }, m_now);
        m_rules.join(peer.id());
    }

    void HostSession::start(Clock::time_point now)
    {
        m_now = now;
        m_gate.start(now);
    }

    void HostSession::on_datagram(const Endpoint& from, const unsigned char* data, size_t size, Clock::time_point now)
    {
        if (!data || size == 0) return;
        m_now = now;
        if (data[0] != udp::kConnect)
        {
            if (RelayPeer* peer = m_peers.find(from))
            {
                const int id = peer->id();
                const bool was_greeted = m_rules.greeted(id);
                peer->on_datagram(data, size, now, m_rules);
                if (!was_greeted && m_rules.greeted(id)) m_gate.greeted(from, m_rules.name(id));
                return;
            }
        }
        m_gate.on_datagram(from, data, size, now); // CONNECT, STUN, PUNCH; anything else is dropped
    }

    void HostSession::tick(Clock::time_point now)
    {
        m_now = now;
        m_gate.tick(now);
        m_peers.pump(now);
        m_peers.reap(now, m_rules, [this, now](const RelayPeer& peer) { m_gate.link_closed(peer.address(), now); });
    }

    int HostSession::begin_close(const std::string& reason, Clock::time_point now)
    {
        const int told = m_peers.open(); // the links Q reaches: live and not already closing (a refused one is)
        m_rules.close_all(reason);       // first: PeerTable::deliver skips links that are closing
        m_peers.close_all(now);
        m_gate.set_closing();
        return told;
    }
} // namespace sbcoop
