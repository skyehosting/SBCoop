// The STUN transactions of one UDP socket (the host's, or a joiner's dial socket), without the
// socket: requests go out through a callback, answers come in through on_datagram, time comes in
// as `now`. It also decides what is STUN on that socket (spec section 1): a datagram is STUN only if
// it carries the magic cookie, matches the id of a transaction we sent, and comes from the server
// we asked (or, for a CHANGE-REQUEST, from the server address that should answer it). Everything
// else is left to the caller, so STUN never reaches UdpLink and nothing else is taken for STUN.
#pragma once

#include "endpoint.hpp"
#include "secure_random.hpp"
#include "stun.hpp"

#include <chrono>
#include <functional>
#include <string>
#include <vector>

namespace sbcoop
{
    class StunProbe
    {
      public:
        using Clock = std::chrono::steady_clock;
        using Send = std::function<void(const Endpoint& to, const std::string& datagram)>;

        enum class Status { Pending, Answered, NoAnswer, Refused };
        struct Result
        {
            Status status = Status::NoAnswer;
            Endpoint mapped; // Answered: our address as the server saw it
            Endpoint other;  // Answered: the server's OTHER-ADDRESS, none if it named none
            Clock::time_point at{};
        };

        static constexpr size_t kMaxTransactions = 16;
        static constexpr size_t kRecent = 32; // forgotten transactions whose late copies are still consumed
        static constexpr int kSends = 3;                                  // at 0, 500 and 1500 ms
        static constexpr auto kGiveUp = std::chrono::milliseconds(2500); // then NoAnswer

        StunProbe(Send send, SecureRandom random);

        // Sends a Binding request to `server`, with a CHANGE-REQUEST when `change` is not 0. The answer
        // counts only from `answer_from` (the server itself for a plain request); a change request answered
        // from the server's own address is Refused (it ignored the change). Returns the transaction id, or 0
        // when `server` is not unicast or kMaxTransactions are still pending.
        int start(const Endpoint& server, uint8_t change, const Endpoint& answer_from, Clock::time_point now);
        // True when the datagram was STUN for one of our transactions (it is then consumed).
        bool on_datagram(const Endpoint& from, const unsigned char* data, size_t size, Clock::time_point now);
        void tick(Clock::time_point now); // resends, gives up
        Result result(int id) const;      // NoAnswer for an unknown id
        void forget(int id);
        void clear();
        size_t pending() const;

      private:
        struct Transaction
        {
            int id = 0;
            stun::TransactionId txid{};
            Endpoint server;
            Endpoint answer_from;
            std::string request;
            int sends = 0;
            Clock::time_point started{};
            Result result;
        };

        struct Recent
        {
            stun::TransactionId txid{};
            Endpoint server;
            Endpoint answer_from;
        };

        Transaction* find(int id);
        bool make_room();
        void retire(const Transaction& t);

        Send m_send;
        SecureRandom m_random;
        std::vector<Transaction> m_transactions;
        std::vector<Recent> m_recent; // a ring of kRecent
        size_t m_recent_next = 0;
        int m_next_id = 1;
    };
} // namespace sbcoop
