// What every Lua binding of SBCoopNet.dll uses: LuaArgs reads the arguments in order (every
// LuaMadeSimple get_* pops index 1), push_text hands text back (NUL-free and NUL-terminated, since
// UE4SS's string calls are not binary-safe).
#pragma once

#include "ue4ss_lua.hpp"
#include "wire.hpp"

#include <cstdint>
#include <string>
#include <string_view>

namespace sbcoop::lua
{
    using RC::LuaMadeSimple::Lua;

    class LuaArgs
    {
      public:
        explicit LuaArgs(const Lua& lua) : m_lua(lua) {}

        // A string argument (one longer than `limit` bytes reads as ""), or "" for anything else.
        std::string text(size_t limit = static_cast<size_t>(-1))
        {
            if (m_lua.get_stack_size() < 1) return {};
            if (!m_lua.is_string())
            {
                m_lua.discard_value();
                return {};
            }
            const std::string_view view = m_lua.get_string();
            if (!view.data() || view.size() > limit) return {};
            return std::string(view);
        }

        int64_t integer(int64_t fallback = 0)
        {
            if (m_lua.get_stack_size() < 1) return fallback;
            if (m_lua.is_integer()) return m_lua.get_integer();
            if (m_lua.is_number()) return static_cast<int64_t>(m_lua.get_number());
            m_lua.discard_value();
            return fallback;
        }

        double number(double fallback = 0.0)
        {
            if (m_lua.get_stack_size() < 1) return fallback;
            if (m_lua.is_number()) return m_lua.get_number();
            m_lua.discard_value();
            return fallback;
        }

        bool boolean(bool fallback = false)
        {
            if (m_lua.get_stack_size() < 1) return fallback;
            if (m_lua.is_bool()) return m_lua.get_bool();
            m_lua.discard_value();
            return fallback;
        }

      private:
        const Lua& m_lua;
    };

    // Strings handed to set_string must be NUL-free and NUL-terminated (lua_pushstring).
    inline void push_text(const Lua& lua, const std::string& text) { lua.set_string(std::string_view(text.c_str())); }

    inline uint16_t to_port(int64_t value)
    {
        return (value >= 1 && value <= 65535) ? static_cast<uint16_t>(value) : sbcoop::kDefaultPort;
    }
} // namespace sbcoop::lua
