#include "relay_rules.hpp"

#include "wire.hpp"

#include <string_view>
#include <utility>

namespace sbcoop
{
    namespace
    {
        constexpr size_t kMaxReason = 64;
        constexpr const char* kDefaultReason = "session closed"; // when nothing printable is left

        // Q's reason: printable ASCII without '|' (every other byte is dropped), trimmed, at most
        // kMaxReason characters. The same cleaning as clean_reason() in relay/sbcoop_relay.py.
        std::string clean_reason(std::string_view reason)
        {
            std::string kept;
            for (const char c : reason)
                if (c >= 0x20 && c <= 0x7E && c != '|') kept.push_back(c);
            kept = trim(kept);
            if (kept.size() > kMaxReason) kept = trim(std::string_view(kept).substr(0, kMaxReason));
            return kept.empty() ? std::string(kDefaultReason) : kept;
        }

        // Enemy streaming (1.3.0): the caps of docs/PROTOCOL.md, on the whole message as Protocol.lua builds it.
        constexpr size_t kMaxEnemyPose = 24 * 1024; // N|<eid>|<poseBlob>
        constexpr size_t kMaxEnemyLook = 32 * 1024; // O|<eid>|<class>|<name>|<appearanceBlob>
        constexpr size_t kMaxEnemyText = 96;        // an enemy's class or object name
        constexpr int kMaxEid = 255;
        constexpr int kMinRangeM = 1, kMaxRangeM = 200;

        // A plain decimal in [low, high]: 1-3 digits, no sign, no leading zero (as Protocol.lua writes it). -1 if not.
        int small_number(std::string_view text, int low, int high)
        {
            if (text.empty() || text.size() > 3 || (text.size() > 1 && text[0] == '0')) return -1;
            int value = 0;
            for (const char c : text)
            {
                if (c < '0' || c > '9') return -1;
                value = value * 10 + (c - '0');
            }
            return (value >= low && value <= high) ? value : -1;
        }

        // An enemy's class or object name: [A-Za-z0-9_]+, at most kMaxEnemyText (Lua's [%w_]+).
        bool is_enemy_text(std::string_view text)
        {
            if (text.empty() || text.size() > kMaxEnemyText) return false;
            for (const char c : text)
                if (!((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_')) return false;
            return true;
        }

        // The field of `text` from `at` up to the next '|' (`at` moves past it); false when no '|' follows.
        bool next_field(std::string_view text, size_t& at, std::string_view& field)
        {
            if (at > text.size()) return false;
            const size_t bar = text.find('|', at);
            if (bar == std::string_view::npos) return false;
            field = text.substr(at, bar - at);
            at = bar + 1;
            return true;
        }
    } // namespace

    RelayRules::RelayRules(Deliver deliver, Refuse refuse, std::string motd)
        : m_deliver(std::move(deliver)), m_refuse(std::move(refuse)), m_motd(std::move(motd))
    {
    }

    void RelayRules::join(int id)
    {
        m_members[id] = Member{};
    }

    bool RelayRules::greeted(int id) const
    {
        const auto it = m_members.find(id);
        return it != m_members.end() && it->second.greeted;
    }

    std::string RelayRules::name(int id) const
    {
        const auto it = m_members.find(id);
        return (it != m_members.end() && it->second.greeted) ? it->second.name : std::string();
    }

    void RelayRules::refuse(int id, const std::string& reason)
    {
        const auto it = m_members.find(id);
        if (it == m_members.end() || it->second.refused) return;
        refuse_member(id, it->second, reason);
    }

    void RelayRules::refuse_member(int id, Member& member, const std::string& reason)
    {
        member.refused = true;
        m_refuse(id, reason);
        // it no longer counts from now on (same_level leaves it out): the senders on its level stop capturing at once,
        // not only at an unrelated B/L/join/leave (1.3.0 review)
        if (member.greeted && member.wants_enemies) update_demand();
    }

    void RelayRules::receive(int id, const std::string& text)
    {
        const auto it = m_members.find(id);
        if (it == m_members.end() || it->second.refused) return;
        Member& member = it->second;
        if (has_nul(text))
        {
            refuse_member(id, member, "NUL byte in frame");
            return;
        }
        if (!is_utf8(text))
        {
            refuse_member(id, member, "frame is not UTF-8");
            return;
        }
        const char kind = text.empty() ? '\0' : text[0];
        const std::string rest = (text.size() > 1 && text[1] == '|') ? text.substr(2) : std::string();
        if (!member.greeted)
        {
            if (kind != 'H')
            {
                refuse_member(id, member, "expected hello");
                return;
            }
            on_hello(id, member, rest);
            return;
        }
        switch (kind)
        {
        case 'P':
            if (rest.size() <= kMaxPose) to_level(id, member, "P|" + std::to_string(id) + "|" + rest, true);
            break;
        case 'S': // 1.2.24: the sounds a player's game started on them this frame, for the copies on their level
            if (rest.size() <= kMaxSound) to_level(id, member, "S|" + std::to_string(id) + "|" + rest, true);
            break;
        case 'A':
            if (rest.size() <= kMaxAppearance)
            {
                member.appearance = rest;
                member.has_appearance = true;
                to_level(id, member, "A|" + std::to_string(id) + "|" + rest, false);
            }
            break;
        case 'L':
            if (is_clean_text(rest, kMaxLevel)) set_level(id, member, rest);
            break;
        case 'K':
            m_deliver(id, "K", false);
            break;
        case 'B': // 1.3.0: this member's enemy interest, kept until it sends another
            on_interest(member, rest);
            break;
        case 'N': // 1.3.0: one of the sender's enemies (its pose, its look, its going)
        case 'O':
        case 'Z':
            on_enemy(id, member, kind, text, rest);
            break;
        default:
            break; // unknown kinds are ignored so newer clients can add messages
        }
    }

    void RelayRules::on_hello(int id, Member& member, const std::string& rest)
    {
        const auto bar = rest.find('|');
        const std::string proto = rest.substr(0, bar);
        const std::string name = trim(bar == std::string::npos ? std::string() : rest.substr(bar + 1));
        if (proto != std::to_string(kProtocolVersion))
        {
            const std::string shown = proto.substr(0, 16); // clean or "?", as the Python relay does
            refuse_member(id, member, "protocol mismatch: relay speaks " + std::to_string(kProtocolVersion) + ", client " +
                                   ((!shown.empty() && is_clean_text(shown, 16)) ? shown : std::string("?")));
            return;
        }
        member.name = (!name.empty() && is_clean_text(name, kMaxName)) ? name : "Player";
        member.greeted = true;
        m_deliver(id, "W|" + std::to_string(id) + "|" + std::to_string(kProtocolVersion) + "|" + m_motd, false);
        // the session's roster (1.2.20): every other player and its level, whatever level they are on
        for (const auto& [other_id, other] : m_members)
            if (other_id != id && other.greeted && !other.refused) m_deliver(id, roster_entry(other_id, other), false);
        announce(id, member);
        update_demand(); // its D on welcome, when it would be 1 (never here: it has no level yet)
    }

    std::string RelayRules::roster_entry(int id, const Member& member)
    {
        return "V|" + std::to_string(id) + "|" + member.level + "|" + member.name;
    }

    void RelayRules::announce(int id, const Member& member)
    {
        const std::string entry = roster_entry(id, member);
        for (const auto& [other_id, other] : m_members)
            if (other_id != id && other.greeted && !other.refused) m_deliver(other_id, entry, false);
    }

    std::vector<int> RelayRules::same_level(int id, const Member& member) const
    {
        std::vector<int> out;
        if (member.level.empty()) return out;
        for (const auto& [other_id, other] : m_members)
        {
            if (other_id == id || !other.greeted || other.refused) continue;
            if (other.level == member.level) out.push_back(other_id);
        }
        return out;
    }

    void RelayRules::to_level(int id, const Member& member, const std::string& text, bool droppable)
    {
        for (int other : same_level(id, member)) m_deliver(other, text, droppable);
    }

    void RelayRules::set_level(int id, Member& member, const std::string& level)
    {
        if (level == member.level) return;
        for (int other : same_level(id, member))
        {
            m_deliver(other, "X|" + std::to_string(id), false);
            m_deliver(id, "X|" + std::to_string(other), false);
        }
        member.level = level;
        for (int other_id : same_level(id, member))
        {
            const Member& other = m_members.at(other_id);
            m_deliver(other_id, "J|" + std::to_string(id) + "|" + member.name, false);
            if (member.has_appearance) m_deliver(other_id, "A|" + std::to_string(id) + "|" + member.appearance, false);
            m_deliver(id, "J|" + std::to_string(other_id) + "|" + other.name, false);
            if (other.has_appearance) m_deliver(id, "A|" + std::to_string(other_id) + "|" + other.appearance, false);
        }
        announce(id, member);
        update_demand(); // it left one level's wanting members and met another's (1.3.0)
    }

    void RelayRules::on_interest(Member& member, const std::string& rest)
    {
        // B|<on 0|1>|<friendM 1-200>|<enemyM 1-200>; anything else is dropped and the last good one stays
        const std::string_view text(rest);
        size_t at = 0;
        std::string_view on, friend_m;
        if (!next_field(text, at, on) || !next_field(text, at, friend_m))
        {
            ++m_dropped;
            return;
        }
        const int wants = small_number(on, 0, 1);
        const int friend_range = small_number(friend_m, kMinRangeM, kMaxRangeM); // not "near": a windows.h macro
        const int range = small_number(text.substr(at), kMinRangeM, kMaxRangeM);
        if (wants < 0 || friend_range < 0 || range < 0)
        {
            ++m_dropped;
            return;
        }
        // the same B again changes nothing and costs no recompute: B flips must not be cheap to send (1.3.0 review)
        if (member.wants_enemies == (wants == 1) && member.friend_m == friend_range && member.enemy_m == range) return;
        member.wants_enemies = wants == 1;
        member.friend_m = friend_range;
        member.enemy_m = range;
        update_demand();
    }

    void RelayRules::on_enemy(int id, const Member& member, char kind, const std::string& text, const std::string& rest)
    {
        const std::string_view fields(rest);
        size_t at = 0;
        std::string_view eid_text;
        bool good = false;
        if (kind == 'Z')
            good = small_number(fields, 1, kMaxEid) > 0; // Z|<eid>
        else if (kind == 'N')
            good = text.size() <= kMaxEnemyPose && next_field(fields, at, eid_text) && small_number(eid_text, 1, kMaxEid) > 0;
        else // O|<eid>|<class>|<name>|<blob>
        {
            std::string_view class_name, object_name;
            good = text.size() <= kMaxEnemyLook && next_field(fields, at, eid_text) && small_number(eid_text, 1, kMaxEid) > 0 &&
                   next_field(fields, at, class_name) && is_enemy_text(class_name) && next_field(fields, at, object_name) &&
                   is_enemy_text(object_name);
        }
        if (!good)
        {
            ++m_dropped;
            return;
        }
        // stateless: N is droppable like P; O and Z are reliable (the sender resends O, and every 5 s)
        to_wanting(id, member, std::string(1, kind) + "|" + std::to_string(id) + "|" + rest, kind == 'N');
    }

    void RelayRules::to_wanting(int id, const Member& member, const std::string& text, bool droppable)
    {
        for (int other : same_level(id, member))
            if (m_members.at(other).wants_enemies) m_deliver(other, text, droppable);
    }

    void RelayRules::update_demand()
    {
        // Every member's D from scratch: a handful of members, and only on a changed B, L, a welcome, a refusal or a leave. This host has no
        // locations, so "near" is "on the same level" (the Python relay also checks the receivers' friend ranges).
        ++m_demand_updates;
        for (auto& [id, member] : m_members)
        {
            if (!member.greeted || member.refused) continue;
            bool demand = false;
            int range = 0;
            for (int other_id : same_level(id, member))
            {
                const Member& other = m_members.at(other_id);
                if (!other.wants_enemies) continue;
                demand = true;
                if (other.enemy_m > range) range = other.enemy_m;
            }
            if (demand == member.demand && range == member.demand_m) continue;
            member.demand = demand;
            member.demand_m = range;
            m_deliver(id, "D|" + std::string(demand ? "1" : "0") + "|" + std::to_string(range), false);
        }
    }

    void RelayRules::leave(int id)
    {
        const auto it = m_members.find(id);
        if (it == m_members.end()) return;
        if (it->second.greeted)
        {
            for (int other : same_level(id, it->second)) m_deliver(other, "X|" + std::to_string(id), false);
            for (const auto& [other_id, other] : m_members) // gone from the session's roster (1.2.20)
                if (other_id != id && other.greeted && !other.refused) m_deliver(other_id, "G|" + std::to_string(id), false);
        }
        // a refused member too, whatever the reason, as the Python relay's removal path does (1.3.0 review)
        const bool counted = it->second.greeted && !it->second.level.empty();
        m_members.erase(it);
        if (counted) update_demand(); // it may have been the only one on its level wanting enemies (1.3.0)
    }

    int RelayRules::close_all(const std::string& reason)
    {
        const std::string notice = "Q|" + clean_reason(reason);
        int told = 0;
        for (const auto& [id, member] : m_members)
        {
            if (member.refused) continue;
            m_deliver(id, notice, false);
            ++told;
        }
        return told;
    }
} // namespace sbcoop
