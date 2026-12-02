// The game's connection to a relay (in-game host or dedicated relay), by address (SBNet_Connect) or,
// since 1.2.0, by invite code (SBNet_ConnectCode: a punch dial). Socket I/O runs on each attempt's own
// thread; Lua only queues outgoing frames and polls received ones, so the game thread never blocks: each
// attempt owns its state (ClientLink), and disconnect() only tells that thread to stop and lets it
// finish on its own (DNS and connect waits cannot hold the caller).
#pragma once

#include "adapter_source.hpp"
#include "address_dial.hpp"
#include "client_link.hpp"
#include "net_config.hpp"
#include "secure_random.hpp"
#include "server_resolver.hpp"

#include <cstdint>
#include <memory>
#include <mutex>
#include <string>
#include <string_view>

namespace sbcoop
{
    class NetClient
    {
      public:
        using State = ClientLink::State;

        NetClient(NetConfig& config, AdapterSource& adapters, ServerResolver& resolver, SecureRandom random,
                  AddressDial::LocalKey local_key);
        NetClient(const NetClient&) = delete;
        NetClient& operator=(const NetClient&) = delete;

        bool connect(const std::string& host, uint16_t port, std::string& error);
        // SBNet_ConnectCode: false with the typed decode error (mistyped, newer_version, wrong_kind,
        // bad_address) or a socket error; true with "" or a warning to show ("UDP port 25562 is busy ...").
        bool connect_code(std::string_view code, bool remembered, std::string& message);
        void disconnect();
        State state() const;
        std::string last_error() const;
        bool send(std::string_view text, bool droppable);
        bool poll(std::string& out);
        std::string stats() const;
        // SBNet_ClientInfo (by_code is false for a dial by address or no link).
        DialReport::View dial_info() const;
        // coop_netcheck on the live dial socket: false when no dial by code is under way.
        bool request_netcheck();

      private:
        std::shared_ptr<ClientLink> current() const;
        // A new attempt replaces the current one; false with the reason while one is live.
        bool begin(std::shared_ptr<ClientLink>& link, std::string& error);

        NetConfig& m_config;
        AdapterSource& m_adapters;
        ServerResolver& m_resolver;
        SecureRandom m_random;
        AddressDial::LocalKey m_local_key;
        mutable std::mutex m_mutex;
        std::shared_ptr<ClientLink> m_link;
        std::weak_ptr<ClientLink> m_last_code_link; // may still hold client_port while its thread ends
    };
} // namespace sbcoop
