#pragma once

#include <cstddef>
#include <cstdint>
#include <utility>
#include <vector>

namespace nkcanvas {

/**
 * Compact open-addressed flat hash map for non-zero uint32_t layout node IDs.
 * Uses linear probing with Knuth backward-shift deletion (no tombstones, no per-node heap allocations).
 */
template <class Value>
class FlatIdMap {
  public:
    struct Entry {
        uint32_t first = 0;
        Value second{};
    };

    template <class EntryPtr>
    class Iterator {
      public:
        Iterator() = default;
        Iterator(EntryPtr ptr, EntryPtr end) : ptr_(ptr), end_(end) { advance(); }
        auto &operator*() const { return *ptr_; }
        EntryPtr operator->() const { return ptr_; }
        Iterator &operator++() {
            ++ptr_;
            advance();
            return *this;
        }
        bool operator==(const Iterator &other) const { return ptr_ == other.ptr_; }
        bool operator!=(const Iterator &other) const { return ptr_ != other.ptr_; }
        EntryPtr raw() const { return ptr_; }

      private:
        void advance() {
            while (ptr_ != end_ && ptr_->first == 0) ++ptr_;
        }
        EntryPtr ptr_ = nullptr;
        EntryPtr end_ = nullptr;
    };

    using iterator = Iterator<Entry *>;
    using const_iterator = Iterator<const Entry *>;

    std::size_t size() const { return size_; }
    bool empty() const { return size_ == 0; }

    iterator begin() { return iterator(slots_.data(), slots_.data() + slots_.size()); }
    iterator end() { return iterator(slots_.data() + slots_.size(), slots_.data() + slots_.size()); }
    const_iterator begin() const { return const_iterator(slots_.data(), slots_.data() + slots_.size()); }
    const_iterator end() const { return const_iterator(slots_.data() + slots_.size(), slots_.data() + slots_.size()); }

    void clear() {
        for (auto &slot : slots_) slot.first = 0;
        size_ = 0;
    }

    void swap(FlatIdMap &other) noexcept {
        slots_.swap(other.slots_);
        std::swap(size_, other.size_);
    }

    void reserve(std::size_t count) {
        if (count == 0) return;
        std::size_t need = 16;
        while (need * 7 < count * 10) need <<= 1;
        if (need > slots_.size()) rehash(need);
    }

    iterator find(uint32_t key) {
        if (!key || slots_.empty()) return end();
        const std::size_t mask = slots_.size() - 1;
        std::size_t idx = hash(key) & mask;
        for (;;) {
            const uint32_t k = slots_[idx].first;
            if (k == key) return iterator(slots_.data() + idx, slots_.data() + slots_.size());
            if (k == 0) return end();
            idx = (idx + 1) & mask;
        }
    }

    const_iterator find(uint32_t key) const {
        if (!key || slots_.empty()) return end();
        const std::size_t mask = slots_.size() - 1;
        std::size_t idx = hash(key) & mask;
        for (;;) {
            const uint32_t k = slots_[idx].first;
            if (k == key) return const_iterator(slots_.data() + idx, slots_.data() + slots_.size());
            if (k == 0) return end();
            idx = (idx + 1) & mask;
        }
    }

    template <class... Args>
    std::pair<iterator, bool> try_emplace(uint32_t key, Args &&...args) {
        if (!key) return {end(), false};
        if (slots_.empty() || (size_ + 1) * 10 >= slots_.size() * 7)
            rehash(slots_.empty() ? 32 : slots_.size() * 2);
        const std::size_t mask = slots_.size() - 1;
        std::size_t idx = hash(key) & mask;
        for (;;) {
            const uint32_t k = slots_[idx].first;
            if (k == key) return {iterator(slots_.data() + idx, slots_.data() + slots_.size()), false};
            if (k == 0) {
                slots_[idx].first = key;
                slots_[idx].second = Value(std::forward<Args>(args)...);
                ++size_;
                return {iterator(slots_.data() + idx, slots_.data() + slots_.size()), true};
            }
            idx = (idx + 1) & mask;
        }
    }

    std::pair<iterator, bool> emplace(uint32_t key, Value value) {
        return try_emplace(key, std::move(value));
    }

    std::size_t erase(uint32_t key) {
        auto it = find(key);
        if (it == end()) return 0;
        erase_at(static_cast<std::size_t>(it.raw() - slots_.data()));
        return 1;
    }

    void erase(iterator it) {
        if (it == end()) return;
        erase_at(static_cast<std::size_t>(it.raw() - slots_.data()));
    }

  private:
    static uint32_t hash(uint32_t key) {
        key ^= key >> 16;
        key *= UINT32_C(0x7feb352d);
        key ^= key >> 15;
        key *= UINT32_C(0x846ca68b);
        key ^= key >> 16;
        return key;
    }

    void erase_at(std::size_t hole) {
        const std::size_t mask = slots_.size() - 1;
        std::size_t next = (hole + 1) & mask;
        while (slots_[next].first != 0) {
            const std::size_t home = hash(slots_[next].first) & mask;
            const bool wraps_past_hole =
                (hole <= next) ? (home <= hole || home > next) : (home <= hole && home > next);
            if (wraps_past_hole) {
                slots_[hole] = std::move(slots_[next]);
                hole = next;
            }
            next = (next + 1) & mask;
        }
        slots_[hole].first = 0;
        slots_[hole].second = Value{};
        --size_;
    }

    void rehash(std::size_t new_cap) {
        std::vector<Entry> old;
        old.swap(slots_);
        slots_.assign(new_cap, Entry{});
        const std::size_t mask = new_cap - 1;
        for (auto &e : old) {
            if (e.first == 0) continue;
            std::size_t idx = hash(e.first) & mask;
            while (slots_[idx].first != 0) idx = (idx + 1) & mask;
            slots_[idx] = std::move(e);
        }
    }

    std::vector<Entry> slots_;
    std::size_t size_ = 0;
};

} // namespace nkcanvas
