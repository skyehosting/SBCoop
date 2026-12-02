#include "net_client.hpp"

#include "code_dial.hpp"
#include "invite_code.hpp"
#include "winsock_setup.hpp"

#include <thread>

namespace sbcoop
{
    namespace
    {
        // The attempt's thread: dial, then the link's pump. Nothing escapes it.
        template <typename Dial>
        void run_attempt(const std::shared_ptr<ClientLink>& link, Dial& dial, UdpSocket& socket)
        {
            try
            {
                uint32_t session = 0;
                if (dial.run(*link, socket, session))
                {
                    link->set_connected();
                    link->pump(socket, session);
                }
            }
            catch (...)
            {
                link->fail("internal error in the connection");
            }
            socket.close();
            link->release_port();
        }
    } // namespace

    NetClient::NetClient(NetConfig& config, AdapterSource& adapters, ServerResolver& resolver, SecureRandom random,
                         AddressDial::LocalKey local_key)
        : m_config(config), m_adapters(adapters), m_resolver(resolver), m_random(std::move(random)),
          m_local_key(std::move(local_key))
    {
    }

    std::shared_ptr<ClientLink> NetClient::current() const
    {
        std::lock_guard lock(m_mutex);
        return m_link;
    }

    bool NetClient::begin(std::shared_ptr<ClientLink>& link, std::string& error)
    {
        const auto existing = current();
        if (existing && !existing->cancelled())
        {
            const auto s = existing->state();
            if (s == State::Connecting || s == State::Connected)
            {
                error = "already connected; use coop_disconnect first";
                return false;
            }
        }
        if (!winsock_ready(error)) return false;
        link = std::make_shared<ClientLink>();
        return true;
    }

    bool NetClient::connect(const std::string& host, uint16_t port, std::string& error)
    {
        std::shared_ptr<ClientLink> link;
        if (!begin(link, error)) return false;
        auto dial = std::make_shared<AddressDial>(host, port, m_local_key, m_random);
        try
        {
            std::thread([link, dial] {
                UdpSocket socket;
                run_attempt(link, *dial, socket);
            }).detach();
        }
        catch (...)
        {
            error = "could not start the connection thread";
            return false;
        }
        std::lock_guard lock(m_mutex);
        if (m_link) m_link->cancel();
        m_link = link;
        return true;
    }

    bool NetClient::connect_code(std::string_view code, bool remembered, std::string& message)
    {
        message.clear();
        CodeDial::Plan plan;
        const codes::Error decoded = codes::decode_invite(code, plan.invite);
        if (decoded != codes::Error::None)
        {
            message = codes::error_name(decoded);
            return false;
        }
        std::shared_ptr<ClientLink> link;
        if (!begin(link, message)) return false;
        plan.remembered = remembered;
        plan.settings = m_config.snapshot();
        std::vector<std::string> names = plan.settings.stun;
        names.insert(names.end(), plan.settings.stun_change.begin(), plan.settings.stun_change.end());
        m_resolver.prefetch(names);
        // client_port now (a quick bind), unless our last code dial still holds it: then the dial thread
        // waits for it. Taken by another program: an OS port at once, and the warning goes back with ok.
        UdpSocket socket;
        {
            std::lock_guard lock(m_mutex);
            plan.holder = m_last_code_link.lock();
        }
        if (!plan.holder || !plan.holder->holds(plan.settings.client_port))
        {
            plan.holder.reset();
            std::string error;
            bool busy = false;
            if (!socket.open(plan.settings.client_port, error, &busy))
            {
                if (!busy || !socket.open(0, error))
                {
                    message = error;
                    return false;
                }
                message = CodeDial::busy_warning(plan.settings.client_port, socket.port());
                link->report().warn(message);
            }
        }
        auto dial = std::make_shared<CodeDial>(std::move(plan), m_adapters, m_resolver, m_random);
        auto owned = std::make_shared<UdpSocket>(std::move(socket));
        try
        {
            std::thread([link, dial, owned] { run_attempt(link, *dial, *owned); }).detach();
        }
        catch (...)
        {
            message = "could not start the connection thread";
            return false;
        }
        std::lock_guard lock(m_mutex);
        if (m_link) m_link->cancel();
        m_link = link;
        m_last_code_link = link;
        return true;
    }

    void NetClient::disconnect()
    {
        std::lock_guard lock(m_mutex);
        if (m_link) m_link->cancel();
        m_link.reset();
    }

    NetClient::State NetClient::state() const
    {
        const auto link = current();
        return link ? link->state() : State::Idle;
    }

    std::string NetClient::last_error() const
    {
        const auto link = current();
        return link ? link->error() : std::string();
    }

    bool NetClient::send(std::string_view text, bool droppable)
    {
        const auto link = current();
        if (!link) return false;
        const auto s = link->state();
        if (s != State::Connected && s != State::Connecting) return false;
        return link->queues().send(text, droppable, s == State::Connected);
    }

    bool NetClient::poll(std::string& out)
    {
        const auto link = current();
        return link && link->queues().poll(out);
    }

    std::string NetClient::stats() const
    {
        const auto link = current();
        return link ? link->queues().stats() : std::string("not connected");
    }

    DialReport::View NetClient::dial_info() const
    {
        const auto link = current();
        return link ? link->report().view() : DialReport::View{};
    }

    bool NetClient::request_netcheck()
    {
        const auto link = current();
        return link && !link->cancelled() && link->report().ask_netcheck();
    }
} // namespace sbcoop
