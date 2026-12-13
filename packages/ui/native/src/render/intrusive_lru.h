#pragma once

namespace nkui {

/**
 * Header-only intrusive doubly-linked LRU list (zero heap allocations).
 *
 * `T` embeds a `Link` member named `lru`. Nodes must remain at stable addresses
 * while linked and be unlinked before destruction.
 */
template <class T>
class IntrusiveLru {
  public:
    struct Link {
        T *prev = nullptr;
        T *next = nullptr;
        bool linked = false;
    };

    bool empty() const { return head_ == nullptr; }
    T *front() const { return head_; }
    T *back() const { return tail_; }

    static T *next(const T *node) { return node ? node->lru.next : nullptr; }
    static T *prev(const T *node) { return node ? node->lru.prev : nullptr; }
    static bool contains(const T *node) { return node && node->lru.linked; }

    void unlink(T *node) {
        if (!node) return;
        Link &link = node->lru;
        if (!link.linked) return;
        if (link.prev) link.prev->lru.next = link.next;
        else head_ = link.next;
        if (link.next) link.next->lru.prev = link.prev;
        else tail_ = link.prev;
        link.prev = nullptr;
        link.next = nullptr;
        link.linked = false;
    }

    void push_back(T *node) {
        if (!node) return;
        Link &link = node->lru;
        if (link.linked) unlink(node);
        link.prev = tail_;
        link.next = nullptr;
        if (tail_) tail_->lru.next = node;
        else head_ = node;
        tail_ = node;
        link.linked = true;
    }

    /** Moves `node` to the most-recently-used tail (inserting it if not yet linked). */
    void touch(T *node) {
        if (!node) return;
        if (node->lru.linked && node == tail_) return;
        push_back(node);
    }

    void clear() {
        while (head_) unlink(head_);
    }

  private:
    T *head_ = nullptr;
    T *tail_ = nullptr;
};

} // namespace nkui
