// Text engine glyphs: rasterization, glyph publication, glyph colors and atlas uploads.

#include "text_engine_internal.h"
#include "text_raster.h"

#include "skribidi/skb_attributes.h"

#include <algorithm>
#include <cmath>
#include <cstdio>
#include <cstring>

namespace nkui {

using namespace text_engine_detail;

namespace {

skb_rasterize_alpha_mode_t raster_mode(GlyphMode mode) {
    return mode == GlyphMode::Sdf ? SKB_RASTERIZE_ALPHA_SDF : SKB_RASTERIZE_ALPHA_MASK;
}

GlyphMode quad_mode(const skb_quad_t &quad, GlyphMode requested) {
    if (quad.flags & SKB_QUAD_IS_COLOR)
        return GlyphMode::Color;
    if (quad.flags & SKB_QUAD_IS_SDF)
        return GlyphMode::Sdf;
    return requested == GlyphMode::Color ? GlyphMode::Alpha : requested;
}

AtlasTextureFormat atlas_format(skb_image_atlas_texture_format_t format) {
    switch (format) {
    case SKB_IMAGE_ATLAS_FORMAT_R8_SDF:
        return AtlasTextureFormat::R8Sdf;
    case SKB_IMAGE_ATLAS_FORMAT_RGBA8_PREMULTIPLIED:
        return AtlasTextureFormat::Rgba8Premultiplied;
    case SKB_IMAGE_ATLAS_FORMAT_R8_MASK:
    default:
        return AtlasTextureFormat::R8Mask;
    }
}

void append_quad(const skb_quad_t &quad, const skb_image_t &atlas, PreparedGlyphs &output) {
    const float u0 =
        (quad.texture.x + quad.pattern.x * quad.texture.width) / static_cast<float>(atlas.width);
    const float v0 =
        (quad.texture.y + quad.pattern.y * quad.texture.height) / static_cast<float>(atlas.height);
    const float u1 = u0 + quad.pattern.width * quad.texture.width / static_cast<float>(atlas.width);
    const float v1 =
        v0 + quad.pattern.height * quad.texture.height / static_cast<float>(atlas.height);
    const uint32_t base = static_cast<uint32_t>(output.vertices.size());
    // A color glyph keeps its own colors: its tint is only an opacity, premultiplied like its texels.
    const bool color = quad.flags & SKB_QUAD_IS_COLOR;
    const uint8_t red = color ? quad.color.a : quad.color.r;
    const uint8_t green = color ? quad.color.a : quad.color.g;
    const uint8_t blue = color ? quad.color.a : quad.color.b;
    const auto vertex = [&quad, red, green, blue](float x, float y, float u, float v) {
        return GlyphVertex{x, y, u, v, red, green, blue, quad.color.a};
    };
    output.vertices.push_back(vertex(quad.geom.x, quad.geom.y, u0, v0));
    output.vertices.push_back(vertex(quad.geom.x + quad.geom.width, quad.geom.y, u1, v0));
    output.vertices.push_back(
        vertex(quad.geom.x + quad.geom.width, quad.geom.y + quad.geom.height, u1, v1));
    output.vertices.push_back(vertex(quad.geom.x, quad.geom.y + quad.geom.height, u0, v1));
    const uint32_t indices[] = {base, base + 1, base + 2, base, base + 2, base + 3};
    output.indices.insert(output.indices.end(), std::begin(indices), std::end(indices));
}

struct RenderGlyphContext {
    TextEngine::State *state = nullptr;
    skb_font_collection_t *font_collection = nullptr;
    const skb_layout_t *layout = nullptr;
    float origin_x = 0.0f;
    float origin_y = 0.0f;
    float pixel_scale = 1.0f;
    GlyphMode requested_mode = GlyphMode::Alpha;
    PreparedGlyphs *output = nullptr;
    int32_t line_start = -1;
    int32_t line_end = -1;
    const std::vector<float> *grid_positions = nullptr;
    const std::vector<float> *grid_source_positions = nullptr;
    GlyphWindow window;
};

// Lines longer than this publish only the horizontal chunks a caller asks for.
constexpr int32_t kWindowedLineCodepoints = 1024;

// Windows snap outward to multiples of this, so small scrolls reuse a snapshot.
constexpr float kGlyphWindowChunk = 1024.0f;

// Slack around a window, in font sizes, for glyphs that overhang their advance.
constexpr float kGlyphWindowSlackEm = 2.0f;

// Snaps a requested extent to whole chunks. Returns false when it is not usable.
bool quantize_glyph_window(GlyphWindow &window) {
    if (!window.bounded())
        return false;
    window.min_x = std::floor(window.min_x / kGlyphWindowChunk) * kGlyphWindowChunk;
    window.max_x = std::ceil(window.max_x / kGlyphWindowChunk) * kGlyphWindowChunk;
    if (window.max_x <= window.min_x)
        window.max_x = window.min_x + kGlyphWindowChunk;
    return true;
}

bool append_render_glyph(const skb_layout_render_glyph_t *glyph, void *context) {
    auto &render = *static_cast<RenderGlyphContext *>(context);
    if (is_line_break_glyph(render.layout, *glyph))
        return true;
    if (render.line_start >= 0 &&
        (glyph->text_range.end <= render.line_start || glyph->text_range.start >= render.line_end))
        return true;
    if (render.window.bounded()) {
        const float slack = glyph->font_size * kGlyphWindowSlackEm;
        const float x = render.origin_x + glyph->offset_x;
        if (x + glyph->advance_x + slack < render.window.min_x || x - slack > render.window.max_x)
            return true;
    }
    if (debug_glyphs()) {
        const uint32_t script = skb_script_to_iso15924_tag(glyph->script);
        std::fprintf(
            stderr, "glyph %c%c%c%c size=%.1f font=%u gid=%u range=%d..%d cp=%x offset=%.1f,%.1f\n",
            static_cast<char>(script >> 24), static_cast<char>(script >> 16),
            static_cast<char>(script >> 8), static_cast<char>(script), glyph->font_size,
            static_cast<unsigned>(glyph->font_handle), static_cast<unsigned>(glyph->glyph_id),
            glyph->text_range.start, glyph->text_range.end,
            glyph->text_range.start >= 0 &&
                    glyph->text_range.start < skb_layout_get_text_count(render.layout)
                ? skb_layout_get_text_at(render.layout, glyph->text_range.start) : 0u,
            glyph->offset_x, glyph->offset_y);
    }
    skb_quad_t quad = skb_image_atlas_get_glyph_quad(
        render.state->atlas, render.origin_x + glyph->offset_x, render.origin_y + glyph->offset_y,
        render.pixel_scale, render.font_collection, glyph->font_handle, glyph->glyph_id,
        glyph->font_size, glyph->color, raster_mode(render.requested_mode));
    if (quad.flags & SKB_QUAD_IS_EMPTY)
        return true;

    if (render.grid_positions && !render.grid_positions->empty()) {
        const auto start = static_cast<size_t>(glyph->text_range.start);
        const auto end = static_cast<size_t>(glyph->text_range.end);
        if (end < render.grid_positions->size() && start < end) {
            const auto &target = *render.grid_positions;
            const auto &source = *render.grid_source_positions;
            const float left = std::min(source[start], source[end]);
            const float advance = std::abs(source[end] - source[start]);
            const float width = target[end] - target[start];
            const float scale = advance > width && advance > 0 ? width / advance : 1.0f;
            const float inset = std::max(0.0f, (width - advance * scale) * 0.5f);
            quad.geom.x = render.output->origin_x + target[start] + inset +
                          (quad.geom.x - render.origin_x - left) * scale;
            quad.geom.width *= scale;
        }
    }

    const GlyphMode actual_mode = quad_mode(quad, render.requested_mode);
    const AtlasTextureId atlas_id = render.state->atlas_texture_ids[quad.texture_idx];
    if (!atlas_id.value)
        return false;
    if (render.output->batches.empty() ||
        render.output->batches.back().atlas.value != atlas_id.value ||
        render.output->batches.back().atlas_generation != quad.texture_generation ||
        render.output->batches.back().mode != actual_mode) {
        render.output->batches.push_back({atlas_id, quad.texture_generation, actual_mode,
                                          static_cast<uint32_t>(render.output->vertices.size()), 0,
                                          static_cast<uint32_t>(render.output->indices.size()), 0});
    }
    const skb_image_t *atlas = skb_image_atlas_get_texture(render.state->atlas, quad.texture_idx);
    if (!atlas)
        return false;
    render.output->source_ranges.push_back({
        static_cast<uint32_t>(render.output->vertices.size()), 4,
        glyph->text_range.start, glyph->text_range.end});
    append_quad(quad, *atlas, *render.output);
    auto &batch = render.output->batches.back();
    batch.vertex_count += 4;
    batch.index_count += 6;
    return true;
}

// Shared across engines, including standalone layout and compiler engines.
AtlasTextureIdSequence atlas_texture_ids;

// Newest snapshots stay alive between frames, within a count and memory budget.
constexpr std::size_t kRetainedPublicationCount = 1024;

constexpr std::size_t kRetainedPublicationBytes = 48u * 1024u * 1024u;

// Keeps a snapshot alive and marks it newest; a snapshot over the whole budget is not kept.
void retain_publication(TextEngine::State &state, uint64_t key,
                        const std::shared_ptr<const PreparedGlyphs> &snapshot) {
    const std::size_t bytes = snapshot->vertices.size() * sizeof(GlyphVertex) +
        snapshot->indices.size() * sizeof(uint32_t) +
        snapshot->source_ranges.size() * sizeof(GlyphSourceRange);
    if (const auto found = state.retained_index.find(key); found != state.retained_index.end()) {
        state.retained_publication_bytes -= found->second->bytes;
        state.retained_publications.erase(found->second);
        state.retained_index.erase(found);
    }
    if (bytes > kRetainedPublicationBytes)
        return;
    state.retained_publications.push_back({key, snapshot, bytes});
    state.retained_index[key] = std::prev(state.retained_publications.end());
    state.retained_publication_bytes += bytes;
    while (state.retained_publications.size() > kRetainedPublicationCount ||
           state.retained_publication_bytes > kRetainedPublicationBytes) {
        const auto &oldest = state.retained_publications.front();
        state.retained_publication_bytes -= oldest.bytes;
        state.retained_index.erase(oldest.key);
        state.retained_publications.pop_front();
    }
}

} // namespace

namespace text_engine_detail {

void atlas_texture_created(skb_image_atlas_t *, uint8_t texture_index, void *context) {
    auto &state = *static_cast<TextEngine::State *>(context);
    if (state.atlas_texture_ids.size() <= texture_index)
        state.atlas_texture_ids.resize(static_cast<size_t>(texture_index) + 1);
    const auto id = atlas_texture_ids.allocate();
    state.atlas_texture_ids[texture_index] = id;
    if (!id.value) state.atlas_identity_exhausted = true;
}

} // namespace text_engine_detail

bool valid_glyph_color_ranges(const std::vector<GlyphColorRange> &ranges) {
    int32_t previous_end = 0;
    for (const auto &range : ranges) {
        if (range.start < previous_end || range.end <= range.start)
            return false;
        previous_end = range.end;
    }
    return true;
}

void apply_glyph_colors(PreparedGlyphs &glyphs, GlyphTint base,
                        const std::vector<GlyphColorRange> &ranges) {
    const auto paint = [](GlyphVertex &vertex, GlyphTint tint) {
        vertex.red = tint.red;
        vertex.green = tint.green;
        vertex.blue = tint.blue;
        vertex.alpha = tint.alpha;
    };
    for (auto &vertex : glyphs.vertices)
        paint(vertex, base);
    for (const auto &source : glyphs.source_ranges) {
        auto range = std::upper_bound(ranges.begin(), ranges.end(), source.start,
            [](int32_t offset, const GlyphColorRange &candidate) { return offset < candidate.start; });
        if (range == ranges.begin())
            continue;
        --range;
        if (source.start >= range->end)
            continue;
        for (uint32_t index = source.first_vertex;
             index < source.first_vertex + source.vertex_count; ++index)
            paint(glyphs.vertices[index], range->tint);
    }
    // A color glyph keeps its own colors: the tint is only an opacity, premultiplied like its texels.
    for (const auto &batch : glyphs.batches) {
        if (batch.mode != GlyphMode::Color)
            continue;
        for (uint32_t index = batch.first_vertex; index < batch.first_vertex + batch.vertex_count; ++index) {
            auto &vertex = glyphs.vertices[index];
            vertex.red = vertex.green = vertex.blue = vertex.alpha;
        }
    }
}

bool TextEngine::prepare_glyphs(float origin_x, float origin_y, float pixel_scale, GlyphMode mode,
                                PreparedGlyphs &output) {
    return prepare_glyphs_internal(state_->active_layout_id, origin_x, origin_y, pixel_scale, mode,
                                   output, -1, -1, 0.0f, 0.0f);
}

bool TextEngine::prepare_glyphs_for_lines(uint32_t first, uint32_t end, float origin_x,
                                          float origin_y, float pixel_scale, GlyphMode mode,
                                          PreparedGlyphs &output) {
    const auto *layout = active_layout(*state_);
    if (!layout || first > end || end > layout->result.lines.size())
        return false;
    return prepare_glyphs_internal(state_->active_layout_id, origin_x, origin_y, pixel_scale,
                                    mode, output, -1, -1, 0, 0,
                                    static_cast<int32_t>(first), static_cast<int32_t>(end));
}

std::shared_ptr<const PreparedGlyphs> TextEngine::published_glyphs_for_lines(
    TextLayoutId id, uint32_t first, uint32_t end, float origin_x, float origin_y,
    float pixel_scale, GlyphMode mode, GlyphTint tint, const std::vector<GlyphColorRange> &ranges) {
    const auto *layout = find_layout(*state_, id);
    if (!layout || first > end || end > layout->result.lines.size())
        return {};
    return publish_glyphs(id, static_cast<int32_t>(first), origin_x, origin_y,
                          pixel_scale, mode, tint, ranges, static_cast<int32_t>(end));
}

bool TextEngine::prepare_glyphs_for_line(uint32_t line_index, float origin_x, float origin_y,
                                         float pixel_scale, GlyphMode mode,
                                         PreparedGlyphs &output) {
    return prepare_glyphs_for_line(state_->active_layout_id, line_index, origin_x, origin_y,
                                   pixel_scale, mode, output);
}

bool TextEngine::prepare_glyphs_for_line(TextLayoutId id, uint32_t line_index, float origin_x,
                                         float origin_y, float pixel_scale, GlyphMode mode,
                                         PreparedGlyphs &output, GlyphPreparation preparation,
                                         GlyphWindow window) {
    const auto *layout = find_layout(*state_, id);
    if (!layout || line_index >= layout->result.lines.size() ||
        line_index >= layout->line_ranges.size())
        return false;
    const auto &line = layout->result.lines[line_index];
    const auto range = layout->line_ranges[line_index];
    return prepare_glyphs_internal(id, origin_x, origin_y, pixel_scale, mode, output, range.start,
                                   range.end, line.bounds.x, line.bounds.y, static_cast<int32_t>(line_index), -1,
                                   preparation, window);
}

std::shared_ptr<const PreparedGlyphs> TextEngine::published_glyphs(TextLayoutId id, float origin_x,
                                                                   float origin_y,
                                                                   float pixel_scale,
                                                                   GlyphMode mode, GlyphTint tint,
                                                                   const std::vector<GlyphColorRange> &ranges,
                                                                   GlyphPreparation preparation) {
    return publish_glyphs(id, -1, origin_x, origin_y, pixel_scale, mode, tint, ranges, -1, preparation);
}

std::shared_ptr<const PreparedGlyphs>
TextEngine::published_glyphs_for_line(TextLayoutId id, uint32_t line_index, float origin_x,
                                      float origin_y, float pixel_scale, GlyphMode mode,
                                      GlyphTint tint, const std::vector<GlyphColorRange> &ranges,
                                      GlyphPreparation preparation, GlyphWindow window) {
    return publish_glyphs(id, static_cast<int32_t>(line_index), origin_x, origin_y, pixel_scale,
                          mode, tint, ranges, -1, preparation, window);
}

std::shared_ptr<const PreparedGlyphs> TextEngine::publish_glyphs(TextLayoutId id,
                                                                 int32_t line_index, float origin_x,
                                                                 float origin_y, float pixel_scale,
                                                                 GlyphMode mode, GlyphTint tint,
                                                                   const std::vector<GlyphColorRange> &ranges, int32_t end_line,
                                                                   GlyphPreparation preparation, GlyphWindow window) {
    const auto *layout = find_layout(*state_, id);
    const auto raster_scale = text_raster_scale(pixel_scale);
    if (!layout || !raster_scale.key || !std::isfinite(origin_x) ||
        !std::isfinite(origin_y))
        return {};
    // The ranges of a whole document are sorted and disjoint; a row only needs to
    // see its own, so rows check just that slice instead of every range per call.
    const bool row_request = line_index >= 0;
    if (!row_request && !valid_glyph_color_ranges(ranges))
        return {};
    pixel_scale = raster_scale.value;
    if (line_index >= 0 && end_line < 0 && static_cast<std::size_t>(line_index) >= layout->result.lines.size())
        return {};

    TextScratchScope scratch(state_->temporary);
    const bool single_line = line_index >= 0 && end_line < 0 &&
        static_cast<std::size_t>(line_index) < layout->line_revisions.size();
    // Row revisions are unique within this engine and may survive a fresh
    // Unicode layout. Keep their paint identity independent of layout IDs.
    auto key = single_line ? uint64_t{0} : static_cast<uint64_t>(id);
    const auto mix = [&key](uint64_t value) {
        key ^= value + 0x9e3779b97f4a7c15ull + (key << 6) + (key >> 2);
    };
    mix(single_line ? 1u : 0u);
    mix(single_line ? layout->line_revisions[line_index]
                    : skb_layout_get_generation(layout->layout.get()));
    mix(font_collection_generation());
    mix(layout->grid_revision);
    mix(raster_scale.key);
    mix(static_cast<uint64_t>(mode));
    // Only a very long single line is windowed; its snapshot then depends on the chunks it holds.
    const bool windowed = single_line &&
        layout->line_ranges[line_index].end - layout->line_ranges[line_index].start >
            kWindowedLineCodepoints &&
        quantize_glyph_window(window);
    if (!windowed)
        window = {};
    else {
        uint32_t bits = 0;
        std::memcpy(&bits, &window.min_x, sizeof(bits));
        mix(bits);
        std::memcpy(&bits, &window.max_x, sizeof(bits));
        mix(bits);
    }
    if (!single_line) {
        mix(static_cast<uint64_t>(line_index + 1));
        mix(static_cast<uint64_t>(end_line + 1));
    }
    // Origins remain unrounded in geometry, so their cache identity must too.
    const auto mix_origin = [&mix](float origin) {
        uint32_t bits = 0;
        if (origin != 0.0f) // Normalize positive and negative zero.
            std::memcpy(&bits, &origin, sizeof(bits));
        mix(bits);
    };
    mix_origin(origin_x);
    mix_origin(origin_y);
    mix(static_cast<uint64_t>(tint.red) << 24 | static_cast<uint64_t>(tint.green) << 16 |
        static_cast<uint64_t>(tint.blue) << 8 | static_cast<uint64_t>(tint.alpha));

    std::vector<GlyphColorRange> relevant_ranges;
    // The span a row request covers; an empty span has no rows to color or look up.
    const bool empty_span = row_request && end_line == line_index;
    skb_range_t span{0, 0};
    auto first_range = ranges.begin();
    if (row_request && !empty_span) {
        span = end_line < 0 ? layout->line_ranges[line_index]
                            : skb_range_t{layout->line_ranges[line_index].start,
                                          layout->line_ranges[end_line - 1].end};
        // Skip the ranges that end before the span starts.
        first_range = std::partition_point(ranges.begin(), ranges.end(),
            [&span](const GlyphColorRange &candidate) { return candidate.end <= span.start; });
    }
    for (auto range_it = empty_span ? ranges.end() : first_range; range_it != ranges.end(); ++range_it) {
        auto range = *range_it;
        if (row_request) {
            if (range.start >= span.end)
                break;
            range.start = std::max(range.start, span.start);
            range.end = std::min(range.end, span.end);
            if (range.start >= range.end)
                continue;
        }
        relevant_ranges.push_back(range);
        const int32_t color_origin = single_line ? layout->line_ranges[line_index].start : 0;
        mix(static_cast<uint64_t>(range.start - color_origin));
        mix(static_cast<uint64_t>(range.end - color_origin));
        mix(static_cast<uint64_t>(range.tint.red) << 24 |
            static_cast<uint64_t>(range.tint.green) << 16 |
            static_cast<uint64_t>(range.tint.blue) << 8 | range.tint.alpha);
    }

    if (const auto found = state_->published_glyphs.find(key);
        found != state_->published_glyphs.end()) {
        if (auto cached = found->second.lock()) {
            if (single_line && cached->source_start >= 0 &&
                (cached->layout_id != id ||
                 cached->first_line != line_index ||
                 cached->source_start != layout->line_ranges[line_index].start) &&
                cached->line_revision == layout->line_revisions[line_index]) {
                const int32_t delta = layout->line_ranges[line_index].start - cached->source_start;
                auto rebased = std::make_shared<PreparedGlyphs>(*cached);
                rebased->layout_id = id;
                rebased->layout_generation = skb_layout_get_generation(layout->layout.get());
                rebased->first_line = line_index;
                rebased->end_line = line_index + 1;
                rebased->source_start += delta;
                for (auto &source : rebased->source_ranges) {
                    source.start += delta;
                    source.end += delta;
                }
                if (prepared_glyphs_current(*rebased)) {
                    state_->published_glyphs[key] = rebased;
                    retain_publication(*state_, key, rebased);
                    return rebased;
                }
            }
            if (prepared_glyphs_current(*cached)) {
                retain_publication(*state_, key, cached);
                return cached;
            }
        }
    }

    auto snapshot = std::make_shared<PreparedGlyphs>();
    if (!snapshot)
        return {};
    const bool prepared =
        end_line >= 0 ? prepare_glyphs_internal(id, origin_x, origin_y, pixel_scale, mode,
                                                *snapshot, -1, -1, 0, 0, line_index, end_line, preparation)
        : line_index < 0 ? prepare_glyphs_internal(id, origin_x, origin_y, pixel_scale, mode,
                                                 *snapshot, -1, -1, 0.0f, 0.0f, -1, -1, preparation)
                       : prepare_glyphs_for_line(id, static_cast<uint32_t>(line_index), origin_x,
                                                 origin_y, pixel_scale, mode, *snapshot, preparation, window);
    if (!prepared)
        return {};

    /* Color only the newly built snapshot, before publishing it. */
    apply_glyph_colors(*snapshot, tint, relevant_ranges);
    snapshot->publication_key = key;

    /* Weak entries keep live snapshots shared and let the rest expire. */
    if (state_->published_glyphs.size() >= state_->published_sweep_size) {
        for (auto entry = state_->published_glyphs.begin();
             entry != state_->published_glyphs.end();) {
            if (entry->second.expired())
                entry = state_->published_glyphs.erase(entry);
            else
                ++entry;
        }
        state_->published_sweep_size = std::max<std::size_t>(256, state_->published_glyphs.size() * 2);
    }
    state_->published_glyphs[key] = snapshot;
    retain_publication(*state_, key, snapshot);
    return snapshot;
}

bool TextEngine::prepare_glyphs_internal(TextLayoutId id, float origin_x, float origin_y,
                                         float pixel_scale, GlyphMode mode, PreparedGlyphs &output,
                                         int32_t line_start, int32_t line_end, float line_x,
                                         float line_y, int32_t line_index, int32_t end_line,
                                         GlyphPreparation preparation, GlyphWindow window) {
    const auto *retained = find_layout(*state_, id);
    const auto raster_scale = text_raster_scale(pixel_scale);
    if (!retained || !raster_scale.key || !std::isfinite(origin_x) || !std::isfinite(origin_y))
        return false;
    pixel_scale = raster_scale.value;
    TextScratchScope scratch(state_->temporary);
    const uint32_t scale_key = static_cast<uint32_t>(raster_scale.key);
    if (state_->last_scale_key != scale_key) {
        state_->last_scale_key = scale_key;
        ++state_->scale_generation;
        if (!state_->scale_generation)
            ++state_->scale_generation;
    }
    output = {};
    output.origin_x = origin_x;
    output.origin_y = origin_y;
    output.pixel_scale = pixel_scale;
    output.mode = mode;
    output.layout_id = id;
    output.first_line = line_index;
    output.end_line = end_line < 0 ? line_index + 1 : end_line;
    output.layout_generation = skb_layout_get_generation(retained->layout.get());
    output.grid_revision = retained->grid_revision;
    output.line_revision = line_index >= 0 && end_line < 0 &&
        static_cast<std::size_t>(line_index) < retained->line_revisions.size()
        ? retained->line_revisions[line_index] : 0;
    if (output.line_revision)
        output.source_start = retained->line_ranges[line_index].start;
    if (!state_->font_collection || !state_->font_collection->state_ ||
        !state_->font_collection->state_->fonts)
        return false;
    const skb_range_t lines = line_index < 0
        ? skb_range_t{0, skb_layout_get_lines_count(retained->layout.get())}
        : skb_range_t{line_index, end_line < 0 ? line_index + 1 : end_line};
    if (preparation == GlyphPreparation::Rasterize &&
        !skb_layout_prepare_glyphs_range(retained->layout.get(), lines, state_->atlas, state_->temporary,
                                         state_->rasterizer, pixel_scale, raster_mode(mode)))
        return false;
    if (debug_glyphs() && retained->options.font_size == 18.0f) {
        const int32_t count = skb_layout_get_text_count(retained->layout.get());
        std::fprintf(stderr, "text properties:");
        for (int32_t i = 0; i < count; ++i) {
            const uint32_t script = skb_script_to_iso15924_tag(
                skb_layout_get_text_property_at(retained->layout.get(), i).script);
            std::fprintf(stderr, " %x/%c%c%c%c", skb_layout_get_text_at(retained->layout.get(), i),
                         static_cast<char>(script >> 24),
                         static_cast<char>(script >> 16), static_cast<char>(script >> 8),
                         static_cast<char>(script));
        }
        std::fprintf(stderr, "\n");
    }
    RenderGlyphContext render{state_,
                              state_->font_collection->state_->fonts,
                              retained->layout.get(),
                              origin_x - line_x,
                              origin_y - line_y,
                              pixel_scale,
                              mode,
                              &output,
                              line_start,
                              line_end,
                              &retained->grid_positions,
                              &retained->grid_source_positions,
                              window};
    if (!skb_layout_iterate_render_glyphs_range(retained->layout.get(), lines, append_render_glyph, &render))
        return false;
    if (resource_limited()) return false;
    state_->prepared_batch_count += output.batches.size();
    return true;
}

bool TextEngine::prepared_glyphs_current(const PreparedGlyphs &glyphs) const {
    const auto *layout = find_layout(*state_, glyphs.layout_id);
    if (!state_->atlas || !layout || glyphs.grid_revision != layout->grid_revision)
        return false;
    if (glyphs.line_revision != 0) {
        if (glyphs.first_line < 0 || glyphs.end_line != glyphs.first_line + 1 ||
            static_cast<std::size_t>(glyphs.first_line) >= layout->line_revisions.size() ||
            glyphs.line_revision != layout->line_revisions[glyphs.first_line] ||
            glyphs.source_start != layout->line_ranges[glyphs.first_line].start)
            return false;
    } else if (glyphs.layout_generation != skb_layout_get_generation(layout->layout.get()))
        return false;
    const int count = skb_image_atlas_get_texture_count(state_->atlas);
    for (const auto &batch : glyphs.batches) {
        bool found = false;
        for (int index = 0; index < count; ++index) {
            if (state_->atlas_texture_ids[index].value != batch.atlas.value)
                continue;
            found = true;
            if (skb_image_atlas_get_texture_generation(state_->atlas, index) !=
                batch.atlas_generation)
                return false;
            break;
        }
        if (!found)
            return false;
    }
    return true;
}

uint32_t TextEngine::atlas_texture_count() const {
    return state_->atlas ? static_cast<uint32_t>(skb_image_atlas_get_texture_count(state_->atlas))
                         : 0;
}

uint32_t TextEngine::scale_generation() const {
    return state_->scale_generation;
}

std::vector<AtlasUpload> TextEngine::pending_atlas_uploads() const {
    return atlas_uploads(false);
}

uint64_t TextEngine::atlas_generation_key() const {
    uint64_t key = 0;
    if (!state_->atlas)
        return key;
    const int count = skb_image_atlas_get_texture_count(state_->atlas);
    for (int index = 0; index < count; ++index) {
        key = key * UINT64_C(1099511628211) ^
              state_->atlas_texture_ids[index].value;
        key = key * UINT64_C(1099511628211) ^
              skb_image_atlas_get_texture_generation(state_->atlas, index);
    }
    return key;
}

bool TextEngine::prepare_glyph_atlas(TextLayoutId id, int32_t line_index, float pixel_scale,
                                     GlyphMode mode) {
    const auto *layout = find_layout(*state_, id);
    const auto raster_scale = text_raster_scale(pixel_scale);
    if (!layout || !raster_scale.key || line_index < -1 ||
        (line_index >= 0 && static_cast<std::size_t>(line_index) >= layout->result.lines.size()))
        return false;
    TextScratchScope scratch(state_->temporary);
    const skb_range_t lines = line_index < 0
        ? skb_range_t{0, skb_layout_get_lines_count(layout->layout.get())}
        : skb_range_t{line_index, line_index + 1};
    const bool prepared = skb_layout_prepare_glyphs_range(layout->layout.get(), lines, state_->atlas,
                                          state_->temporary, state_->rasterizer, raster_scale.value,
                                          raster_mode(mode));
    return prepared && !resource_limited();
}

std::vector<AtlasUpload> TextEngine::atlas_uploads(bool include_clean) const {
    std::vector<AtlasUpload> uploads;
    if (!state_->atlas)
        return uploads;
    const int count = skb_image_atlas_get_texture_count(state_->atlas);
    for (int index = 0; index < count; ++index) {
        const auto snapshot = skb_image_atlas_peek_texture_dirty(state_->atlas, index);
        const skb_rect2i_t dirty = snapshot.dirty;
        const bool is_dirty = !skb_rect2i_is_empty(dirty);
        if (!is_dirty && !include_clean)
            continue;
        const AtlasTextureId texture = state_->atlas_texture_ids[index];
        if (!snapshot.pixels || !texture.value)
            continue;
        const uint8_t bytes_per_pixel =
            snapshot.format == SKB_IMAGE_ATLAS_FORMAT_RGBA8_PREMULTIPLIED ? 4 : 1;
        uploads.push_back({texture, static_cast<uint8_t>(index), atlas_format(snapshot.format),
                           bytes_per_pixel, snapshot.width, snapshot.height, snapshot.stride_bytes,
                           is_dirty ? dirty.x : 0, is_dirty ? dirty.y : 0,
                           is_dirty ? dirty.width : snapshot.width,
                           is_dirty ? dirty.height : snapshot.height, snapshot.pixels, is_dirty,
                           snapshot.texture_generation, snapshot.epoch, state_->atlas_owner});
    }
    return uploads;
}

bool TextEngine::acknowledge_atlas_upload(AtlasTextureId texture, uint64_t dirty_epoch) {
    if (!state_->atlas || !texture.value || !dirty_epoch)
        return false;
    const int count = skb_image_atlas_get_texture_count(state_->atlas);
    for (int index = 0; index < count; ++index) {
        if (state_->atlas_texture_ids[index].value != texture.value)
            continue;
        return skb_image_atlas_ack_texture_dirty(state_->atlas, index, dirty_epoch);
    }
    return false;
}

} // namespace nkui
