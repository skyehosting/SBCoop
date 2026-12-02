#include "stun_probe.hpp"

#include <cstring>

namespace sbcoop
{
    namespace
    {
        // When the n-th send (0-based) of a transaction is due, counted from its start.
        std::chrono::milliseconds send_offset(int n)
        {
            static constexpr int kOffsets[StunProbe::kSends] = {0, 500, 1500};
            return std::chrono::milliseconds(kOffsets[n]);
        }
    } // namespace

    StunProbe::StunProbe(Send send, SecureRandom random) : m_send(std::move(send)), m_random(std::move(random)) {}

    StunProbe::Transaction* StunProbe::find(int id)
    {
        for (auto& t : m_transactions)
            if (t.id == id) return &t;
        return nullptr;
    }

    void StunProbe::retire(const Transaction& t)
    {
        const Recent r{t.txid, t.server, t.answer_from};
        if (m_recent.size() < kRecent)
            m_recent.push_back(r);
        else
            m_recent[m_recent_next] = r;
        m_recent_next = (m_recent_next + 1) % kRecent;
    }

    bool StunProbe::make_room()
    {
        if (m_transactions.size() < kMaxTransactions) return true;
        for (auto it = m_transactions.begin(); it != m_transactions.end(); ++it)
        {
            if (it->result.status == Status::Pending) continue;
            retire(*it);
            m_transactions.erase(it); // the oldest finished one
            return true;
        }
        return false;
    }

    int StunProbe::start(const Endpoint& server, uint8_t change, const Endpoint& answer_from, Clock::time_point now)
    {
        if (!ipv4::is_unicast(server) || !ipv4::is_unicast(answer_from) || !make_room()) return 0;
        Transaction t;
        t.id = m_next_id++;
        if (m_next_id <= 0) m_next_id = 1;
        if (!m_random.fill(t.txid.data(), t.txid.size())) return 0;
        t.server = server;
        t.answer_from = answer_from;
        t.request = stun::binding_request(t.txid, change);
        t.started = now;
        t.result.status = Status::Pending;
        m_transactions.push_back(std::move(t));
        tick(now); // the first send goes out at once
        return m_transactions.back().id;
    }

    bool StunProbe::on_datagram(const Endpoint& from, const unsigned char* data, size_t size, Clock::time_point now)
    {
        if (!stun::has_header(data, size)) return false;
        for (auto& t : m_transactions)
        {
            if (std::memcmp(t.txid.data(), data + 8, t.txid.size()) != 0) continue;
            const bool expected = from == t.answer_from;
            if (!expected && !(from == t.server)) return false; // not from a server we asked: not STUN for us
            if (t.result.status != Status::Pending) return true; // a late copy
            if (!expected)
            {
                t.result.status = Status::Refused; // a change request answered from the address we sent to
                t.result.at = now;
                return true;
            }
            stun::Response response;
            if (stun::parse_response(data, size, response) != stun::Parse::Ok) return true; // keep waiting
            t.result.status = response.success ? Status::Answered : Status::Refused;
            t.result.mapped = response.mapped;
            t.result.other = response.other;
            t.result.at = now;
            return true;
        }
        for (const auto& r : m_recent) // a late copy of an answer we already used: still ours, still nothing
            if (std::memcmp(r.txid.data(), data + 8, r.txid.size()) == 0)
                return from == r.answer_from || from == r.server;
        return false;
    }

    void StunProbe::tick(Clock::time_point now)
    {
        for (auto& t : m_transactions)
        {
            if (t.result.status != Status::Pending) continue;
            if (now - t.started >= kGiveUp)
            {
                t.result.status = Status::NoAnswer;
                t.result.at = now;
                continue;
            }
            if (t.sends < kSends && now - t.started >= send_offset(t.sends))
            {
                ++t.sends;
                m_send(t.server, t.request);
            }
        }
    }

    StunProbe::Result StunProbe::result(int id) const
    {
        for (const auto& t : m_transactions)
            if (t.id == id) return t.result;
        return Result{};
    }

    void StunProbe::forget(int id)
    {
        for (auto it = m_transactions.begin(); it != m_transactions.end(); ++it)
            if (it->id == id)
            {
                retire(*it);
                m_transactions.erase(it);
                return;
            }
    }

    void StunProbe::clear()
    {
        for (const auto& t : m_transactions) retire(t);
        m_transactions.clear();
    }

    size_t StunProbe::pending() const
    {
        size_t n = 0;
        for (const auto& t : m_transactions)
            if (t.result.status == Status::Pending) ++n;
        return n;
    }
} // namespace sbcoop
