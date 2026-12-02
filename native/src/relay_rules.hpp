// The relay's protocol rules (docs/PROTOCOL.md) without any sockets: for each joined connection,
// each received frame and each leave, what is sent to whom. The rules of relay/sbcoop_relay.py by level only: this
// host has no rooms and keeps no locations (so no near/far and no distance rules).
// RelayHost owns the sockets, feeds this class and delivers what it emits.
// Enemy streaming (1.3.0): B (a member's interest) is kept per member; N/O/Z (a sender's enemies) go only to the
// members on its level whose B is on; D tells each member, on change only, whether anyone on its level wants enemies
// and the largest enemy range wanted. Nothing of N/O/Z is cached: the sender resends O.
#pragma once

#include <cstdint>
#include <functional>
#include <map>
#include <string>
#include <vector>

namespace sbcoop
{
    class RelayRules
    {
      public:
        // Queues `text` for member `id`; droppable frames may be skipped under backlog.
        using Deliver = std::function<void(int id, const std::string& text, bool droppable)>;
        // Tells member `id` why it is refused; the transport flushes it and closes the connection.
        using Refuse = std::function<void(int id, const std::string& reason)>;

        RelayRules(Deliver deliver, Refuse refuse, std::string motd);

        void join(int id);
        void receive(int id, const std::string& text);
        void leave(int id);
        bool greeted(int id) const;
        // The name a greeted member said hello with ("" before its hello).
        std::string name(int id) const;
        // A transport-level refusal (bad frame header): same effect as a rule refusal.
        void refuse(int id, const std::string& reason);
        // The session is over: Q|<reason> (cleaned) to every member that was not refused, greeted or not
        // (1.2.0: a joiner that has its link but has not said hello yet stops too); the transport skips
        // members it is already closing. The transport then flushes and closes them all. Returns how many.
        int close_all(const std::string& reason);
        // Enemy frames (N/O/Z) and interests (B) dropped as malformed or over their caps (1.3.0).
        uint64_t dropped() const { return m_dropped; }
        // How many times every member's D was worked out (tests: an unchanged B costs nothing; 1.3.0 review).
        uint64_t demand_updates() const { return m_demand_updates; }

      private:
        struct Member
        {
            bool greeted = false;
            bool refused = false;
            std::string name;
            std::string level;
            std::string appearance;
            bool has_appearance = false;
            // B (1.3.0): whether it wants its level's enemies and its two ranges (metres, 1-200)
            bool wants_enemies = false;
            int friend_m = 0;
            int enemy_m = 0;
            // the last D it was sent (D|0|0 until then)
            bool demand = false;
            int demand_m = 0;
        };

        void refuse_member(int id, Member& member, const std::string& reason);
        void on_hello(int id, Member& member, const std::string& rest);
        void set_level(int id, Member& member, const std::string& level);
        void to_level(int id, const Member& member, const std::string& text, bool droppable);
        std::vector<int> same_level(int id, const Member& member) const;
        // V|<id>|<level>|<name>: one roster entry; announce() sends a member's to every other greeted member (1.2.20)
        static std::string roster_entry(int id, const Member& member);
        void announce(int id, const Member& member);
        // 1.3.0 enemy streaming
        void on_interest(Member& member, const std::string& rest);
        void on_enemy(int id, const Member& member, char kind, const std::string& text, const std::string& rest);
        void to_wanting(int id, const Member& member, const std::string& text, bool droppable);
        void update_demand();

        Deliver m_deliver;
        Refuse m_refuse;
        std::string m_motd;
        std::map<int, Member> m_members;
        uint64_t m_dropped = 0;
        uint64_t m_demand_updates = 0;
    };
} // namespace sbcoop
