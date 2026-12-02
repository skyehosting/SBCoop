#include "socket_net_check.hpp"

#include "udp_socket.hpp"

#include <mutex>
#include <thread>

namespace sbcoop
{
    struct SocketNetCheck::Shared
    {
        std::mutex mutex;
        bool running = false;
        MappingMonitor::Report report;

        void set(const MappingMonitor::Report& r, bool still_running)
        {
            std::lock_guard lock(mutex);
            report = r;
            running = still_running;
        }
    };

    namespace
    {
        using Clock = std::chrono::steady_clock;

        void run_check(const std::shared_ptr<SocketNetCheck::Shared>& shared, UdpSocket& socket, MappingMonitor& monitor)
        {
            const auto until = Clock::now() + SocketNetCheck::kCheckLimit;
            unsigned char buffer[2048];
            monitor.start(Clock::now());
            for (;;)
            {
                socket.wait(10);
                const auto now = Clock::now();
                for (int i = 0; i < 64; ++i)
                {
                    size_t n = 0;
                    Endpoint from;
                    const auto r = socket.receive(buffer, sizeof(buffer), n, from);
                    if (r == UdpSocket::Receive::Empty) break;
                    if (r == UdpSocket::Receive::Datagram) monitor.on_datagram(from, buffer, n, now);
                }
                monitor.tick(now);
                const auto report = monitor.report();
                if (report.state != NetworkCheck::State::Running)
                {
                    shared->set(report, false);
                    return;
                }
                if (now >= until)
                {
                    shared->set(MappingMonitor::Report{NetworkCheck::State::Failed, "", "the check took too long"}, false);
                    return;
                }
            }
        }
    } // namespace

    SocketNetCheck::SocketNetCheck(NetConfig& config, AdapterSource& adapters, ServerResolver& resolver, SecureRandom random)
        : m_config(config), m_adapters(adapters), m_resolver(resolver), m_random(std::move(random)),
          m_shared(std::make_shared<Shared>())
    {
    }

    MappingMonitor::Report SocketNetCheck::report() const
    {
        std::lock_guard lock(m_shared->mutex);
        return m_shared->report;
    }

    bool SocketNetCheck::start(uint16_t avoid_port, std::string& error)
    {
        {
            std::lock_guard lock(m_shared->mutex);
            if (m_shared->running)
            {
                error = "a check is already running";
                return false;
            }
        }
        const NetConfig::Values settings = m_config.snapshot();
        auto socket = std::make_shared<UdpSocket>();
        bool busy = false;
        const bool wanted_free = avoid_port != settings.client_port;
        if (!(wanted_free && socket->open(settings.client_port, error, &busy)) && !socket->open(0, error)) return false;
        std::vector<std::string> names = settings.stun;
        names.insert(names.end(), settings.stun_change.begin(), settings.stun_change.end());
        m_resolver.prefetch(names);
        m_shared->set(MappingMonitor::Report{NetworkCheck::State::Running, "checking...", ""}, true);
        auto shared = m_shared;
        ServerResolver& resolver = m_resolver;
        AdapterSource& adapters = m_adapters;
        SecureRandom random = m_random;
        try
        {
            std::thread([shared, socket, settings, &resolver, &adapters, random] {
                try
                {
                    const auto deadline = Clock::now() + kResolveWait;
                    NetworkCheck::Config c;
                    c.servers = resolver.resolve(settings.stun, deadline, nullptr);
                    c.change_servers = resolver.resolve(settings.stun_change, deadline, nullptr);
                    c.local_port = socket->port();
                    c.local_ips = adapters.current().ips;
                    MappingMonitor monitor(
                        [socket](const Endpoint& to, const std::string& datagram) { socket->send_to(to, datagram); }, random,
                        std::move(c), true);
                    run_check(shared, *socket, monitor);
                }
                catch (...)
                {
                    shared->set(MappingMonitor::Report{NetworkCheck::State::Failed, "", "the check failed"}, false);
                }
                socket->close();
            }).detach();
        }
        catch (...)
        {
            m_shared->set(MappingMonitor::Report{NetworkCheck::State::Failed, "", "could not start the check"}, false);
            error = "could not start the check";
            return false;
        }
        error.clear();
        return true;
    }
} // namespace sbcoop
