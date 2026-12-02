// The in-game relay (`host`): one UDP socket and its thread. The thread looks up the STUN servers and
// this PC's adapters (bounded waits, never on the game thread), then runs one HostSession (the gate,
// the links, the rules) until a stop or a close. What to send to whom is RelayRules' job, the same
// rules as relay/sbcoop_relay.py; the scenario tests in tests/relay_scenarios.py run against both.
// Every public method may be called from any thread; the session's own requests (invite, accept, ...)
// go through session(), which serialises them with the host thread.
#pragma once

#include "adapter_source.hpp"
#include "guarded_session.hpp"
#include "host_events.hpp"
#include "net_config.hpp"
#include "secure_random.hpp"
#include "server_resolver.hpp"
#include "udp_socket.hpp"

#include <atomic>
#include <chrono>
#include <cstdint>
#include <mutex>
#include <string>
#include <thread>

namespace sbcoop
{
    class RelayHost
    {
      public:
        // What SBNet_HostInfo reports.
        struct Info
        {
            bool running = false; // still true while closing
            bool closing = false; // from close() until the host thread has ended
            uint16_t port = 0;
            int clients = 0;
        };

        static constexpr auto kResolveWait = std::chrono::seconds(2); // for the STUN server names at a start

        RelayHost(NetConfig& config, AdapterSource& adapters, ServerResolver& resolver, SecureRandom random);
        ~RelayHost();
        RelayHost(const RelayHost&) = delete;
        RelayHost& operator=(const RelayHost&) = delete;

        // Binds the port and starts the host thread with the configured settings; `host_name` names the
        // session in its welcome ("<hostName>'s game"). False with "the last session is still closing",
        // "already hosting on port <n>" or a socket error.
        bool start(uint16_t port, int max_clients, const std::string& host_name, std::string& error);
        // Immediate: BYE to every player, the socket closes; waits for the host thread to end.
        void stop();
        // Graceful, and returns at once: the host thread sends Q|<reason> to every player, flushes each
        // link (until its reliable backlog is empty, at most 2 s), says BYE, closes the socket and ends
        // (event C|<players told>). False with "already closing" or "not hosting".
        bool close(const std::string& reason, std::string& error);
        // closing is read before running: on its way out the host thread clears running, then closing,
        // so a host that is ending never reads as running and not closing.
        Info info() const;
        int client_count() const { return m_client_count.load(); }
        uint16_t port() const { return m_port.load(); }

        // The local key the host's own client presents (CONNECT kind 3), while a session runs on `port`.
        bool local_key_for(uint16_t port, udp::LocalKey& out) const;
        GuardedSession& session() { return m_session; }
        HostEvents& events() { return m_events; }

      private:
        using Clock = std::chrono::steady_clock;
        struct Plan
        {
            std::string motd;
            int max_clients = 32;
            NetConfig::Values settings;
            udp::LocalKey local_key{};
        };

        void run(const Plan& plan);
        std::unique_ptr<HostSession> make_session(const Plan& plan);
        // One round of the session: the datagrams that wait, the close when it is asked for, the tick.
        // False once the session is over.
        bool serve(unsigned char* buffer, size_t capacity);
        void finish();
        bool cut_short() const { return m_stop.load() || m_closing.load(); }

        NetConfig& m_config;
        AdapterSource& m_adapters;
        ServerResolver& m_resolver;
        SecureRandom m_random;
        HostEvents m_events; // kept across sessions: C|<n> comes once a close has finished
        GuardedSession m_session;
        UdpSocket m_socket; // opened by start(), used and closed by the host thread
        std::thread m_thread;
        std::atomic<bool> m_stop{false};
        std::atomic<bool> m_running{false};
        std::atomic<bool> m_closing{false}; // a close was asked for; cleared when the host thread ends
        std::atomic<int> m_client_count{0};
        std::atomic<uint16_t> m_port{0};
        std::mutex m_lifecycle;  // start(), stop() and close(); never taken by the host thread
        mutable std::mutex m_guard; // m_close_reason and m_local_key between the threads
        std::string m_close_reason;
        udp::LocalKey m_local_key{};
        // the host thread's own
        bool m_close_started = false;
        Clock::time_point m_close_began{};
        int m_told = 0;
    };
} // namespace sbcoop
