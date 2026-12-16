// UI renderer draws: scissor, paths and their paint images, rect borders, images, box shadows and
// surface meshes.

#include "ui_renderer_internal.h"

#include <algorithm>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <limits>

namespace nkui {

using namespace ui_renderer_detail;

namespace {

struct SolidMesh {
    std::vector<SolidVertex> vertices;
    std::vector<uint32_t> indices;
};

enum class PathShaderMode : uint8_t {
    Solid = 0,
    LinearGradient = 1,
    Image = 2,
};

constexpr uint32_t kPathShaderVec4Count = 7 + 1 + 2 * kMaxPreparedGradientStops;

struct PathUniforms {
    std::array<float, 4> inner_color;
    std::array<float, 4> outer_color;
    std::array<float, 4> extent_radius_feather;
    std::array<float, 4> inverse_x;
    std::array<float, 4> inverse_y;
    std::array<float, 4> mode;
    std::array<float, 4> coverage;
    std::array<float, 4> gradient_line;
    std::array<float, 4> gradient_colors[kMaxPreparedGradientStops];
    std::array<float, 4> gradient_offsets[kMaxPreparedGradientStops];
};

static_assert(sizeof(PathUniforms) == sizeof(float) * 4 * kPathShaderVec4Count);

struct PathMesh {
    std::vector<PathVertex> vertices;
    std::vector<uint32_t> indices;
};

void transform_identity(float *transform) {
    transform[0] = 1.0f;
    transform[1] = 0.0f;
    transform[2] = 0.0f;
    transform[3] = 1.0f;
    transform[4] = 0.0f;
    transform[5] = 0.0f;
}

void transform_multiply(float *transform, const float *other) {
    const float a = transform[0] * other[0] + transform[1] * other[2];
    const float c = transform[2] * other[0] + transform[3] * other[2];
    const float tx = transform[4] * other[0] + transform[5] * other[2] + other[4];
    const float b = transform[0] * other[1] + transform[1] * other[3];
    const float d = transform[2] * other[1] + transform[3] * other[3];
    const float ty = transform[4] * other[1] + transform[5] * other[3] + other[5];
    transform[0] = a;
    transform[1] = b;
    transform[2] = c;
    transform[3] = d;
    transform[4] = tx;
    transform[5] = ty;
}

void transform_inverse(float *inverse, const float *transform) {
    const double determinant = static_cast<double>(transform[0]) * transform[3] -
                               static_cast<double>(transform[2]) * transform[1];
    if (determinant > -1e-6 && determinant < 1e-6) {
        transform_identity(inverse);
        return;
    }
    const double reciprocal = 1.0 / determinant;
    inverse[0] = static_cast<float>(transform[3] * reciprocal);
    inverse[2] = static_cast<float>(-transform[2] * reciprocal);
    inverse[4] = static_cast<float>((static_cast<double>(transform[2]) * transform[5] -
                                     static_cast<double>(transform[3]) * transform[4]) *
                                    reciprocal);
    inverse[1] = static_cast<float>(-transform[1] * reciprocal);
    inverse[3] = static_cast<float>(transform[0] * reciprocal);
    inverse[5] = static_cast<float>((static_cast<double>(transform[1]) * transform[4] -
                                     static_cast<double>(transform[0]) * transform[5]) *
                                    reciprocal);
}

const PreparedTexture *find_texture(const PreparedPathData &path, PreparedImageToken token) {
    const auto &textures = path.textures();
    const auto found = std::find_if(textures.begin(), textures.end(), [token](const auto &texture) {
        return texture.token == token;
    });
    return found == textures.end() ? nullptr : &*found;
}

bool resolve_paint_image(UiRendererImpl::State &state, const PreparedPathData &path,
                         PreparedImageToken token, nkgpu_image &image, nkgpu_sampler &sampler,
                         PreparedTextureType &type, PreparedImageFlags &flags) {
    if (!token) {
        image = state.white_image;
        sampler = state.white_sampler;
        type = PreparedTextureType::Rgba;
        flags = PreparedImageFlags::Premultiplied;
        return true;
    }
    const PreparedTexture *source = find_texture(path, token);
    if (!source)
        return fail(state, "prepared path paint texture is missing");
    auto &cached = state.paint_images[&path][token];
    if (!upload_texture(state, *source, cached))
        return false;
    image = cached.image;
    sampler = cached.sampler;
    type = cached.type;
    flags = cached.flags;
    return true;
}

PathUniforms path_uniforms(const PreparedPathOperation &operation, const float transform[6],
                           float opacity, PreparedTextureType texture_type,
                           PreparedImageFlags texture_flags) {
    PathUniforms uniforms{};
    const float inner_alpha = operation.paint.inner_color.a * opacity;
    const float outer_alpha = operation.paint.outer_color.a * opacity;
    uniforms.inner_color = {operation.paint.inner_color.r * inner_alpha,
                            operation.paint.inner_color.g * inner_alpha,
                            operation.paint.inner_color.b * inner_alpha, inner_alpha};
    uniforms.outer_color = {operation.paint.outer_color.r * outer_alpha,
                            operation.paint.outer_color.g * outer_alpha,
                            operation.paint.outer_color.b * outer_alpha, outer_alpha};
    uniforms.extent_radius_feather = {operation.paint.extent[0], operation.paint.extent[1],
                                      operation.paint.radius, operation.paint.feather};
    float paint_transform[6];
    std::memcpy(paint_transform, operation.paint.transform, sizeof(paint_transform));
    transform_multiply(paint_transform, transform);
    float inverse[6];
    transform_inverse(inverse, paint_transform);
    uniforms.inverse_x = {inverse[0], inverse[2], inverse[4], 0.0f};
    uniforms.inverse_y = {inverse[1], inverse[3], inverse[5], 0.0f};
    const PathShaderMode mode = operation.paint.image_token ? PathShaderMode::Image
                                : operation.paint.kind == PreparedPaintKind::LinearGradient
                                    ? PathShaderMode::LinearGradient
                                    : PathShaderMode::Solid;
    uniforms.mode = {static_cast<float>(mode),
                     mode == PathShaderMode::LinearGradient
                         ? static_cast<float>(std::min(operation.paint.gradient_stop_count,
                                                       kMaxPreparedGradientStops))
                     : texture_type == PreparedTextureType::Alpha ? 1.0f
                                                                  : 0.0f,
                     has_flag(texture_flags, PreparedImageFlags::FlipY) ? 1.0f : 0.0f,
                     has_flag(texture_flags, PreparedImageFlags::Premultiplied) ? 1.0f : 0.0f};
    if (mode == PathShaderMode::LinearGradient) {
        uniforms.gradient_line = {operation.paint.gradient_start[0],
                                  operation.paint.gradient_start[1],
                                  operation.paint.gradient_end[0], operation.paint.gradient_end[1]};
        const uint32_t stop_count =
            std::min(operation.paint.gradient_stop_count, kMaxPreparedGradientStops);
        for (uint32_t index = 0; index < stop_count; ++index) {
            const auto &stop = operation.paint.gradient_stops[index];
            const float alpha = stop.color.a * opacity;
            uniforms.gradient_colors[index] = {stop.color.r * alpha, stop.color.g * alpha,
                                               stop.color.b * alpha, alpha};
            uniforms.gradient_offsets[index] = {stop.offset, 0.0f, 0.0f, 0.0f};
        }
    }
    const float width =
        operation.kind == PreparedPathKind::Stroke ? operation.stroke_width : operation.fringe;
    uniforms.coverage = {operation.kind == PreparedPathKind::Triangles ? 0.0f : 1.0f,
                         operation.fringe > 0.0f
                             ? (width * 0.5f + operation.fringe * 0.5f) / operation.fringe
                             : 1.0f,
                         -1.0f, 0.0f};
    return uniforms;
}

void append_path_range(PathMesh &mesh, const PreparedPathData &path, uint32_t offset,
                       uint32_t count, bool strip, const float transform[6]) {
    if (count < 3)
        return;
    const uint32_t base = static_cast<uint32_t>(mesh.vertices.size());
    for (uint32_t index = 0; index < count; ++index) {
        const auto &source = path.vertices()[offset + index];
        mesh.vertices.push_back({source.x * transform[0] + source.y * transform[2] + transform[4],
                                 source.x * transform[1] + source.y * transform[3] + transform[5],
                                 source.u, source.v});
    }
    if (!strip) {
        for (uint32_t index = 1; index + 1 < count; ++index)
            mesh.indices.insert(mesh.indices.end(), {base, base + index, base + index + 1});
    } else {
        for (uint32_t index = 0; index + 2 < count; ++index) {
            if (index & 1)
                mesh.indices.insert(mesh.indices.end(),
                                    {base + index + 1, base + index, base + index + 2});
            else
                mesh.indices.insert(mesh.indices.end(),
                                    {base + index, base + index + 1, base + index + 2});
        }
    }
}

/* A paint ui_quad draws: one solid color, no image or gradient, its fringe covered as path.glsl covers it. */
bool quad_paint(const PreparedPathOperation &operation) {
    const auto &paint = operation.paint;
    return operation.kind != PreparedPathKind::Triangles && !paint.image_token &&
        paint.kind == PreparedPaintKind::Solid && paint.inner_color.r == paint.outer_color.r &&
        paint.inner_color.g == paint.outer_color.g && paint.inner_color.b == paint.outer_color.b &&
        paint.inner_color.a == paint.outer_color.a;
}

/*
 * A fill-mode mesh as ui_quad instances: `color` premultiplied, fringe coverage `uv` scaled by `multiplier`. A triangle
 * and the next one, when that one is (its first corner, its third, another), make one instance, as a fan's and a
 * strip's neighbours do; any other is an instance alone, its last corner its third again, which covers nothing. Each
 * triangle keeps its corners in order, and the triangles theirs.
 */
void append_fill_quads(std::vector<QuadInstance> &out, std::span<const PathVertex> vertices,
                       std::span<const uint32_t> indices, const std::array<float, 4> &color, float multiplier) {
    for (std::size_t at = 0; at + 2 < indices.size();) {
        const uint32_t a = indices[at], b = indices[at + 1], c = indices[at + 2];
        uint32_t d = c;
        if (at + 5 < indices.size() && indices[at + 3] == a && indices[at + 4] == c) {
            d = indices[at + 5];
            at += 6;
        } else
            at += 3;
        QuadInstance quad{};
        const uint32_t corners[4] = {a, b, c, d};
        for (std::size_t corner = 0; corner < 4; ++corner) {
            const auto &vertex = vertices[corners[corner]];
            quad.corners[corner * 2] = vertex.x; quad.corners[corner * 2 + 1] = vertex.y;
            quad.uv[corner * 2] = vertex.u; quad.uv[corner * 2 + 1] = vertex.v;
        }
        quad.color = color;
        quad.params[0] = multiplier;
        quad.clip = kNoClip;
        out.push_back(quad);
    }
}

PathMesh make_paint_mesh(const PreparedPathData &path, const PreparedPathOperation &operation,
                         const float transform[6], bool fringe_only = false) {
    PathMesh mesh;
    if (operation.kind == PreparedPathKind::Triangles) {
        const uint32_t base = 0;
        for (uint32_t index = 0; index < operation.vertex_count; ++index) {
            const auto &source = path.vertices()[operation.vertex_offset + index];
            mesh.vertices.push_back(
                {source.x * transform[0] + source.y * transform[2] + transform[4],
                 source.x * transform[1] + source.y * transform[3] + transform[5], source.u,
                 source.v});
            mesh.indices.push_back(base + index);
        }
        return mesh;
    }
    for (uint32_t index = 0; index < operation.path_count; ++index) {
        const auto &range = path.paths()[operation.path_offset + index];
        if (operation.kind == PreparedPathKind::Fill && !fringe_only)
            append_path_range(mesh, path, range.fill_offset, range.fill_count, false, transform);
        if (operation.kind == PreparedPathKind::Stroke || fringe_only ||
            operation.kind == PreparedPathKind::Fill)
            append_path_range(mesh, path, range.stroke_offset, range.stroke_count, true, transform);
    }
    return mesh;
}

} // namespace

namespace ui_renderer_detail {

/* A scissor rectangle in whole pixels: enabled, left, top, width, height; false when it is not a usable one. */
bool scissor_rect(bool enabled, float x, float y, float width, float height, std::array<int32_t, 5> &out) {
    out = {};
    if (!enabled) return true;
    const double x_coordinate = static_cast<double>(x);
    const double y_coordinate = static_cast<double>(y);
    const double right_coordinate = x_coordinate + static_cast<double>(width);
    const double bottom_coordinate = y_coordinate + static_cast<double>(height);
    const double min_coordinate = static_cast<double>(std::numeric_limits<int32_t>::min());
    const double max_coordinate = static_cast<double>(std::numeric_limits<int32_t>::max());
    if (!std::isfinite(x) || !std::isfinite(y) || !std::isfinite(width) || !std::isfinite(height) || width < 0.0f ||
        height < 0.0f || x_coordinate < min_coordinate || x_coordinate > max_coordinate ||
        y_coordinate < min_coordinate || y_coordinate > max_coordinate || right_coordinate < min_coordinate ||
        right_coordinate > max_coordinate || bottom_coordinate < min_coordinate || bottom_coordinate > max_coordinate)
        return false;
    const auto left = static_cast<int32_t>(std::floor(x));
    const auto top = static_cast<int32_t>(std::floor(y));
    const auto right = static_cast<int32_t>(std::ceil(right_coordinate));
    const auto bottom = static_cast<int32_t>(std::ceil(bottom_coordinate));
    out = {1, left, top, std::max(0, right - left), std::max(0, bottom - top)};
    return true;
}

bool upload_texture(UiRendererImpl::State &state, const PreparedTexture &source,
                    UiRendererImpl::State::PaintImage &image) {
    image.last_used_frame = state.frame_serial;
    if (!image.image) {
        const uint32_t bytes_per_pixel = source.type == PreparedTextureType::Rgba ? 4 : 1;
        const auto format = source.type == PreparedTextureType::Rgba ? NKGPU_IMAGEFORMAT_RGBA8
                                                                     : NKGPU_IMAGEFORMAT_R8;
        if (source.pixels.size() !=
                static_cast<size_t>(source.width) * source.height * bytes_per_pixel ||
            !gpu_result(state,
                        nkgpu_image_create(
                            state.renderer, static_cast<uint32_t>(source.width),
                            static_cast<uint32_t>(source.height), format, source.pixels.data(),
                            static_cast<uint32_t>(source.pixels.size()), 1, &image.image)))
            return false;
        const auto filter = has_flag(source.flags, PreparedImageFlags::Nearest)
                                ? NKGPU_FILTER_NEAREST
                                : NKGPU_FILTER_LINEAR;
        const auto wrap_u = has_flag(source.flags, PreparedImageFlags::RepeatX)
                                ? NKGPU_WRAP_REPEAT
                                : NKGPU_WRAP_CLAMP_TO_EDGE;
        const auto wrap_v = has_flag(source.flags, PreparedImageFlags::RepeatY)
                                ? NKGPU_WRAP_REPEAT
                                : NKGPU_WRAP_CLAMP_TO_EDGE;
        if (!gpu_result(state, nkgpu_sampler_create(state.renderer, filter, filter, wrap_u, wrap_v,
                                                    &image.sampler))) {
            nkgpu_image_destroy(state.renderer, image.image);
            image.image = {};
            return false;
        }
        image.bytes = source.pixels.size();
        image.type = source.type;
        image.flags = source.flags;
        state.stats.gpu_resources += 3;
        image.generation = source.generation;
        ++state.stats.image_uploads;
        state.stats.uploaded_bytes += source.pixels.size();
    }
    if (image.generation != source.generation) {
        const uint32_t bytes_per_pixel = source.type == PreparedTextureType::Rgba ? 4 : 1;
        if (!gpu_result(state,
                        nkgpu_image_update(
                            state.renderer, image.image, 0, 0, static_cast<uint32_t>(source.width),
                            static_cast<uint32_t>(source.height), source.pixels.data(),
                            static_cast<uint32_t>(source.width) * bytes_per_pixel)))
            return false;
        image.generation = source.generation;
        ++state.stats.image_uploads;
        state.stats.uploaded_bytes += source.pixels.size();
    }
    return true;
}

// Uploaded source images are reconstructible from prepared display-list resources.
// Bound this cache just like raster/effect caches, without evicting a current-frame image.
void trim_image_cache(UiRendererImpl::State &state) {
    constexpr uint64_t budget = 64u * 1024u * 1024u;
    constexpr size_t entry_limit = 128;
    constexpr uint64_t idle_frames = 120;
    using Image = UiRendererImpl::State::PaintImage;
    auto release = [&](Image &image) {
        if (image.sampler.id) nkgpu_sampler_destroy(state.renderer, image.sampler);
        if (image.image.id) nkgpu_image_destroy(state.renderer, image.image);
    };
    uint64_t bytes = 0;
    size_t count = 0;
    auto sweep = [&](auto &images) {
        for (auto it = images.begin(); it != images.end();) {
            if (state.frame_serial - it->second.last_used_frame > idle_frames) {
                release(it->second);
                it = images.erase(it);
            } else {
                bytes += it->second.bytes;
                ++count;
                ++it;
            }
        }
    };
    sweep(state.images);
    for (auto &entry : state.paint_images) sweep(entry.second);
    while (bytes > budget || count > entry_limit) {
        Image *victim = nullptr;
        auto find = [&](auto &images) {
            for (auto &entry : images) {
                auto &image = entry.second;
                if (image.last_used_frame != state.frame_serial &&
                    (!victim || image.last_used_frame < victim->last_used_frame)) victim = &image;
            }
        };
        find(state.images);
        for (auto &entry : state.paint_images) find(entry.second);
        if (!victim) break;
        bytes -= victim->bytes;
        --count;
        release(*victim);
        auto erase = [&](auto &images) {
            for (auto it = images.begin(); it != images.end(); ++it)
                if (&it->second == victim) { images.erase(it); return true; }
            return false;
        };
        if (!erase(state.images))
            for (auto &entry : state.paint_images) if (erase(entry.second)) break;
    }
    for (auto it = state.paint_images.begin(); it != state.paint_images.end();)
        if (it->second.empty()) it = state.paint_images.erase(it); else ++it;
}

} // namespace ui_renderer_detail

bool UiRendererImpl::drawSurfaceMesh(const SurfaceMeshView &mesh) {
    if (!state_->in_pass || mesh.vertices.empty() || mesh.indices.empty())
        return fail(*state_, "invalid surface mesh draw");
    if (!ensure_surface_mesh_pipeline(*state_))
        return false;
    return draw_mesh(*state_, state_->surface_mesh_pipeline, mesh.vertices, mesh.indices, nullptr, 0, {}, {},
                     state_->surface_mesh_vertices, {}, mesh.model_view_projection.data(),
                     sizeof(mesh.model_view_projection));
}

bool UiRendererImpl::setScissor(bool enabled, float x, float y, float width, float height) {
    if (!state_->in_pass)
        return fail(*state_, "scissor outside UI pass");
    std::array<int32_t, 5> rect{};
    if (!scissor_rect(enabled, x, y, width, height, rect)) return fail(*state_, "invalid UI scissor rectangle");
    return emit_scissor(*state_, static_cast<uint32_t>(rect[0]), rect[1], rect[2], rect[3], rect[4]);
}

bool UiRendererImpl::drawPath(const PreparedPathData &path, uint32_t operation_index,
                              float opacity) {
    static const float identity[6] = {1, 0, 0, 1, 0, 0};
    return drawPath(path, operation_index, identity, opacity);
}

bool UiRendererImpl::drawPath(const PreparedPathData &path, uint32_t operation_index,
                              const float transform[6], float opacity) {
    if ((!state_->in_pass && !state_->preparing) || !transform || operation_index >= path.operations().size() ||
        !std::isfinite(opacity) || opacity < 0.0f || opacity > 1.0f)
        return fail(*state_, "invalid path draw");
    for (int index = 0; index < 6; ++index)
        if (!std::isfinite(transform[index]))
            return fail(*state_, "path transform is not finite");


    const auto &operation = path.operations()[operation_index];
    // The layout compiler has already applied the linear transform. Keep the distance
    // coordinates local so the retained batch can translate the quad without repainting it.
    if (operation.analytical_rect && operation.kind == PreparedPathKind::Fill &&
        operation.fringe > 0 && quad_paint(operation) &&
        transform[0] == 1 && transform[1] == 0 && transform[2] == 0 && transform[3] == 1) {
        const auto &b = operation.bounds;
        const float half_width = (b[2] - b[0]) * 0.5f, half_height = (b[3] - b[1]) * 0.5f;
        const float pad = operation.fringe * 0.5f;
        const float x = half_width + pad, y = half_height + pad;
        const float left = b[0] + transform[4] - pad, right = b[2] + transform[4] + pad;
        const float top = b[1] + transform[5] - pad, bottom = b[3] + transform[5] + pad;
        const float inner_alpha = operation.paint.inner_color.a * opacity;
        QuadInstance quad{};
        quad.corners = {left, top, right, top, right, bottom, left, bottom};
        quad.uv = {-x, -y, x, -y, x, y, -x, y};
        quad.color = {operation.paint.inner_color.r * inner_alpha,
                      operation.paint.inner_color.g * inner_alpha,
                      operation.paint.inner_color.b * inner_alpha, inner_alpha};
        // ui_fill_fs selects the distance-field branch on paint_params.y > 0. For an unrounded
        // rectangle (radius == 0), FLT_MIN enters that branch without affecting half_extent - radius
        // or the signed distance in float32, preserving exact subpixel AA on fractional edges.
        const float clamped_radius =
            std::min(operation.rounded_rect_radius, std::min(half_width, half_height));
        const float shader_radius = clamped_radius > 0.0f
                                        ? clamped_radius
                                        : std::numeric_limits<float>::min();
        quad.params = {1.0f / operation.fringe, shader_radius, half_width, half_height};
        quad.clip = kNoClip;
        return draw_quads(*state_, state_->ui_fill_pipeline, std::span<const QuadInstance>(&quad, 1));
    }
    nkgpu_image paint_image{};
    nkgpu_sampler paint_sampler{};
    PreparedTextureType texture_type = PreparedTextureType::Rgba;
    PreparedImageFlags texture_flags = PreparedImageFlags::None;
    if (!resolve_paint_image(*state_, path, operation.paint.image_token, paint_image, paint_sampler,
                             texture_type, texture_flags))
        return false;
    PathUniforms paint = path_uniforms(operation, transform, opacity, texture_type, texture_flags);
    if (operation.analytical_rect) {
        // A later scale, skew or rotation needs a mesh in the original device space.
        const auto &b = operation.bounds;
        const float r = operation.rounded_rect_radius;
        NanoVGPath outline;
        outline.rounded_rect(b[0], b[1], b[2], b[3], r, r, r, r);
        PathPreparationParams params;
        params.device_pixel_ratio = 1.0f / operation.fringe;
        params.fringe_width = operation.fringe;
        PreparedGeometry geometry;
        PreparedPath mesh;
        if (!outline.valid() || !prepare_fill(outline, params, geometry) ||
            !mesh.set(PreparedPathKind::Fill, geometry, operation.paint))
            return fail(*state_, "rounded rectangle preparation failed");
        return drawPath(mesh.data(), 0, transform, opacity);
    }
    if (operation.kind == PreparedPathKind::Fill &&
        (operation.path_count != 1 || !path.paths()[operation.path_offset].convex)) {
        const std::array<float, 4> stencil_color{};
        for (uint32_t index = 0; index < operation.path_count; ++index) {
            const auto &range = path.paths()[operation.path_offset + index];
            if (range.fill_count < 3)
                continue;
            SolidMesh fan;
            for (uint32_t vertex = 0; vertex < range.fill_count; ++vertex) {
                const auto &source = path.vertices()[range.fill_offset + vertex];
                fan.vertices.push_back(
                    {source.x * transform[0] + source.y * transform[2] + transform[4],
                     source.x * transform[1] + source.y * transform[3] + transform[5]});
            }
            for (uint32_t vertex = 1; vertex + 1 < range.fill_count; ++vertex)
                fan.indices.insert(fan.indices.end(), {0, vertex, vertex + 1});
            const bool even_odd = operation.fill_rule == PathFillRule::EvenOdd;
            if (!ensure_fill_stencil_pipeline(*state_, even_odd))
                return false;
            const auto stencil_pipeline = even_odd
                                              ? state_->fill_stencil_even_odd_pipeline
                                              : state_->fill_stencil_pipeline;
            if (!draw_mesh(*state_, stencil_pipeline, fan.vertices, fan.indices,
                           stencil_color.data(), sizeof(stencil_color), {}, {},
                           state_->solid_vertices))
                return false;
        }
        const PathMesh fringe = make_paint_mesh(path, operation, transform, true);
        if (!fringe.indices.empty()) {
            if (!ensure_path_fringe_pipeline(*state_) ||
                !draw_mesh(*state_, state_->path_fringe_pipeline, fringe.vertices, fringe.indices,
                           &paint, sizeof(paint), paint_image, paint_sampler,
                           state_->solid_vertices))
                return false;
        }
        const auto point = [transform](float x, float y) {
            return PathVertex{x * transform[0] + y * transform[2] + transform[4],
                              x * transform[1] + y * transform[3] + transform[5], 0.5f, 1.0f};
        };
        const std::array<PathVertex, 4> cover{point(operation.bounds[0], operation.bounds[1]),
                                              point(operation.bounds[2], operation.bounds[1]),
                                              point(operation.bounds[2], operation.bounds[3]),
                                              point(operation.bounds[0], operation.bounds[3])};
        paint.coverage[0] = 0.0f;
        if (!ensure_path_cover_pipeline(*state_))
            return false;
        return draw_mesh(*state_, state_->path_cover_pipeline, cover, kQuadIndices,
                         &paint, sizeof(paint), paint_image, paint_sampler, state_->solid_vertices);
    }

    const PathMesh mesh = make_paint_mesh(path, operation, transform);
    if (mesh.indices.empty())
        return fail(*state_, "empty prepared path");
    if (quad_paint(operation)) {
        // The path shader's solid paint is its color under the fringe coverage, which ui_quad computes the same way.
        std::vector<QuadInstance> quads;
        quads.reserve(mesh.indices.size() / 6 + 1);
        append_fill_quads(quads, mesh.vertices, mesh.indices, paint.inner_color, paint.coverage[1]);
        return draw_quads(*state_, state_->ui_fill_pipeline, quads);
    }
    if (!ensure_path_pipeline(*state_))
        return false;
    return draw_mesh(*state_, state_->path_pipeline, mesh.vertices, mesh.indices, &paint,
                     sizeof(paint), paint_image, paint_sampler, state_->solid_vertices);
}

bool UiRendererImpl::drawRectBorder(float x, float y, float width, float height,
                                    const float transform[6], float opacity,
                                    const RectBorderDescriptor &border) {
    if ((!state_->in_pass && !state_->preparing) || !transform || !std::isfinite(opacity) || opacity < 0.0f ||
        opacity > 1.0f || !valid_rect_border(x, y, width, height, border.width, border.color.data()) ||
        !std::all_of(transform, transform + 6, [](float value) { return std::isfinite(value); }))
        return fail(*state_, "invalid rectangular border draw");

    if (opacity == 0.0f || border.color[3] == 0.0f)
        return true;
    const bool axis_aligned = transform[1] == 0.0f && transform[2] == 0.0f;
    if (!axis_aligned) {
        // Rotated/skewed rectangles keep vector antialiasing. Pixel snapping
        // is meaningful only when their edges follow the device pixel grid.
        const float scale = std::max(std::hypot(transform[0], transform[1]),
                                     std::hypot(transform[2], transform[3]));
        if (scale == 0.0f) return true;
        const float logical_width = border.width == 0.0f ? 1.0f / scale : border.width;
        const float edge = std::min({logical_width, width * 0.5f, height * 0.5f});
        NanoVGPath path;
        const auto rectangle = [&](float left, float top, float right, float bottom) {
            path.move_to(left, top);
            path.line_to(right, top);
            path.line_to(right, bottom);
            path.line_to(left, bottom);
            path.close();
        };
        rectangle(x, y, x + width, y + height);
        if (width > 2.0f * edge && height > 2.0f * edge)
            rectangle(x + edge, y + edge, x + width - edge, y + height - edge);
        PathPreparationParams params;
        params.fill_rule = PathFillRule::EvenOdd;
        std::copy_n(transform, 6, params.transform.begin());
        PreparedGeometry geometry;
        PreparedPaint paint{};
        paint.transform[0] = paint.transform[3] = 1.0f;
        paint.feather = 1.0f;
        paint.inner_color = paint.outer_color =
            {border.color[0], border.color[1], border.color[2], border.color[3]};
        PreparedPath prepared;
        return prepare_fill(path, params, geometry) &&
               prepared.set(PreparedPathKind::Fill, geometry, paint) &&
               drawPath(prepared.data(), 0, opacity);
    }

    const float x0 = x * transform[0] + transform[4];
    const float x1 = (x + width) * transform[0] + transform[4];
    const float y0 = y * transform[3] + transform[5];
    const float y1 = (y + height) * transform[3] + transform[5];
    if (!std::isfinite(x0) || !std::isfinite(x1) || !std::isfinite(y0) || !std::isfinite(y1))
        return fail(*state_, "rectangular border exceeds device coordinates");
    // Stay inside the logical bounds so node-local clipping cannot remove a
    // side. Quantize thickness once per axis, rather than rounding four edges
    // independently. Width zero is a device hairline and remains one pixel
    // at any render scale. Reflection uses the same inset border geometry.
    const float left = std::ceil(std::min(x0, x1));
    const float right = std::floor(std::max(x0, x1));
    const float top = std::ceil(std::min(y0, y1));
    const float bottom = std::floor(std::max(y0, y1));
    if (right <= left || bottom <= top)
        return true;
    const float edge_x = std::min((right - left) * 0.5f,
        std::max(1.0f, std::floor(border.width * std::abs(transform[0]) + 0.5f)));
    const float edge_y = std::min((bottom - top) * 0.5f,
        std::max(1.0f, std::floor(border.width * std::abs(transform[3]) + 0.5f)));
    const float inner_left = left + edge_x, inner_right = right - edge_x;
    const float inner_top = top + edge_y, inner_bottom = bottom - edge_y;
    const float alpha = border.color[3] * opacity;
    const std::array<float, 4> color{border.color[0] * alpha, border.color[1] * alpha,
                                   border.color[2] * alpha, alpha};
    // Fully covered: the fringe coordinate's center at full depth, so ui_quad paints the color as it is.
    const auto corner = [&](float px, float py) { return PathVertex{px, py, 0.5f, 1.0f}; };
    const std::array<PathVertex, 8> vertices{corner(left, top), corner(right, top), corner(right, bottom),
                                             corner(left, bottom), corner(inner_left, inner_top),
                                             corner(inner_right, inner_top), corner(inner_right, inner_bottom),
                                             corner(inner_left, inner_bottom)};
    // One nonoverlapping ring, a side an instance: translucent corners are shaded exactly once.
    static constexpr std::array<uint32_t, 24> ring{0, 1, 5, 0, 5, 4, 1, 2, 6, 1, 6, 5,
                                                   2, 3, 7, 2, 7, 6, 3, 0, 4, 3, 4, 7};
    std::vector<QuadInstance> quads;
    quads.reserve(4);
    append_fill_quads(quads, vertices, ring, color, 1.0f);
    if (!draw_quads(*state_, state_->ui_fill_pipeline, quads)) return false;
    // Kept, the ring's inside is a hole: what it leaves as it is, which batching may draw across.
    if (state_->preparing && !state_->preparing->empty() && inner_right > inner_left && inner_bottom > inner_top)
        state_->preparing->back().hole = {inner_left, inner_top, inner_right, inner_bottom};
    return true;
}

bool UiRendererImpl::drawImage(const PreparedTexture &image, float x, float y, float width,
                               float height, const float transform[6], float opacity) {
    if (!state_->in_pass || !transform || !std::isfinite(opacity) || opacity < 0.0f ||
        opacity > 1.0f || image.width <= 0 || image.height <= 0 ||
        image.type != PreparedTextureType::Rgba || image.pixels.empty())
        return fail(*state_, "invalid image draw");
    auto &gpu_image = state_->images[image.token];
    if (!upload_texture(*state_, image, gpu_image))
        return false;
    const auto point = [transform](float px, float py, float u, float v) {
        return TextureVertex{px * transform[0] + py * transform[2] + transform[4],
                             px * transform[1] + py * transform[3] + transform[5], u, v};
    };
    const std::array<TextureVertex, 4> vertices{
        point(x, y, 0.0f, 0.0f), point(x + width, y, 1.0f, 0.0f),
        point(x + width, y + height, 1.0f, 1.0f), point(x, y + height, 0.0f, 1.0f)};
    const std::array<float, 4> tint = {opacity, opacity, opacity, opacity};
    if (!ensure_composite_pipeline(*state_))
        return false;
    return draw_mesh(*state_, state_->composite_pipeline, vertices, kQuadIndices, tint.data(),
                     sizeof(tint), gpu_image.image, gpu_image.sampler, state_->composite_vertices);
}

bool UiRendererImpl::drawBoxShadow(float x, float y, float width, float height,
                                   const float transform[6], float opacity,
                                   const BoxShadowDescriptor &shadow) {
    if ((!state_->in_pass && !state_->preparing) || !transform || !std::isfinite(opacity) || opacity < 0.0f ||
        opacity > 1.0f || !std::isfinite(x) || !std::isfinite(y) || !std::isfinite(width) ||
        !std::isfinite(height) || width <= 0.0f || height <= 0.0f)
        return fail(*state_, "invalid box-shadow geometry");
    for (const float value : shadow.radii)
        if (!std::isfinite(value) || value < 0.0f)
            return fail(*state_, "invalid box-shadow radii");
    for (const float value : shadow.color)
        if (!std::isfinite(value) || value < 0.0f || value > 1.0f)
            return fail(*state_, "invalid box-shadow color");
    if (!std::isfinite(shadow.offset_x) || !std::isfinite(shadow.offset_y) ||
        !std::isfinite(shadow.blur_sigma) || shadow.blur_sigma < 0.0f ||
        !std::isfinite(shadow.spread))
        return fail(*state_, "invalid box-shadow parameters");
    for (int index = 0; index < 6; ++index)
        if (!std::isfinite(transform[index]))
            return fail(*state_, "box-shadow transform is not finite");

    const float shape_x = x + shadow.offset_x - shadow.spread;
    const float shape_y = y + shadow.offset_y - shadow.spread;
    const float shape_width = width + 2.0f * shadow.spread;
    const float shape_height = height + 2.0f * shadow.spread;
    if (!std::isfinite(shape_x) || !std::isfinite(shape_y) || !std::isfinite(shape_width) ||
        !std::isfinite(shape_height))
        return fail(*state_, "box-shadow geometry overflow");
    if (shape_width <= 0.0f || shape_height <= 0.0f)
        return true;
    const float blur_extent = shadow.blur_sigma * 3.0f;
    if (!std::isfinite(blur_extent))
        return fail(*state_, "box-shadow blur is too large");
    const float left = shape_x - blur_extent;
    const float top = shape_y - blur_extent;
    const float right = shape_x + shape_width + blur_extent;
    const float bottom = shape_y + shape_height + blur_extent;
    if (!std::isfinite(left) || !std::isfinite(top) || !std::isfinite(right) ||
        !std::isfinite(bottom))
        return fail(*state_, "box-shadow bounds overflow");
    // Shadow mode: uv is the position before the transform, in the frame of the casting box: the instance carries
    // its rectangle, then the box.
    QuadInstance quad{};
    std::size_t at = 0;
    for (const auto &[px, py] : {std::pair{left, top}, {right, top}, {right, bottom}, {left, bottom}}) {
        quad.corners[at++] = px * transform[0] + py * transform[2] + transform[4];
        quad.corners[at++] = px * transform[1] + py * transform[3] + transform[5];
    }
    quad.uv = {left, top, right, bottom, x, y, width, height};
    quad.color = {shadow.color[0], shadow.color[1], shadow.color[2], shadow.color[3] * opacity};
    quad.params = {shadow.offset_x, shadow.offset_y, shadow.blur_sigma, shadow.spread};
    quad.radii = shadow.radii;
    quad.clip = kNoClip;
    return draw_quads(*state_, state_->ui_shadow_pipeline, std::span<const QuadInstance>(&quad, 1));
}

} // namespace nkui
