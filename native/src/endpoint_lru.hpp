// A fixed-size map from an endpoint key (or an IP) to per-source state, forgetting the least recently
// used entry when full. Every lookup and insert is O(1), so a flood of spoofed sources costs no more
// than a trickle. Used by Admission's limiters.
#pragma once

#include <cstddef>
#include <cstdint>
#include <list>
#include <unordered_map>
#include <utility>

namespace sbcoop
{
    template <typename T>
    class EndpointLru
    {
      public:
        explicit EndpointLru(size_t capacity) : m_capacity(capacity < 1 ? 1 : capacity) {}

        // The entry for `key` (now the most recent), or nullptr.
        T* find(uint64_t key)
        {
            const auto it = m_index.find(key);
            if (it == m_index.end()) return nullptr;
            m_order.splice(m_order.begin(), m_order, it->second);
            return &it->second->second;
        }

        // The entry for `key`, made (value-initialised) if new, evicting the least recent when full.
        T& get(uint64_t key, bool* created = nullptr)
        {
            if (T* found = find(key))
            {
                if (created) *created = false;
                return *found;
            }
            if (m_index.size() >= m_capacity)
            {
                m_index.erase(m_order.back().first);
                m_order.pop_back();
            }
            m_order.emplace_front(key, T{});
            m_index[key] = m_order.begin();
            if (created) *created = true;
            return m_order.front().second;
        }

        void erase(uint64_t key)
        {
            const auto it = m_index.find(key);
            if (it == m_index.end()) return;
            m_order.erase(it->second);
            m_index.erase(it);
        }

        size_t size() const { return m_index.size(); }
        size_t capacity() const { return m_capacity; }

      private:
        size_t m_capacity;
        std::list<std::pair<uint64_t, T>> m_order; // most recent first
        std::unordered_map<uint64_t, typename std::list<std::pair<uint64_t, T>>::iterator> m_index;
    };
} // namespace sbcoop
