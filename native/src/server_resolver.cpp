#include "server_resolver.hpp"

#include "net_config.hpp"
#include "winsock_setup.hpp"

#include <condition_variable>
#include <map>
#include <mutex>
#include <thread>

namespace sbcoop
{
    struct ServerResolver::Shared
    {
        enum class State { Pending, Done, Failed };
        struct Entry
        {
            State state = State::Pending;
            Endpoint address;
            Clock::time_point at{};
        };

        Lookup lookup;
        std::mutex mutex;
        std::condition_variable changed;
        std::map<std::string, Entry> entries;
    };

    ServerResolver::ServerResolver(Lookup lookup) : m_shared(std::make_shared<Shared>())
    {
        m_shared->lookup = std::move(lookup);
    }

    bool ServerResolver::system_lookup(const std::string& host, uint16_t port, Endpoint& out)
    {
        std::string error;
        if (!winsock_ready(error)) return false;
        addrinfo hints{};
        hints.ai_family = AF_INET;
        hints.ai_socktype = SOCK_DGRAM;
        hints.ai_protocol = IPPROTO_UDP;
        addrinfo* found = nullptr;
        if (::getaddrinfo(host.c_str(), std::to_string(port).c_str(), &hints, &found) != 0 || !found) return false;
        bool ok = false;
        for (const addrinfo* a = found; a && !ok; a = a->ai_next)
        {
            if (a->ai_family != AF_INET || !a->ai_addr) continue;
            const auto* in = reinterpret_cast<const sockaddr_in*>(a->ai_addr);
            const Endpoint e{ntohl(in->sin_addr.s_addr), ntohs(in->sin_port)};
            if (ipv4::is_unicast(e))
            {
                out = e;
                ok = true;
            }
        }
        ::freeaddrinfo(found);
        return ok;
    }

    void ServerResolver::prefetch(const std::vector<std::string>& names)
    {
        const auto now = Clock::now();
        std::lock_guard lock(m_shared->mutex);
        // the cache is full: the settled name looked up longest ago makes room
        const auto evict_oldest = [this] {
            auto oldest = m_shared->entries.end();
            for (auto it = m_shared->entries.begin(); it != m_shared->entries.end(); ++it)
                if (it->second.state != Shared::State::Pending && (oldest == m_shared->entries.end() || it->second.at < oldest->second.at))
                    oldest = it;
            if (oldest == m_shared->entries.end()) return false;
            m_shared->entries.erase(oldest);
            return true;
        };
        for (const auto& name : names)
        {
            std::string host;
            uint16_t port = 0;
            if (!NetConfig::split_server(name, host, port)) continue;
            const auto it = m_shared->entries.find(name);
            if (it != m_shared->entries.end())
            {
                const auto& e = it->second;
                const auto keep = e.state == Shared::State::Done ? Clock::duration(kKeepFor) : Clock::duration(kRetryAfter);
                if (e.state == Shared::State::Pending || now - e.at < keep) continue;
            }
            else if (m_shared->entries.size() >= kMaxNames && !evict_oldest())
                continue; // every known name is still being looked up
            m_shared->entries[name] = Shared::Entry{};
            try
            {
                std::thread([shared = m_shared, name, host, port] {
                    Endpoint address;
                    bool ok = false;
                    try
                    {
                        ok = shared->lookup && shared->lookup(host, port, address);
                    }
                    catch (...)
                    {
                        ok = false; // nothing escapes a thread
                    }
                    std::lock_guard guard(shared->mutex);
                    auto& entry = shared->entries[name];
                    entry.state = ok ? Shared::State::Done : Shared::State::Failed;
                    entry.address = address;
                    entry.at = Clock::now();
                    shared->changed.notify_all();
                }).detach();
            }
            catch (...) // no thread to be had: that name does not resolve this time
            {
                auto& entry = m_shared->entries[name];
                entry.state = Shared::State::Failed;
                entry.at = now;
            }
        }
    }

    std::vector<NetworkCheck::Server> ServerResolver::resolve(const std::vector<std::string>& names, Clock::time_point deadline,
                                                              const std::function<bool()>& cancelled)
    {
        prefetch(names);
        std::unique_lock lock(m_shared->mutex);
        auto pending = [&] {
            for (const auto& name : names)
            {
                const auto it = m_shared->entries.find(name);
                if (it != m_shared->entries.end() && it->second.state == Shared::State::Pending) return true;
            }
            return false;
        };
        while (pending() && Clock::now() < deadline && !(cancelled && cancelled()))
            m_shared->changed.wait_for(lock, std::chrono::milliseconds(20));
        std::vector<NetworkCheck::Server> out;
        for (const auto& name : names)
        {
            const auto it = m_shared->entries.find(name);
            if (it == m_shared->entries.end() || it->second.state != Shared::State::Done) continue;
            out.push_back(NetworkCheck::Server{it->second.address, name});
        }
        return out;
    }
} // namespace sbcoop
