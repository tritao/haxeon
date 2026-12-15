#pragma once

#include "nativekit_gpu.h"
#include "prepare/atlas_texture_id.h"
#include "render/intrusive_lru.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstring>
#include <memory>
#include <string>
#include <unordered_map>
#include <vector>

namespace nkui {

struct GeometryKey {
    uint64_t generation = 0;
    uint32_t kind = 0;
    int width = 0, height = 0;
    std::array<uint32_t, 11> placement{};
    bool operator==(const GeometryKey &) const = default;
};
struct GeometryKeyHash {
    std::size_t operator()(const GeometryKey &key) const {
        uint64_t hash = key.generation;
        const auto mix = [&](uint32_t value) { hash = (hash ^ value) * UINT64_C(1099511628211); };
        mix(key.kind); mix(key.width); mix(key.height);
        for (const auto value : key.placement) mix(value);
        return hash;
    }
};

struct GeometryMesh {
    nkgpu_pipeline pipeline{};
    nkgpu_sampler sampler{};
    nkgpu_image image{};
    AtlasTextureKey atlas{};
    uint32_t stride = 0;
    std::vector<uint8_t> vertices, vertex_uniforms, fragment_uniforms;
    std::vector<uint32_t> indices;
    /* Its vertex uniform is the target size and an offset (`value.zw`), which a draw sets to move the mesh. */
    bool placed = false;
    /* ui_quad instances, `stride` bytes each with four corners first, and no indices. */
    bool instanced = false;
    /* A rectangle inside its vertices' bounds it leaves as it is, as a border's inside (empty when none). */
    std::array<float, 4> hole{};
};

/** Bounded immutable geometry versions; frame visits govern eviction, not scene invalidation. */
class RetainedGeometry {
  public:
    struct Range { std::size_t page = 0; uint32_t offset = 0, size = 0; };
    struct Mesh {
        nkgpu_pipeline pipeline{};
        nkgpu_sampler sampler{};
        nkgpu_image image{};
        AtlasTextureKey atlas{};
        uint32_t stride = 0, count = 0;
        Range vertices, indices;
        /* Where its vertices are (left, top, right, bottom), and the hole it leaves; both before it is moved. */
        std::array<float, 4> bounds{}, hole{};
        /* Both on whole pixels: the edges of the pixels whose centers its vertices can cover, and of those its hole
           holds whole. A mesh is only moved by whole pixels, so moving these edges moves its pixels exactly. */
        std::array<float, 4> cover{}, inside{};
        /* Its uniforms, interned: equal blocks have equal IDs, and 0 is none. */
        uint32_t vertex_block = 0, fragment_block = 0;
        bool placed = false;
        /* Drawn as ui_quad instances: `count` is its instances, and `indices` is empty. */
        bool instanced = false;
        /* Its atlas page's image, as looked up in the renderer's atlases when they were at `atlas_epoch`. */
        nkgpu_image atlas_image{};
        uint64_t atlas_epoch = 0;
    };
    struct Entry {
        std::vector<Mesh> meshes;
        uint64_t used = 0, first_frame = 0;
        /* Prepared, even when it drew nothing: a command wholly outside its pass keeps that answer instead of being
           prepared again every frame. Until then the entry only marks that its key was seen. */
        bool prepared = false;
        /* Which version this is: entries are pooled, so one dropped is not freed, and what still names it can tell. */
        uint64_t serial = 0;
        /* How many kept runs draw it: one held is not evicted. */
        uint32_t holders = 0;
        GeometryKey key{};
        IntrusiveLru<Entry>::Link lru{};
    };
#if defined(__EMSCRIPTEN__)
    static constexpr uint32_t page_bytes = 128 * 1024;
#else
    static constexpr uint32_t page_bytes = 64 * 1024;
#endif
    template<uint32_t block_bytes>
    struct DirtyRanges {
        static_assert(page_bytes % block_bytes == 0);
        struct Span { uint32_t begin = page_bytes, end = 0; };
        std::array<Span, page_bytes / block_bytes> dirty{};
        void mark(uint32_t offset, uint32_t size) {
            const uint32_t end = offset + size;
            for (uint32_t at = offset; at < end;) {
                const auto block = at / block_bytes;
                auto &span = dirty[block];
                span.begin = std::min(span.begin, at);
                at = std::min(end, (block + 1) * block_bytes);
                span.end = std::max(span.end, at);
            }
        }
        template<class Write>
        bool flush(Write write) const {
            Span pending;
            for (const auto &span : dirty) {
                if (!span.end) continue;
                // Coalesce nearby edits to limit driver calls.
                if (pending.end && span.begin > pending.end + 512) {
                    if (!write(pending.begin, pending.end - pending.begin)) return false;
                    pending = {};
                }
                pending.begin = std::min(pending.begin, span.begin);
                pending.end = span.end;
            }
            return !pending.end || write(pending.begin, pending.end - pending.begin);
        }
    };
    struct Page {
        nkgpu_buffer buffer{};
        nkgpu_buffer_usage usage = NKGPU_BUFFER_VERTEX;
        /* Its vertices' size: a vertex page holds one layout, so every vertex in it is a whole number of strides in. */
        uint32_t stride = 0;
        std::vector<uint8_t> bytes;
        std::vector<Range> free;
        // Only WebGL is guaranteed to support several range updates without replacing the buffer.
#ifdef __EMSCRIPTEN__
        DirtyRanges<1024> changes;
#else
        DirtyRanges<page_bytes> changes;
#endif
        bool dirty = false;
    };
    explicit RetainedGeometry(uint64_t budget) : budget_(budget) {}

    ~RetainedGeometry() {
        for (const auto &page : pages_) if (page.buffer.id) nkgpu_buffer_destroy(owner_, page.buffer);
    }
    void limit(uint64_t budget) { budget_ = std::min(budget_, budget); }
    void begin(uint64_t frame) { frame_ = frame; full_ = false; hits = misses = 0; }
    Entry *find(const GeometryKey &key) {
        const auto found = entries_.find(key);
        if (found == entries_.end()) {
            while (entries_.size() >= 4096) if (!evict()) return nullptr;
            auto *candidate = make();
            candidate->key = key;
            candidate->used = candidate->first_frame = frame_;
            entries_.emplace(key, candidate);
            lru_.push_back(candidate);
            return nullptr;
        }
        found->second->used = frame_;
        if (!found->second->holders) lru_.touch(found->second);
        if (!found->second->prepared) return nullptr;
        ++hits;
        return found->second;
    }
    /** Keeps `entry` from eviction while something draws it; a hold is given back with `release_hold`. */
    void hold(Entry *entry) {
        if (entry->holders++ == 0) lru_.unlink(entry);
    }
    /** Gives back a hold on the version `serial` names, unless that version was dropped since. */
    void release_hold(Entry *entry, uint64_t serial) {
        if (entry->serial == serial && entry->holders && --entry->holders == 0)
            lru_.push_back(entry);
    }
    /** Drops every version whose meshes sample a glyph atlas the renderer no longer holds: its UVs belong to the old page. */
    template <class Alive>
    void drop_stale_atlases(const Alive &alive) {
        for (auto entry = entries_.begin(); entry != entries_.end();) {
            bool stale = false;
            for (const auto &mesh : entry->second->meshes)
                if (mesh.atlas.texture.value && !alive(mesh.atlas)) { stale = true; break; }
            if (!stale) { ++entry; continue; }
            drop(entry->second);
            entry = entries_.erase(entry);
        }
    }
    bool admit(const GeometryKey &key) {
        const auto found = entries_.find(key);
        const bool repeated = found != entries_.end() && found->second->first_frame != frame_;
        if (!repeated) ++misses;
        return repeated;
    }
    Entry *insert(const GeometryKey &key, const std::vector<GeometryMesh> &source) {
        ++misses;
        if (full_) return nullptr;
        while (entries_.size() >= 4096 && !entries_.contains(key))
            if (!evict()) { full_ = true; return nullptr; }
        for (const auto &mesh : source)
            if (mesh.vertices.size() > page_bytes || mesh.indices.size() * sizeof(uint32_t) > page_bytes ||
                (mesh.instanced && (!mesh.stride || mesh.vertices.size() % mesh.stride)))
                return nullptr;
        Entry entry;
        entry.used = frame_;
        entry.prepared = true;
        entry.serial = next_serial_++;
        for (const auto &source_mesh : source) {
            Mesh mesh;
            mesh.pipeline = source_mesh.pipeline; mesh.sampler = source_mesh.sampler; mesh.image = source_mesh.image;
            mesh.atlas = source_mesh.atlas; mesh.stride = source_mesh.stride; mesh.placed = source_mesh.placed;
            mesh.instanced = source_mesh.instanced;
            mesh.count = count(source_mesh);
            mesh.hole = source_mesh.hole;
            mesh.bounds = vertex_bounds(source_mesh.vertices.data(), source_mesh.vertices.size(), source_mesh.stride,
                                        source_mesh.instanced ? 4 : 1);
            mesh.cover = {std::floor(mesh.bounds[0]), std::floor(mesh.bounds[1]), std::ceil(mesh.bounds[2]),
                          std::ceil(mesh.bounds[3])};
            mesh.inside = {std::ceil(mesh.hole[0]), std::ceil(mesh.hole[1]), std::floor(mesh.hole[2]),
                           std::floor(mesh.hole[3])};
            if (!allocate(NKGPU_BUFFER_VERTEX, source_mesh.vertices.data(), source_mesh.vertices.size(), mesh.vertices,
                          source_mesh.stride)) {
                release(entry); return nullptr;
            }
            if (!source_mesh.instanced &&
                !allocate(NKGPU_BUFFER_INDEX, reinterpret_cast<const uint8_t *>(source_mesh.indices.data()),
                          source_mesh.indices.size() * sizeof(uint32_t), mesh.indices)) {
                release(mesh.vertices); release(entry); return nullptr;
            }
            mesh.vertex_block = intern(source_mesh.vertex_uniforms);
            mesh.fragment_block = intern(source_mesh.fragment_uniforms);
            entry.meshes.push_back(std::move(mesh));
        }
        const auto found = entries_.find(key);
        if (found != entries_.end()) {
            drop(found->second);
            entries_.erase(found);
        }
        auto *kept = make();
        *kept = std::move(entry);
        kept->key = key;
        entries_.emplace(key, kept);
        lru_.push_back(kept);
        return kept;
    }
    /** Creates and uploads a single page if it has not been created yet or has pending edits. */
    bool upload_page(nkgpu_renderer renderer, std::size_t page_index) {
        owner_ = renderer;
        last_result = NKGPU_OK;
        if (page_index >= pages_.size()) return true;
        auto &page = pages_[page_index];
        if (!page.buffer.id) {
            nkgpu_buffer_desc desc{};
            desc.struct_size = sizeof(desc); desc.size = page.bytes.size();
            desc.usage = page.usage; desc.dynamic_update = 1;
#ifndef __EMSCRIPTEN__
            desc.data = page.bytes.data(); desc.data_size = page.bytes.size();
#endif
            if ((last_result = nkgpu_buffer_create_desc(renderer, &desc, &page.buffer)) != NKGPU_OK) return false;
            if (desc.data_size) {
                page.changes = {};
                page.dirty = false;
                return true;
            }
        }
        if (!page.dirty) return true;
        // WebGL can populate just the written ranges, even on a newly reserved page.
        if (!page.changes.flush([&](uint32_t offset, uint32_t size) {
            last_result = nkgpu_buffer_update(renderer, page.buffer, offset, page.bytes.data() + offset, size);
            return last_result == NKGPU_OK;
        })) return false;
        page.changes = {};
        page.dirty = false;
        return true;
    }
    bool upload(nkgpu_renderer renderer) {
        owner_ = renderer;
        last_result = NKGPU_OK;
        for (std::size_t index = 0; index < pages_.size(); ++index)
            if (!upload_page(renderer, index)) return false;
        return true;
    }
    /** Rewrites `size` bytes `offset` into a kept range; uploaded with its page. */
    void write(const Range &range, uint32_t offset, const uint8_t *data, uint32_t size) {
        if (!size) return;
        auto &page = pages_[range.page];
        std::memcpy(page.bytes.data() + range.offset + offset, data, size);
        page.changes.mark(range.offset + offset, size);
        page.dirty = true;
    }
    nkgpu_buffer buffer(const Range &range) const { return pages_[range.page].buffer; }
    nkgpu_buffer page_buffer(std::size_t page) const { return pages_[page].buffer; }
    /** The CPU copy of a range's bytes, as uploaded. */
    const uint8_t *data(const Range &range) const { return pages_[range.page].bytes.data() + range.offset; }
    const uint8_t *bytes(const Range &range) const { return pages_[range.page].bytes.data() + range.offset; }
    uint64_t size_bytes() const { return pages_.size() * uint64_t{page_bytes}; }
    bool matches(const Entry &entry, const std::vector<GeometryMesh> &source) const {
        if (entry.meshes.size() != source.size()) return false;
        for (std::size_t index = 0; index < source.size(); ++index) {
            const auto &a = entry.meshes[index]; const auto &b = source[index];
            if (a.pipeline.id != b.pipeline.id || a.sampler.id != b.sampler.id ||
                (!a.atlas.texture.value && a.image.id != b.image.id) ||
                a.atlas.texture.value != b.atlas.texture.value || a.atlas.generation != b.atlas.generation ||
                a.stride != b.stride || a.instanced != b.instanced || a.count != count(b) ||
                a.vertices.size != b.vertices.size() ||
                a.hole != b.hole ||
                a.indices.size != b.indices.size() * sizeof(uint32_t) ||
                block(a.vertex_block) != b.vertex_uniforms || block(a.fragment_block) != b.fragment_uniforms ||
                std::memcmp(bytes(a.vertices), b.vertices.data(), a.vertices.size) ||
                std::memcmp(bytes(a.indices), b.indices.data(), a.indices.size)) return false;
        }
        return true;
    }
    /** The bytes of an interned uniform block; none is empty. */
    const std::vector<uint8_t> &block(uint32_t id) const { return blocks_[id].bytes; }
    /**
     * Keeps `count` indices in a page, for a batch drawn the same way frame after frame; false when there is no room
     * left. Freed with `release`.
     */
    bool keep_indices(const uint32_t *indices, uint32_t count, Range &range) {
        return allocate(NKGPU_BUFFER_INDEX, reinterpret_cast<const uint8_t *>(indices), count * sizeof(uint32_t), range);
    }
    /** Keeps a batch's copy of its members' vertices, `stride` bytes each, in a page; false when there is no room. */
    bool keep_vertices(const uint8_t *vertices, std::size_t size, uint32_t stride, Range &range) {
        return size <= page_bytes && allocate(NKGPU_BUFFER_VERTEX, vertices, size, range, stride);
    }
    // Give scrolling batches room to slide in place without wrapping every few scroll steps.
    bool reserve_window(uint32_t bytes, uint32_t stride, Range &range) {
        if (!stride || bytes < stride * 2 || bytes > page_bytes || bytes % stride) return false;
        const uint32_t max_window = (page_bytes / stride) * stride;
        const uint32_t target = bytes >= page_bytes / 4 ? max_window
            : std::min<uint32_t>(max_window, ((bytes * 4) / stride) * stride);
        return allocate(NKGPU_BUFFER_VERTEX, nullptr, target, range, stride);
    }
    // Align a shared instance at its original byte address. When the window reaches an
    // end, restart at the opposite end so subsequent steps have room in that direction.
    static uint32_t window_start(uint32_t capacity, uint32_t bytes, uint32_t stride, int64_t desired) {
        const auto room = capacity - bytes;
        if (desired < 0) return (room / stride) * stride;
        return static_cast<uint64_t>(desired) > room ? 0 : static_cast<uint32_t>(desired);
    }
    /** What a mesh draws: its indices, or its instances. */
    static uint32_t count(const GeometryMesh &mesh) {
        return static_cast<uint32_t>(mesh.instanced ? mesh.vertices.size() / mesh.stride : mesh.indices.size());
    }
    /**
     * The rectangle (left, top, right, bottom) of the positions: the first `points` pairs of floats of each vertex (an
     * instance's corners).
     */
    static std::array<float, 4> vertex_bounds(const uint8_t *vertices, std::size_t size, uint32_t stride,
                                              uint32_t points = 1) {
        std::array<float, 4> bounds{0, 0, 0, 0};
        if (!stride || size < stride || stride < points * 2 * sizeof(float)) return bounds;
        bool first = true;
        for (std::size_t at = 0; at + stride <= size; at += stride) {
            for (uint32_t point = 0; point < points; ++point) {
                float position[2];
                std::memcpy(position, vertices + at + point * sizeof(position), sizeof(position));
                if (first) { bounds = {position[0], position[1], position[0], position[1]}; first = false; continue; }
                bounds[0] = std::min(bounds[0], position[0]); bounds[1] = std::min(bounds[1], position[1]);
                bounds[2] = std::max(bounds[2], position[0]); bounds[3] = std::max(bounds[3], position[1]);
            }
        }
        return bounds;
    }
    void release(Range range) {
        if (!range.size) return;
        auto &free = pages_[range.page].free;
        range.size = (range.size + 3) & ~uint32_t{3};
        const auto position = std::lower_bound(free.begin(), free.end(), range.offset,
            [](const auto &range, uint32_t offset) { return range.offset < offset; });
        auto inserted = free.insert(position, range);
        if (inserted != free.begin()) {
            auto previous = inserted - 1;
            if (previous->offset + previous->size == inserted->offset) {
                previous->size += inserted->size; inserted = free.erase(inserted) - 1;
            }
        }
        if (inserted + 1 != free.end() && inserted->offset + inserted->size == (inserted + 1)->offset) {
            inserted->size += (inserted + 1)->size; free.erase(inserted + 1);
        }
    }
    uint64_t hits = 0, misses = 0;
    nkgpu_result last_result = NKGPU_OK;

  private:
    uint64_t budget_, frame_ = 0;
    nkgpu_renderer owner_{};
    bool full_ = false;
    std::vector<Page> pages_;
    std::unordered_map<GeometryKey, Entry *, GeometryKeyHash> entries_;
    std::vector<std::unique_ptr<Entry>> pool_;
    std::vector<Entry *> free_entries_;
    IntrusiveLru<Entry> lru_;
    uint64_t next_serial_ = 1;

    Entry *make() {
        Entry *entry;
        if (free_entries_.empty()) {
            pool_.push_back(std::make_unique<Entry>());
            entry = pool_.back().get();
        } else {
            entry = free_entries_.back();
            free_entries_.pop_back();
        }
        *entry = Entry{};
        entry->serial = next_serial_++;
        return entry;
    }
    /* Releases its ranges and returns it to the pool as no version at all. */
    void drop(Entry *entry) {
        lru_.unlink(entry);
        release(*entry);
        *entry = Entry{};
        free_entries_.push_back(entry);
    }

    bool allocate(nkgpu_buffer_usage usage, const uint8_t *data, std::size_t size, Range &range, uint32_t stride = 0) {
        if (!size) return false;
        const auto aligned = static_cast<uint32_t>((size + 3) & ~std::size_t{3});
        // Vertices of one layout share pages: sizes are whole strides, so places in a page stay whole strides apart.
        if (usage == NKGPU_BUFFER_VERTEX && (!stride || stride % 4 || size % stride)) stride = 0;
        for (;;) {
            for (std::size_t index = 0; index < pages_.size(); ++index) {
                auto &page = pages_[index];
                if (page.usage != usage || page.stride != stride) continue;
                for (auto free = page.free.begin(); free != page.free.end(); ++free) {
                    if (free->size < aligned) continue;
                    range = {index, free->offset, static_cast<uint32_t>(size)};
                    if (data) {
                        std::memcpy(page.bytes.data() + free->offset, data, size);
                        page.changes.mark(free->offset, static_cast<uint32_t>(size));
                        page.dirty = true;
                    }
                    free->offset += aligned; free->size -= aligned;
                    if (!free->size) page.free.erase(free);
                    return true;
                }
            }
            if (size_bytes() + page_bytes <= budget_) {
                Page page; page.usage = usage; page.stride = stride; page.bytes.resize(page_bytes);
                page.free.push_back({pages_.size(), 0, page_bytes});
                pages_.push_back(std::move(page));
                continue;
            }
            if (!data) return false;
            if (!evict()) { full_ = true; return false; }
        }
    }
    bool evict() {
        for (Entry *victim = lru_.front(); victim; victim = lru_.next(victim)) {
            if (victim->used == frame_ || victim->holders) continue;
            const GeometryKey key = victim->key;
            drop(victim);
            entries_.erase(key);
            return true;
        }
        return false;
    }
    void release(const Entry &entry) {
        for (const auto &mesh : entry.meshes) {
            release(mesh.vertices);
            release(mesh.indices);
            unintern(mesh.vertex_block);
            unintern(mesh.fragment_block);
        }
    }

    /* Uniform blocks by content, counted by the meshes holding them; block 0 is none. */
    struct Block {
        std::vector<uint8_t> bytes;
        uint32_t holders = 0;
    };
    std::vector<Block> blocks_{Block{}};
    std::vector<uint32_t> free_blocks_;
    std::unordered_map<std::string, uint32_t> block_ids_;
    uint32_t intern(const std::vector<uint8_t> &bytes) {
        if (bytes.empty()) return 0;
        std::string key(reinterpret_cast<const char *>(bytes.data()), bytes.size());
        const auto found = block_ids_.find(key);
        if (found != block_ids_.end()) {
            ++blocks_[found->second].holders;
            return found->second;
        }
        uint32_t id;
        if (free_blocks_.empty()) {
            id = static_cast<uint32_t>(blocks_.size());
            blocks_.emplace_back();
        } else {
            id = free_blocks_.back();
            free_blocks_.pop_back();
        }
        blocks_[id] = {bytes, 1};
        block_ids_.emplace(std::move(key), id);
        return id;
    }
    void unintern(uint32_t id) {
        if (!id || --blocks_[id].holders) return;
        block_ids_.erase(std::string(reinterpret_cast<const char *>(blocks_[id].bytes.data()), blocks_[id].bytes.size()));
        blocks_[id] = {};
        free_blocks_.push_back(id);
    }
};

} // namespace nkui
