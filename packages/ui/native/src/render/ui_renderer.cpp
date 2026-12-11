// UI renderer: construction, device objects and pipelines, custom effect registration, frames and stats.

#include "ui_renderer_internal.h"
#include "ui_shader_tables.h"

#include <cmath>
#include <cstddef>
#include <cstdint>
#include <memory>

namespace nkui {

using namespace ui_renderer_detail;

namespace {

enum class UiShaderKind {
    Solid,
    UiQuad,
    Path,
    AlphaGlyph,
    SdfGlyph,
    ColorGlyph,
    Composite,
    Effect,
    Blur,
    DropShadow,
    Mask,
    SurfaceMesh
};

bool create_shader(UiRendererImpl::State &state, UiShaderKind kind, nkgpu_shader &out_shader) {
    using namespace shader_source;
    const auto create = [&](const auto &table) {
        return gpu_result(state, nkgpu_shader_create_from_table(
                                     state.renderer, table, std::size(table), &out_shader));
    };
    switch (kind) {
    case UiShaderKind::Solid: return create(solid_default_table);
    case UiShaderKind::UiQuad: return create(ui_quad_default_table);
    case UiShaderKind::Path: return create(path_default_table);
    case UiShaderKind::AlphaGlyph: return create(text_alpha_default_table);
    case UiShaderKind::SdfGlyph: return create(text_sdf_default_table);
    case UiShaderKind::ColorGlyph: return create(text_color_default_table);
    case UiShaderKind::Composite: return create(composite_default_table);
    case UiShaderKind::Effect: return create(effect_default_table);
    case UiShaderKind::Blur: return create(blur_default_table);
    case UiShaderKind::DropShadow: return create(drop_shadow_default_table);
    case UiShaderKind::Mask: return create(mask_default_table);
    case UiShaderKind::SurfaceMesh: return create(surface_mesh_default_table);
    }
    return fail(state, "unknown UI shader program");
}

struct VertexAttribute {
    uint32_t location;
    uint32_t offset;
    nkgpu_vertex_format format;
};

struct PipelineOptions {
    const nkgpu_blend_state *blend = nullptr;
    const nkgpu_stencil_state *stencil = nullptr;
    bool depth_stencil = false;
    bool cull = false;
    nkgpu_cull_mode cull_mode = NKGPU_CULLMODE_NONE;
    nkgpu_face_winding winding = NKGPU_FACEWINDING_CCW;
    bool set_color_mask = false;
    nkgpu_color_write_mask color_mask = NKGPU_COLORMASK_RGBA;
};

bool create_pipeline(UiRendererImpl::State &state, nkgpu_shader shader, uint32_t stride,
                     std::initializer_list<VertexAttribute> attributes,
                     const PipelineOptions &options, nkgpu_pipeline &out_pipeline) {
    nkgpu_pipeline_builder builder{};
    if (!gpu_result(state, nkgpu_pipeline_begin(state.renderer, shader, stride, &builder)))
        return false;
    for (const auto &attribute : attributes) {
        if (!gpu_result(state, nkgpu_pipeline_attribute(builder, attribute.location, 0,
                                                        attribute.offset, attribute.format)))
            return false;
    }
    if (!gpu_result(state, nkgpu_pipeline_index_type(builder, NKGPU_INDEXTYPE_UINT32)) ||
        (options.blend && !gpu_result(state, nkgpu_pipeline_blend(builder, options.blend))) ||
        (options.stencil && !gpu_result(state, nkgpu_pipeline_stencil(builder, options.stencil))) ||
        (options.depth_stencil && !gpu_result(state, nkgpu_pipeline_depth_stencil(builder, 1))) ||
        (options.cull && !gpu_result(state, nkgpu_pipeline_cull_mode(builder, options.cull_mode,
                                                                     options.winding))) ||
        (options.set_color_mask &&
         !gpu_result(state, nkgpu_pipeline_color_write_mask(builder, options.color_mask))))
        return false;
    return gpu_result(state, nkgpu_pipeline_end(builder, &out_pipeline));
}

nkgpu_blend_state premultiplied_blend() {
    return {1,
            NKGPU_BLENDFACTOR_ONE,
            NKGPU_BLENDFACTOR_ONE_MINUS_SRC_ALPHA,
            NKGPU_BLENDOP_ADD,
            NKGPU_BLENDFACTOR_ONE,
            NKGPU_BLENDFACTOR_ONE_MINUS_SRC_ALPHA,
            NKGPU_BLENDOP_ADD};
}

const char *custom_fragment_source(nkgpu_backend backend,
                                   const CustomEffectRegistration &registration) {
    if (backend == NKGPU_BACKEND_D3D11)
        return registration.hlsl5_fragment;
    if (backend == NKGPU_BACKEND_METAL)
        return registration.metal_macos_fragment;
    return backend == NKGPU_BACKEND_GLES3 ? registration.glsl300es_fragment
                                          : registration.glsl410_fragment;
}

bool create_custom_effect(UiRendererImpl::State &state,
                          const CustomEffectRegistration &registration, nkgpu_shader &out_shader,
                          nkgpu_pipeline &out_pipeline) {
    if (!registration.registration_id || !registration.name || !registration.name[0] ||
        registration.parameter_components > kCustomEffectParameterComponents ||
        registration.pass_count != 1 || registration.sampling_inputs != 1)
        return fail(state, "invalid custom effect registration");
    for (const float value : registration.ink_overflow)
        if (!std::isfinite(value) || value < 0.0f)
            return fail(state, "invalid custom effect ink overflow");
    const nkgpu_backend backend = nkgpu_query_backend(state.renderer);
    const char *fragment = custom_fragment_source(backend, registration);
    if (!fragment)
        return fail(state, "custom effect shader source is unavailable for this backend");
    auto standard = std::to_array(shader_source::effect_default_table);
    for (auto &entry : standard)
        entry.fragment = fragment;
    if (!gpu_result(state, nkgpu_shader_create_from_table(
                               state.renderer, standard.data(), standard.size(), &out_shader)))
        return false;
    const auto blend = premultiplied_blend();
    PipelineOptions options{};
    options.blend = &blend;
    return create_pipeline(
        state, out_shader, sizeof(TextureVertex),
        {{0, 0, NKGPU_VERTEXFORMAT_FLOAT2}, {1, sizeof(float) * 2, NKGPU_VERTEXFORMAT_FLOAT2}},
        options, out_pipeline);
}

nkgpu_stencil_face_state stencil_face(nkgpu_compare_func compare, nkgpu_stencil_op fail_op,
                                      nkgpu_stencil_op depth_fail_op, nkgpu_stencil_op pass_op) {
    return {compare, fail_op, depth_fail_op, pass_op};
}

} // namespace

UiRendererImpl::UiRendererImpl(nk_surface surface) : UiRendererImpl(surface, nullptr) {}

UiRendererImpl::UiRendererImpl(nk_surface surface, const nk_surface_frame_target *frame_target,
                               const UiStreamBufferConfig &streams)
    : state_(new State) {
    state_->stream_config = streams;
    state_->surface = surface;
    if (!surface) {
        state_->error = "UI renderer requires a NativeKit surface";
        return;
    }
    const nkgpu_result created =
        frame_target
            ? nkgpu_renderer_create_for_frame_target(surface, frame_target, &state_->renderer)
            : nkgpu_renderer_create(surface, &state_->renderer);
    if (!gpu_result(*state_, created))
        return;
    state_->graphics_api = nkgpu_query_graphics_api(state_->renderer);
}

UiRendererImpl::~UiRendererImpl() {
    if (!state_)
        return;
    if (state_->in_frame)
        endFrame();
    if (state_->renderer.id) {
        state_->geometry.reset();
        nkgpu_renderer_destroy(state_->renderer);
    }
    delete state_;
}

bool UiRendererImpl::initialize() {
    if (!state_ || !state_->renderer.id)
        return fail(*state_, "NativeKit GPU renderer creation failed");
    if (state_->initialized)
        return fail(*state_, "UI renderer is already initialized");

    if (!create_shader(*state_, UiShaderKind::Solid, state_->solid_shader) ||
        !create_shader(*state_, UiShaderKind::Path, state_->path_shader) ||
        !create_shader(*state_, UiShaderKind::AlphaGlyph, state_->alpha_glyph_shader) ||
        !create_shader(*state_, UiShaderKind::SdfGlyph, state_->sdf_glyph_shader) ||
        !create_shader(*state_, UiShaderKind::ColorGlyph, state_->color_glyph_shader) ||
        !create_shader(*state_, UiShaderKind::Composite, state_->composite_shader) ||
        !create_shader(*state_, UiShaderKind::Effect, state_->effect_shader) ||
        !create_shader(*state_, UiShaderKind::Blur, state_->blur_shader) ||
        !create_shader(*state_, UiShaderKind::DropShadow, state_->drop_shadow_shader) ||
        !create_shader(*state_, UiShaderKind::UiQuad, state_->ui_quad_shader) ||
        !create_shader(*state_, UiShaderKind::Mask, state_->mask_shader) ||
        !create_shader(*state_, UiShaderKind::SurfaceMesh, state_->surface_mesh_shader))
        return false;

    const auto premultiplied = premultiplied_blend();
    const nkgpu_blend_state glyph_blend{1,
                                        NKGPU_BLENDFACTOR_SRC_ALPHA,
                                        NKGPU_BLENDFACTOR_ONE_MINUS_SRC_ALPHA,
                                        NKGPU_BLENDOP_ADD,
                                        NKGPU_BLENDFACTOR_ONE,
                                        NKGPU_BLENDFACTOR_ONE_MINUS_SRC_ALPHA,
                                        NKGPU_BLENDOP_ADD};
    auto make_stencil = [](nkgpu_stencil_face_state front, nkgpu_stencil_face_state back) {
        nkgpu_stencil_state result{};
        result.enabled = 1;
        result.read_mask = 0xFF;
        result.write_mask = 0xFF;
        result.front = front;
        result.back = back;
        return result;
    };
    const auto keep = stencil_face(NKGPU_COMPAREFUNC_ALWAYS, NKGPU_STENCILOP_KEEP,
                                   NKGPU_STENCILOP_KEEP, NKGPU_STENCILOP_KEEP);
    const auto increment_front = stencil_face(NKGPU_COMPAREFUNC_ALWAYS, NKGPU_STENCILOP_KEEP,
                                              NKGPU_STENCILOP_KEEP, NKGPU_STENCILOP_INCREMENT_WRAP);
    const auto decrement_back = stencil_face(NKGPU_COMPAREFUNC_ALWAYS, NKGPU_STENCILOP_KEEP,
                                             NKGPU_STENCILOP_KEEP, NKGPU_STENCILOP_DECREMENT_WRAP);
    const auto invert = stencil_face(NKGPU_COMPAREFUNC_ALWAYS, NKGPU_STENCILOP_KEEP,
                                     NKGPU_STENCILOP_KEEP, NKGPU_STENCILOP_INVERT);
    const auto zero_cover = stencil_face(NKGPU_COMPAREFUNC_NOT_EQUAL, NKGPU_STENCILOP_ZERO,
                                         NKGPU_STENCILOP_ZERO, NKGPU_STENCILOP_ZERO);
    const auto equal_keep = stencil_face(NKGPU_COMPAREFUNC_EQUAL, NKGPU_STENCILOP_KEEP,
                                         NKGPU_STENCILOP_KEEP, NKGPU_STENCILOP_KEEP);
    const auto fill_stencil = make_stencil(increment_front, decrement_back);
    const auto even_odd_stencil = make_stencil(invert, invert);
    const auto cover_stencil = make_stencil(zero_cover, zero_cover);
    const auto fringe_stencil = make_stencil(equal_keep, equal_keep);

    PipelineOptions color_options{};
    color_options.blend = &premultiplied;
    PipelineOptions stencil_options{};
    stencil_options.stencil = &fill_stencil;
    stencil_options.set_color_mask = true;
    stencil_options.color_mask = NKGPU_COLORMASK_NONE;
    PipelineOptions even_odd_options = stencil_options;
    even_odd_options.stencil = &even_odd_stencil;
    PipelineOptions cover_options{};
    cover_options.blend = &premultiplied;
    cover_options.stencil = &cover_stencil;
    PipelineOptions fringe_options{};
    fringe_options.blend = &premultiplied;
    fringe_options.stencil = &fringe_stencil;
    PipelineOptions glyph_options{};
    glyph_options.blend = &glyph_blend;
    PipelineOptions surface_options{};
    surface_options.depth_stencil = true;
    surface_options.cull = true;
    surface_options.cull_mode = NKGPU_CULLMODE_BACK;
    surface_options.winding = NKGPU_FACEWINDING_CCW;

    if (!create_pipeline(*state_, state_->solid_shader, sizeof(SolidVertex),
                         {{0, offsetof(SolidVertex, x), NKGPU_VERTEXFORMAT_FLOAT2}}, color_options,
                         state_->solid_pipeline) ||
        !create_pipeline(*state_, state_->solid_shader, sizeof(SolidVertex),
                         {{0, offsetof(SolidVertex, x), NKGPU_VERTEXFORMAT_FLOAT2}}, PipelineOptions{},
                         state_->clear_pipeline) ||
        !create_pipeline(*state_, state_->solid_shader, sizeof(SolidVertex),
                         {{0, offsetof(SolidVertex, x), NKGPU_VERTEXFORMAT_FLOAT2}},
                         stencil_options, state_->fill_stencil_pipeline) ||
        !create_pipeline(*state_, state_->solid_shader, sizeof(SolidVertex),
                         {{0, offsetof(SolidVertex, x), NKGPU_VERTEXFORMAT_FLOAT2}},
                         even_odd_options, state_->fill_stencil_even_odd_pipeline) ||
        !create_pipeline(*state_, state_->solid_shader, sizeof(SolidVertex),
                         {{0, offsetof(SolidVertex, x), NKGPU_VERTEXFORMAT_FLOAT2}}, cover_options,
                         state_->fill_cover_pipeline) ||
        !create_pipeline(*state_, state_->path_shader, sizeof(PathVertex),
                         {{0, offsetof(PathVertex, x), NKGPU_VERTEXFORMAT_FLOAT2},
                          {1, offsetof(PathVertex, u), NKGPU_VERTEXFORMAT_FLOAT2}},
                         color_options, state_->path_pipeline) ||
        !create_pipeline(*state_, state_->path_shader, sizeof(PathVertex),
                         {{0, offsetof(PathVertex, x), NKGPU_VERTEXFORMAT_FLOAT2},
                          {1, offsetof(PathVertex, u), NKGPU_VERTEXFORMAT_FLOAT2}},
                         cover_options, state_->path_cover_pipeline) ||
        !create_pipeline(*state_, state_->path_shader, sizeof(PathVertex),
                         {{0, offsetof(PathVertex, x), NKGPU_VERTEXFORMAT_FLOAT2},
                          {1, offsetof(PathVertex, u), NKGPU_VERTEXFORMAT_FLOAT2}},
                         fringe_options, state_->path_fringe_pipeline) ||
        !create_pipeline(*state_, state_->alpha_glyph_shader, sizeof(GlyphVertex),
                         {{0, offsetof(GlyphVertex, x), NKGPU_VERTEXFORMAT_FLOAT2},
                          {1, offsetof(GlyphVertex, u), NKGPU_VERTEXFORMAT_FLOAT2},
                          {2, offsetof(GlyphVertex, red), NKGPU_VERTEXFORMAT_UBYTE4N}},
                         glyph_options, state_->alpha_glyph_pipeline) ||
        !create_pipeline(*state_, state_->sdf_glyph_shader, sizeof(GlyphVertex),
                         {{0, offsetof(GlyphVertex, x), NKGPU_VERTEXFORMAT_FLOAT2},
                          {1, offsetof(GlyphVertex, u), NKGPU_VERTEXFORMAT_FLOAT2},
                          {2, offsetof(GlyphVertex, red), NKGPU_VERTEXFORMAT_UBYTE4N}},
                         glyph_options, state_->sdf_glyph_pipeline) ||
        !create_pipeline(*state_, state_->color_glyph_shader, sizeof(GlyphVertex),
                         {{0, offsetof(GlyphVertex, x), NKGPU_VERTEXFORMAT_FLOAT2},
                          {1, offsetof(GlyphVertex, u), NKGPU_VERTEXFORMAT_FLOAT2},
                          {2, offsetof(GlyphVertex, red), NKGPU_VERTEXFORMAT_UBYTE4N}},
                         color_options, state_->color_glyph_pipeline) ||
        !create_pipeline(*state_, state_->composite_shader, sizeof(TextureVertex),
                         {{0, offsetof(TextureVertex, x), NKGPU_VERTEXFORMAT_FLOAT2},
                          {1, offsetof(TextureVertex, u), NKGPU_VERTEXFORMAT_FLOAT2}},
                         color_options, state_->composite_pipeline) ||
        !create_pipeline(*state_, state_->effect_shader, sizeof(TextureVertex),
                         {{0, offsetof(TextureVertex, x), NKGPU_VERTEXFORMAT_FLOAT2},
                          {1, offsetof(TextureVertex, u), NKGPU_VERTEXFORMAT_FLOAT2}},
                         color_options, state_->effect_pipeline) ||
        !create_pipeline(*state_, state_->blur_shader, sizeof(TextureVertex),
                         {{0, offsetof(TextureVertex, x), NKGPU_VERTEXFORMAT_FLOAT2},
                          {1, offsetof(TextureVertex, u), NKGPU_VERTEXFORMAT_FLOAT2}},
                         color_options, state_->blur_pipeline) ||
        !create_pipeline(*state_, state_->drop_shadow_shader, sizeof(TextureVertex),
                         {{0, offsetof(TextureVertex, x), NKGPU_VERTEXFORMAT_FLOAT2},
                          {1, offsetof(TextureVertex, u), NKGPU_VERTEXFORMAT_FLOAT2}},
                         color_options, state_->drop_shadow_pipeline) ||
        !create_pipeline(*state_, state_->ui_quad_shader, sizeof(QuadVertex),
                         {{0, offsetof(QuadVertex, x), NKGPU_VERTEXFORMAT_FLOAT2},
                          {1, offsetof(QuadVertex, u), NKGPU_VERTEXFORMAT_FLOAT2},
                          {2, offsetof(QuadVertex, color), NKGPU_VERTEXFORMAT_FLOAT4},
                          {3, offsetof(QuadVertex, params), NKGPU_VERTEXFORMAT_FLOAT4},
                          {4, offsetof(QuadVertex, shape), NKGPU_VERTEXFORMAT_FLOAT4},
                          {5, offsetof(QuadVertex, radii), NKGPU_VERTEXFORMAT_FLOAT4}},
                         color_options, state_->ui_quad_pipeline) ||
        !create_pipeline(*state_, state_->mask_shader, sizeof(TextureVertex),
                         {{0, offsetof(TextureVertex, x), NKGPU_VERTEXFORMAT_FLOAT2},
                          {1, offsetof(TextureVertex, u), NKGPU_VERTEXFORMAT_FLOAT2}},
                         color_options, state_->mask_pipeline) ||
        !create_pipeline(*state_, state_->surface_mesh_shader, sizeof(SurfaceMeshVertex),
                         {{0, offsetof(SurfaceMeshVertex, x), NKGPU_VERTEXFORMAT_FLOAT3},
                          {1, offsetof(SurfaceMeshVertex, red), NKGPU_VERTEXFORMAT_UBYTE4N}},
                         surface_options, state_->surface_mesh_pipeline))
        return false;

    const auto nearest = NKGPU_FILTER_NEAREST;
    const auto linear = NKGPU_FILTER_LINEAR;
    const auto clamp = NKGPU_WRAP_CLAMP_TO_EDGE;
    if (!gpu_result(*state_, nkgpu_sampler_create(state_->renderer, nearest, nearest, clamp, clamp,
                                                  &state_->sampler)) ||
        !gpu_result(*state_, nkgpu_sampler_create(state_->renderer, linear, linear, clamp, clamp,
                                                  &state_->glyph_sampler)) ||
        !gpu_result(*state_, nkgpu_sampler_create(state_->renderer, linear, linear, clamp, clamp,
                                                  &state_->surface_sampler)) ||
        !gpu_result(*state_, nkgpu_sampler_create(state_->renderer, nearest, nearest, clamp, clamp,
                                                  &state_->white_sampler)))
        return false;
    const std::array<uint8_t, 4> white{255, 255, 255, 255};
    if (!gpu_result(*state_,
                    nkgpu_image_create(state_->renderer, 1, 1, NKGPU_IMAGEFORMAT_RGBA8,
                                       white.data(), white.size(), 0, &state_->white_image)))
        return false;
    const auto &config = state_->stream_config;
    const uint64_t initial_bytes = uint64_t{config.vertex_page_bytes} * 2 +
        uint64_t{config.small_vertex_page_bytes} * 2 + config.index_page_bytes;
    const auto valid_page = [](uint32_t bytes) {
        return bytes && !(bytes & 3) && bytes <= uint32_t{INT32_MAX};
    };
    if (!valid_page(config.vertex_page_bytes) || !valid_page(config.small_vertex_page_bytes) ||
        !valid_page(config.index_page_bytes) || initial_bytes > config.memory_budget_bytes)
        return fail(*state_, "invalid UI stream buffer configuration");
    const auto create_stream = [this](size_t index, uint32_t size, nkgpu_buffer_usage usage,
                                      nkgpu_buffer &buffer) {
        if (!gpu_result(*state_, nkgpu_buffer_create_stream(state_->renderer, size, usage, &buffer)))
            return false;
        auto &pool = state_->streams[index];
        pool.usage = usage;
        pool.page_bytes = size;
        pool.pages.push_back(buffer);
        state_->stream_bytes += size;
        return true;
    };
    if (!create_stream(0, config.vertex_page_bytes, NKGPU_BUFFER_VERTEX, state_->solid_vertices) ||
        !create_stream(1, config.vertex_page_bytes, NKGPU_BUFFER_VERTEX, state_->glyph_vertices) ||
        !create_stream(2, config.small_vertex_page_bytes, NKGPU_BUFFER_VERTEX, state_->composite_vertices) ||
        !create_stream(3, config.small_vertex_page_bytes, NKGPU_BUFFER_VERTEX, state_->surface_mesh_vertices) ||
        !create_stream(4, config.index_page_bytes, NKGPU_BUFFER_INDEX, state_->indices))
        return false;
    state_->stats.gpu_resources = 38;
    state_->initialized = true;
    return true;
}

nkgpu_renderer UiRendererImpl::gpuRenderer() const {
    return state_ ? state_->renderer : nkgpu_renderer{};
}

bool UiRendererImpl::valid() const {
    return state_ && state_->initialized && !lost();
}

bool UiRendererImpl::lost() const {
    if (!state_ || !state_->renderer.id)
        return false;
    nkgpu_renderer_state renderer_state = NKGPU_RENDERER_READY;
    return nkgpu_renderer_get_state(state_->renderer, &renderer_state) == NKGPU_OK &&
           renderer_state == NKGPU_RENDERER_LOST;
}

bool UiRendererImpl::encodePassCommands() {
    if (!state_ || !state_->in_frame || state_->in_pass || state_->recording)
        return state_ ? fail(*state_, "pass encoding requires an immediate frame between passes") : false;
    state_->encoding_pass = true;
    return true;
}

bool UiRendererImpl::beginFrame(bool record, const nk_surface_frame_target *frame_target) {
    if (!valid() || state_->in_frame)
        return fail(*state_, "invalid UI frame state");
    state_->resource_limited = false;
    state_->error.clear();
    for (auto &pool : state_->streams) {
        pool.cursor = 0;
        pool.cursor_known = false;
    }
    recycle_transient_targets(*state_);
    state_->target_aliases.clear();
    ++state_->frame_serial;
    if (!state_->frame_serial)
        ++state_->frame_serial;
    for (auto &pass : state_->prepared_passes) pass.prepared = false;
    state_->recording = record;
    state_->encoding_pass = false;
    state_->has_frame_target = frame_target != nullptr;
    if (frame_target)
        state_->frame_target = *frame_target;
    else
        state_->frame_target = {};
    state_->record_commands.clear();
    if (record) {
        if (!gpu_result(*state_, nkgpu_batch_begin(state_->renderer, &state_->batch))) {
            state_->recording = false;
            return false;
        }
        ++state_->stats.recorded_frames;
    } else if (!gpu_result(*state_, frame_target ? nkgpu_frame_begin_with_target(state_->renderer,
                                                                                 frame_target)
                                                 : nkgpu_frame_begin(state_->renderer))) {
        state_->recording = false;
        return false;
    }
    state_->in_frame = true;
    state_->in_pass = false;
    return true;
}

bool UiRendererImpl::registerCustomEffect(const CustomEffectRegistration &registration) {
    if (!state_->initialized)
        return fail(*state_, "custom effects require an initialized UI renderer");
    if (!registration.registration_id || !registration.name ||
        state_->custom_effects.find(registration.registration_id) != state_->custom_effects.end())
        return fail(*state_, "custom effect registration ID is invalid or already registered");
    State::CustomEffect implementation{};
    implementation.registration_id = registration.registration_id;
    implementation.parameter_components = registration.parameter_components;
    implementation.pass_count = registration.pass_count;
    implementation.sampling_inputs = registration.sampling_inputs;
    implementation.ink_overflow = registration.ink_overflow;
    if (!create_custom_effect(*state_, registration, implementation.shader,
                              implementation.pipeline))
        return false;
    state_->custom_effects.emplace(registration.registration_id, implementation);
    return true;
}

bool UiRendererImpl::endFrame() {
    if (!state_ || !state_->in_frame)
        return true;
    if (state_->in_pass && !endPass())
        return false;
    state_->encoding_pass = false;
    if (state_->recording) {
        const bool sealed = gpu_result(*state_, nkgpu_batch_seal(state_->batch));
        const bool submitted =
            sealed &&
            gpu_result(*state_, nkgpu_batch_submit(state_->renderer, state_->batch,
                                                   state_->has_frame_target ? &state_->frame_target
                                                                            : nullptr));
        /* The batch is always released, including after a failed submission. */
        nkgpu_batch_destroy(state_->batch);
        state_->batch = {};
        state_->record_commands.clear();
        state_->recording = false;
        state_->has_frame_target = false;
        state_->in_frame = false;
        trim_image_cache(*state_);
        trim_atlas_cache(*state_);
        trim_surfaces(*state_);
        trim_depth_scratch(*state_);
        return sealed && submitted;
    }
    if (!gpu_result(*state_, nkgpu_end_frame_deferred_present(state_->renderer)))
        return false;
    state_->in_frame = false;
    state_->has_frame_target = false;
    trim_image_cache(*state_);
    trim_atlas_cache(*state_);
    trim_surfaces(*state_);
    trim_depth_scratch(*state_);
    return true;
}

void UiRendererImpl::abortFrame() {
    if (!state_ || !state_->in_frame)
        return;
    if (state_->batch.id) nkgpu_batch_destroy(state_->batch);
    state_->batch = {};
    state_->record_commands.clear();
    nkgpu_frame_abort(state_->renderer);
    state_->recording = false;
    state_->encoding_pass = false;
    state_->in_pass = false;
    state_->in_frame = false;
    state_->has_frame_target = false;
    // Cached passes inserted during this frame may never have executed.
    for (auto *cache : {&state_->effect_cache, &state_->raster_cache}) {
        for (auto it = cache->begin(); it != cache->end();) {
            if (it->second.last_used_frame == state_->frame_serial) {
                destroy_cached_effect(*state_, it->second);
                it = cache->erase(it);
            } else ++it;
        }
    }
    state_->target_aliases.clear();
    for (auto &[id, surface] : state_->surfaces) surface.generation = 0;
}

bool UiRendererImpl::resourceLimited() const { return state_ && state_->resource_limited; }

UiRendererStats UiRendererImpl::stats() const {
    if (!state_)
        return {};
    UiRendererStats stats = state_->stats;
    stats.atlas_pages = state_->atlases.size();
    stats.atlas_bytes = 0;
    for (const auto &[key, atlas] : state_->atlases) {
        (void)key;
        stats.atlas_bytes += atlas.pixels.size();
    }
    stats.transient_target_pool_hits = state_->transient_target_pool_hits;
    stats.transient_target_pool_misses = state_->transient_target_pool_misses;
    stats.transient_target_pool_count = pooled_transient_target_count(*state_);
    stats.transient_target_pool_bytes = pooled_transient_target_bytes(*state_);
    stats.effect_cache_hits = state_->effect_cache_hits;
    stats.effect_cache_misses = state_->effect_cache_misses;
    stats.effect_cache_entries = state_->effect_cache.size();
    stats.effect_cache_bytes = cached_effect_bytes(*state_);
    stats.raster_cache_hits = state_->raster_cache_hits;
    stats.raster_cache_misses = state_->raster_cache_misses;
    stats.raster_cache_entries = state_->raster_cache.size();
    stats.surface_targets_live = state_->surfaces.size();
    stats.raster_cache_bytes = cached_raster_bytes(*state_);
    stats.cache_resources = cache_resources(*state_);
    if (state_->renderer.id) {
        nkgpu_renderer_stats gpu{};
        if (nkgpu_renderer_get_stats(state_->renderer, &gpu) == NKGPU_OK) {
            stats.gpu = {gpu.frames,
                         gpu.passes,
                         gpu.draw_calls,
                         gpu.buffers_live,
                         gpu.images_live,
                         gpu.samplers_live,
                         gpu.shaders_live,
                         gpu.pipelines_live,
                         gpu.render_targets_live,
                         gpu.buffer_bytes,
                         gpu.image_bytes,
                         gpu.render_target_bytes,
                         gpu.upload_bytes,
                         gpu.resource_creations,
                         gpu.resource_destructions,
                         gpu.surface_recreations,
                         gpu.device_losses,
                         gpu.failed_allocations};
        }
    }
    return stats;
}

const char *UiRendererImpl::lastError() const {
    return state_ ? state_->error.c_str() : "UI renderer is unavailable";
}

std::unique_ptr<UiRenderer> create_ui_renderer(nk_surface surface) {
    if (!surface)
        return nullptr;
    return std::make_unique<UiRendererImpl>(surface);
}

std::unique_ptr<UiRenderer> create_ui_renderer(nk_surface surface,
                                               const nk_surface_frame_target *frame_target) {
    if (!surface)
        return nullptr;
    return std::make_unique<UiRendererImpl>(surface, frame_target);
}

std::unique_ptr<UiRenderer> create_ui_renderer(nk_surface surface,
    const nk_surface_frame_target *frame_target, const UiStreamBufferConfig &streams) {
    if (!surface) return nullptr;
    return std::make_unique<UiRendererImpl>(surface, frame_target, streams);
}

} // namespace nkui
