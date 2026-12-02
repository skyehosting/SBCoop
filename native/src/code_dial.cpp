#include "code_dial.hpp"

#include "punch_dialer.hpp"

#include <thread>

namespace sbcoop
{
    namespace
    {
        using Clock = std::chrono::steady_clock;
        constexpr int kWaitMs = 10;
        constexpr int kReadsPerRound = 256;
    } // namespace

    CodeDial::CodeDial(Plan plan, AdapterSource& adapters, ServerResolver& resolver, SecureRandom random)
        : m_plan(std::move(plan)), m_adapters(adapters), m_resolver(resolver), m_random(std::move(random))
    {
    }

    std::string CodeDial::busy_warning(uint16_t client_port, uint16_t fallback_port)
    {
        return "UDP port " + std::to_string(client_port) + " is busy (another copy of the game?); using port " +
               std::to_string(fallback_port) + ", so your reply code lasts this session";
    }

    bool CodeDial::bind(ClientLink& link, UdpSocket& socket)
    {
        const uint16_t wanted = m_plan.settings.client_port;
        const auto until = Clock::now() + kPortWait;
        while (m_plan.holder && m_plan.holder->holds(wanted) && Clock::now() < until && !link.cancelled())
            std::this_thread::sleep_for(std::chrono::milliseconds(10)); // our last dial is letting the port go
        std::string error;
        bool busy = false;
        if (socket.open(wanted, error, &busy)) return true;
        if (busy && socket.open(0, error))
        {
            link.report().warn(busy_warning(wanted, socket.port()));
            return true;
        }
        link.fail(error);
        return false;
    }

    bool CodeDial::run(ClientLink& link, UdpSocket& socket, uint32_t& session)
    {
        if (!socket.is_open() && !bind(link, socket)) return false;
        m_plan.holder.reset();
        link.hold_port(socket.port());
        link.report().begin(socket.port());

        const auto cancelled = [&link] { return link.cancelled(); };
        const auto deadline = Clock::now() + kResolveWait;
        PunchDialer::Config c;
        c.stun_servers = m_resolver.resolve(m_plan.settings.stun, deadline, cancelled);
        c.change_servers = m_resolver.resolve(m_plan.settings.stun_change, deadline, cancelled);
        const Adapters adapters = m_adapters.current();
        c.invite = m_plan.invite;
        c.remembered = m_plan.remembered;
        c.player = m_plan.settings.player;
        c.local_port = socket.port();
        c.lan_ip = adapters.lan_ip;
        c.adapter_subnets = adapters.subnets;
        c.adapter_ips = adapters.ips;
        PunchDialer dialer(
            std::move(c), [&socket](const Endpoint& to, const std::string& datagram) { socket.send_to(to, datagram); },
            m_random);
        dialer.start(Clock::now());

        unsigned char buffer[2048];
        while (!link.cancelled())
        {
            socket.wait(kWaitMs);
            const auto now = Clock::now();
            for (int i = 0; i < kReadsPerRound; ++i)
            {
                size_t n = 0;
                Endpoint from;
                const auto r = socket.receive(buffer, sizeof(buffer), n, from);
                if (r == UdpSocket::Receive::Empty) break;
                if (r == UdpSocket::Receive::Datagram) dialer.on_datagram(from, buffer, n, now);
            }
            if (link.report().netcheck_wanted() && dialer.monitor().run_check(now)) link.report().netcheck_started();
            dialer.tick(now);
            const PunchDialer::Info info = dialer.info();
            const bool done = info.phase == PunchDialer::Phase::Connected || info.phase == PunchDialer::Phase::Failed;
            link.report().publish(info, !done, dialer.monitor().report());
            if (info.phase == PunchDialer::Phase::Failed)
            {
                link.fail(info.error);
                return false;
            }
            if (info.phase == PunchDialer::Phase::Connected)
            {
                if (!socket.connect_to(info.host_endpoint))
                {
                    link.fail("cannot use the link the host opened");
                    return false;
                }
                session = info.session;
                return true;
            }
        }
        link.fail("cancelled");
        return false;
    }
} // namespace sbcoop
