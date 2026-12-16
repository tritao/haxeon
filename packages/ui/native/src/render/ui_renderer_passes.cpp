// UI renderer passes: render targets and their pools, effect and raster caches, depth scratch, pass
// begin/end and command submission.

#include "ui_renderer_internal.h"
#include "render/command_state.h"

#include <cmath>
#include <cstddef>
#include <cstdint>
#include <limits>
#include <utility>

namespace nkui {

using namespace ui_renderer_detail;

namespace {

void destroy_target(UiRendererImpl::State &state, UiRendererImpl::State::Target &target) {
    if (target.color.id)
        nkgpu_image_destroy(state.renderer, target.color);
    target = {};
}

bool is_transient_target(ResourceId target) {
    return static_cast<uint16_t>(target.value) >= kFirstTransientRenderTargetSlot;
}

constexpr size_t kMaxPooledTransientTargets = 4;

void recycle_transient_target(UiRendererImpl::State &state, UiRendererImpl::State::Target target) {
    if (!target.color.id)
        return;
    if (pooled_transient_target_count(state) >= kMaxPooledTransientTargets) {
        destroy_target(state, target);
        if (state.stats.gpu_resources)
            --state.stats.gpu_resources;
        return;
    }
    const UiRendererImpl::State::TargetPoolKey key{target.width, target.height};
    state.transient_target_pool[key].push_back(std::move(target));
}

bool create_target(UiRendererImpl::State &state, UiRendererImpl::State::Target &target, int width,
                   int height);

bool acquire_transient_target(UiRendererImpl::State &state, UiRendererImpl::State::Target &target,
                              int width, int height) {
    const UiRendererImpl::State::TargetPoolKey key{width, height};
    auto found = state.transient_target_pool.find(key);
    if (found != state.transient_target_pool.end() && !found->second.empty()) {
        target = std::move(found->second.back());
        found->second.pop_back();
        if (found->second.empty())
            state.transient_target_pool.erase(found);
        ++state.transient_target_pool_hits;
        return true;
    }
    ++state.transient_target_pool_misses;
    return create_target(state, target, width, height);
}

bool create_target(UiRendererImpl::State &state, UiRendererImpl::State::Target &target, int width,
                   int height) {
    nkgpu_image_desc color_desc{};
    color_desc.struct_size = sizeof(color_desc);
    color_desc.width = static_cast<uint32_t>(width);
    color_desc.height = static_cast<uint32_t>(height);
    // Pipelines inherit the surface attachment format. Cached/offscreen draws
    // must use that same format; explicit backends use BGRA window targets.
    const auto backend = nkgpu_query_backend(state.renderer);
    color_desc.format = backend == NKGPU_BACKEND_D3D11 || backend == NKGPU_BACKEND_METAL
                            ? NKGPU_IMAGEFORMAT_BGRA8 : NKGPU_IMAGEFORMAT_RGBA8;
    color_desc.usage = NKGPU_IMAGE_SAMPLED | NKGPU_IMAGE_RENDER_TARGET;
    if (!gpu_result(state, nkgpu_image_create_desc(state.renderer, &color_desc, &target.color)))
        return false;
    const nkgpu_result image_result =
        nkgpu_image_get_graphics_image(state.renderer, target.color, &target.image);
    if (!gpu_result(state, image_result)) {
        nkgpu_image_destroy(state.renderer, target.color);
        target = {};
        return false;
    }
    target.width = width;
    target.height = height;
    state.stats.gpu_resources += 1;
    return true;
}

constexpr size_t kMaxCachedEffectTargets = 16;

// A text viewport can contain dozens of independently cached visual rows.
// Raster entries still share the bounded byte budget below.
constexpr size_t kMaxCachedRasterTargets = 128;

constexpr uint64_t kMaxCachedEffectBytes = 64u * 1024u * 1024u;

uint64_t effect_target_bytes(const UiRendererImpl::State::Target &target) {
    if (target.width <= 0 || target.height <= 0)
        return 0;
    const uint64_t width = static_cast<uint64_t>(target.width);
    const uint64_t height = static_cast<uint64_t>(target.height);
    if (width > std::numeric_limits<uint64_t>::max() / height / 4u)
        return std::numeric_limits<uint64_t>::max();
    return width * height * 4u;
}

void destroy_cached_raster(UiRendererImpl::State &state,
                           UiRendererImpl::State::EffectCacheEntry &entry) {
    const bool alive = entry.target.color.id != 0;
    destroy_target(state, entry.target);
    if (alive && state.stats.gpu_resources)
        --state.stats.gpu_resources;
}

void touch_raster_cache_entry(UiRendererImpl::State &state, uint64_t key,
                              UiRendererImpl::State::EffectCacheEntry &entry) {
    entry.key = key;
    entry.last_used_frame = state.frame_serial;
    state.raster_lru.touch(&entry);
}

void unlink_raster_cache_entry(UiRendererImpl::State &state,
                               UiRendererImpl::State::EffectCacheEntry &entry,
                               uint64_t entry_bytes) {
    state.raster_lru.unlink(&entry);
    state.raster_cache_bytes =
        state.raster_cache_bytes > entry_bytes ? state.raster_cache_bytes - entry_bytes : 0;
}

bool make_effect_cache_room(UiRendererImpl::State &state, int width, int height) {
    if (width <= 0 || height <= 0)
        return false;
    const uint64_t width_value = static_cast<uint64_t>(width);
    const uint64_t height_value = static_cast<uint64_t>(height);
    if (width_value > std::numeric_limits<uint64_t>::max() / height_value / 4u)
        return false;
    const uint64_t bytes = width_value * height_value * 4u;
    if (bytes > kMaxCachedEffectBytes)
        return false;
    while (state.effect_cache.size() >= kMaxCachedEffectTargets) {
        auto victim = state.effect_cache.end();
        for (auto iterator = state.effect_cache.begin(); iterator != state.effect_cache.end();
             ++iterator) {
            if (iterator->second.last_used_frame == state.frame_serial)
                continue;
            if (victim == state.effect_cache.end() ||
                iterator->second.last_used_frame < victim->second.last_used_frame)
                victim = iterator;
        }
        if (victim == state.effect_cache.end())
            return false;
        destroy_cached_effect(state, victim->second);
        state.effect_cache.erase(victim);
    }
    while (cached_effect_bytes(state) > kMaxCachedEffectBytes - bytes) {
        auto victim = state.effect_cache.end();
        for (auto iterator = state.effect_cache.begin(); iterator != state.effect_cache.end();
             ++iterator) {
            if (iterator->second.last_used_frame == state.frame_serial)
                continue;
            if (victim == state.effect_cache.end() ||
                iterator->second.last_used_frame < victim->second.last_used_frame)
                victim = iterator;
        }
        if (victim == state.effect_cache.end())
            return false;
        destroy_cached_effect(state, victim->second);
        state.effect_cache.erase(victim);
    }
    return true;
}

bool make_raster_cache_room(UiRendererImpl::State &state, int width, int height,
                            UiRendererImpl::State::EffectCacheEntry &replacement) {
    if (width <= 0 || height <= 0)
        return false;
    const uint64_t width_value = static_cast<uint64_t>(width);
    const uint64_t height_value = static_cast<uint64_t>(height);
    if (width_value > std::numeric_limits<uint64_t>::max() / height_value / 4u)
        return false;
    const uint64_t bytes = width_value * height_value * 4u;
    if (bytes > kMaxCachedEffectBytes)
        return false;
    const auto evict = [&](auto victim) {
        const uint64_t victim_bytes = effect_target_bytes(victim->second.target);
        auto &target = victim->second.target;
        // Repaint a compatible LRU target instead of destroying its GPU
        // attachments and allocating identical ones for the next cache key.
        // Current-frame entries remain protected by the selection below.
        if (!replacement.target.color.id && target.width == width && target.height == height &&
            target.color.id && target.image.id)
            std::swap(replacement.target, target);
        unlink_raster_cache_entry(state, victim->second, victim_bytes);
        destroy_cached_raster(state, victim->second);
        state.raster_cache.erase(victim);
    };
    const auto next_victim = [&]() {
        if (state.raster_lru.empty())
            return state.raster_cache.end();
        auto *entry = state.raster_lru.front();
        // raster_lru is kept in non-decreasing last_used_frame order, so once the
        // front entry was used in this frame no older evictable victim exists.
        if (entry->last_used_frame == state.frame_serial)
            return state.raster_cache.end();
        return state.raster_cache.find(entry->key);
    };
    while (state.raster_cache.size() >= kMaxCachedRasterTargets) {
        const auto victim = next_victim();
        if (victim == state.raster_cache.end())
            return false;
        evict(victim);
    }
    while (state.raster_cache_bytes > kMaxCachedEffectBytes - bytes) {
        const auto victim = next_victim();
        if (victim == state.raster_cache.end())
            return false;
        evict(victim);
    }
    return true;
}

bool acquire_depth_scratch(UiRendererImpl::State &state, int width, int height, nkgpu_image &image) {
    auto &scratch = state.depth_scratch[{width, height}];
    if (!scratch.image.id) {
        nkgpu_image_desc desc{};
        desc.struct_size = sizeof(desc);
        desc.width = static_cast<uint32_t>(width);
        desc.height = static_cast<uint32_t>(height);
        desc.format = NKGPU_IMAGEFORMAT_DEPTH24_STENCIL8;
        desc.usage = NKGPU_IMAGE_DEPTH_STENCIL;
        if (!gpu_result(state, nkgpu_image_create_desc(state.renderer, &desc, &scratch.image))) {
            state.depth_scratch.erase({width, height});
            return false;
        }
    }
    scratch.last_used_frame = state.frame_serial;
    image = scratch.image;
    return true;
}

bool begin_target_pass(UiRendererImpl::State &state, UiRendererImpl::State::Target &target,
                       bool load_existing) {
    if (!target.color.id)
        return false;
    nkgpu_image depth{};
    if (!acquire_depth_scratch(state, target.width, target.height, depth))
        return false;
    /*
     * On GL a new pass's color is cleared by drawing, not by the pass's clear action. Mesa's Intel driver turns that
     * action into a fast clear of the image's compression blocks, and when the image is cleared while the frame before,
     * which drew and sampled it, is still on the GPU, some 8x4-pixel blocks miss the clear and keep that frame's pixels,
     * which this pass then draws over again. A draw is ordinary rendering, which the driver orders.
     */
    const auto backend = nkgpu_query_backend(state.renderer);
    const bool clear_by_draw =
        !load_existing && (backend == NKGPU_BACKEND_GLCORE || backend == NKGPU_BACKEND_GLES3);
    nkgpu_render_pass_desc render_pass{};
    render_pass.struct_size = sizeof(render_pass);
    render_pass.color_count = 1;
    render_pass.colors[0].image = target.color;
    render_pass.colors[0].action.load_action =
        load_existing || clear_by_draw ? NKGPU_LOADACTION_LOAD : NKGPU_LOADACTION_CLEAR;
    render_pass.colors[0].action.store_action = NKGPU_STOREACTION_STORE;
    render_pass.colors[0].action.clear_color = {0.0f, 0.0f, 0.0f, 0.0f};
    /*
     * Even a resumed pass starts from cleared depth and stencil: path fills return the stencil to zero as they cover, and
     * surface meshes are depth-tested only within their producer's own pass.
     */
    render_pass.depth_stencil = depth;
    render_pass.depth_stencil_action.load_action = NKGPU_LOADACTION_CLEAR;
    render_pass.depth_stencil_action.store_action = NKGPU_STOREACTION_DISCARD;
    render_pass.depth_stencil_action.clear_depth = 1.0f;
    if (clear_by_draw && !ensure_clear_pipeline(state))
        return false;
    if (state.recording) {
        nkgpu_batch_pass pass{};
        pass.struct_size = sizeof(pass);
        pass.kind = NKGPU_BATCH_PASS_RENDER;
        pass.render_pass = &render_pass;
        if (!gpu_result(state, nkgpu_batch_append_pass(state.batch, &pass)))
            return false;
    } else if (!gpu_result(state, nkgpu_begin_render_pass(state.renderer, &render_pass))) {
        return false;
    }
    state.width = target.width;
    state.height = target.height;
    state.in_pass = true;
    state.emit_state.reset();
    ++state.stats.passes;
    if (clear_by_draw) {
        const auto width = static_cast<float>(target.width), height = static_cast<float>(target.height);
        const std::array<SolidVertex, 4> corners{{{0, 0}, {width, 0}, {width, height}, {0, height}}};
        const std::array<float, 4> transparent{0, 0, 0, 0};
        if (!emit_scissor(state, 0, 0, 0, target.width, target.height) ||
            !draw_mesh(state, state.clear_pipeline, corners, kQuadIndices, transparent.data(), sizeof(transparent)))
            return false;
    }
    return true;
}

} // namespace

namespace ui_renderer_detail {

size_t pooled_transient_target_count(const UiRendererImpl::State &state) {
    size_t result = 0;
    for (const auto &[key, targets] : state.transient_target_pool) {
        (void)key;
        result += targets.size();
    }
    return result;
}

uint64_t pooled_transient_target_bytes(const UiRendererImpl::State &state) {
    uint64_t result = 0;
    for (const auto &[key, targets] : state.transient_target_pool) {
        const uint64_t bytes =
            static_cast<uint64_t>(key.width) * static_cast<uint64_t>(key.height) * 4u;
        result += bytes * targets.size();
    }
    return result;
}

/*
 * A producer's target is kept under its resource's ID, which a destroyed resource never returns to. Once the owner the
 * surface was marked with is gone, nothing can draw the target again: release it with its surface state.
 */
void trim_surfaces(UiRendererImpl::State &state) {
    for (auto it = state.surfaces.begin(); it != state.surfaces.end();) {
        if (!it->second.owned || !it->second.owner.expired()) {
            ++it;
            continue;
        }
        const auto target = state.targets.find(it->first);
        if (target != state.targets.end()) {
            if (target->second.color.id && state.stats.gpu_resources)
                --state.stats.gpu_resources;
            destroy_target(state, target->second);
            state.targets.erase(target);
        }
        it = state.surfaces.erase(it);
    }
}

void recycle_transient_targets(UiRendererImpl::State &state) {
    for (auto iterator = state.targets.begin(); iterator != state.targets.end();) {
        if (!is_transient_target(ResourceId{iterator->first})) {
            ++iterator;
            continue;
        }
        recycle_transient_target(state, std::move(iterator->second));
        iterator = state.targets.erase(iterator);
    }
}

uint64_t cached_effect_bytes(const UiRendererImpl::State &state) {
    uint64_t result = 0;
    for (const auto &[key, entry] : state.effect_cache) {
        (void)key;
        const uint64_t bytes = effect_target_bytes(entry.target);
        if (result > std::numeric_limits<uint64_t>::max() - bytes)
            return std::numeric_limits<uint64_t>::max();
        result += bytes;
    }
    return result;
}

uint64_t cached_raster_bytes(const UiRendererImpl::State &state) {
    return state.raster_cache_bytes;
}

void destroy_cached_effect(UiRendererImpl::State &state,
                           UiRendererImpl::State::EffectCacheEntry &entry) {
    const bool alive = entry.target.color.id != 0;
    destroy_target(state, entry.target);
    if (alive && state.stats.gpu_resources)
        --state.stats.gpu_resources;
}

std::unordered_map<uint64_t, UiRendererImpl::State::EffectCacheEntry>::iterator
erase_raster_cache_entry(
    UiRendererImpl::State &state,
    std::unordered_map<uint64_t, UiRendererImpl::State::EffectCacheEntry>::iterator it) {
    const uint64_t bytes = effect_target_bytes(it->second.target);
    unlink_raster_cache_entry(state, it->second, bytes);
    destroy_cached_raster(state, it->second);
    return state.raster_cache.erase(it);
}

UiRendererImpl::State::Target *resolve_target(UiRendererImpl::State &state, ResourceId id) {
    const auto alias = state.target_aliases.find(id.value);
    if (alias != state.target_aliases.end()) {
        if (alias->second.raster) {
            const auto cached = state.raster_cache.find(alias->second.key);
            if (cached != state.raster_cache.end())
                return &cached->second.target;
        } else {
            const auto cached = state.effect_cache.find(alias->second.key);
            if (cached != state.effect_cache.end())
                return &cached->second.target;
        }
        state.target_aliases.erase(alias);
    }
    const auto found = state.targets.find(id.value);
    return found == state.targets.end() ? nullptr : &found->second;
}

/* An extent that stopped being drawn releases its depth image; one drawn now and then keeps it for a while. */
void trim_depth_scratch(UiRendererImpl::State &state) {
    constexpr uint64_t idle_frames = 120;
    for (auto it = state.depth_scratch.begin(); it != state.depth_scratch.end();) {
        if (state.frame_serial - it->second.last_used_frame > idle_frames) {
            nkgpu_image_destroy(state.renderer, it->second.image);
            it = state.depth_scratch.erase(it);
        } else {
            ++it;
        }
    }
}

uint64_t cache_resources(const UiRendererImpl::State &state) {
    uint64_t result = state.depth_scratch.size() + pooled_transient_target_count(state);
    for (const auto *cache : {&state.effect_cache, &state.raster_cache})
        for (const auto &[key, entry] : *cache) {
            (void)key;
            result += entry.target.color.id ? 1 : 0;
        }
    for (const auto &[key, atlas] : state.atlases) {
        (void)key;
        result += atlas.image.id ? 1 : 0;
    }
    const auto images = [&](const auto &map) {
        for (const auto &[key, image] : map) {
            (void)key;
            result += (image.image.id ? 1 : 0) + (image.sampler.id ? 1 : 0);
        }
    };
    images(state.images);
    for (const auto &[path, map] : state.paint_images) {
        (void)path;
        images(map);
    }
    return result;
}

} // namespace ui_renderer_detail

bool UiRendererImpl::beginWindowPass(int width, int height, bool clear) {
    if (!valid() || !state_->in_frame || state_->in_pass || width <= 0 || height <= 0)
        return fail(*state_, "invalid UI window pass");
    if (state_->recording) {
        nkgpu_batch_pass pass{};
        pass.struct_size = sizeof(pass);
        pass.kind = NKGPU_BATCH_PASS_WINDOW;
        pass.clear = clear ? 1 : 0;
        pass.width = static_cast<uint32_t>(width);
        pass.height = static_cast<uint32_t>(height);
        if (!gpu_result(*state_, nkgpu_batch_append_pass(state_->batch, &pass)))
            return false;
    } else if (!gpu_result(*state_,
                           nkgpu_begin_window_pass(state_->renderer, static_cast<uint32_t>(width),
                                                   static_cast<uint32_t>(height), clear ? 1 : 0))) {
        return false;
    }
    state_->width = width;
    state_->height = height;
    state_->in_pass = true;
    state_->emit_state.reset();
    ++state_->stats.passes;
    return true;
}

bool UiRendererImpl::beginTargetPass(ResourceId target_id, int width, int height,
                                     bool load_existing) {
    if (!valid() || !state_->in_frame || state_->in_pass ||
        !is_resource_id(target_id, ResourceKind::RenderTarget) || width <= 0 || height <= 0)
        return fail(*state_, "invalid UI render-target pass");
    const bool transient = is_transient_target(target_id);
    auto found = state_->targets.find(target_id.value);
    if (found != state_->targets.end() &&
        (found->second.width != width || found->second.height != height)) {
        if (transient) {
            recycle_transient_target(*state_, std::move(found->second));
            state_->targets.erase(found);
        } else {
            destroy_target(*state_, found->second);
        }
    }
    auto &target = state_->targets[target_id.value];
    if (!target.color.id && !(transient ? acquire_transient_target(*state_, target, width, height)
                                        : create_target(*state_, target, width, height)))
        return false;
    if (target.width != width || target.height != height) {
        if (transient) {
            recycle_transient_target(*state_, std::move(target));
            state_->targets.erase(target_id.value);
            auto &replacement = state_->targets[target_id.value];
            if (!acquire_transient_target(*state_, replacement, width, height))
                return false;
        } else {
            return fail(*state_, "render-target dimensions changed unexpectedly");
        }
    }
    return begin_target_pass(*state_, target, load_existing);
}

bool UiRendererImpl::beginEffectPass(ResourceId target_id, uint64_t cache_key, int width,
                                     int height, bool &cache_hit) {
    cache_hit = false;
    if (!valid() || !state_->in_frame || state_->in_pass ||
        !is_resource_id(target_id, ResourceKind::RenderTarget) || width <= 0 || height <= 0)
        return fail(*state_, "invalid UI effect pass");
    if (!cache_key)
        return beginTargetPass(target_id, width, height, false);

    auto found = state_->effect_cache.find(cache_key);
    if (found != state_->effect_cache.end() &&
        (found->second.target.width != width || found->second.target.height != height ||
         !found->second.target.color.id || !found->second.target.image.id)) {
        destroy_cached_effect(*state_, found->second);
        state_->effect_cache.erase(found);
        found = state_->effect_cache.end();
    }
    if (found != state_->effect_cache.end()) {
        found->second.last_used_frame = state_->frame_serial;
        state_->target_aliases[target_id.value] = {false, cache_key};
        ++state_->effect_cache_hits;
        cache_hit = true;
        return true;
    }
    ++state_->effect_cache_misses;

    if (!make_effect_cache_room(*state_, width, height))
        return beginTargetPass(target_id, width, height, false);

    {
        const auto inserted = state_->effect_cache.try_emplace(cache_key);
        if (!inserted.second)
            return fail(*state_, "effect cache insertion failed");
        auto &entry = inserted.first->second;
        if (!create_target(*state_, entry.target, width, height)) {
            state_->effect_cache.erase(inserted.first);
            return false;
        }
        entry.last_used_frame = state_->frame_serial;
        state_->target_aliases[target_id.value] = {false, cache_key};
        if (!begin_target_pass(*state_, entry.target, false)) {
            destroy_cached_effect(*state_, entry);
            state_->effect_cache.erase(inserted.first);
            state_->target_aliases.erase(target_id.value);
            return false;
        }
    }
    return true;
}

bool UiRendererImpl::beginRasterPass(ResourceId target_id, uint64_t cache_key, int width,
                                     int height, bool &cache_hit) {
    cache_hit = false;
    if (!valid() || !state_->in_frame || state_->in_pass ||
        !is_resource_id(target_id, ResourceKind::RenderTarget) || width <= 0 || height <= 0)
        return fail(*state_, "invalid UI raster pass");
    if (!cache_key)
        return beginTargetPass(target_id, width, height, false);

    auto found = state_->raster_cache.find(cache_key);
    if (found != state_->raster_cache.end() &&
        (found->second.target.width != width || found->second.target.height != height ||
         !found->second.target.color.id || !found->second.target.image.id)) {
        erase_raster_cache_entry(*state_, found);
        found = state_->raster_cache.end();
    }
    if (found != state_->raster_cache.end()) {
        touch_raster_cache_entry(*state_, cache_key, found->second);
        state_->target_aliases[target_id.value] = {true, cache_key};
        ++state_->raster_cache_hits;
        cache_hit = true;
        return true;
    }
    ++state_->raster_cache_misses;
    State::EffectCacheEntry replacement;
    if (!make_raster_cache_room(*state_, width, height, replacement)) {
        destroy_cached_raster(*state_, replacement);
        return beginTargetPass(target_id, width, height, false);
    }
    const auto inserted = state_->raster_cache.try_emplace(cache_key);
    if (!inserted.second) {
        destroy_cached_raster(*state_, replacement);
        return fail(*state_, "raster cache insertion failed");
    }
    auto &entry = inserted.first->second;
    std::swap(entry.target, replacement.target);
    if (!entry.target.color.id && !create_target(*state_, entry.target, width, height)) {
        state_->raster_cache.erase(inserted.first);
        return false;
    }
    touch_raster_cache_entry(*state_, cache_key, entry);
    state_->raster_cache_bytes += effect_target_bytes(entry.target);
    state_->target_aliases[target_id.value] = {true, cache_key};
    if (!begin_target_pass(*state_, entry.target, false)) {
        erase_raster_cache_entry(*state_, inserted.first);
        state_->target_aliases.erase(target_id.value);
        return false;
    }
    return true;
}

bool UiRendererImpl::beginSurfacePass(ResourceId target, const SurfaceDescriptor &description,
                                      bool load_existing) {
    /*
     * A live producer renders through callbacks and cannot be recorded, so the
     * executor keeps frames that use one on the inline path.
     */
    if (state_->recording)
        return fail(*state_, "surface producers cannot be recorded");
    if (description.format != SurfacePixelFormat::Rgba8 || description.width <= 0 ||
        description.height <= 0 ||
        (description.alpha != SurfaceAlphaMode::Opaque &&
         description.alpha != SurfaceAlphaMode::Premultiplied) ||
        (description.filter != SurfaceFilter::Nearest &&
         description.filter != SurfaceFilter::Linear) ||
        description.color_space != SurfaceColorSpace::Linear)
        return fail(*state_, "invalid producer surface descriptor");
    if (!ensure_surface_mesh_pipeline(*state_))
        return false;
    return beginTargetPass(target, description.width, description.height, load_existing);
}

bool UiRendererImpl::surfaceHasContent(ResourceId target) const {
    const auto found = state_->targets.find(target.value);
    return found != state_->targets.end() && found->second.color.id && found->second.image.id;
}

bool UiRendererImpl::surfaceIsCurrent(ResourceId target, uint32_t generation,
                                      const SurfaceDescriptor &description) const {
    const auto found = state_->surfaces.find(target.value);
    if (found == state_->surfaces.end())
        return false;
    const auto &surface = found->second;
    return surface.generation == generation && surface.width == description.width &&
           surface.height == description.height && surface.format == description.format &&
           surface.alpha == description.alpha && surface.filter == description.filter &&
           surface.color_space == description.color_space;
}

void UiRendererImpl::markSurfaceCurrent(ResourceId target, uint32_t generation,
                                        const SurfaceDescriptor &description,
                                        std::weak_ptr<const void> owner) {
    const bool owned = !owner.expired();
    state_->surfaces[target.value] = {
        generation,        description.width,  description.height,     description.format,
        description.alpha, description.filter, description.color_space, std::move(owner), owned};
}

bool UiRendererImpl::endPass() {
    if (!state_->in_pass)
        return fail(*state_, "no UI pass to end");
    if (state_->recording) {
        /* The recorded pass is validated and retained when it is closed. */
        if (!state_->record_commands.empty()) {
            const bool appended = gpu_result(
                *state_,
                nkgpu_batch_append_command(state_->batch, state_->record_commands.data(),
                                           static_cast<uint32_t>(state_->record_commands.size())));
            state_->record_commands.clear();
            if (!appended)
                return false;
        }
    } else {
        if (state_->encoding_pass && !state_->record_commands.empty()) {
            RenderCostProbe submission_cost("gpu_submit", {"compact", "replay"});
            submission_cost.success = false;
            CommandStateCounts counts;
            if (!compact_gpu_commands(state_->record_commands, &counts))
                return fail(*state_, "invalid owned GPU command stream");
            state_->stats.pipeline_changes += counts.pipelines;
            state_->stats.binding_changes += counts.bindings;
            state_->stats.uniform_changes += counts.uniforms;
            state_->stats.submitted_command_bytes += state_->record_commands.size();
            submission_cost.mark(0);
            const bool submitted = gpu_result(*state_, nkgpu_submit_commands(state_->renderer,
                state_->record_commands.data(), static_cast<uint32_t>(state_->record_commands.size())));
            submission_cost.mark(1);
            submission_cost.success = submitted;
            state_->record_commands.clear();
            if (!submitted) return false;
        }
        if (!gpu_result(*state_, nkgpu_end_pass(state_->renderer))) return false;
    }
    state_->in_pass = false;
    return true;
}

} // namespace nkui
