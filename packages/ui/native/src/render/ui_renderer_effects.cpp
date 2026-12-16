// UI renderer effects: target composites, color-matrix, blur and drop-shadow effects, custom effects
// and masks.

#include "ui_renderer_internal.h"

#include <cmath>
#include <cstddef>
#include <cstdint>

namespace nkui {

using namespace ui_renderer_detail;

namespace {

struct ColorMatrixUniforms {
    std::array<float, 4> rows[5];
};

static_assert(sizeof(ColorMatrixUniforms) == sizeof(float) * kColorMatrixComponents);

struct BlurUniforms {
    std::array<float, 4> value;
};

static_assert(sizeof(BlurUniforms) == sizeof(float) * 4);

struct DropShadowUniforms {
    std::array<float, 12> value;
};

static_assert(sizeof(DropShadowUniforms) == sizeof(float) * 12);

struct MaskUniforms {
    std::array<float, 4> value[3];
};

static_assert(sizeof(MaskUniforms) == sizeof(float) * 12);

float render_target_v(const UiRendererImpl::State &state, float top_fraction) {
    // GL render textures have a bottom-left origin; D3D/Metal use top-left.
    return state.graphics_api == NK_GRAPHICS_D3D11 || state.graphics_api == NK_GRAPHICS_METAL
               ? top_fraction : 1.0f - top_fraction;
}

std::array<TextureVertex, 4> composite_vertices(float x, float y, float width, float height,
                                              const float transform[6], float top_v, float bottom_v, float right_u = 1.0f) {
    const auto point = [transform](float px, float py, float u, float v) {
        return TextureVertex{px * transform[0] + py * transform[2] + transform[4],
                             px * transform[1] + py * transform[3] + transform[5], u, v};
    };
    return {point(x, y, 0.0f, top_v), point(x + width, y, right_u, top_v),
            point(x + width, y + height, right_u, bottom_v), point(x, y + height, 0.0f, bottom_v)};
}

bool valid_composite(UiRendererImpl::State &state, const float transform[6], float opacity,
                     const std::array<float, 2> &source_uv_extent) {
    if (!state.in_pass || !transform || !std::isfinite(opacity) || opacity < 0.0f || opacity > 1.0f)
        return fail(state, "invalid image composite");
    for (float extent : source_uv_extent)
        if (!std::isfinite(extent) || extent <= 0 || extent > 1)
            return fail(state, "invalid target sampling extent");
    for (int index = 0; index < 6; ++index)
        if (!std::isfinite(transform[index]))
            return fail(state, "image transform is not finite");
    return true;
}

bool draw_composite(UiRendererImpl::State &state, float x, float y, float width, float height,
                    const float transform[6], float opacity, nkgpu_image image,
                    nk_graphics_image external_image, nkgpu_sampler sampler,
                    const std::array<float, 2> &source_uv_extent,
                    int source_width = 0, int source_height = 0) {
    auto vertices = composite_vertices(x, y, width, height, transform,
                                             render_target_v(state, 0.0f),
                                             render_target_v(state, source_uv_extent[1]), source_uv_extent[0]);
    constexpr float texel_tolerance = 0.01f;
    // Native-size target texels need the same pixel phase through every
    // intermediate composite. Fractional translations otherwise accumulate
    // nearest-sampling ties and can duplicate a one-pixel edge.
    if (source_width > 0 && source_height > 0 &&
        transform[1] == 0 && transform[2] == 0 && transform[0] > 0 && transform[3] > 0 &&
        std::abs(vertices[1].x - vertices[0].x - source_width * source_uv_extent[0]) <= texel_tolerance &&
        std::abs(vertices[3].y - vertices[0].y - source_height * source_uv_extent[1]) <= texel_tolerance) {
        const float dx = std::floor(vertices[0].x + 0.5f) - vertices[0].x;
        const float dy = std::floor(vertices[0].y + 0.5f) - vertices[0].y;
        for (auto &vertex : vertices) {
            vertex.x += dx;
            vertex.y += dy;
        }
    }
    const std::array<float, 4> tint = {opacity, opacity, opacity, opacity};
    if (!ensure_composite_pipeline(state))
        return false;
    return draw_mesh(state, state.composite_pipeline, vertices, kQuadIndices, tint.data(), sizeof(tint),
                     image, sampler, state.composite_vertices, external_image);
}

} // namespace

bool UiRendererImpl::applyEffect(ResourceId source, const EffectDescriptor &effect) {
    return applyEffectRegion(source, effect, 0.0f, 0.0f, 0.0f, 0.0f);
}

bool UiRendererImpl::applyEffectRegion(ResourceId source, const EffectDescriptor &effect, float x,
                                       float y, float region_width, float region_height) {
    if (!state_->in_pass ||
        (effect.kind != EffectKind::ColorMatrix && effect.kind != EffectKind::Blur &&
         effect.kind != EffectKind::DropShadow))
        return fail(*state_, "unsupported UI effect");
    for (const float value : effect.color_matrix)
        if (!std::isfinite(value))
            return fail(*state_, "UI effect parameters are not finite");
    if ((effect.kind == EffectKind::Blur || effect.kind == EffectKind::DropShadow) &&
        (effect.color_matrix[0] < 0.0f ||
         (effect.color_matrix[1] != 0.0f && effect.color_matrix[1] != 1.0f)))
        return fail(*state_, "invalid blur effect parameters");
    if (effect.kind == EffectKind::DropShadow)
        for (size_t index = 4; index < 8; ++index)
            if (effect.color_matrix[index] < 0.0f || effect.color_matrix[index] > 1.0f)
                return fail(*state_, "invalid drop-shadow color");
    const auto *found = resolve_target(*state_, source);
    if (!found || !found->image.id)
        return fail(*state_, "effect input target was not rendered");
    const bool has_region = region_width > 0.0f || region_height > 0.0f;
    if (has_region && (region_width <= 0.0f || region_height <= 0.0f || x < 0.0f || y < 0.0f ||
                       x + region_width > static_cast<float>(found->width) + 0.01f ||
                       y + region_height > static_cast<float>(found->height) + 0.01f))
        return fail(*state_, "backdrop source rectangle is outside its target");
    if (!setScissor(false, 0.0f, 0.0f, 0.0f, 0.0f))
        return false;

    const float width = static_cast<float>(state_->width);
    const float height = static_cast<float>(state_->height);
    const float source_width = static_cast<float>(found->width);
    const float source_height = static_cast<float>(found->height);
    const float u0 = has_region ? x / source_width : 0.0f;
    const float u1 = has_region ? (x + region_width) / source_width : 1.0f;
    const float v1 = render_target_v(*state_, has_region ? y / source_height : 0.0f);
    const float v0 = render_target_v(*state_, has_region ? (y + region_height) / source_height : 1.0f);
    const std::array<TextureVertex, 4> vertices{{
        {0.0f, 0.0f, u0, v1},
        {width, 0.0f, u1, v1},
        {width, height, u1, v0},
        {0.0f, height, u0, v0},
    }};
    if (effect.kind == EffectKind::Blur) {
        if (!ensure_blur_pipeline(*state_))
            return false;
        const BlurUniforms uniforms{{effect.color_matrix[0], effect.color_matrix[1],
                                     1.0f / source_width, 1.0f / source_height}};
        return draw_mesh(*state_, state_->blur_pipeline, vertices, kQuadIndices, &uniforms,
                         sizeof(uniforms), {}, state_->surface_sampler, state_->composite_vertices,
                         found->image);
    }
    if (effect.kind == EffectKind::DropShadow) {
        if (!ensure_drop_shadow_pipeline(*state_))
            return false;
        const DropShadowUniforms uniforms{{effect.color_matrix[0], effect.color_matrix[1],
                                           effect.color_matrix[2], effect.color_matrix[3],
                                           effect.color_matrix[4], effect.color_matrix[5],
                                           effect.color_matrix[6], effect.color_matrix[7],
                                           1.0f / source_width, 1.0f / source_height, 0.0f, 0.0f}};
        return draw_mesh(*state_, state_->drop_shadow_pipeline, vertices, kQuadIndices, &uniforms,
                         sizeof(uniforms), {}, state_->surface_sampler, state_->composite_vertices,
                         found->image);
    }
    if (!ensure_effect_pipeline(*state_))
        return false;
    ColorMatrixUniforms uniforms{};
    for (uint32_t row = 0; row < 4; ++row) {
        for (uint32_t column = 0; column < 4; ++column)
            uniforms.rows[row][column] = effect.color_matrix[row * 5 + column];
        uniforms.rows[4][row] = effect.color_matrix[row * 5 + 4];
    }
    return draw_mesh(*state_, state_->effect_pipeline, vertices, kQuadIndices, &uniforms,
                     sizeof(uniforms), {}, state_->sampler, state_->composite_vertices,
                     found->image);
}

bool UiRendererImpl::applyCustomEffect(ResourceId source, const CustomEffectDescriptor &effect) {
    return applyCustomEffectRegion(source, effect, 0.0f, 0.0f, 0.0f, 0.0f);
}

bool UiRendererImpl::applyCustomEffectRegion(ResourceId source,
                                             const CustomEffectDescriptor &effect, float x, float y,
                                             float region_width, float region_height) {
    if (!state_->in_pass || !effect.registration_id ||
        effect.parameter_count > kCustomEffectParameterComponents || effect.pass_count != 1 ||
        effect.sampling_inputs != 1)
        return fail(*state_, "invalid custom UI effect");
    for (const float value : effect.ink_overflow)
        if (!std::isfinite(value) || value < 0.0f)
            return fail(*state_, "custom UI effect overflow is invalid");
    for (const float value : effect.parameters)
        if (!std::isfinite(value))
            return fail(*state_, "custom UI effect parameters are not finite");
    const auto registered = state_->custom_effects.find(effect.registration_id);
    if (registered == state_->custom_effects.end())
        return fail(*state_, "custom UI effect registration is unavailable");
    const auto &implementation = registered->second;
    if (effect.parameter_count != implementation.parameter_components ||
        effect.pass_count != implementation.pass_count ||
        effect.sampling_inputs != implementation.sampling_inputs)
        return fail(*state_, "custom UI effect descriptor does not match its registration");
    for (size_t index = 0; index < implementation.ink_overflow.size(); ++index)
        if (effect.ink_overflow[index] != implementation.ink_overflow[index])
            return fail(*state_, "custom UI effect overflow does not match its registration");
    const auto *found = resolve_target(*state_, source);
    if (!found || !found->image.id)
        return fail(*state_, "custom effect input target was not rendered");
    const bool has_region = region_width > 0.0f || region_height > 0.0f;
    if (has_region && (region_width <= 0.0f || region_height <= 0.0f || x < 0.0f || y < 0.0f ||
                       x + region_width > static_cast<float>(found->width) + 0.01f ||
                       y + region_height > static_cast<float>(found->height) + 0.01f))
        return fail(*state_, "custom effect source rectangle is outside its target");
    if (!setScissor(false, 0.0f, 0.0f, 0.0f, 0.0f))
        return false;
    const float width = static_cast<float>(state_->width);
    const float height = static_cast<float>(state_->height);
    const float source_width = static_cast<float>(found->width);
    const float source_height = static_cast<float>(found->height);
    const float u0 = has_region ? x / source_width : 0.0f;
    const float u1 = has_region ? (x + region_width) / source_width : 1.0f;
    const float v1 = render_target_v(*state_, has_region ? y / source_height : 0.0f);
    const float v0 = render_target_v(*state_, has_region ? (y + region_height) / source_height : 1.0f);
    const std::array<TextureVertex, 4> vertices{{{0.0f, 0.0f, u0, v1},
                                                 {width, 0.0f, u1, v1},
                                                 {width, height, u1, v0},
                                                 {0.0f, height, u0, v0}}};
    return draw_mesh(*state_, implementation.pipeline, vertices, kQuadIndices, effect.parameters.data(),
                     sizeof(effect.parameters), {}, state_->surface_sampler,
                     state_->composite_vertices, found->image);
}

bool UiRendererImpl::applyMask(ResourceId source, const MaskDescriptor &mask,
                               const PreparedTexture *image) {
    if (!state_->in_pass || mask.kind < MaskKind::Rectangle || mask.kind > MaskKind::Image)
        return fail(*state_, "unsupported UI mask");
    for (const float value : mask.values)
        if (!std::isfinite(value))
            return fail(*state_, "UI mask parameters are not finite");
    if ((mask.kind == MaskKind::RoundedRect || mask.kind == MaskKind::Circle) &&
        mask.values[0] < 0.0f)
        return fail(*state_, "invalid UI mask radius");
    if (mask.kind == MaskKind::LinearGradient && (mask.values[4] < 0.0f || mask.values[4] > 1.0f ||
                                                  mask.values[5] < 0.0f || mask.values[5] > 1.0f))
        return fail(*state_, "invalid UI mask gradient");
    if ((mask.kind == MaskKind::Image) != (image != nullptr))
        return fail(*state_, "UI mask image input is invalid");
    const auto *found = resolve_target(*state_, source);
    if (!found || !found->image.id)
        return fail(*state_, "mask input target was not rendered");
    if (!setScissor(false, 0.0f, 0.0f, 0.0f, 0.0f))
        return false;

    const float width = static_cast<float>(state_->width);
    const float height = static_cast<float>(state_->height);
    const float top_v = render_target_v(*state_, 0.0f);
    const float bottom_v = render_target_v(*state_, 1.0f);
    const std::array<TextureVertex, 4> vertices{{
        {0.0f, 0.0f, 0.0f, top_v},
        {width, 0.0f, 1.0f, top_v},
        {width, height, 1.0f, bottom_v},
        {0.0f, height, 0.0f, bottom_v},
    }};
    MaskUniforms uniforms{};
    uniforms.value[0] = {static_cast<float>(static_cast<uint32_t>(mask.kind)), mask.values[0],
                         mask.values[0], mask.values[1]};
    uniforms.value[1] = {mask.values[2], mask.values[3], mask.values[4], mask.values[5]};
    uniforms.value[2] = {width, height, 1.0f / width, 1.0f / height};

    nkgpu_image mask_gpu_image = state_->white_image;
    nkgpu_sampler mask_gpu_sampler = state_->white_sampler;
    if (image) {
        auto &prepared = state_->images[image->token];
        if (!upload_texture(*state_, *image, prepared))
            return false;
        mask_gpu_image = prepared.image;
        mask_gpu_sampler = prepared.sampler;
    }
    if (!ensure_mask_pipeline(*state_))
        return false;
    return draw_mesh(*state_, state_->mask_pipeline, vertices, kQuadIndices, &uniforms, sizeof(uniforms),
                     {}, state_->surface_sampler, state_->composite_vertices, found->image, nullptr,
                     0, mask_gpu_image, mask_gpu_sampler);
}

bool UiRendererImpl::compositeImage(ResourceId target_id, float x, float y, float width,
                                    float height, const float transform[6], float opacity,
                                    const std::array<float, 2> &source_uv_extent) {
    if (!valid_composite(*state_, transform, opacity, source_uv_extent))
        return false;
    const auto *found = resolve_target(*state_, target_id);
    if (!found || !found->image.id)
        return fail(*state_, "target was not rendered");
    if (width <= 0.0f)
        width = static_cast<float>(found->width);
    if (height <= 0.0f)
        height = static_cast<float>(found->height);
    nkgpu_sampler sampler = state_->sampler;
    const auto surface = state_->surfaces.find(target_id.value);
    if (surface != state_->surfaces.end()) {
        if (surface->second.filter == SurfaceFilter::Linear)
            sampler = state_->surface_sampler;
        else if (surface->second.filter != SurfaceFilter::Nearest)
            return fail(*state_, "surface filter is unsupported");
    }
    return draw_composite(*state_, x, y, width, height, transform, opacity, {}, found->image,
                          sampler, source_uv_extent, found->width, found->height);
}

bool UiRendererImpl::compositeImage(nk_graphics_image image, float x, float y, float width,
                                    float height, const float transform[6], float opacity,
                                    const std::array<float, 2> &source_uv_extent) {
    if (!valid_composite(*state_, transform, opacity, source_uv_extent) || !image.id)
        return fail(*state_, "invalid graphics-image composite");
    return draw_composite(*state_, x, y, width, height, transform, opacity, {}, image,
                          state_->surface_sampler, source_uv_extent);
}

} // namespace nkui
