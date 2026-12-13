#include "render/ui_renderer.h"
#include "prepare/nanovg_path.h"
#include "render/retained_geometry.h"
#include "render/command_state.h"
#include "nativekit.h"
#include "nativekit_window.h"
#include "nativekit_time.h"
#include "nativekit_gpu.h"
#include "testing.h"
#if defined(__APPLE__)
#define GL_SILENCE_DEPRECATION
#include <OpenGL/gl3.h>
#elif defined(_WIN32)
#include <windows.h>
#include <GL/gl.h>
#else
#include <GL/gl.h>
#endif
#include <array>
#include <cstdio>
#include <cstring>
#include <utility>
#include <vector>

namespace {
bool check(bool value, const char *message, nkui::UiRenderer *renderer = nullptr) {
    if (!value) std::fprintf(stderr, "stream buffers: %s: %s\n", message,
        renderer ? renderer->lastError() : nk_last_error());
    return value;
}
bool command_state_boundaries() {
    std::vector<uint8_t> source, compact;
    const auto record = [&](uint32_t opcode, std::initializer_list<uint32_t> words) {
        for (const uint32_t value : {opcode, static_cast<uint32_t>(8 + words.size() * 4)})
            for (unsigned shift = 0; shift < 32; shift += 8) source.push_back(value >> shift);
        for (const auto value : words)
            for (unsigned shift = 0; shift < 32; shift += 8) source.push_back(value >> shift);
    };
    for (const uint32_t pipeline : {1u, 1u, 2u, 1u}) {
        record(NKGPU_COMMAND_APPLY_PIPELINE, {pipeline});
        record(NKGPU_COMMAND_APPLY_UNIFORMS, {0, 4, 123});
        record(NKGPU_COMMAND_APPLY_IMAGE, {0, 7});
        record(NKGPU_COMMAND_DRAW, {0, 3, 1});
    }
    record(NKGPU_COMMAND_APPLY_GRAPHICS_IMAGE, {0, 7});
    record(NKGPU_COMMAND_DRAW, {0, 3, 1});
    compact = source;
    if (!nkui::compact_gpu_commands(compact)) return false;
    unsigned pipelines = 0, uniforms = 0, images = 0, external = 0, draws = 0;
    const auto read = [&](std::size_t offset) {
        return uint32_t(compact[offset]) | uint32_t(compact[offset + 1]) << 8 |
            uint32_t(compact[offset + 2]) << 16 | uint32_t(compact[offset + 3]) << 24;
    };
    for (std::size_t offset = 0; offset < compact.size(); offset += read(offset + 4)) {
        switch (read(offset)) {
        case NKGPU_COMMAND_APPLY_PIPELINE: ++pipelines; break;
        case NKGPU_COMMAND_APPLY_UNIFORMS: ++uniforms; break;
        case NKGPU_COMMAND_APPLY_IMAGE: ++images; break;
        case NKGPU_COMMAND_APPLY_GRAPHICS_IMAGE: ++external; break;
        case NKGPU_COMMAND_DRAW: ++draws; break;
        }
    }
    if (!check(pipelines == 3 && uniforms == 3 && images == 1 && external == 1 && draws == 5,
               "command state lost shader uniforms, image type or draw order")) return false;
    source.pop_back();
    return check(!nkui::compact_gpu_commands(source), "truncated owned command accepted");
}
bool batch_storage();
const float identity[6] = {1, 0, 0, 1, 0, 0};
nkui::PreparedTexture texture(uint32_t token, std::vector<uint8_t> pixels) {
    nkui::PreparedTexture result{};
    result.token = token; result.width = result.height = 1; result.generation = 1;
    result.pixels = std::move(pixels);
    return result;
}
bool pixels_match(bool swapped = false) {
    std::array<uint8_t, 4> left{}, right{};
    glReadPixels(16, 32, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, left.data());
    glReadPixels(48, 32, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, right.data());
    if (swapped) std::swap(left, right);
    return left[0] > 240 && left[2] < 10 && right[0] < 10 && right[2] > 240;
}
bool rounded_fills(nk_surface surface) {
    auto renderer = nkui::create_ui_renderer(surface);
    if (!renderer || !renderer->initialize()) return false;
    nkui::PreparedPaint paint{};
    paint.transform[0] = paint.transform[3] = paint.feather = 1;
    nkui::PreparedPath red, blue;
    paint.inner_color = paint.outer_color = {1, 0, 0, 1};
    red.set_rounded_rect({0, 0, 28, 28}, 8, 1, paint);
    paint.inner_color = paint.outer_color = {0, 0, 1, 1};
    blue.set_rounded_rect({0, 0, 28, 28}, 8, 1, paint);
    // Translation uses the quad. A later rotation must materialize the missing mesh.
    const float translate[] = {1, 0, 0, 1, 2, 18};
    const float rotate[] = {0, 1, -1, 0, 62, 18};
    return check(renderer->beginFrame(false) && renderer->beginWindowPass(64, 64, true) &&
                 renderer->drawPath(red.data(), 0, translate, 1) &&
                 renderer->drawPath(blue.data(), 0, rotate, 1) &&
                 renderer->endFrame() && pixels_match(), "rounded fill fallback", renderer.get());
}
bool retained_geometry_storage() {
    nkui::RetainedGeometry cache(128 * 1024);
    nkui::GeometryMesh mesh;
    mesh.stride = 16; mesh.vertices.resize(4096, 37); mesh.indices = {0, 1, 2};
    std::vector<nkui::GeometryMesh> source{mesh};
    nkui::GeometryKey key;
    nkui::RetainedGeometry candidates(128 * 1024);
    for (uint64_t frame = 1; frame < 200; ++frame) {
        candidates.begin(frame); key.generation = frame;
        if (!check(!candidates.find(key) && !candidates.admit(key) && candidates.size_bytes() == 0,
                   "one-frame geometry consumed retained pages")) return false;
    }
    candidates.begin(200); key.generation = 1000;
    if (candidates.find(key) || candidates.admit(key)) return false;
    candidates.begin(201);
    if (!check(!candidates.find(key) && candidates.admit(key) && candidates.insert(key, source),
               "stable geometry was not admitted after reuse")) return false;
    key.generation = 1;
    cache.begin(1);
    auto *entry = cache.insert(key, source);
    if (!check(entry && cache.matches(*entry, source), "geometry storage round trip")) return false;
    source.front().vertices.front() ^= 1;
    if (!check(!cache.matches(*entry, source), "geometry byte mismatch was accepted")) return false;
    source.front().vertices.front() ^= 1;
    for (uint64_t frame = 2; frame < 150; ++frame) {
        cache.begin(frame);
        for (uint64_t index = 0; index < 12; ++index) {
            key.generation = frame * 12 + index;
            std::fill(source.front().vertices.begin(), source.front().vertices.end(), static_cast<uint8_t>(key.generation));
            entry = cache.insert(key, source);
            if (!check(entry && cache.matches(*entry, source) && cache.find(key) == entry,
                       "geometry eviction/reuse damaged bytes")) return false;
        }
        for (uint64_t index = 0; index < 12; ++index) {
            key.generation = frame * 12 + index;
            std::fill(source.front().vertices.begin(), source.front().vertices.end(), static_cast<uint8_t>(key.generation));
            entry = cache.find(key);
            if (!check(entry && cache.matches(*entry, source), "current-frame geometry was overwritten")) return false;
        }
        if (!check(cache.size_bytes() == 128 * 1024, "geometry storage exceeded budget")) return false;
    }
    cache.begin(151);
    key.generation = 0;
    source.front().vertices.resize(65537);
    if (!check(cache.insert(key, source) == nullptr, "oversized geometry did not fall back")) return false;
    return batch_storage();
}

// What batching reads from kept meshes (ADR 0010, section 6): vertices of one layout share pages, so meshes in a page
// are whole strides apart and a batch joins them in place; each mesh knows where it paints and the hole it leaves; and
// a batch's copy of its members' vertices is kept in a page of their layout.
bool batch_storage() {
    // Exercise the WebGL range policy on native builds too, including a failed upload and retry.
    nkui::RetainedGeometry::DirtyRanges<4096> changes;
    changes.mark(61500, 120);
    changes.mark(4080, 120);
    changes.mark(3900, 60);
    changes.mark(65536 - 120, 120);
    changes.mark(4096, 0);
    if (!check(!changes.flush([](uint32_t, uint32_t) { return false; }), "upload failure ignored")) return false;
    std::vector<std::pair<uint32_t, uint32_t>> writes;
    changes.flush([&](uint32_t offset, uint32_t size) {
        writes.emplace_back(offset, size);
        return true;
    });
    if (!check(writes == std::vector<std::pair<uint32_t, uint32_t>>{{3900, 300}, {61500, 4036}},
               "sparse writes lost or merged across untouched blocks")) return false;

    nkui::RetainedGeometry cache(1024 * 1024);
    cache.begin(1);
    const auto mesh = [](uint32_t stride, uint32_t vertices, float x) {
        nkui::GeometryMesh result;
        result.stride = stride;
        result.vertices.resize(std::size_t{stride} * vertices);
        for (uint32_t vertex = 0; vertex < vertices; ++vertex) {
            const float position[2]{x + float(vertex), -float(vertex)};
            std::memcpy(result.vertices.data() + std::size_t{vertex} * stride, position, sizeof(position));
        }
        result.indices = {0, 1, 2};
        return result;
    };
    std::vector<std::pair<uint32_t, const nkui::RetainedGeometry::Entry *>> kept;
    nkui::GeometryKey key;
    // Interleaved layouts, of sizes that would leave a shared page's places out of step.
    for (uint32_t index = 0; index < 12; ++index) {
        const uint32_t stride = index % 2 ? 80 : 20;
        key.generation = 100 + index;
        auto source = mesh(stride, 3 + index, float(index));
        if (index == 5) source.hole = {1.0f, -2.0f, 4.0f, -1.0f};
        const auto *entry = cache.insert(key, {source});
        if (!check(entry && cache.matches(*entry, {source}), "batch storage: mesh round trip")) return false;
        kept.emplace_back(stride, entry);
        source.hole = {9.0f, 9.0f, 10.0f, 10.0f};
        if (index == 5 && !check(!cache.matches(*entry, {source}), "batch storage: a mesh's hole was not compared"))
            return false;
    }
    for (const auto &[stride, entry] : kept) {
        const auto &placed = entry->meshes.front();
        if (!check(placed.vertices.offset % stride == 0, "batch storage: a vertex is not whole strides into its page"))
            return false;
        for (const auto &[other_stride, other] : kept)
            if (other_stride != stride &&
                !check(other->meshes.front().vertices.page != placed.vertices.page,
                       "batch storage: vertex layouts share a page"))
                return false;
        const float first = placed.bounds[0];
        const uint32_t count = placed.vertices.size / stride;
        if (!check(placed.bounds == std::array<float, 4>{first, -float(count - 1), first + float(count - 1), 0.0f},
                   "batch storage: mesh bounds are not its vertices' positions"))
            return false;
    }
    if (!check(kept[5].second->meshes.front().hole == std::array<float, 4>{1.0f, -2.0f, 4.0f, -1.0f} &&
                   kept[4].second->meshes.front().hole == std::array<float, 4>{},
               "batch storage: a mesh's hole was not kept"))
        return false;
    const auto copy = mesh(80, 7, 3.0f);
    nkui::RetainedGeometry::Range range{};
    if (!check(cache.keep_vertices(copy.vertices.data(), copy.vertices.size(), 80, range) &&
                   range.page == kept[1].second->meshes.front().vertices.page && range.offset % 80 == 0 &&
                   !std::memcmp(cache.data(range), copy.vertices.data(), copy.vertices.size()),
               "batch storage: a batch's vertex copy is not kept with its layout"))
        return false;
    cache.release(range);
    std::vector<uint8_t> oversized(nkui::RetainedGeometry::page_bytes + 80);
    if (!check(!cache.keep_vertices(oversized.data(), oversized.size(), 80, range),
               "batch storage: a copy larger than a page was kept"))
        return false;

    // ui_quad meshes are instances: no indices, a count of instances, and bounds over each instance's four corners.
    nkui::GeometryMesh quads;
    quads.stride = 120;
    quads.instanced = true;
    quads.vertices.resize(3 * 120);
    for (uint32_t instance = 0; instance < 3; ++instance) {
        const float corners[8]{float(instance), 0.0f, 10.0f, -5.0f, 10.0f, 7.0f, -2.0f, 7.0f};
        std::memcpy(quads.vertices.data() + std::size_t{instance} * 120, corners, sizeof(corners));
    }
    key.generation = 200;
    const auto *instanced = cache.insert(key, {quads});
    if (!check(instanced && cache.matches(*instanced, {quads}), "batch storage: instanced mesh round trip"))
        return false;
    const auto &kept_quads = instanced->meshes.front();
    if (!check(kept_quads.instanced && kept_quads.count == 3 && kept_quads.indices.size == 0 &&
                   kept_quads.bounds == std::array<float, 4>{-2.0f, -5.0f, 10.0f, 7.0f},
               "batch storage: an instanced mesh is not kept as its instances"))
        return false;
    quads.instanced = false;
    if (!check(!cache.matches(*instanced, {quads}), "batch storage: instancing was not compared")) return false;

    // A window can shift by whole instances in either direction and restart at a page edge.
    using Geometry = nkui::RetainedGeometry;
    Geometry single(Geometry::page_bytes);
    Geometry::Range window{};
    constexpr uint32_t live = 180 * 120;
    if (!check(single.reserve_window(live, 120, window) && window.size % 120 == 0 &&
                   window.size >= live + 120 && Geometry::window_start(window.size, live, 120, 120) == 120 &&
                   Geometry::window_start(window.size, live, 120, -120) == window.size - live &&
                   Geometry::window_start(window.size, live, 120, window.size - live + 120) == 0,
               "scrolling window lost alignment or crossed its page")) return false;
    Geometry::Range second{};
    if (!check(!single.reserve_window(live, 120, second), "scrolling window exceeded its budget")) return false;
    single.release(window);
    if (!check(single.reserve_window(live, 120, second), "scrolling page was not reused")) return false;
    single.release(second);

    // A kept copy is rewritten in place where a member changed, and that span is what its page uploads next.
    if (!check(cache.keep_vertices(copy.vertices.data(), copy.vertices.size(), 80, range),
               "batch storage: keep a copy to rewrite"))
        return false;
    const std::vector<uint8_t> member(80, 0x5a);
    cache.write(range, 2 * 80, member.data(), 80);
    auto expected = copy.vertices;
    std::fill_n(expected.begin() + 2 * 80, 80, uint8_t{0x5a});
    const bool rewritten = !std::memcmp(cache.data(range), expected.data(), expected.size());
    cache.release(range);
    if (!check(rewritten, "batch storage: a kept copy was not rewritten in place")) return false;

    // Overflowing the 4,096-entry cap evicts oldest unheld entries while keeping held ones intact.
    Geometry lru(4 * 1024 * 1024);
    nkui::GeometryMesh small;
    small.stride = 16;
    small.vertices.resize(128, 42);
    small.indices = {0, 1, 2};
    lru.begin(1);
    key.generation = 1;
    auto *held = lru.insert(key, {small});
    if (!check(held != nullptr, "lru: insert held entry")) return false;
    const uint64_t held_serial = held->serial;
    lru.hold(held);
    key.generation = 2;
    if (!check(lru.insert(key, {small}) != nullptr, "lru: insert oldest unheld entry")) return false;
    for (uint64_t frame = 2; frame <= 520; ++frame) {
        lru.begin(frame);
        for (uint64_t index = 0; index < 10; ++index) {
            key.generation = frame * 10 + index;
            if (!check(lru.insert(key, {small}) != nullptr, "lru: eviction past 4096 cap")) return false;
        }
    }
    lru.begin(521);
    key.generation = 1;
    if (!check(lru.find(key) == held, "lru: held entry was evicted")) return false;
    key.generation = 2;
    if (!check(lru.find(key) == nullptr, "lru: oldest unheld entry was not evicted")) return false;
    lru.release_hold(held, held_serial);
    for (uint64_t frame = 522; frame <= 950; ++frame) {
        lru.begin(frame);
        for (uint64_t index = 0; index < 10; ++index) {
            key.generation = 100000 + frame * 10 + index;
            if (!check(lru.insert(key, {small}) != nullptr, "lru: eviction after release_hold")) return false;
        }
    }
    lru.begin(951);
    key.generation = 1;
    if (!check(lru.find(key) == nullptr, "lru: released entry was not evicted")) return false;
    nkui::GeometryMesh atlas_mesh = small;
    atlas_mesh.atlas.texture.value = 7;
    atlas_mesh.atlas.generation = 1;
    key.generation = 999999;
    if (!check(lru.insert(key, {atlas_mesh}) != nullptr, "lru: insert atlas entry")) return false;
    lru.drop_stale_atlases([](const nkui::AtlasTextureKey &atlas) { return atlas.generation != 1; });
    return check(lru.find(key) == nullptr, "lru: stale atlas entry was not dropped");
}

bool raster_reuse(nk_surface surface, bool recorded, bool encoded = false) {
    auto renderer = nkui::create_ui_renderer(surface);
    if (!check(renderer && renderer->initialize(), "initialize raster reuse", renderer.get())) return false;
    const auto begin = [&] {
        return renderer->beginFrame(recorded) && (!encoded || renderer->encodePassCommands());
    };
    auto red = texture(1, {255, 0, 0, 255});
    auto blue = texture(2, {0, 0, 255, 255});
    auto white = texture(3, {255, 255, 255, 255});
    const auto target = nkui::make_resource_id(nkui::ResourceKind::RenderTarget, 1, 0x8000);
    nkui::UiRendererStats full{};
    // Establish the borrowed window framebuffer before the offscreen passes.
    // Overflow the 128-entry cache with equal-sized, changing contents. Its
    // GPU allocation count must plateau while every new result still renders.
    for (uint64_t key = 1; key <= 144; ++key) {
        bool hit = false;
        const bool swapped = key % 2 == 0;
        if (!check(begin() &&
                   renderer->beginWindowPass(64, 64, true) && renderer->endPass() &&
                   renderer->beginRasterPass(target, key, 64, 64, hit) && !hit &&
                   renderer->drawImage(swapped ? blue : red, 0, 0, 32, 64, identity) &&
                   renderer->drawImage(swapped ? red : blue, 32, 0, 32, 64, identity) &&
                   renderer->endPass() && renderer->beginWindowPass(64, 64, true) &&
                   renderer->compositeImage(target, 0, 0, 64, 64, identity, 1, {1, 1}) &&
                   renderer->endFrame() && pixels_match(swapped),
                   "raster replacement pixels", renderer.get())) {
            std::array<uint8_t, 4> left{}, right{};
            glReadPixels(16, 32, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, left.data());
            glReadPixels(48, 32, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, right.data());
            std::fprintf(stderr, "raster key=%llu recorded=%d left=%u,%u,%u right=%u,%u,%u\n",
                static_cast<unsigned long long>(key), recorded, left[0], left[1], left[2], right[0], right[1], right[2]);
            return false;
        }
        auto stats = renderer->stats();
        if (key == 128) full = stats;
        if (key > 128 && !check(stats.gpu.resource_creations == full.gpu.resource_creations &&
                              stats.gpu.resource_destructions == full.gpu.resource_destructions &&
                              stats.raster_cache_entries == 128 &&
                              stats.raster_cache_bytes == full.raster_cache_bytes,
                              "raster replacement allocated or grew the cache", renderer.get())) return false;
    }
    // A hit protects the oldest entry while another key needs a replacement.
    const auto protected_target = nkui::make_resource_id(nkui::ResourceKind::RenderTarget, 1, 0x8001);
    bool hit = false;
    if (!check(begin() && renderer->beginWindowPass(64, 64, true) && renderer->endPass() &&
               renderer->beginRasterPass(protected_target, 17, 64, 64, hit) && hit &&
               renderer->beginRasterPass(target, 145, 64, 64, hit) && !hit &&
               renderer->drawImage(blue, 0, 0, 64, 64, identity) && renderer->endPass() &&
               renderer->beginWindowPass(64, 64, true) &&
               renderer->compositeImage(protected_target, 0, 0, 64, 64, identity, 1, {1, 1}) &&
               renderer->endFrame() && pixels_match(), "current-frame raster was recycled", renderer.get())) return false;
    // A recycled target must be cleared, not retain the unused right half.
    if (!check(begin() && renderer->beginWindowPass(64, 64, true) && renderer->endPass() &&
               renderer->beginRasterPass(target, 146, 64, 64, hit) &&
               !hit && renderer->drawImage(red, 0, 0, 32, 64, identity) && renderer->endPass() &&
               renderer->beginWindowPass(64, 64, true) &&
               renderer->drawImage(white, 0, 0, 64, 64, identity) &&
               renderer->compositeImage(target, 0, 0, 64, 64, identity, 1, {1, 1}) &&
               renderer->endFrame(), "clear recycled raster", renderer.get())) return false;
    std::array<uint8_t, 4> right{};
    glReadPixels(48, 32, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, right.data());
    if (!check(right[0] > 240 && right[1] > 240 && right[2] > 240,
               "recycled raster retained old pixels", renderer.get())) return false;
    // Aborting a replacement cannot publish its unfinished contents as a hit.
    if (!check(begin() && renderer->beginWindowPass(64, 64, true) && renderer->endPass() &&
               renderer->beginRasterPass(target, 147, 64, 64, hit) &&
               !hit, "begin aborted replacement", renderer.get())) return false;
    renderer->abortFrame();
    if (!check(begin() && renderer->beginWindowPass(64, 64, true) && renderer->endPass() &&
               renderer->beginRasterPass(target, 147, 64, 64, hit) &&
               !hit && renderer->drawImage(red, 0, 0, 32, 64, identity) &&
               renderer->drawImage(blue, 32, 0, 32, 64, identity) && renderer->endPass() &&
               renderer->beginWindowPass(64, 64, true) &&
               renderer->compositeImage(target, 0, 0, 64, 64, identity, 1, {1, 1}) &&
               renderer->endFrame() && pixels_match(), "retry aborted replacement", renderer.get())) return false;
    // An incompatible size still allocates correctly and renders at its new extent.
    const auto before_resize = renderer->stats();
    if (!check(begin() && renderer->beginWindowPass(64, 64, true) && renderer->endPass() &&
               renderer->beginRasterPass(target, 148, 32, 32, hit) && !hit &&
               renderer->drawImage(red, 0, 0, 16, 32, identity) &&
               renderer->drawImage(blue, 16, 0, 16, 32, identity) && renderer->endPass() &&
               renderer->beginWindowPass(64, 64, true) &&
               renderer->compositeImage(target, 0, 0, 64, 64, identity, 1, {1, 1}) &&
               renderer->endFrame() && pixels_match() &&
               renderer->stats().gpu.resource_creations > before_resize.gpu.resource_creations &&
               renderer->stats().raster_cache_entries == 128,
               "raster size change", renderer.get())) return false;
    return true;
}
bool run(nk_surface surface, bool recorded, bool encoded = false) {
    nkui::UiStreamBufferConfig config{64, 64, 64, 8192};
    auto renderer = nkui::create_ui_renderer(surface, nullptr, config);
    if (!check(renderer && renderer->initialize(), "initialize", renderer.get())) return false;
    const auto begin = [&] {
        return renderer->beginFrame(recorded) && (!encoded || renderer->encodePassCommands());
    };
    auto red = texture(1, {255, 0, 0, 255});
    auto blue = texture(2, {0, 0, 255, 255});
    // Both streams must support a single mesh larger than a normal page.
    std::vector<nkui::SurfaceMeshVertex> vertices(128, {0, 0, 0, 0, 255, 0, 255});
    vertices[0].x = -.5f; vertices[0].y = -.5f;
    vertices[1].x = .5f; vertices[1].y = -.5f;
    vertices[2].y = .5f;
    std::vector<uint32_t> indices;
    for (int index = 0; index < 64; ++index) indices.insert(indices.end(), {0, 1, 2});
    nkui::SurfaceMeshView mesh{vertices, indices, {1,0,0,0, 0,1,0,0, 0,0,1,0, 0,0,0,1}};
    nkui::UiRendererStats high_water{};
    for (int frame = 0; frame < 6; ++frame) {
        if (!check(begin() && renderer->beginWindowPass(64, 64, true),
                   "begin frame", renderer.get())) return false;
        if (!check(renderer->drawSurfaceMesh(mesh), "oversized mesh", renderer.get())) return false;
        for (int index = 0; index < 10; ++index) {
            if (!check(renderer->drawImage(red, 0, 0, 32, 64, identity) &&
                       renderer->drawImage(blue, 32, 0, 32, 64, identity),
                       "roll over page", renderer.get())) return false;
        }
        if (!check(renderer->endFrame(), "submit frame", renderer.get()) ||
            !check(frame > 0 && frame < 5 ? true : pixels_match(), "page rollover corrupted pixels")) return false;
        auto stats = renderer->stats();
        if (!frame) high_water = stats;
        else if (!check(stats.gpu.buffer_bytes == high_water.gpu.buffer_bytes &&
                        stats.gpu.buffers_live == high_water.gpu.buffers_live &&
                        stats.gpu.resource_creations == high_water.gpu.resource_creations,
                        "pages were not reused", renderer.get())) return false;
    }
    if (!check(high_water.gpu.buffers_live > 5 && high_water.gpu.buffer_bytes <= 8192,
               "page budget or allocation count", renderer.get())) return false;
    renderer.reset();

    // A rejected recorded frame must not be replayed, and its next frame must work.
    // The four initial stream pages (vertex, two small vertex, index) fill the budget: the next page exceeds it.
    config.memory_budget_bytes = 256;
    renderer = nkui::create_ui_renderer(surface, nullptr, config);
    if (!check(renderer->initialize(), "initialize bounded renderer", renderer.get())) return false;
    for (int attempt = 0; attempt < 3; ++attempt) {
        if (!check(begin() && renderer->beginWindowPass(64, 64, true) &&
                   renderer->drawImage(red, 0, 0, 32, 64, identity), "first bounded draw", renderer.get())) return false;
        if (!check(!renderer->drawImage(blue, 32, 0, 32, 64, identity) && renderer->resourceLimited(),
                   "budget exhaustion was not recoverable", renderer.get())) return false;
        renderer->abortFrame();
        if (!check(begin() && !renderer->resourceLimited() &&
                   renderer->beginWindowPass(64, 64, true) &&
                   renderer->drawImage(red, 0, 0, 64, 64, identity) && renderer->endFrame(),
                   "retry after budget exhaustion", renderer.get())) return false;
    }
    renderer.reset();
    config.memory_budget_bytes = 8192;
    renderer = nkui::create_ui_renderer(surface, nullptr, config);
    if (!check(renderer->initialize() && begin() &&
               renderer->beginWindowPass(64, 64, true) &&
               renderer->drawImage(red, 0, 0, 32, 64, identity), "allocation failure setup", renderer.get())) return false;
    nkgpu_test_fail_next_buffer_creation();
    if (!check(!renderer->drawImage(blue, 32, 0, 32, 64, identity) && renderer->resourceLimited(),
               "allocation failure classification", renderer.get())) return false;
    renderer->abortFrame();
    if (!check(begin() && renderer->beginWindowPass(64, 64, true) &&
               renderer->drawImage(red, 0, 0, 32, 64, identity) &&
               renderer->drawImage(blue, 32, 0, 32, 64, identity) && renderer->endFrame() && pixels_match(),
               "retry after allocation failure", renderer.get())) return false;
    return true;
}
}
/*
 * On GL an offscreen pass is cleared by a draw, not by its clear action: Mesa's Intel driver makes that action a fast
 * clear, and a target fast-cleared while the frame before, which drew and composited it, was still on the GPU kept that
 * frame's pixels in a few 8x4 blocks. The race shows only on that GPU; this keeps the clear a draw, and checks that it
 * clears what the frame before left in a target kept across frames.
 */
bool offscreen_clear_draws(nk_surface surface, bool recorded, bool encoded = false) {
    auto renderer = nkui::create_ui_renderer(surface);
    if (!check(renderer && renderer->initialize(), "initialize offscreen clear", renderer.get())) return false;
    const auto begin = [&] {
        return renderer->beginFrame(recorded) && (!encoded || renderer->encodePassCommands());
    };
    auto red = texture(1, {255, 0, 0, 255});
    auto blue = texture(2, {0, 0, 255, 255});
    auto white = texture(3, {255, 255, 255, 255});
    const auto layer = nkui::make_resource_id(nkui::ResourceKind::RenderTarget, 1, 0x0100);
    if (!check(begin() && renderer->beginWindowPass(64, 64, true) && renderer->endPass() &&
               renderer->beginTargetPass(layer, 64, 64, false) &&
               renderer->drawImage(red, 0, 0, 64, 64, identity) && renderer->endPass() &&
               renderer->beginWindowPass(64, 64, true) &&
               renderer->compositeImage(layer, 0, 0, 64, 64, identity, 1, {1, 1}) && renderer->endFrame(),
               "offscreen clear: first frame", renderer.get())) return false;
    if (!check(begin() && renderer->beginWindowPass(64, 64, true) && renderer->endPass(),
               "offscreen clear: second frame", renderer.get())) return false;
    const auto before = renderer->stats().draws;
    if (!check(renderer->beginTargetPass(layer, 64, 64, false) && renderer->stats().draws == before + 1,
               "offscreen clear is not a draw", renderer.get())) return false;
    // A loaded pass keeps its pixels and draws nothing to begin.
    if (!check(renderer->drawImage(blue, 32, 0, 32, 64, identity) && renderer->endPass() &&
               renderer->beginTargetPass(layer, 64, 64, true) && renderer->stats().draws == before + 2 &&
               renderer->endPass() && renderer->beginWindowPass(64, 64, true) &&
               renderer->drawImage(white, 0, 0, 64, 64, identity) &&
               renderer->compositeImage(layer, 0, 0, 64, 64, identity, 1, {1, 1}) && renderer->endFrame(),
               "offscreen clear: loaded pass", renderer.get())) return false;
    std::array<uint8_t, 4> left{}, right{};
    glReadPixels(16, 32, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, left.data());
    glReadPixels(48, 32, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, right.data());
    return check(left[0] > 240 && left[1] > 240 && left[2] > 240 && right[0] < 10 && right[2] > 240,
                 "offscreen clear kept the frame before's pixels", renderer.get());
}
int main() {
    if (!retained_geometry_storage() || !command_state_boundaries()) return 1;
    nk_init_options init{}; init.struct_size = sizeof(init); init.api_version = NK_API_VERSION;
    /* The test draws on the init thread, outside the frame path: GTK's UI thread. */
    init.render_thread = NK_RENDER_THREAD_UI;
    if (nk_init(&init) != NK_OK) return 1;
    nk_window_options options{}; options.struct_size = sizeof(options);
    options.width = options.height = 64; options.title = "UIKit stream buffers";
    nk_window window = 0; nk_surface surface = 0;
    bool success = nk_window_create(&options, &window) == NK_OK;
    if (success) success = nkgpu_surface_create(window, 64, 64, &surface) == NKGPU_OK;
    if (success) success = nk_window_activate(window) == NK_OK;
    struct FrameTest { bool complete = false; bool success = false; } test;
    if (success) success = nk_surface_set_frame_mode(surface, NK_SURFACE_FRAME_ON_DEMAND) == NK_OK;
    if (success) success = nk_surface_set_frame_callback(surface,
        [](nk_surface surface, int32_t width, int32_t height, void *data) {
            auto &test = *static_cast<FrameTest *>(data);
            if (width != 64 || height != 64) {
                nk_surface_request_frame(surface);
                return;
            }
            test.success = run(surface, false) && run(surface, true) && run(surface, false, true) &&
                           rounded_fills(surface) &&
                           raster_reuse(surface, false) && raster_reuse(surface, true) && raster_reuse(surface, false, true) &&
                           offscreen_clear_draws(surface, false) && offscreen_clear_draws(surface, true) &&
                           offscreen_clear_draws(surface, false, true);
            test.complete = true;
        }, &test) == NK_OK;
    if (success) success = nk_surface_request_frame(surface) == NK_OK;
    const double deadline = nk_time_seconds() + 15.0;
    while (success && !test.complete && nk_time_seconds() < deadline) {
        nk_event event{}; event.struct_size = sizeof(event);
        success = nk_poll_event(&event) == NK_OK;
        nk_event_release(&event);
        if (!test.complete) nk_wait_events_timeout(.01);
    }
    success = success && test.complete && test.success;
    if (surface) nk_surface_set_frame_callback(surface, nullptr, nullptr);
    if (surface) nk_surface_destroy(surface);
    if (window) nk_window_destroy(window);
    nk_shutdown();
    if (success) std::puts("PASS: stream pages, raster recycling, offscreen clears, pixels, budgets and allocation recovery");
    return success ? 0 : 1;
}
