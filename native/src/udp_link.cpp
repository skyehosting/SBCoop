#include "udp_link.hpp"

#include "hmac.hpp"

#include <algorithm>
#include <cstring>

namespace sbcoop
{
    namespace udp
    {
        void put32(std::string& out, uint32_t v)
        {
            const char b[4] = {static_cast<char>((v >> 24) & 0xFF), static_cast<char>((v >> 16) & 0xFF),
                               static_cast<char>((v >> 8) & 0xFF), static_cast<char>(v & 0xFF)};
            out.append(b, 4);
        }

        uint32_t get32(const unsigned char* p)
        {
            return (uint32_t(p[0]) << 24) | (uint32_t(p[1]) << 16) | (uint32_t(p[2]) << 8) | uint32_t(p[3]);
        }

        static void put16(std::string& out, uint16_t v)
        {
            out.push_back(static_cast<char>((v >> 8) & 0xFF));
            out.push_back(static_cast<char>(v & 0xFF));
        }

        static uint16_t get16(const unsigned char* p) { return static_cast<uint16_t>((p[0] << 8) | p[1]); }

        std::string make_connect(uint32_t nonce, uint32_t cookie)
        {
            std::string out;
            out.push_back(static_cast<char>(kConnect));
            out.append("SBC", 3);
            out.push_back(static_cast<char>(kVersion));
            put32(out, nonce);
            put32(out, cookie);
            out.resize(kConnectSize, '\0');
            return out;
        }

        bool connect_tag(const Connect& connect, const unsigned char* secret, size_t secret_size,
                         std::array<unsigned char, kTagSize>& out)
        {
            std::string message("SBC2", 4);
            message.push_back(static_cast<char>(connect.kind));
            message.append(reinterpret_cast<const char*>(connect.reserved.data()), connect.reserved.size());
            put32(message, connect.nonce);
            put32(message, connect.cookie);
            message.append(reinterpret_cast<const char*>(connect.player.data()), connect.player.size());
            Sha256Digest digest{};
            const bool ok = hmac_sha256(secret, secret_size, reinterpret_cast<const unsigned char*>(message.data()),
                                        message.size(), digest);
            std::memcpy(out.data(), digest.data(), out.size());
            return ok;
        }

        bool connect_tag_valid(const Connect& connect, const unsigned char* secret, size_t secret_size)
        {
            std::array<unsigned char, kTagSize> want{};
            return connect_tag(connect, secret, secret_size, want) &&
                   constant_time_equal(want.data(), connect.tag.data(), want.size());
        }

        std::string make_connect(uint32_t nonce, uint32_t cookie, uint8_t kind, const unsigned char* secret,
                                 size_t secret_size, const PlayerId& player)
        {
            Connect c;
            c.version = kVersion;
            c.nonce = nonce;
            c.cookie = cookie;
            c.kind = kind;
            c.player = player;
            if (kind != kAuthNone) connect_tag(c, secret, secret_size, c.tag);
            std::string out = make_connect(nonce, cookie);
            out[13] = static_cast<char>(kind);
            std::memcpy(out.data() + 22, c.tag.data(), c.tag.size());
            std::memcpy(out.data() + 39, player.data(), player.size());
            return out;
        }

        bool parse_connect(const unsigned char* data, size_t size, Connect& out)
        {
            if (!data || size < kConnectSize || data[0] != kConnect || std::memcmp(data + 1, "SBC", 3) != 0) return false;
            out.version = data[4];
            out.nonce = get32(data + 5);
            out.cookie = get32(data + 9);
            out.kind = data[13];
            std::memcpy(out.reserved.data(), data + 14, out.reserved.size());
            std::memcpy(out.tag.data(), data + 22, out.tag.size());
            out.flags = data[38];
            std::memcpy(out.player.data(), data + 39, out.player.size());
            return true;
        }

        std::string make_punch(uint32_t round)
        {
            std::string out(1, static_cast<char>(kPunch));
            out.append("SBP", 3);
            out.push_back(static_cast<char>(kVersion));
            out.append(8, '\0');
            put32(out, round);
            out.resize(kPunchSize, '\0');
            return out;
        }

        bool parse_punch(const unsigned char* data, size_t size, uint32_t& round)
        {
            if (!data || size < kPunchSize || size > kMaxDatagram || data[0] != kPunch || std::memcmp(data + 1, "SBP", 3) != 0)
                return false;
            round = get32(data + 13);
            return true;
        }

        std::string make_challenge(uint32_t nonce, uint32_t cookie)
        {
            std::string out(1, static_cast<char>(kChallenge));
            put32(out, nonce);
            put32(out, cookie);
            return out;
        }

        std::string make_accept(uint32_t nonce, uint32_t session)
        {
            std::string out(1, static_cast<char>(kAccept));
            put32(out, nonce);
            put32(out, session);
            return out;
        }

        std::string make_refuse(uint32_t nonce, std::string_view reason)
        {
            std::string out(1, static_cast<char>(kRefuse));
            put32(out, nonce);
            out.append(reason.substr(0, 48));
            return out;
        }

        std::string make_bye(uint32_t session)
        {
            std::string out(1, static_cast<char>(kBye));
            put32(out, session);
            return out;
        }

        // DATA: type, session, seq, payload. FRAG: type, session, message, index, count, payload.
        constexpr size_t kDataHeader = 9;
        constexpr size_t kFragHeader = 13;
        constexpr size_t kDataPayload = kMaxDatagram - kDataHeader;
        constexpr size_t kFragPayload = kMaxDatagram - kFragHeader;

        uint16_t read_u16(const unsigned char* p) { return get16(p); }
        void write_u16(std::string& out, uint16_t v) { put16(out, v); }
    } // namespace udp

    UdpLink::UdpLink(uint32_t session, Send send, Clock::time_point now)
        : m_session(session), m_send(std::move(send)), m_last_heard(now)
    {
    }

    void UdpLink::send_unreliable(std::string_view message)
    {
        if (message.empty()) return;
        const size_t count = (message.size() + udp::kFragPayload - 1) / udp::kFragPayload;
        if (count > kMaxFragments) return;
        const uint32_t id = m_next_message++;
        for (size_t i = 0; i < count; ++i)
        {
            std::string packet(1, static_cast<char>(udp::kFrag));
            udp::put32(packet, m_session);
            udp::put32(packet, id);
            udp::write_u16(packet, static_cast<uint16_t>(i));
            udp::write_u16(packet, static_cast<uint16_t>(count));
            packet.append(message.substr(i * udp::kFragPayload, udp::kFragPayload));
            m_send(packet);
        }
    }

    UdpLink::Input UdpLink::on_datagram(const unsigned char* data, size_t size, Clock::time_point now, std::string& stream,
                                        std::vector<std::string>& messages)
    {
        if (size < 5 || udp::get32(data + 1) != m_session) return Input::Ignored;
        const uint8_t type = data[0];
        m_last_heard = now;
        switch (type)
        {
        case udp::kData:
        {
            if (size < udp::kDataHeader) return Input::Ignored;
            const uint32_t seq = udp::get32(data + 5);
            const char* payload = reinterpret_cast<const char*>(data + udp::kDataHeader);
            const size_t length = size - udp::kDataHeader;
            m_ack_due = true;
            if (seq <= m_delivered) return Input::Ok; // a resend of something we have: acknowledge again
            if (seq == m_delivered + 1)
            {
                stream.append(payload, length);
                ++m_delivered;
                for (auto it = m_early.find(m_delivered + 1); it != m_early.end(); it = m_early.find(m_delivered + 1))
                {
                    stream.append(it->second);
                    ++m_delivered;
                    m_early.erase(it);
                }
            }
            else if (seq - m_delivered <= 1024 && m_early.size() < 1024)
            {
                m_early.emplace(seq, std::string(payload, length));
            }
            return Input::Ok;
        }
        case udp::kAck:
            if (size < 13) return Input::Ignored;
            on_ack(udp::get32(data + 5), udp::get32(data + 9), now);
            return Input::Ok;
        case udp::kFrag:
            on_fragment(data, size, now, messages);
            return Input::Ok;
        case udp::kBye:
            return Input::Bye;
        default:
            return Input::Ignored;
        }
    }

    void UdpLink::acknowledge(uint32_t seq, Clock::time_point now)
    {
        const auto it = m_inflight.find(seq);
        if (it == m_inflight.end()) return;
        if (it->second.tries == 1) // Karn: time only packets sent once
        {
            const double sample = std::chrono::duration<double, std::milli>(now - it->second.sent).count();
            m_srtt_ms = m_srtt_ms * 0.875 + sample * 0.125;
            m_rto_ms = std::clamp(m_srtt_ms * 2.0 + 50.0, 100.0, 2000.0);
        }
        m_inflight_bytes -= it->second.packet.size() - udp::kDataHeader;
        m_inflight.erase(it);
    }

    void UdpLink::on_ack(uint32_t cumulative, uint32_t mask, Clock::time_point now)
    {
        while (!m_inflight.empty() && m_inflight.begin()->first <= cumulative) acknowledge(m_inflight.begin()->first, now);
        for (uint32_t i = 0; i < 32; ++i)
            if (mask & (1u << i)) acknowledge(cumulative + 1 + i, now);
    }

    void UdpLink::on_fragment(const unsigned char* data, size_t size, Clock::time_point now, std::vector<std::string>& messages)
    {
        if (size < udp::kFragHeader) return;
        const uint32_t id = udp::get32(data + 5);
        const uint16_t index = udp::read_u16(data + 9);
        const uint16_t count = udp::read_u16(data + 11);
        if (count == 0 || count > kMaxFragments || index >= count) return;
        std::string part(reinterpret_cast<const char*>(data + udp::kFragHeader), size - udp::kFragHeader);
        if (count == 1)
        {
            messages.push_back(std::move(part));
            return;
        }
        auto it = m_partials.find(id);
        if (it == m_partials.end())
        {
            if (m_partials.size() >= kMaxPartials) return;
            it = m_partials.emplace(id, Partial{}).first;
            it->second.count = count;
            it->second.started = now;
        }
        Partial& p = it->second;
        if (p.count != count || p.parts.count(index) || m_partial_bytes + part.size() > kMaxPartialBytes) return;
        m_partial_bytes += part.size();
        p.bytes += part.size();
        p.parts.emplace(index, std::move(part));
        if (p.parts.size() < p.count) return;
        std::string whole;
        whole.reserve(p.bytes);
        for (auto& [i, piece] : p.parts) whole += piece;
        m_partial_bytes -= p.bytes;
        m_partials.erase(it);
        messages.push_back(std::move(whole));
    }

    void UdpLink::pump(Clock::time_point now)
    {
        // new reliable data, within the window
        while (m_pending_offset < m_pending.size() && m_inflight.size() < kWindow)
        {
            const size_t length = std::min(udp::kDataPayload, m_pending.size() - m_pending_offset);
            Outgoing o;
            o.packet.assign(1, static_cast<char>(udp::kData));
            udp::put32(o.packet, m_session);
            udp::put32(o.packet, m_next_seq);
            o.packet.append(m_pending, m_pending_offset, length);
            o.sent = o.first = now;
            o.tries = 1;
            m_pending_offset += length;
            m_inflight_bytes += length;
            m_send(o.packet);
            m_inflight.emplace(m_next_seq++, std::move(o));
        }
        if (m_pending_offset > 64 * 1024 || m_pending_offset == m_pending.size())
        {
            m_pending.erase(0, m_pending_offset);
            m_pending_offset = 0;
        }
        // resend what was not acknowledged in time (backing off per try)
        int resent = 0;
        for (auto& [seq, o] : m_inflight)
        {
            const double wait = m_rto_ms * double(1 << std::min(o.tries - 1, 3));
            if (std::chrono::duration<double, std::milli>(now - o.sent).count() < wait) continue;
            m_send(o.packet);
            o.sent = now;
            ++o.tries;
            if (++resent >= 128) break;
        }
        // acknowledge: everything up to m_delivered, plus which of the next 32 arrived early
        if (m_ack_due)
        {
            uint32_t mask = 0;
            for (const auto& [seq, unused] : m_early)
            {
                if (seq <= m_delivered) continue;
                const uint32_t bit = seq - m_delivered - 1;
                if (bit >= 32) break;
                mask |= 1u << bit;
            }
            std::string ack(1, static_cast<char>(udp::kAck));
            udp::put32(ack, m_session);
            udp::put32(ack, m_delivered);
            udp::put32(ack, mask);
            m_send(ack);
            m_ack_due = false;
        }
        // forget unreliable messages that will not complete
        for (auto it = m_partials.begin(); it != m_partials.end();)
        {
            if (now - it->second.started > std::chrono::seconds(2))
            {
                m_partial_bytes -= it->second.bytes;
                it = m_partials.erase(it);
            }
            else
                ++it;
        }
    }

    bool UdpLink::dead(Clock::time_point now) const
    {
        return !m_inflight.empty() &&
               now - m_inflight.begin()->second.first > std::chrono::milliseconds(kGiveUpMs);
    }
} // namespace sbcoop
