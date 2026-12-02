// SBCoop over UDP (docs/PROTOCOL.md, "Transport"): one peer-to-peer link with two channels.
//   reliable:   an ordered byte stream (the length-prefixed frames of the protocol), split into
//               numbered DATA packets, acknowledged and resent until acknowledged;
//   unreliable: whole messages (poses) as FRAG packets, split when larger than one datagram and
//               reassembled; a lost fragment loses that message only.
// The link has no socket: it emits datagrams through a callback, so the client, the in-game host
// and the tests drive it the same way.
// The handshake builders live here too: CONNECT with its 1.2.0 auth block (bytes 13..46: kind, tag,
// player id; a 1.1.0 peer reads only bytes 0..12) and PUNCH, which an in-game host sends to open its
// router toward a joiner and which nobody answers.
#pragma once

#include <array>
#include <chrono>
#include <cstdint>
#include <functional>
#include <map>
#include <string>
#include <string_view>
#include <vector>

namespace sbcoop
{
    namespace udp
    {
        constexpr uint8_t kVersion = 2;
        constexpr size_t kMaxDatagram = 1200;
        constexpr uint8_t kData = 0x01, kAck = 0x02, kFrag = 0x03, kBye = 0x04;
        constexpr uint8_t kConnect = 0x10, kChallenge = 0x11, kAccept = 0x12, kRefuse = 0x13, kPunch = 0x14;
        constexpr size_t kConnectSize = 64; // padded so the host never answers with more than it got
        constexpr size_t kPunchSize = 24;
        constexpr uint8_t kAuthNone = 0, kAuthInvite = 1, kAuthLocal = 3; // CONNECT byte 13
        constexpr size_t kTagSize = 16;

        using Token = std::array<unsigned char, 8>;     // kind 1 secret: the invite token
        using LocalKey = std::array<unsigned char, 16>; // kind 3 secret: the host's key for its own client
        using PlayerId = std::array<unsigned char, 8>;  // 8 random bytes per install; all zero = none

        // The fields of a CONNECT (spec section 1). Bytes 47..63 are zero.
        struct Connect
        {
            uint8_t version = 0;
            uint32_t nonce = 0;
            uint32_t cookie = 0;
            uint8_t kind = kAuthNone;
            std::array<unsigned char, 8> reserved{}; // bytes 14..21 (phase 2: pairId)
            std::array<unsigned char, kTagSize> tag{};
            uint8_t flags = 0; // byte 38 (bit 0 reserved for phase 2)
            PlayerId player{};
        };

        void put32(std::string& out, uint32_t v);
        uint32_t get32(const unsigned char* p);

        std::string make_connect(uint32_t nonce, uint32_t cookie); // kind 0 without a player id (1.1.0 form)
        // Kind 1 (secret: the invite token) or 3 (secret: the local key) carries the tag; kind 0 leaves it zero.
        std::string make_connect(uint32_t nonce, uint32_t cookie, uint8_t kind, const unsigned char* secret,
                                 size_t secret_size, const PlayerId& player);
        // At least kConnectSize bytes that start 0x10 "SBC". The version is not checked here: the host
        // admits a CONNECT before it looks at the version (spec section 2).
        bool parse_connect(const unsigned char* data, size_t size, Connect& out);
        // First 16 bytes of HMAC-SHA256(secret, "SBC2" | kind | bytes 14..21 | nonce | cookie | player id).
        bool connect_tag(const Connect& connect, const unsigned char* secret, size_t secret_size,
                         std::array<unsigned char, kTagSize>& out);
        // The CONNECT's tag is the one `secret` makes (compared in constant time).
        bool connect_tag_valid(const Connect& connect, const unsigned char* secret, size_t secret_size);

        std::string make_challenge(uint32_t nonce, uint32_t cookie);
        std::string make_accept(uint32_t nonce, uint32_t session);
        std::string make_refuse(uint32_t nonce, std::string_view reason);
        std::string make_bye(uint32_t session);

        // [0] 0x14, "SBP", [4] version, [5..12] zero, [13..16] round, [17..23] zero.
        std::string make_punch(uint32_t round);
        // At least kPunchSize bytes with that header (longer ones are a later version's: still a PUNCH).
        bool parse_punch(const unsigned char* data, size_t size, uint32_t& round);
    } // namespace udp

    class UdpLink
    {
      public:
        using Clock = std::chrono::steady_clock;
        using Send = std::function<void(const std::string&)>;
        enum class Input { Ok, Ignored, Bye };

        static constexpr size_t kWindow = 512;            // DATA packets in flight
        static constexpr int kGiveUpMs = 15000;           // an unacknowledged packet this old: link dead
        static constexpr size_t kMaxPartials = 32;        // unreliable messages being reassembled
        static constexpr size_t kMaxPartialBytes = 2 * 1024 * 1024;
        static constexpr uint16_t kMaxFragments = 256;

        UdpLink(uint32_t session, Send send, Clock::time_point now);

        void queue_reliable(std::string_view bytes) { m_pending.append(bytes.data(), bytes.size()); }
        void send_unreliable(std::string_view message);

        // Handles one datagram from the peer: reliable bytes go to `stream` in order, whole
        // unreliable messages to `messages`.
        Input on_datagram(const unsigned char* data, size_t size, Clock::time_point now, std::string& stream,
                          std::vector<std::string>& messages);

        // Sends what is waiting, resends what was lost, acknowledges what arrived.
        void pump(Clock::time_point now);

        bool dead(Clock::time_point now) const;
        size_t backlog() const { return (m_pending.size() - m_pending_offset) + m_inflight_bytes; }
        Clock::time_point last_heard() const { return m_last_heard; }
        uint32_t session() const { return m_session; }
        void bye() { m_send(udp::make_bye(m_session)); }

      private:
        struct Outgoing
        {
            std::string packet;
            Clock::time_point sent;
            Clock::time_point first;
            int tries = 0;
        };
        struct Partial
        {
            uint16_t count = 0;
            std::map<uint16_t, std::string> parts;
            size_t bytes = 0;
            Clock::time_point started;
        };

        void on_ack(uint32_t cumulative, uint32_t mask, Clock::time_point now);
        void acknowledge(uint32_t seq, Clock::time_point now);
        void on_fragment(const unsigned char* data, size_t size, Clock::time_point now, std::vector<std::string>& messages);

        uint32_t m_session;
        Send m_send;
        // reliable, sending
        std::string m_pending;
        size_t m_pending_offset = 0;
        std::map<uint32_t, Outgoing> m_inflight;
        size_t m_inflight_bytes = 0;
        uint32_t m_next_seq = 1;
        double m_srtt_ms = 100.0;
        double m_rto_ms = 300.0;
        // reliable, receiving
        uint32_t m_delivered = 0;
        std::map<uint32_t, std::string> m_early;
        bool m_ack_due = false;
        // unreliable
        uint32_t m_next_message = 1;
        std::map<uint32_t, Partial> m_partials;
        size_t m_partial_bytes = 0;
        Clock::time_point m_last_heard;
    };
} // namespace sbcoop
