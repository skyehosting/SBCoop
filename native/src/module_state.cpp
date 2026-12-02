#include "module_state.hpp"

#include "windows_clipboard.hpp"

namespace sbcoop
{
    NetConfig& shared_config()
    {
        static auto* instance = new NetConfig();
        return *instance;
    }

    AdapterSource& shared_adapters()
    {
        static auto* instance = new AdapterSource(&AdapterSource::scan_system);
        return *instance;
    }

    ServerResolver& shared_resolver()
    {
        static auto* instance = new ServerResolver(&ServerResolver::system_lookup);
        return *instance;
    }

    RelayHost& shared_relay_host()
    {
        static auto* instance = new RelayHost(shared_config(), shared_adapters(), shared_resolver(), SecureRandom());
        return *instance;
    }

    NetClient& shared_net_client()
    {
        static auto* instance =
            new NetClient(shared_config(), shared_adapters(), shared_resolver(), SecureRandom(),
                          [](uint16_t port, udp::LocalKey& key) { return shared_relay_host().local_key_for(port, key); });
        return *instance;
    }

    NetCheckRouter& shared_netcheck()
    {
        static auto* own_socket = new SocketNetCheck(shared_config(), shared_adapters(), shared_resolver(), SecureRandom());
        static auto* instance = new NetCheckRouter(shared_relay_host(), shared_net_client(), *own_socket);
        return *instance;
    }

    ClipboardWorker& shared_clipboard()
    {
        static auto* instance = new ClipboardWorker(std::make_unique<WindowsClipboard>());
        return *instance;
    }

    PoseRegistry& shared_poses()
    {
        static auto* instance = new PoseRegistry();
        return *instance;
    }

    FreezeRecorder& shared_freeze_recorder()
    {
        static auto* instance = new FreezeRecorder();
        return *instance;
    }

    PerfRecorder& shared_perf_recorder()
    {
        static auto* instance = new PerfRecorder();
        return *instance;
    }

    bool perf_start(std::string_view path, std::string_view header, std::string& why)
    {
        if (path.empty())
        {
            why = "no path given";
            return false;
        }
        const std::string about =
            std::string(header.empty() ? std::string_view("SBCoop (version not given)") : header.substr(0, 400)) + " | " +
            kModuleVersion;
        return shared_perf_recorder().start(path, about, why);
    }

    std::string freeze_about(std::string_view mod_version)
    {
        return "SBCoop " + std::string(mod_version.empty() ? std::string_view("(version not given)") : mod_version) + ", " +
               kModuleVersion;
    }

    bool freeze_watch(std::string_view path, std::string_view mod_version)
    {
        return !path.empty() && shared_freeze_recorder().start(path, freeze_about(mod_version));
    }

    bool configure(std::string_view key, std::string_view value, std::string& error)
    {
        if (!shared_config().set(key, value, error)) return false;
        if (key == "admission") shared_relay_host().session().set_mode(shared_config().snapshot().mode);
        return true;
    }
} // namespace sbcoop
