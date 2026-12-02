// The hosted session as the game thread reaches it (spec section 9: SBNet_HostInvite, HostAccept,
// HostAllow, HostForget, HostNetwork, NetCheck while hosting, coop_admission): the HostSession behind one
// mutex that the host thread holds only while it handles a batch of datagrams or a tick, so a call from
// the game thread waits for at most that. While the host thread is still starting (looking up the STUN
// servers), knocks are kept and applied once the session exists, and the admission mode follows the
// last coop_admission. Every method may be called from any thread.
#pragma once

#include "host_session.hpp"

#include <memory>
#include <mutex>
#include <optional>
#include <string>
#include <string_view>
#include <vector>

namespace sbcoop
{
    class GuardedSession
    {
      public:
        using Clock = std::chrono::steady_clock;
        static constexpr size_t kMaxQueuedKnocks = 32;

        // ---- the host thread ----
        void expect();                                    // start() was called: requests wait for the session
        void install(std::unique_ptr<HostSession> session); // started: queued knocks and mode applied
        std::unique_ptr<HostSession> remove();            // the session ended (or never started)
        template <typename Fn>
        void with(Fn&& fn) // runs fn(HostSession&) under the lock, when there is a session
        {
            std::lock_guard lock(m_mutex);
            if (m_session) fn(*m_session);
        }

        // ---- the game thread (SBNet_*) ----
        // code, tokenHex; false with the reason ("not hosting", "the host is starting", "no address yet").
        bool invite(bool rotate, std::string& code, std::string& token_hex, std::string& error);
        bool accept(std::string_view code, std::string& message, std::string& verdict);
        bool allow(std::string_view record);
        int forget(std::string_view who);
        // flags, public and LAN "ip:port" ("" for none), age in seconds (-1: none); false when not hosting.
        bool network(int& flags, std::string& public_endpoint, std::string& lan, int& age_seconds);
        bool start_netcheck(std::string& error);
        MappingMonitor::Report netcheck_report();
        void set_mode(Admission::Mode mode);

      private:
        enum class Phase { Idle, Starting, Running };

        mutable std::mutex m_mutex;
        Phase m_phase = Phase::Idle;
        std::unique_ptr<HostSession> m_session;
        std::vector<std::string> m_knocks; // SBNet_HostAllow records that came while the host was starting
        std::optional<Admission::Mode> m_mode;
    };
} // namespace sbcoop
