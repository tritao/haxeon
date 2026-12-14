// UI renderer glyphs: the GPU mirror of the text engine's atlases and glyph batch drawing.

#include "ui_renderer_internal.h"
#include "prepare/text_raster.h"

#include <cmath>
#include <cstddef>
#include <cstdint>

namespace nkui {

using namespace ui_renderer_detail;

namespace {

AtlasTextureKey atlas_key(AtlasTextureId texture, uint32_t generation) {
    return {texture, generation};
}

void copy_atlas_pixels(UiRendererImpl::State::AtlasImage &target, const AtlasUpload &upload,
                       bool full);

bool create_atlas_image(UiRendererImpl::State &state, UiRendererImpl::State::AtlasImage &atlas,
                        const AtlasUpload &upload) {
    const nkgpu_image_format format = upload.format == AtlasTextureFormat::Rgba8Premultiplied
                                          ? NKGPU_IMAGEFORMAT_RGBA8
                                          : NKGPU_IMAGEFORMAT_R8;
    atlas.width = upload.texture_width;
    atlas.height = upload.texture_height;
    atlas.format = upload.format;
    atlas.bytes_per_pixel = upload.bytes_per_pixel;
    atlas.generation = upload.generation;
    atlas.owner = upload.owner;
    atlas.pixels.resize(static_cast<size_t>(upload.texture_width) * upload.texture_height *
                        upload.bytes_per_pixel);
    copy_atlas_pixels(atlas, upload, true);
    if (!gpu_result(state, nkgpu_image_create(state.renderer, upload.texture_width,
                                              upload.texture_height, format, atlas.pixels.data(),
                                              static_cast<uint32_t>(atlas.pixels.size()), 1,
                                              &atlas.image)))
        return false;
    return true;
}

// Retained geometry bakes glyph UVs for one atlas page: once the page is gone those versions can never be drawn.
void drop_geometry_for_missing_atlases(UiRendererImpl::State &state) {
    if (!state.geometry) return;
    state.geometry->drop_stale_atlases([&state](const AtlasTextureKey &key) { return state.atlases.contains(key); });
}

void copy_atlas_pixels(UiRendererImpl::State::AtlasImage &target, const AtlasUpload &upload,
                       bool full) {
    const int32_t x = full ? 0 : upload.x;
    const int32_t y = full ? 0 : upload.y;
    const int32_t width = full ? upload.texture_width : upload.width;
    const int32_t height = full ? upload.texture_height : upload.height;
    for (int32_t row = 0; row < height; ++row) {
        const auto *source = upload.pixels + static_cast<size_t>(y + row) * upload.row_pitch +
                             static_cast<size_t>(x) * upload.bytes_per_pixel;
        auto *destination =
            target.pixels.data() +
            (static_cast<size_t>(y + row) * target.width + x) * target.bytes_per_pixel;
        std::memcpy(destination, source, static_cast<size_t>(width) * upload.bytes_per_pixel);
    }
}

bool valid_atlas_upload(const AtlasUpload &upload) {
    if (!upload.pixels || upload.texture_width <= 0 || upload.texture_height <= 0 ||
        (upload.bytes_per_pixel != 1 && upload.bytes_per_pixel != 4) || upload.row_pitch <= 0 ||
        upload.row_pitch < upload.texture_width * upload.bytes_per_pixel || upload.x < 0 ||
        upload.y < 0 || upload.width <= 0 || upload.height <= 0 ||
        upload.x > upload.texture_width - upload.width ||
        upload.y > upload.texture_height - upload.height)
        return false;
    return true;
}

void retire_atlas_generations(UiRendererImpl::State &state, AtlasTextureId texture,
                              uint32_t generation) {
    const uint64_t epoch = state.atlas_epoch;
    for (auto iterator = state.atlases.begin(); iterator != state.atlases.end();) {
        if (iterator->first.texture.value != texture.value ||
            iterator->second.generation == generation) {
            ++iterator;
            continue;
        }
        nkgpu_image_destroy(state.renderer, iterator->second.image);
        iterator = state.atlases.erase(iterator);
        ++state.atlas_epoch;
    }
    if (state.atlas_epoch != epoch) drop_geometry_for_missing_atlases(state);
}

void align_native_alpha_glyph(std::array<GlyphVertex, 4> &corners,
                              int atlas_width, int atlas_height) {
    const float texel_width = (corners[1].u - corners[0].u) * atlas_width;
    const float texel_height = (corners[3].v - corners[0].v) * atlas_height;
    if (std::abs(corners[1].x - corners[0].x - texel_width) >= kGlyphTexelTolerance ||
        std::abs(corners[3].y - corners[0].y - texel_height) >= kGlyphTexelTolerance)
        return;

    // Quantized raster sizes differ slightly from the draw scale. Eliminate
    // that error as well as the subpixel origin to preserve a 1:1 texel mapping.
    // floor(x + 0.5) is invariant under integer translations, including when
    // a row-cache origin crosses negative half pixels.
    const float left = std::floor(corners[0].x + 0.5f);
    const float top = std::floor(corners[0].y + 0.5f);
    corners[0].x = corners[3].x = left;
    corners[1].x = corners[2].x = left + texel_width;
    corners[0].y = corners[1].y = top;
    corners[2].y = corners[3].y = top + texel_height;
}

} // namespace

namespace ui_renderer_detail {

// Run after frame submission: queued uploads keep their source owner alive.
// Geometry entries are created only against live atlases, so they go stale only when one is retired.
void trim_atlas_cache(UiRendererImpl::State &state) {
    const uint64_t epoch = state.atlas_epoch;
    for (auto it = state.atlases.begin(); it != state.atlases.end();) {
        if (!it->second.owner.expired()) { ++it; continue; }
        nkgpu_image_destroy(state.renderer, it->second.image);
        it = state.atlases.erase(it);
        ++state.atlas_epoch;
    }
    if (state.atlas_epoch != epoch) drop_geometry_for_missing_atlases(state);
}

} // namespace ui_renderer_detail

bool UiRendererImpl::uploadAtlases(TextEngine &engine, bool include_clean) {
    if (engine.resource_limited()) {
        state_->resource_limited = true;
        return fail(*state_, "glyph atlas identity capacity exhausted");
    }
    for (const auto &upload : engine.atlas_uploads(true)) {
        const auto key = atlas_key(upload.texture, upload.generation);
        auto found = state_->atlases.find(key);
        if (!include_clean && !upload.dirty && found != state_->atlases.end())
            continue;
        if (!valid_atlas_upload(upload))
            return fail(*state_, "invalid atlas upload region");
        bool replacing_generation = false;
        if (found == state_->atlases.end()) {
            for (const auto &[existing_key, existing_atlas] : state_->atlases) {
                (void)existing_atlas;
                if (existing_key.texture.value == upload.texture.value) {
                    replacing_generation = true;
                    break;
                }
            }
        }
        const bool new_generation = found == state_->atlases.end();
        if (new_generation) {
            State::AtlasImage atlas;
            if (!create_atlas_image(*state_, atlas, upload))
                return false;
            found = state_->atlases.emplace(key, std::move(atlas)).first;
            ++state_->atlas_epoch;
            ++state_->stats.gpu_resources;
            ++state_->stats.atlas_rebuilds;
            if (replacing_generation)
                ++state_->stats.atlas_reallocations;
        } else if (found->second.width != upload.texture_width ||
                   found->second.height != upload.texture_height ||
                   found->second.format != upload.format ||
                   found->second.bytes_per_pixel != upload.bytes_per_pixel) {
            return fail(*state_, "atlas generation changed dimensions");
        }
        const uint64_t dirty_bytes = upload.dirty ? static_cast<uint64_t>(upload.width) *
                                                        upload.height * upload.bytes_per_pixel
                                                  : 0;
        state_->stats.atlas_dirty_bytes += dirty_bytes;
        state_->stats.atlas_dirty_upload_bytes += dirty_bytes;
        if (upload.dirty)
            state_->stats.atlas_dirty_capacity_bytes +=
                static_cast<uint64_t>(upload.texture_width) * upload.texture_height *
                upload.bytes_per_pixel;
        // Dynamic image creation uploads its initial pixels through the GPU
        // contract. Later dirty updates upload only the dirty subrect so GL/WebGL
        // can update the texture in place via glTexSubImage2D without recreating it.
        bool partial_upload = false;
        if (!new_generation) {
            const uint32_t row_pitch =
                static_cast<uint32_t>(found->second.width) * found->second.bytes_per_pixel;
            if (upload.dirty) {
                copy_atlas_pixels(found->second, upload, false);
                const uint8_t *dirty_pixels =
                    found->second.pixels.data() +
                    (static_cast<size_t>(upload.y) * found->second.width + upload.x) *
                        found->second.bytes_per_pixel;
                if (!gpu_result(*state_,
                                nkgpu_image_update(state_->renderer, found->second.image,
                                                   static_cast<uint32_t>(upload.x),
                                                   static_cast<uint32_t>(upload.y),
                                                   static_cast<uint32_t>(upload.width),
                                                   static_cast<uint32_t>(upload.height),
                                                   dirty_pixels, row_pitch)))
                    return false;
                partial_upload = true;
            } else {
                copy_atlas_pixels(found->second, upload, true);
                if (!gpu_result(*state_, nkgpu_image_update(state_->renderer, found->second.image,
                                                            0, 0,
                                                            static_cast<uint32_t>(found->second.width),
                                                            static_cast<uint32_t>(found->second.height),
                                                            found->second.pixels.data(), row_pitch)))
                    return false;
            }
        }
        const uint64_t uploaded_bytes =
            partial_upload ? dirty_bytes : found->second.pixels.size();
        if (partial_upload) {
            ++state_->stats.atlas_subregion_uploads;
            ++state_->stats.atlas_partial_updates;
            state_->stats.atlas_subregion_bytes += dirty_bytes;
        } else {
            ++state_->stats.atlas_full_uploads;
        }
        ++state_->stats.glyph_uploads;
        found->second.generation = upload.generation;
        ++state_->stats.image_uploads;
        state_->stats.uploaded_bytes += uploaded_bytes;
        state_->stats.atlas_uploaded_bytes += uploaded_bytes;
        if (upload.dirty && !engine.acknowledge_atlas_upload(upload.texture, upload.dirty_epoch))
            return fail(*state_, "atlas upload acknowledgement failed");
        if (new_generation)
            retire_atlas_generations(*state_, upload.texture, upload.generation);
    }
    const TextEngineStats current = engine.stats();
    auto &previous = state_->text_stats[&engine];
    state_->stats.text_layout_cache_hits +=
        current.text_layout_cache_hits >= previous.text_layout_cache_hits
            ? current.text_layout_cache_hits - previous.text_layout_cache_hits
            : current.text_layout_cache_hits;
    state_->stats.text_layout_cache_misses +=
        current.text_layout_cache_misses >= previous.text_layout_cache_misses
            ? current.text_layout_cache_misses - previous.text_layout_cache_misses
            : current.text_layout_cache_misses;
    state_->stats.glyphs_rasterized += current.glyphs_rasterized >= previous.glyphs_rasterized
                                           ? current.glyphs_rasterized - previous.glyphs_rasterized
                                           : current.glyphs_rasterized;
    previous = current;
    state_->stats.atlas_scale_generation =
        std::max<uint64_t>(state_->stats.atlas_scale_generation, current.scale_generation);
    return true;
}

bool UiRendererImpl::drawGlyphs(const PreparedGlyphs &glyphs, float opacity) {
    static const float identity[6] = {1, 0, 0, 1, 0, 0};
    return drawGlyphs(glyphs, identity, 0.0f, 0.0f, opacity);
}

bool UiRendererImpl::drawGlyphs(const PreparedGlyphs &glyphs, const float transform[6],
                                float origin_x, float origin_y, float opacity) {
    if ((!state_->in_pass && !state_->preparing) || !transform || !std::isfinite(opacity) || opacity < 0.0f ||
        opacity > 1.0f || !std::isfinite(glyphs.pixel_scale) || glyphs.pixel_scale <= 0.0f)
        return fail(*state_, "invalid glyph draw");
    if (!std::isfinite(origin_x) || !std::isfinite(origin_y) ||
        !std::all_of(transform, transform + 6, [](float value) { return std::isfinite(value); }))
        return fail(*state_, "invalid glyph transform");
    const bool axis_aligned = transform[1] == 0.0f && transform[2] == 0.0f &&
                              transform[0] > 0.0f && transform[3] > 0.0f;
    for (const auto &batch : glyphs.batches) {
        const auto atlas = state_->atlases.find(atlas_key(batch.atlas, batch.atlas_generation));
        if (atlas == state_->atlases.end())
            return fail(*state_, "glyph atlas was not uploaded");
        if (batch.atlas_generation != atlas->second.generation)
            return fail(*state_, "glyph atlas generation is stale");
        const bool color_format = atlas->second.format == AtlasTextureFormat::Rgba8Premultiplied;
        if ((batch.mode == GlyphMode::Color) != color_format ||
            (batch.mode == GlyphMode::Sdf) != (atlas->second.format == AtlasTextureFormat::R8Sdf))
            return fail(*state_, "glyph mode does not match atlas format");
        // Glyph color is straight (premultiplied for color glyphs), with atlas mode in params.z.
        const float mode = batch.mode == GlyphMode::Color ? kQuadColorGlyph
                           : batch.mode == GlyphMode::Sdf ? kQuadSdfGlyph
                                                          : kQuadAlphaGlyph;
        // One instance a glyph: its corners as its quad's vertices, its color as its first's (a glyph's vertices
        // share one).
        const auto quad_instance = [mode](const std::array<GlyphVertex, 4> &corners) {
            QuadInstance quad{};
            for (std::size_t corner = 0; corner < 4; ++corner) {
                quad.corners[corner * 2] = corners[corner].x; quad.corners[corner * 2 + 1] = corners[corner].y;
                quad.uv[corner * 2] = corners[corner].u; quad.uv[corner * 2 + 1] = corners[corner].v;
            }
            const auto &first = corners[0];
            quad.color = {first.red / 255.0f, first.green / 255.0f, first.blue / 255.0f, first.alpha / 255.0f};
            quad.params = {0.0f, 0.0f, mode, 0.0f};
            quad.clip = kNoClip;
            return quad;
        };
        // A retained paragraph can contain millions of offscreen glyphs.
        // Cull transformed quads before appending to the bounded GPU streams.
        // A prepared mesh is not culled: it is kept in its own space and
        // placed by each draw's translation, which can bring any of it into
        // view; the compiler windows a line to its clip instead.
        auto &quads = state_->scratch_glyph_quads;
        quads.clear();
        quads.reserve(batch.vertex_count / 4);
        for (uint32_t quad = 0; quad + 3 < batch.vertex_count; quad += 4) {
            std::array<GlyphVertex, 4> corners;
            float left = INFINITY, top = INFINITY;
            float right = -INFINITY, bottom = -INFINITY;
            for (size_t corner = 0; corner < 4; ++corner) {
                auto vertex = glyphs.vertices[batch.first_vertex + quad + corner];
                const float x = vertex.x + origin_x;
                const float y = vertex.y + origin_y;
                vertex.x = x * transform[0] + y * transform[2] + transform[4];
                vertex.y = x * transform[1] + y * transform[3] + transform[5];
                vertex.alpha = static_cast<uint8_t>(vertex.alpha * opacity);
                // Color glyph vertices are premultiplied: opacity scales every channel.
                if (batch.mode == GlyphMode::Color) {
                    vertex.red = static_cast<uint8_t>(vertex.red * opacity);
                    vertex.green = static_cast<uint8_t>(vertex.green * opacity);
                    vertex.blue = static_cast<uint8_t>(vertex.blue * opacity);
                }
                corners[corner] = vertex;
            }
            // Only native-size alpha bitmaps snap. Scaled, rotated, color and
            // SDF glyphs retain interpolated placement regardless of zoom.
            if (batch.mode == GlyphMode::Alpha && axis_aligned)
                align_native_alpha_glyph(corners, atlas->second.width, atlas->second.height);
            for (const auto &vertex : corners) {
                left = std::min(left, vertex.x);
                top = std::min(top, vertex.y);
                right = std::max(right, vertex.x);
                bottom = std::max(bottom, vertex.y);
            }
            if (!state_->preparing &&
                (right <= 0.0f || bottom <= 0.0f || left >= state_->width || top >= state_->height))
                continue;
            quads.push_back(quad_instance(corners));
        }
        // Linear sampling is exact at aligned texel centers and also handles
        // transformed glyphs correctly; integer zoom alone cannot choose it.
        if (state_->preparing) state_->prepare_atlas = {batch.atlas, batch.atlas_generation};
        if (!draw_quads(*state_, state_->ui_glyph_pipeline, quads, atlas->second.image, state_->glyph_sampler))
            return false;
    }
    return true;
}

} // namespace nkui
