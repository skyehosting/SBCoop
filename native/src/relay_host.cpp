#include "relay_host.hpp"

#include <algorithm>

namespace sbcoop
{
    namespace
    {
        constexpr auto kCloseLimit = std::chrono::milliseconds(2500); // a graceful close never takes longer
        constexpr int kWaitMs = 5;
        constexpr int kDatagramsPerLock = 256; // the game thread waits for at most one batch
        constexpr int kBatchesPerRound = 16;
    } // namespace

    RelayHost::RelayHost(NetConfig& config, AdapterSource& adapters, ServerResolver& resolver, SecureRandom random)
        : m_config(config), m_adapters(adapters), m_resolver(resolver), m_random(std::move(random))
    {
    }

    RelayHost::~RelayHost() { stop(); }

    RelayHost::Info RelayHost::info() const
    {
        Info out;
        out.closing = m_closing.load();
        out.running = m_running.load();
        out.port = m_port.load();
        out.clients = m_client_count.load();
        return out;
    }

    bool RelayHost::local_key_for(uint16_t port, udp::LocalKey& out) const
    {
        if (!m_running.load() || m_closing.load() || port == 0 || port != m_port.load()) return false;
        std::lock_guard lock(m_guard);
        out = m_local_key;
        return true;
    }

    bool RelayHost::start(uint16_t port, int max_clients, const std::string& host_name, std::string& error)
    {
        std::lock_guard lock(m_lifecycle);
        if (m_closing.load())
        {
            error = "the last session is still closing";
            return false;
        }
        if (m_running.load())
        {
            error = "already hosting on port " + std::to_string(m_port.load());
            return false;
        }
        if (m_thread.joinable()) m_thread.join(); // a session that closed itself: its thread has finished
        if (!m_socket.open(port, error)) return false;

        Plan plan;
        plan.motd = HostSession::motd_for(host_name);
        plan.max_clients = std::clamp(max_clients, 1, 200);
        plan.settings = m_config.snapshot();
        if (!m_random.fill(plan.local_key.data(), plan.local_key.size())) plan.local_key = {}; // the gate makes one
        {
            std::lock_guard guard(m_guard);
            m_local_key = plan.local_key;
            m_close_reason.clear();
        }
        std::vector<std::string> names = plan.settings.stun;
        names.insert(names.end(), plan.settings.stun_change.begin(), plan.settings.stun_change.end());
        m_resolver.prefetch(names); // the lookups start now; the host thread waits for them
        m_events.clear();
        m_session.expect();
        m_port = m_socket.port();
        m_client_count = 0;
        m_stop = false;
        m_closing = false;
        m_running = true;
        try
        {
            m_thread = std::thread([this, plan] { run(plan); });
        }
        catch (...)
        {
            m_running = false;
            m_session.remove();
            m_socket.close();
            error = "could not start the host thread";
            return false;
        }
        return true;
    }

    void RelayHost::stop()
    {
        std::lock_guard lock(m_lifecycle);
        if (!m_running.load() && !m_thread.joinable()) return;
        m_stop = true; // also cuts a close short
        if (m_thread.joinable()) m_thread.join();
        m_running = false;
        m_closing = false;
    }

    bool RelayHost::close(const std::string& reason, std::string& error)
    {
        // The lifecycle lock orders this with start() and stop(), which hold it only briefly; the close
        // itself happens on the host thread (serve, then run's exit). closing is tested first, as in
        // start() and info(): the host thread clears running, then closing.
        std::lock_guard lock(m_lifecycle);
        if (m_closing.load())
        {
            error = "already closing";
            return false;
        }
        if (!m_running.load())
        {
            error = "not hosting";
            return false;
        }
        {
            std::lock_guard guard(m_guard);
            m_close_reason = reason;
        }
        m_closing = true;
        return true;
    }

    std::unique_ptr<HostSession> RelayHost::make_session(const Plan& plan)
    {
        const auto deadline = Clock::now() + kResolveWait;
        const auto cancelled = [this] { return cut_short(); };
        auto servers = m_resolver.resolve(plan.settings.stun, deadline, cancelled);
        auto change = m_resolver.resolve(plan.settings.stun_change, deadline, cancelled);
        if (cut_short()) return nullptr; // stopped or closed while starting: no session to run
        const Adapters adapters = m_adapters.current();
        HostSession::Setup setup;
        HostGate::Config& g = setup.gate;
        g.port = m_port.load();
        g.max_clients = plan.max_clients;
        g.mode = m_config.snapshot().mode; // the latest coop_admission
        g.token = plan.settings.token;
        g.local_key = plan.local_key;
        g.adapter_subnets = adapters.subnets;
        g.adapter_ips = adapters.ips;
        g.lan_ip = adapters.lan_ip;
        g.trusted_ranges = plan.settings.trusted;
        g.stun_servers = std::move(servers);
        g.change_servers = std::move(change);
        setup.motd = plan.motd;
        return std::make_unique<HostSession>(std::move(setup), m_socket, m_events, m_random);
    }

    void RelayHost::run(const Plan& plan)
    {
        try
        {
            m_close_started = false;
            m_told = 0;
            if (auto session = make_session(plan))
            {
                session->start(Clock::now());
                m_session.install(std::move(session));
                unsigned char buffer[2048];
                while (!m_stop.load() && serve(buffer, sizeof(buffer)))
                {
                }
            }
        }
        catch (...) // nothing escapes the host thread: the session ends as at a stop
        {
        }
        finish();
    }

    bool RelayHost::serve(unsigned char* buffer, size_t capacity)
    {
        m_socket.wait(kWaitMs);
        bool more = true;
        for (int batch = 0; more && batch < kBatchesPerRound; ++batch)
            m_session.with([&](HostSession& s) {
                const auto now = Clock::now();
                for (int i = 0; i < kDatagramsPerLock; ++i)
                {
                    size_t size = 0;
                    Endpoint from;
                    const auto r = m_socket.receive(buffer, capacity, size, from);
                    if (r == UdpSocket::Receive::Empty)
                    {
                        more = false;
                        return;
                    }
                    if (r == UdpSocket::Receive::Datagram) s.on_datagram(from, buffer, size, now);
                }
            });
        bool going = true;
        m_session.with([&](HostSession& s) {
            const auto now = Clock::now();
            if (!m_close_started && m_closing.load())
            {
                std::string reason;
                {
                    std::lock_guard guard(m_guard);
                    reason = m_close_reason;
                }
                m_told = s.begin_close(reason, now);
                m_close_started = true;
                m_close_began = now;
            }
            s.tick(now);
            m_client_count = s.live();
            going = !(m_close_started && (s.live() == 0 || now - m_close_began > kCloseLimit));
        });
        return going;
    }

    void RelayHost::finish()
    {
        try
        {
            if (auto session = m_session.remove()) session->end(); // BYE to every link still there
        }
        catch (...)
        {
        }
        m_client_count = 0;
        m_socket.close();
        if (m_closing.load()) m_events.closed(m_told);
        m_running = false; // before m_closing, so the host never looks "running, not closing" on its way out
        m_closing = false;
    }
} // namespace sbcoop
