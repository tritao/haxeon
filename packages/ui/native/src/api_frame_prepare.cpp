// Per-frame preparation both frame builders share: visible text, cached path geometry, paints, effect cache keys and
// plan statistics.

#include "api_internal.h"

#include "prepare/prepared_path.h"

#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstring>

using namespace nkui_api;

namespace {

uint32_t float_bits(float value) {
    uint32_t bits = 0;
    std::memcpy(&bits, &value, sizeof(bits));
    return bits;
}

float average_scale(const std::array<float, 6> &transform) {
    const float x_scale = std::sqrt(transform[0] * transform[0] + transform[2] * transform[2]);
    const float y_scale = std::sqrt(transform[1] * transform[1] + transform[3] * transform[3]);
    return (x_scale + y_scale) * 0.5f;
}

uint64_t geometry_memory_bytes(const nkui::PreparedGeometry &geometry) {
    return static_cast<uint64_t>(geometry.paths.capacity()) * sizeof(nkui::PreparedPathRange) +
           static_cast<uint64_t>(geometry.vertices.capacity()) * sizeof(nkui::PreparedVertex);
}

} // namespace

namespace nkui_api {

// Called with resources_mutex held after failed glyph preparation.
nkui_result text_resource_failure(nkui_result fallback) {
    for (const auto &slot : resources)
        if (slot.text && slot.text->resource_limited()) return NKUI_ERROR_RESOURCE_LIMIT;
    return fallback;
}

void add_effect_cache_pixel_scale(nkui::RenderPlan &plan, float pixel_scale) {
    const uint32_t scale = float_bits(pixel_scale);
    for (auto &pass : plan.passes) {
        if (pass.kind == nkui::RenderPassKind::Raster && !pass.cache_key)
            pass.cache_key = static_cast<uint64_t>(scale) ^ UINT64_C(0xD6E8FEB86659FD93);
        if ((pass.kind != nkui::RenderPassKind::Effect &&
             pass.kind != nkui::RenderPassKind::Raster) ||
            !pass.cache_key)
            continue;
        pass.cache_key ^= static_cast<uint64_t>(scale) + UINT64_C(0x9E3779B97F4A7C15) +
                          (pass.cache_key << 6) + (pass.cache_key >> 2);
        if (!pass.cache_key)
            pass.cache_key = 1;
    }
}

PathCacheKey path_cache_key(nkui_resource path, const std::array<float, 6> &transform,
                            float pixel_scale, const nkui::RenderCommand &command) {
    PathCacheKey key{};
    key.path = path.id;
    key.pixel_scale = float_bits(pixel_scale);
    key.kind = static_cast<uint32_t>(command.kind);
    key.stroke_width = float_bits(command.stroke_width);
    key.line_cap = command.line_cap;
    key.line_join = command.line_join;
    key.miter_limit = float_bits(command.miter_limit);
    for (size_t index = 0; index < transform.size(); ++index)
        key.transform[index] = float_bits(transform[index]);
    return key;
}

// Retain bounded viewport snapshots without mutating an earlier command's range.
std::pair<uint32_t, uint32_t> visible_text_line_range(
    ResourceSlot &layout, const nkui::RenderCommand &command,
    const std::array<float, 6> &transform, const nkui_frame_info &frame,
    const nkui::RenderTargetDescriptor &target) {
    float min_y = -INFINITY, max_y = INFINITY;
    // Rotated/skewed text keeps the full preparation path. Axis-aligned text
    // can map the framebuffer/scissor bounds back to its local vertical range.
    if (transform[1] == 0 && transform[2] == 0 && transform[3] != 0 &&
        target.origin_x == 0.0f && target.origin_y == 0.0f) {
        float top = 0;
        float bottom = target.height > 0 ? static_cast<float>(target.height)
                                         : static_cast<float>(frame.framebuffer_height);
        if (command.has_scissor) {
            top = std::max(top, command.scissor_y);
            bottom = std::min(bottom, command.scissor_y + command.scissor_height);
        }
        if (bottom < top)
            bottom = top;
        const float a = (top - transform[5]) / transform[3] - command.y;
        const float b = (bottom - transform[5]) / transform[3] - command.y;
        min_y = std::min(a, b);
        max_y = std::max(a, b);
    }
    return layout.text->visible_lines(min_y, max_y);
}

// Horizontal counterpart of visible_text_line_range, in layout units relative to
// the command origin. Very long lines publish only the glyphs inside it, so a row
// shifts it by its own offset.
nkui::GlyphWindow visible_text_window(
    const nkui::RenderCommand &command, const std::array<float, 6> &transform,
    const nkui_frame_info &frame, const nkui::RenderTargetDescriptor &target) {
    if (transform[1] != 0 || transform[2] != 0 || transform[0] == 0 ||
        target.origin_x != 0.0f || target.origin_y != 0.0f)
        return {};
    float left = 0;
    float right = target.width > 0 ? static_cast<float>(target.width)
                                  : static_cast<float>(frame.framebuffer_width);
    if (command.has_scissor) {
        left = std::max(left, command.scissor_x);
        right = std::min(right, command.scissor_x + command.scissor_width);
    }
    if (right < left)
        right = left;
    const float a = (left - transform[4]) / transform[0] - command.x;
    const float b = (right - transform[4]) / transform[0] - command.x;
    return {std::min(a, b), std::max(a, b)};
}

nkui::GlyphWindow row_window(nkui::GlyphWindow window, float row_x) {
    window.min_x -= row_x;
    window.max_x -= row_x;
    return window;
}

std::shared_ptr<nkui::PreparedGlyphs> prepare_visible_text(
    ResourceSlot &layout, const nkui::RenderCommand &command,
    const std::array<float, 6> &transform, const nkui_frame_info &frame,
    const nkui::RenderTargetDescriptor &target, int32_t scale_key, float scale) {
    const auto lines = visible_text_line_range(layout, command, transform, frame, target);
    const auto key = std::make_tuple(scale_key, lines.first, lines.second);
    auto found = layout.visible_text_glyphs.find(key);
    if (found == layout.visible_text_glyphs.end()) {
        if (layout.visible_text_glyphs.size() >= 16)
            layout.visible_text_glyphs.clear();
        found = layout.visible_text_glyphs.emplace(key, std::make_shared<nkui::PreparedGlyphs>()).first;
    }
    auto glyphs = found->second;
    if (!layout.text->prepared_glyphs_current(*glyphs)) {
        // A sealed frame may still own the previous viewport. Rebuild into a
        // fresh buffer instead of changing glyphs that its render thread reads.
        if (found->second.use_count() > 2) {
            glyphs = std::make_shared<nkui::PreparedGlyphs>();
            found->second = glyphs;
        }
        if (lines.second - lines.first <= 1) {
            layout.visible_line_glyphs.clear();
            if (!layout.text->prepare_glyphs_for_lines(lines.first, lines.second, 0, 0, scale,
                                                       nkui::GlyphMode::Alpha, *glyphs))
                return {};
            tint_text_glyphs(*glyphs, layout.text_color, layout.text_color_ranges);
            return glyphs;
        }
        *glyphs = {};
        glyphs->layout_id = layout.text->active_layout_id();
        glyphs->layout_generation = layout.text->layout_generation();
        glyphs->first_line = static_cast<int32_t>(lines.first);
        glyphs->end_line = static_cast<int32_t>(lines.second);
        glyphs->pixel_scale = scale;
        glyphs->mode = nkui::GlyphMode::Alpha;
        std::map<std::pair<int32_t, uint32_t>, std::shared_ptr<const nkui::PreparedGlyphs>> retained_rows;
        bool complete = true;
        for (uint32_t index = lines.first; index < lines.second; ++index) {
            auto row = layout.text->published_glyphs_for_line(
                glyphs->layout_id, index, 0, 0, scale, nkui::GlyphMode::Alpha,
                glyph_tint_from_color(layout.text_color), layout.text_color_ranges);
            if (!row) {
                complete = false;
                break;
            }
            retained_rows[{scale_key, index}] = row;
            const auto bounds = layout.text->line_bounds(index);
            const uint32_t vertex_base = static_cast<uint32_t>(glyphs->vertices.size());
            const uint32_t index_base = static_cast<uint32_t>(glyphs->indices.size());
            for (auto vertex : row->vertices) {
                // Row geometry stays in layout units. The draw transform
                // applies the device scale exactly once, including row offsets.
                vertex.x += bounds.x;
                vertex.y += bounds.y;
                glyphs->vertices.push_back(vertex);
            }
            for (uint32_t vertex_index : row->indices)
                glyphs->indices.push_back(vertex_index + vertex_base);
            for (auto batch : row->batches) {
                batch.first_vertex += vertex_base;
                batch.first_index += index_base;
                glyphs->batches.push_back(batch);
            }
            for (auto source : row->source_ranges) {
                source.first_vertex += vertex_base;
                glyphs->source_ranges.push_back(source);
            }
        }
        // Keep only the viewport's rows alive across the next edit. The
        // engine's row revision rejects changed geometry, colors and atlases.
        layout.visible_line_glyphs = std::move(retained_rows);
        if (!complete || !layout.text->prepared_glyphs_current(*glyphs)) {
            if (!layout.text->prepare_glyphs_for_lines(lines.first, lines.second, 0, 0, scale,
                                                       nkui::GlyphMode::Alpha, *glyphs))
                return {};
            tint_text_glyphs(*glyphs, layout.text_color, layout.text_color_ranges);
        }
    }
    return glyphs;
}

// Reserve the first transient slot for the offscreen frame root. Compositor and
// layout compilation start their per-frame allocations after it when this root
// is active, so backdrop frames do not grow the target pool by one permanent ID.
constexpr uint16_t kBackdropRootTargetSlot = 0x8000;

nkui::ResourceId backdrop_root_target() {
    return nkui::make_resource_id(nkui::ResourceKind::RenderTarget, 1, kBackdropRootTargetSlot);
}

void append_backdrop_window_composite(nkui::RenderPlan &plan, nkui::ResourceId root_target,
                                      nkui::ResourceId window_target, bool load_existing) {
    nkui::RenderPass window_pass;
    window_pass.target = window_target;
    window_pass.load_existing = load_existing;
    window_pass.commands.push_back({nkui::RenderCommandKind::CompositeTarget, root_target});
    plan.passes.push_back(std::move(window_pass));
    plan.dependencies.push_back({root_target, window_target});
}

void accumulate_render_plan_stats(nkui_renderer_stats &stats, const nkui::RenderPlan &plan) {
    stats.isolated_layers += plan.isolated_layers;
    stats.bounded_layers += plan.bounded_layers;
    for (const auto &pass : plan.passes) {
        if (pass.kind == nkui::RenderPassKind::Effect) {
            ++stats.effect_passes;
            if (pass.backdrop)
                ++stats.backdrop_passes;
        } else if (pass.kind == nkui::RenderPassKind::Mask) {
            ++stats.mask_passes;
        }
    }
}

std::array<float, 6> tessellation_transform(const std::array<float, 6> &transform) {
    return {transform[0], transform[1], transform[2], transform[3], 0.0f, 0.0f};
}

std::array<float, 6> placement_transform(const std::array<float, 6> &transform) {
    return {1.0f, 0.0f, 0.0f, 1.0f, transform[4], transform[5]};
}

PreparedPathCacheEntry *prepare_cached_path(RendererSlot &renderer, nkui_resource path_handle,
                                            const ResourceSlot &path,
                                            const std::array<float, 6> &transform,
                                            float pixel_scale, const nkui::RenderCommand &command) {
    const PathCacheKey key = path_cache_key(path_handle, transform, pixel_scale, command);
    if (const auto found = renderer.paths.find(key); found != renderer.paths.end()) {
        ++renderer.stats.path_cache_hits;
        renderer.path_recency.splice(renderer.path_recency.begin(), renderer.path_recency, found->second.recency);
        return &found->second;
    }
    ++renderer.stats.path_cache_misses;
    if (!path.path || !path.path->valid())
        return nullptr;
    nkui::PathPreparationParams params;
    params.device_pixel_ratio = pixel_scale;
    params.transform = transform;
    const bool stroke = command.kind == nkui::RenderCommandKind::StrokePath;
    if (stroke) {
        params.stroke_width = command.stroke_width * average_scale(transform);
        params.line_cap = static_cast<nkui::PathLineCap>(command.line_cap);
        params.line_join = static_cast<nkui::PathLineJoin>(command.line_join);
        params.miter_limit = command.miter_limit;
    }
    nkui::PreparedGeometry geometry;
    ++renderer.stats.path_preparations;
    const auto start = std::chrono::steady_clock::now();
    const bool prepared = stroke ? nkui::prepare_stroke(*path.path, params, geometry)
                                 : nkui::prepare_fill(*path.path, params, geometry);
    renderer.stats.path_tessellation_nanoseconds +=
        static_cast<uint64_t>(std::chrono::duration_cast<std::chrono::nanoseconds>(
                                  std::chrono::steady_clock::now() - start)
                                  .count());
    if (!prepared)
        return nullptr;
    const uint64_t geometry_bytes = geometry_memory_bytes(geometry);
    renderer.stats.path_vertices_generated += geometry.vertices.size();
    renderer.stats.path_geometry_bytes_allocated += geometry_bytes;
    {
        auto cached_geometry = std::make_shared<const nkui::PreparedGeometry>(std::move(geometry));
        // Evict only the least recently used geometry. Clearing the entire
        // cache lets transient paths repeatedly discard frequently drawn icons.
        constexpr size_t max_cached_paths = 256;
        if (renderer.paths.size() >= max_cached_paths) {
            const auto victim = renderer.paths.find(renderer.path_recency.back());
            renderer.stats.path_geometry_bytes_retained -= geometry_memory_bytes(*victim->second.geometry);
            renderer.paths.erase(victim);
            renderer.path_recency.pop_back();
        }
        auto [found, inserted] = renderer.paths.emplace(key, PreparedPathCacheEntry{});
        if (!inserted)
            return &found->second;
        renderer.path_recency.push_front(key);
        found->second.recency = renderer.path_recency.begin();
        found->second.geometry = std::move(cached_geometry);
        renderer.stats.path_geometry_bytes_retained += geometry_bytes;
        return &found->second;
    }
}

nkui::PreparedPaint paint_color(ResourceSlot *paint, const std::array<float, 6> &tessellation) {
    nkui::PreparedPaint result{};
    result.transform[0] = result.transform[3] = 1.0f;
    result.feather = 1.0f;
    const nkui_color color = paint ? paint->color : nkui_color{0.0f, 0.0f, 0.0f, 1.0f};
    result.inner_color = {color.red, color.green, color.blue, color.alpha};
    result.outer_color = result.inner_color;
    if (!paint || paint->paint_kind != nkui::PreparedPaintKind::LinearGradient)
        return result;

    result.kind = nkui::PreparedPaintKind::LinearGradient;
    const auto transform_point = [&tessellation](const std::array<float, 2> &point) {
        return std::array<float, 2>{point[0] * tessellation[0] + point[1] * tessellation[2],
                                    point[0] * tessellation[1] + point[1] * tessellation[3]};
    };
    const auto start = transform_point(paint->gradient_start);
    const auto end = transform_point(paint->gradient_end);
    result.gradient_start[0] = start[0];
    result.gradient_start[1] = start[1];
    result.gradient_end[0] = end[0];
    result.gradient_end[1] = end[1];
    result.gradient_stop_count = static_cast<uint32_t>(paint->gradient_stops.size());
    for (uint32_t index = 0; index < result.gradient_stop_count; ++index) {
        const auto &stop = paint->gradient_stops[index];
        result.gradient_stops[index].offset = stop.offset;
        result.gradient_stops[index].color = {stop.color.red, stop.color.green, stop.color.blue,
                                              stop.color.alpha};
    }
    result.inner_color = result.gradient_stops[0].color;
    result.outer_color = result.gradient_stops[result.gradient_stop_count - 1].color;
    return result;
}

} // namespace nkui_api
