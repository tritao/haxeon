#include "ui_renderer.h"
#include "render/render_cost.h"
#include "render/retained_geometry.h"
#include "render/command_state.h"
#include "compositor/render_plan.h"
#include "render/frame_resources.h"
#include <bit>

#include "frame_resources.h"
#include "prepare/text_raster.h"
#include "ui_shader_tables.h"

#include "adapter_internal.h"
#include "nativekit_gpu.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstring>
#include <iterator>
#include <limits>
#include <span>
#include <string>
#include <type_traits>
#include <unordered_map>
#include <vector>

namespace nkui {

class UiRendererImpl final : public UiRenderer {
  public:
    explicit UiRendererImpl(nk_surface surface);
    UiRendererImpl(nk_surface surface, const nk_surface_frame_target *frame_target,
                   const UiStreamBufferConfig &streams = {});
    ~UiRendererImpl() override;
    bool initialize() override;
    bool valid() const override;
    bool lost() const override;
    nkgpu_renderer gpuRenderer() const override;
    bool beginFrame(bool record, const nk_surface_frame_target *frame_target) override;
    bool encodePassCommands() override;
    bool prepareCommands(const RenderPlan &, const FrameResources &, int, int) override;
    bool preparedPass(std::size_t) const override;
    bool drawPreparedPass(std::size_t, const PreparedCommandDraw &) override;
    std::array<uint64_t, 3> geometryCacheStats() const override;
    bool beginWindowPass(int width, int height, bool clear) override;
    bool beginTargetPass(ResourceId target, int width, int height, bool load_existing) override;
    bool beginEffectPass(ResourceId target, uint64_t cache_key, int width, int height,
                         bool &cache_hit) override;
    bool beginRasterPass(ResourceId target, uint64_t cache_key, int width, int height,
                         bool &cache_hit) override;
    bool beginSurfacePass(ResourceId target, const SurfaceDescriptor &description,
                          bool load_existing) override;
    bool drawSurfaceMesh(const SurfaceMeshView &mesh) override;
    bool surfaceHasContent(ResourceId target) const override;
    bool surfaceIsCurrent(ResourceId target, uint32_t generation,
                          const SurfaceDescriptor &description) const override;
    void markSurfaceCurrent(ResourceId target, uint32_t generation,
                            const SurfaceDescriptor &description,
                            std::weak_ptr<const void> owner) override;
    bool setScissor(bool enabled, float x, float y, float width, float height) override;
    bool drawPath(const PreparedPathData &path, uint32_t operation_index, float opacity) override;
    bool drawPath(const PreparedPathData &path, uint32_t operation_index, const float transform[6],
                  float opacity) override;
    bool drawImage(const PreparedTexture &image, float x, float y, float width, float height,
                   const float transform[6], float opacity) override;
    bool drawBoxShadow(float x, float y, float width, float height, const float transform[6],
                       float opacity, const BoxShadowDescriptor &shadow) override;
    bool drawRectBorder(float x, float y, float width, float height, const float transform[6],
                        float opacity, const RectBorderDescriptor &border) override;
    bool uploadAtlases(TextEngine &engine, bool include_clean) override;
    bool drawGlyphs(const PreparedGlyphs &glyphs, float opacity) override;
    bool drawGlyphs(const PreparedGlyphs &glyphs, const float transform[6], float origin_x,
                    float origin_y, float opacity) override;
    bool compositeImage(ResourceId target, float x, float y, float width, float height,
                        const float transform[6], float opacity,
                        const std::array<float, 2> &source_uv_extent) override;
    bool compositeImage(nk_graphics_image image, float x, float y, float width, float height,
                        const float transform[6], float opacity,
                        const std::array<float, 2> &source_uv_extent) override;
    bool applyEffect(ResourceId source, const EffectDescriptor &effect) override;
    bool applyEffectRegion(ResourceId source, const EffectDescriptor &effect, float x, float y,
                           float width, float height) override;
    bool applyCustomEffect(ResourceId source, const CustomEffectDescriptor &effect) override;
    bool applyCustomEffectRegion(ResourceId source, const CustomEffectDescriptor &effect, float x,
                                 float y, float width, float height) override;
    bool registerCustomEffect(const CustomEffectRegistration &registration) override;
    bool applyMask(ResourceId source, const MaskDescriptor &mask,
                   const PreparedTexture *image) override;
    bool endPass() override;
    bool endFrame() override;
    void abortFrame() override;
    bool resourceLimited() const override;
    UiRendererStats stats() const override;
    const char *lastError() const override;

    struct State;

  private:
    State *state_ = nullptr;
};

struct UiRendererImpl::State {
    struct AtlasImage {
        nkgpu_image image{};
        int width = 0;
        int height = 0;
        AtlasTextureFormat format = AtlasTextureFormat::R8Mask;
        uint8_t bytes_per_pixel = 0;
        uint32_t generation = 0;
        std::weak_ptr<const void> owner;
        std::vector<uint8_t> pixels;
    };

    struct Target {
        nkgpu_image color{};
        nk_graphics_image image{};
        int width = 0;
        int height = 0;
    };

    struct TargetPoolKey {
        int width = 0;
        int height = 0;

        bool operator==(const TargetPoolKey &other) const {
            return width == other.width && height == other.height;
        }
    };

    struct TargetPoolKeyHash {
        size_t operator()(const TargetPoolKey &key) const {
            const auto width = static_cast<size_t>(static_cast<uint32_t>(key.width));
            const auto height = static_cast<size_t>(static_cast<uint32_t>(key.height));
            return (width * size_t{0x9E3779B1u}) ^ (height + (width << 6) + (width >> 2));
        }
    };

    /* A depth-stencil image of one extent, shared by every target of that extent. */
    struct DepthScratch {
        nkgpu_image image{};
        uint64_t last_used_frame = 0;
    };

    struct EffectCacheEntry {
        Target target;
        uint64_t last_used_frame = 0;
    };

    struct TargetAlias {
        bool raster = false;
        uint64_t key = 0;
    };

    struct SurfaceState {
        uint32_t generation = 0;
        int width = 0;
        int height = 0;
        SurfacePixelFormat format = SurfacePixelFormat::Rgba8;
        SurfaceAlphaMode alpha = SurfaceAlphaMode::Premultiplied;
        SurfaceFilter filter = SurfaceFilter::Nearest;
        SurfaceColorSpace color_space = SurfaceColorSpace::Linear;
        /* The surface resource's lifetime, when its producer was bound with one. */
        std::weak_ptr<const void> owner;
        bool owned = false;
    };

    struct PaintImage {
        nkgpu_image image{};
        nkgpu_sampler sampler{};
        uint32_t generation = 0;
        uint64_t last_used_frame = 0;
        uint64_t bytes = 0;
        PreparedTextureType type = PreparedTextureType::Rgba;
        PreparedImageFlags flags = PreparedImageFlags::None;
    };

    struct CustomEffect {
        uint32_t registration_id = 0;
        uint32_t parameter_components = 0;
        uint32_t pass_count = 1;
        uint32_t sampling_inputs = 1;
        std::array<float, 4> ink_overflow{};
        nkgpu_shader shader{};
        nkgpu_pipeline pipeline{};
    };

    std::unique_ptr<RetainedGeometry> geometry;
    /*
     * A kept mesh as a batch draws it (ADR 0010, sections 6 and 7): its bindings, its interned uniforms, where its
     * vertices and indices are, its scissor and the shift it is drawn with. `generic`, when not negative, names instead
     * a command of its run that is drawn directly.
     */
    struct DrawMesh {
        nkgpu_pipeline pipeline{};
        nkgpu_sampler sampler{};
        nkgpu_image image{};
        std::size_t vertex_page = 0, index_page = 0;
        uint32_t vertex_offset = 0, index_offset = 0, stride = 0, count = 0;
        const uint32_t *indices = nullptr;
        uint32_t vertex_block = 0, fragment_block = 0;
        bool placed = false;
        std::array<int32_t, 5> scissor{};
        std::array<float, 2> shift{};
        /* Which version of which kept mesh it is: the entry's serial and the mesh's place in it. */
        uint64_t identity = 0;
        int32_t generic = -1;
    };
    /*
     * What a run draws, kept with the run's item (ADR 0010, section 7): a run's commands never change, so what it
     * draws holds while the pass's size, the part of its anchor's offset within a pixel and the atlas images do. Its
     * meshes are held, so none is evicted under it.
     */
    struct KeptRun {
        bool valid = false;
        std::array<float, 2> within{};
        /* Per command, its kept mesh entry (null for one drawn directly) and the entry's version. */
        std::vector<RetainedGeometry::Entry *> entries;
        std::vector<uint64_t> serials;
        /* What it draws in order, shifted beyond its anchor's whole pixels. */
        std::vector<DrawMesh> meshes;
    };
    /* An item of a prepared pass: its run, or none for the pass's own commands, and what the run draws. */
    struct ItemRecord {
        std::shared_ptr<const RenderRun> run;
        KeptRun kept;
    };
    /* Meshes drawn as one: from the one mesh's own indices, from indices kept in a page, or from indices streamed. */
    struct Batch {
        DrawMesh head;
        uint32_t count = 0;
        std::vector<uint32_t> streamed;
    };
    /* A step of a prepared pass: a batch, or a command drawn directly. */
    struct Step {
        uint32_t batch = UINT32_MAX;
        const RenderCommand *command = nullptr;
        std::array<float, 2> offset{};
        uint32_t command_index = 0;
    };
    struct PreparedPass {
        bool prepared = false;
        std::vector<Step> steps;
        std::vector<Batch> batches;
        /* Its items as last prepared: the revision the plan gave them, with what they were made for. */
        uint64_t revision = 0;
        int width = 0, height = 0;
        uint64_t atlas_epoch = 0;
        std::vector<ItemRecord> records;
    };
    std::vector<PreparedPass> prepared_passes;
    /*
     * The batches of more than one mesh drawn in recent frames, by a hash of the meshes they join: one drawn the frame
     * before is given indices kept in a page, so drawing it again uploads nothing.
     */
    struct KeptBatch {
        std::vector<uint64_t> meshes;
        RetainedGeometry::Range range{};
        bool stored = false;
        uint64_t used = 0;
    };
    std::unordered_map<uint64_t, KeptBatch> kept_batches;
    /* Scratch kept across frames for gathering batches. */
    struct BatchLink {
        uint64_t identity;
        uint32_t base, count;
        const uint32_t *indices;
    };
    std::vector<BatchLink> batch_links;
    std::vector<uint64_t> batch_identities;
    std::vector<uint32_t> batch_indices;
    std::vector<DrawMesh> draw_scratch;
    std::vector<ItemRecord> next_records;
    std::vector<DrawMesh> batch_members;
    std::vector<uint8_t> placed_uniforms;
    std::vector<GeometryMesh> *preparing = nullptr;
    int prepare_width = 0, prepare_height = 0;
    AtlasTextureKey prepare_atlas{};

    nkgpu_renderer renderer{};
    nkgpu_shader solid_shader{};
    nkgpu_shader path_shader{};
    nkgpu_shader alpha_glyph_shader{};
    nkgpu_shader sdf_glyph_shader{};
    nkgpu_shader color_glyph_shader{};
    nkgpu_shader composite_shader{};
    nkgpu_shader effect_shader{};
    nkgpu_shader blur_shader{};
    nkgpu_shader drop_shadow_shader{};
    nkgpu_shader box_shadow_shader{};
    nkgpu_shader mask_shader{};
    nkgpu_shader surface_mesh_shader{};
    nkgpu_pipeline solid_pipeline{};
    nkgpu_pipeline fill_stencil_pipeline{};
    nkgpu_pipeline fill_stencil_even_odd_pipeline{};
    nkgpu_pipeline fill_cover_pipeline{};
    nkgpu_pipeline path_pipeline{};
    nkgpu_pipeline path_cover_pipeline{};
    nkgpu_pipeline path_fringe_pipeline{};
    nkgpu_pipeline alpha_glyph_pipeline{};
    nkgpu_pipeline sdf_glyph_pipeline{};
    nkgpu_pipeline color_glyph_pipeline{};
    nkgpu_pipeline composite_pipeline{};
    nkgpu_pipeline effect_pipeline{};
    nkgpu_pipeline blur_pipeline{};
    nkgpu_pipeline drop_shadow_pipeline{};
    nkgpu_pipeline box_shadow_pipeline{};
    nkgpu_pipeline mask_pipeline{};
    nkgpu_pipeline surface_mesh_pipeline{};
    nkgpu_sampler sampler{};
    nkgpu_sampler glyph_sampler{};
    nkgpu_sampler surface_sampler{};
    nkgpu_sampler white_sampler{};
    nkgpu_image white_image{};
    nkgpu_buffer solid_vertices{};
    nkgpu_buffer glyph_vertices{};
    nkgpu_buffer composite_vertices{};
    nkgpu_buffer surface_mesh_vertices{};
    nkgpu_buffer indices{};
    struct StreamPool {
        nkgpu_buffer_usage usage = NKGPU_BUFFER_VERTEX;
        uint32_t page_bytes = 0;
        size_t cursor = 0;
        /** Free bytes of the cursor page, once queried this frame; appends only advance it. */
        uint64_t cursor_remaining = 0;
        bool cursor_known = false;
        std::vector<nkgpu_buffer> pages;
    };
    std::array<StreamPool, 5> streams;
    UiStreamBufferConfig stream_config{};
    uint64_t stream_bytes = 0;
    bool resource_limited = false;
    std::unordered_map<AtlasTextureKey, AtlasImage, AtlasTextureKeyHash> atlases;
    /* Moves whenever an atlas image comes or goes, so what was looked up in `atlases` before is known to be stale. */
    uint64_t atlas_epoch = 1;
    std::unordered_map<uint32_t, Target> targets;
    /*
     * Depth and stencil contents never outlive a pass (begin_target_pass clears and discards them), so targets keep only
     * their color image and borrow depth by extent.
     */
    std::unordered_map<TargetPoolKey, DepthScratch, TargetPoolKeyHash> depth_scratch;
    std::unordered_map<TargetPoolKey, std::vector<Target>, TargetPoolKeyHash> transient_target_pool;
    uint64_t transient_target_pool_hits = 0;
    uint64_t transient_target_pool_misses = 0;
    std::unordered_map<uint64_t, EffectCacheEntry> effect_cache;
    std::unordered_map<uint64_t, EffectCacheEntry> raster_cache;
    std::unordered_map<uint32_t, TargetAlias> target_aliases;
    uint64_t effect_cache_hits = 0;
    uint64_t effect_cache_misses = 0;
    uint64_t raster_cache_hits = 0;
    uint64_t raster_cache_misses = 0;
    uint64_t frame_serial = 0;
    std::unordered_map<uint32_t, SurfaceState> surfaces;
    std::unordered_map<const PreparedPathData *, std::unordered_map<PreparedImageToken, PaintImage>>
        paint_images;
    std::unordered_map<uint32_t, PaintImage> images;
    std::unordered_map<uint32_t, CustomEffect> custom_effects;
    std::unordered_map<const TextEngine *, TextEngineStats> text_stats;
    UiRendererStats stats{};
    std::string error;
    nk_surface surface = 0;
    nk_graphics_api graphics_api = 0;
    nk_graphics_device device_identity{};
    int width = 0;
    int height = 0;
    bool initialized = false;
    bool in_frame = false;
    bool in_pass = false;
    /* The scissor last emitted in this pass, so an equal one is not emitted again between batches. */
    bool scissor_known = false;
    std::array<int32_t, 5> scissor{};
    /* Sealed-submission recording for the frame in progress. */
    nkgpu_batch batch{};
    bool recording = false;
    bool encoding_pass = false;
    std::vector<uint8_t> record_commands;
    nk_surface_frame_target frame_target{};
    bool has_frame_target = false;
};

namespace {

struct TextureVertex {
    float x;
    float y;
    float u;
    float v;
};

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

struct BoxShadowUniforms {
    std::array<float, 4> value[4];
};

static_assert(sizeof(BoxShadowUniforms) == sizeof(float) * 16);

struct MaskUniforms {
    std::array<float, 4> value[3];
};

static_assert(sizeof(MaskUniforms) == sizeof(float) * 12);

struct SolidVertex {
    float x;
    float y;
};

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

struct PathVertex {
    float x;
    float y;
    float u;
    float v;
};

struct PathMesh {
    std::vector<PathVertex> vertices;
    std::vector<uint32_t> indices;
};

bool fail(UiRendererImpl::State &state, const char *message) {
    state.error = message;
    return false;
}

bool gpu_result(UiRendererImpl::State &state, nkgpu_result result) {
    if (result == NKGPU_OK)
        return true;
    state.error = nkgpu_last_error();
    if (state.error.empty())
        state.error = "NativeKit GPU operation failed";
    return false;
}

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

/*
 * Command emission. A recorded frame collects packed command records in place
 * of applying them, and nkgpu_batch_append_command() validates and retains
 * every record when the pass closes. Nothing here touches GPU state, which is
 * what lets a frame be recorded while resources are still created eagerly.
 */
// Grows the stream once per record and returns its bytes for the caller to fill.
uint8_t *append_bytes(std::vector<uint8_t> &bytes, std::size_t size) {
    const std::size_t offset = bytes.size();
    bytes.resize(offset + size);
    return bytes.data() + offset;
}

uint8_t *write_u32(uint8_t *out, uint32_t value) {
    std::memcpy(out, &value, sizeof(value));
    return out + sizeof(value);
}

void append_record(std::vector<uint8_t> &bytes, uint32_t opcode,
                   std::initializer_list<uint32_t> payload) {
    const auto size = static_cast<uint32_t>(8 + payload.size() * sizeof(uint32_t));
    uint8_t *out = write_u32(write_u32(append_bytes(bytes, size), opcode), size);
    for (const uint32_t word : payload)
        out = write_u32(out, word);
}

std::vector<uint8_t> &command_bytes(UiRendererImpl::State &state) { return state.record_commands; }

bool emit_pipeline(UiRendererImpl::State &state, nkgpu_pipeline pipeline) {
    if (state.recording || state.encoding_pass) {
        append_record(command_bytes(state), NKGPU_COMMAND_APPLY_PIPELINE, {pipeline.id});
        return true;
    }
    return gpu_result(state, nkgpu_apply_pipeline(state.renderer, pipeline));
}

bool emit_vertex_buffer(UiRendererImpl::State &state, uint32_t slot, nkgpu_buffer buffer,
                        uint32_t offset) {
    if (state.recording || state.encoding_pass) {
        append_record(command_bytes(state), NKGPU_COMMAND_APPLY_VERTEX_BUFFER,
                      {slot, buffer.id, offset});
        return true;
    }
    return gpu_result(state, nkgpu_apply_vertex_buffer(state.renderer, slot, buffer, offset));
}

bool emit_index_buffer(UiRendererImpl::State &state, nkgpu_buffer buffer, uint32_t offset) {
    if (state.recording || state.encoding_pass) {
        append_record(command_bytes(state), NKGPU_COMMAND_APPLY_INDEX_BUFFER, {buffer.id, offset});
        return true;
    }
    return gpu_result(state, nkgpu_apply_index_buffer(state.renderer, buffer, offset));
}

bool emit_image(UiRendererImpl::State &state, uint32_t slot, nkgpu_image image) {
    if (state.recording || state.encoding_pass) {
        append_record(command_bytes(state), NKGPU_COMMAND_APPLY_IMAGE, {slot, image.id});
        return true;
    }
    return gpu_result(state, nkgpu_apply_image(state.renderer, slot, image));
}

bool emit_graphics_image(UiRendererImpl::State &state, uint32_t slot, nk_graphics_image image) {
    if (state.recording || state.encoding_pass) {
        append_record(command_bytes(state), NKGPU_COMMAND_APPLY_GRAPHICS_IMAGE, {slot, image.id});
        return true;
    }
    return gpu_result(state, nkgpu_apply_graphics_image(state.renderer, slot, image));
}

bool emit_sampler(UiRendererImpl::State &state, uint32_t slot, nkgpu_sampler sampler) {
    if (state.recording || state.encoding_pass) {
        append_record(command_bytes(state), NKGPU_COMMAND_APPLY_SAMPLER, {slot, sampler.id});
        return true;
    }
    return gpu_result(state, nkgpu_apply_sampler(state.renderer, slot, sampler));
}

bool emit_uniforms(UiRendererImpl::State &state, uint32_t slot, const uint8_t *data,
                   uint32_t size) {
    if (state.recording || state.encoding_pass) {
        uint8_t *out = append_bytes(command_bytes(state), 8 + 8 + size);
        out = write_u32(out, NKGPU_COMMAND_APPLY_UNIFORMS);
        out = write_u32(out, 8 + 8 + size);
        out = write_u32(write_u32(out, slot), size);
        if (size) std::memcpy(out, data, size);
        return true;
    }
    return gpu_result(state, nkgpu_apply_uniform_data(state.renderer, slot, data, size));
}

bool emit_scissor(UiRendererImpl::State &state, uint32_t enabled, int32_t x, int32_t y,
                  int32_t width, int32_t height) {
    const std::array<int32_t, 5> scissor{static_cast<int32_t>(enabled), x, y, width, height};
    if (state.scissor_known && state.scissor == scissor) return true;
    state.scissor_known = true;
    state.scissor = scissor;
    if (state.recording || state.encoding_pass) {
        append_record(command_bytes(state), NKGPU_COMMAND_APPLY_SCISSOR,
                      {enabled, static_cast<uint32_t>(x), static_cast<uint32_t>(y),
                       static_cast<uint32_t>(width), static_cast<uint32_t>(height)});
        return true;
    }
    return gpu_result(state, nkgpu_apply_scissor(state.renderer, enabled, x, y, width, height));
}

bool emit_draw(UiRendererImpl::State &state, uint32_t base, uint32_t count, uint32_t instances) {
    if (render_cost_enabled()) ++render_cost_draw_count();
    if (state.recording || state.encoding_pass) {
        append_record(command_bytes(state), NKGPU_COMMAND_DRAW, {base, count, instances});
        return true;
    }
    return gpu_result(state, nkgpu_draw(state.renderer, base, count, instances));
}

bool reserve_stream(UiRendererImpl::State &state, nkgpu_buffer base, uint32_t bytes,
                    nkgpu_buffer &selected);

bool reserve_stream(UiRendererImpl::State &state, nkgpu_buffer base, uint32_t bytes,
                    nkgpu_buffer &selected) {
    for (auto &pool : state.streams) {
        if (pool.pages.empty() || pool.pages.front().id != base.id)
            continue;
        const uint64_t aligned = (uint64_t{bytes} + 3) & ~uint64_t{3};
        // Sokol rewinds a stream page lazily on its first append of a frame and then advances it
        // by each 4-byte-aligned append. Only this renderer appends to its pages, so one query
        // per page and frame is enough; later reservations subtract their aligned size.
        while (pool.cursor < pool.pages.size()) {
            if (!pool.cursor_known) {
                nkgpu_stream_buffer_info info{};
                if (!gpu_result(state, nkgpu_buffer_get_stream_info(
                        state.renderer, pool.pages[pool.cursor], &info)))
                    return false;
                pool.cursor_remaining = info.remaining;
                pool.cursor_known = true;
            }
            if (aligned <= pool.cursor_remaining) {
                selected = pool.pages[pool.cursor];
                pool.cursor_remaining -= aligned;
                return true;
            }
            ++pool.cursor;
            pool.cursor_known = false;
        }
        const uint64_t capacity = std::max<uint64_t>(pool.page_bytes, aligned);
        if (capacity > uint64_t{INT32_MAX} ||
            capacity > state.stream_config.memory_budget_bytes - state.stream_bytes -
                (state.geometry ? state.geometry->size_bytes() : 0)) {
            state.resource_limited = true;
            return fail(state, "UI stream buffer memory budget exceeded");
        }
        nkgpu_buffer page{};
        const auto result = nkgpu_buffer_create_stream(state.renderer,
            static_cast<uint32_t>(capacity), pool.usage, &page);
        if (result == NKGPU_ERROR_OUT_OF_MEMORY)
            state.resource_limited = true;
        if (!gpu_result(state, result))
            return false;
        pool.pages.push_back(page);
        pool.cursor_remaining = capacity - aligned;
        pool.cursor_known = true;
        state.stream_bytes += capacity;
        ++state.stats.gpu_resources;
        selected = page;
        return true;
    }
    return fail(state, "unknown UI stream buffer");
}

constexpr std::array<uint32_t, 6> kQuadIndices{0, 1, 2, 0, 2, 3};

/** Streams one mesh; `vertices` is any contiguous range, so fixed quads stay on the stack. */
template <class Vertices>
bool draw_mesh(UiRendererImpl::State &state, nkgpu_pipeline pipeline,
               const Vertices &vertices, std::span<const uint32_t> indices,
               const void *fragment_uniforms, size_t fragment_uniform_size, nkgpu_image image = {},
               nkgpu_sampler sampler = {}, nkgpu_buffer vertex_buffer = {},
               nk_graphics_image external_image = {}, const void *vertex_uniforms = nullptr,
               size_t vertex_uniform_size = 0, nkgpu_image second_image = {},
               nkgpu_sampler second_sampler = {}, nk_graphics_image second_external_image = {}) {
    using Vertex = std::remove_cvref_t<decltype(*std::data(vertices))>;
    if (std::empty(vertices) || indices.empty())
        return true;
    if ((!state.in_pass && !state.preparing) || indices.size() > UINT32_MAX || std::size(vertices) > UINT32_MAX)
        return fail(state, "invalid UI mesh or pass state");
    if (state.preparing) {
        GeometryMesh mesh;
        mesh.pipeline = pipeline; mesh.sampler = sampler; mesh.image = image;
        mesh.atlas = state.prepare_atlas; mesh.stride = sizeof(Vertex);
        const auto *data = reinterpret_cast<const uint8_t *>(std::data(vertices));
        mesh.vertices.assign(data, data + std::size(vertices) * sizeof(Vertex));
        mesh.indices.assign(indices.begin(), indices.end());
        if (fragment_uniform_size) {
            const auto *data = static_cast<const uint8_t *>(fragment_uniforms);
            mesh.fragment_uniforms.assign(data, data + fragment_uniform_size);
        }
        const std::array<float, 4> viewport{static_cast<float>(state.prepare_width),
                                          static_cast<float>(state.prepare_height), 0, 0};
        const auto *uniforms = static_cast<const uint8_t *>(vertex_uniforms ? vertex_uniforms : viewport.data());
        const auto size = vertex_uniforms ? vertex_uniform_size : sizeof(viewport);
        mesh.vertex_uniforms.assign(uniforms, uniforms + size);
        mesh.placed = !vertex_uniforms;
        state.preparing->push_back(std::move(mesh));
        return true;
    }
    auto *cost = render_cost_mesh_probe();
    double cost_started = cost ? render_cost_time() : 0;
    const auto mark = [&](std::size_t phase) {
        if (!cost) return;
        const auto now = render_cost_time();
        cost->add(phase, now - cost_started);
        cost_started = now;
    };
    uint32_t vertex_offset = 0;
    uint32_t index_offset = 0;
    const size_t vertex_bytes = std::size(vertices) * sizeof(Vertex);
    const size_t index_bytes = indices.size() * sizeof(uint32_t);
    nkgpu_buffer vertices_page{}, indices_page{};
    if (vertex_bytes > UINT32_MAX || index_bytes > UINT32_MAX)
        return fail(state, "UI mesh exceeds the GPU address range");
    // Reserve both uploads before changing either cursor. Recorded commands retain
    // the selected handles, so rolling to a new page never invalidates prior draws.
    if (!reserve_stream(state, vertex_buffer.id ? vertex_buffer : state.solid_vertices,
                        static_cast<uint32_t>(vertex_bytes), vertices_page) ||
        !reserve_stream(state, state.indices, static_cast<uint32_t>(index_bytes), indices_page))
        return false;
    mark(0);
    if (!gpu_result(state, nkgpu_buffer_append(state.renderer, vertices_page,
                        reinterpret_cast<const uint8_t *>(std::data(vertices)),
                        static_cast<uint32_t>(vertex_bytes), &vertex_offset)) ||
        !gpu_result(state, nkgpu_buffer_append(state.renderer, indices_page,
                        reinterpret_cast<const uint8_t *>(indices.data()),
                        static_cast<uint32_t>(index_bytes), &index_offset)))
        return false;
    mark(1);
    if (!emit_pipeline(state, pipeline) ||
        !emit_vertex_buffer(state, 0, vertices_page, vertex_offset) ||
        !emit_index_buffer(state, indices_page, index_offset))
        return false;
    if (!state.encoding_pass) ++state.stats.pipeline_changes;
    if ((image.id && !emit_image(state, 0, image)) ||
        (!image.id && external_image.id && !emit_graphics_image(state, 0, external_image)) ||
        (sampler.id && !emit_sampler(state, 0, sampler)) ||
        (second_image.id && !emit_image(state, 1, second_image)) ||
        (!second_image.id && second_external_image.id &&
         !emit_graphics_image(state, 1, second_external_image)) ||
        (second_sampler.id && !emit_sampler(state, 1, second_sampler)))
        return false;
    if (!state.encoding_pass) ++state.stats.binding_changes;
    mark(2);
    const std::array<float, 4> viewport = {static_cast<float>(state.width),
                                           static_cast<float>(state.height), 0.0f, 0.0f};
    const void *vertex_data = vertex_uniforms ? vertex_uniforms : viewport.data();
    const size_t vertex_size = vertex_uniforms ? vertex_uniform_size : sizeof(viewport);
    if (!emit_uniforms(state, 0, reinterpret_cast<const uint8_t *>(vertex_data),
                       static_cast<uint32_t>(vertex_size)))
        return false;
    if (fragment_uniforms &&
        !emit_uniforms(state, 1, static_cast<const uint8_t *>(fragment_uniforms),
                       static_cast<uint32_t>(fragment_uniform_size)))
        return false;
    mark(3);
    if (!emit_draw(state, 0, static_cast<uint32_t>(indices.size()), 1))
        return false;
    mark(4);
    ++state.stats.draws;
    state.stats.transient_bytes += vertex_bytes + index_bytes;
    return true;
}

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

bool same_draw_mesh(const UiRendererImpl::State::DrawMesh &a, const UiRendererImpl::State::DrawMesh &b) {
    return a.pipeline.id == b.pipeline.id && a.sampler.id == b.sampler.id && a.image.id == b.image.id &&
        a.vertex_page == b.vertex_page && a.index_page == b.index_page && a.vertex_offset == b.vertex_offset &&
        a.index_offset == b.index_offset && a.stride == b.stride && a.count == b.count && a.indices == b.indices &&
        a.vertex_block == b.vertex_block && a.fragment_block == b.fragment_block && a.placed == b.placed &&
        a.scissor == b.scissor && a.shift == b.shift && a.identity == b.identity && a.generic == b.generic;
}

bool same_kept(const UiRendererImpl::State::KeptRun &a, const UiRendererImpl::State::KeptRun &b) {
    if (a.within != b.within || a.entries != b.entries || a.serials != b.serials || a.meshes.size() != b.meshes.size()) return false;
    for (std::size_t index = 0; index < a.meshes.size(); ++index)
        if (!same_draw_mesh(a.meshes[index], b.meshes[index])) return false;
    return true;
}

/* Draws a batch: its bindings and uniforms once, a placed one's moved by its shift, and its indices in one draw. */
bool draw_batch(UiRendererImpl::State &state, const UiRendererImpl::State::Batch &batch) {
    const auto &head = batch.head;
    auto &geometry = *state.geometry;
    if (!emit_scissor(state, static_cast<uint32_t>(head.scissor[0]), head.scissor[1], head.scissor[2], head.scissor[3],
                      head.scissor[4]))
        return false;
    nkgpu_buffer index_buffer = geometry.page_buffer(head.index_page);
    uint32_t index_offset = head.index_offset;
    if (!batch.streamed.empty()) {
        const uint64_t index_bytes = uint64_t{batch.streamed.size()} * sizeof(uint32_t);
        if (index_bytes > UINT32_MAX) return fail(state, "UI mesh batch exceeds the GPU address range");
        if (!reserve_stream(state, state.indices, static_cast<uint32_t>(index_bytes), index_buffer) ||
            !gpu_result(state, nkgpu_buffer_append(state.renderer, index_buffer,
                                                   reinterpret_cast<const uint8_t *>(batch.streamed.data()),
                                                   static_cast<uint32_t>(index_bytes), &index_offset)))
            return false;
    }
    const auto &vertex_uniforms = geometry.block(head.vertex_block);
    const uint8_t *vertex_data = vertex_uniforms.data();
    if (head.placed && vertex_uniforms.size() >= 4 * sizeof(float)) {
        auto &placed = state.placed_uniforms;
        placed.assign(vertex_uniforms.begin(), vertex_uniforms.end());
        std::memcpy(placed.data() + 2 * sizeof(float), head.shift.data(), 2 * sizeof(float));
        vertex_data = placed.data();
    }
    const auto &fragment_uniforms = geometry.block(head.fragment_block);
    if (!emit_pipeline(state, head.pipeline) ||
        !emit_vertex_buffer(state, 0, geometry.page_buffer(head.vertex_page), head.vertex_offset) ||
        !emit_index_buffer(state, index_buffer, index_offset) || (head.image.id && !emit_image(state, 0, head.image)) ||
        (head.sampler.id && !emit_sampler(state, 0, head.sampler)) ||
        !emit_uniforms(state, 0, vertex_data, static_cast<uint32_t>(vertex_uniforms.size())) ||
        (!fragment_uniforms.empty() &&
         !emit_uniforms(state, 1, fragment_uniforms.data(), static_cast<uint32_t>(fragment_uniforms.size()))) ||
        !emit_draw(state, 0, batch.count, 1))
        return false;
    if (!state.encoding_pass) {
        ++state.stats.pipeline_changes;
        ++state.stats.binding_changes;
    }
    ++state.stats.draws;
    return true;
}

void destroy_target(UiRendererImpl::State &state, UiRendererImpl::State::Target &target) {
    if (target.color.id)
        nkgpu_image_destroy(state.renderer, target.color);
    target = {};
}

bool is_transient_target(ResourceId target) {
    return static_cast<uint16_t>(target.value) >= kFirstTransientRenderTargetSlot;
}

constexpr size_t kMaxPooledTransientTargets = 4;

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
    uint64_t result = 0;
    for (const auto &[key, entry] : state.raster_cache) {
        (void)key;
        const uint64_t bytes = effect_target_bytes(entry.target);
        if (result > std::numeric_limits<uint64_t>::max() - bytes)
            return std::numeric_limits<uint64_t>::max();
        result += bytes;
    }
    return result;
}

void destroy_cached_effect(UiRendererImpl::State &state,
                           UiRendererImpl::State::EffectCacheEntry &entry) {
    const bool alive = entry.target.color.id != 0;
    destroy_target(state, entry.target);
    if (alive && state.stats.gpu_resources)
        --state.stats.gpu_resources;
}

void destroy_cached_raster(UiRendererImpl::State &state,
                           UiRendererImpl::State::EffectCacheEntry &entry) {
    const bool alive = entry.target.color.id != 0;
    destroy_target(state, entry.target);
    if (alive && state.stats.gpu_resources)
        --state.stats.gpu_resources;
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
        auto &target = victim->second.target;
        // Repaint a compatible LRU target instead of destroying its GPU
        // attachments and allocating identical ones for the next cache key.
        // Current-frame entries remain protected by the selection below.
        if (!replacement.target.color.id && target.width == width && target.height == height &&
            target.color.id && target.image.id)
            std::swap(replacement.target, target);
        destroy_cached_raster(state, victim->second);
        state.raster_cache.erase(victim);
    };
    while (state.raster_cache.size() >= kMaxCachedRasterTargets) {
        auto victim = state.raster_cache.end();
        for (auto iterator = state.raster_cache.begin(); iterator != state.raster_cache.end();
             ++iterator) {
            if (iterator->second.last_used_frame == state.frame_serial)
                continue;
            if (victim == state.raster_cache.end() ||
                iterator->second.last_used_frame < victim->second.last_used_frame)
                victim = iterator;
        }
        if (victim == state.raster_cache.end())
            return false;
        evict(victim);
    }
    while (cached_raster_bytes(state) > kMaxCachedEffectBytes - bytes) {
        auto victim = state.raster_cache.end();
        for (auto iterator = state.raster_cache.begin(); iterator != state.raster_cache.end();
             ++iterator) {
            if (iterator->second.last_used_frame == state.frame_serial)
                continue;
            if (victim == state.raster_cache.end() ||
                iterator->second.last_used_frame < victim->second.last_used_frame)
                victim = iterator;
        }
        if (victim == state.raster_cache.end())
            return false;
        evict(victim);
    }
    return true;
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

bool begin_target_pass(UiRendererImpl::State &state, UiRendererImpl::State::Target &target,
                       bool load_existing) {
    if (!target.color.id)
        return false;
    nkgpu_image depth{};
    if (!acquire_depth_scratch(state, target.width, target.height, depth))
        return false;
    nkgpu_render_pass_desc render_pass{};
    render_pass.struct_size = sizeof(render_pass);
    render_pass.color_count = 1;
    render_pass.colors[0].image = target.color;
    render_pass.colors[0].action.load_action =
        load_existing ? NKGPU_LOADACTION_LOAD : NKGPU_LOADACTION_CLEAR;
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
    state.scissor_known = false;
    ++state.stats.passes;
    return true;
}

const PreparedTexture *find_texture(const PreparedPathData &path, PreparedImageToken token) {
    const auto &textures = path.textures();
    const auto found = std::find_if(textures.begin(), textures.end(), [token](const auto &texture) {
        return texture.token == token;
    });
    return found == textures.end() ? nullptr : &*found;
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

namespace {

enum class UiShaderKind {
    Solid,
    Path,
    AlphaGlyph,
    SdfGlyph,
    ColorGlyph,
    Composite,
    Effect,
    Blur,
    DropShadow,
    BoxShadow,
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
    case UiShaderKind::Path: return create(path_default_table);
    case UiShaderKind::AlphaGlyph: return create(text_alpha_default_table);
    case UiShaderKind::SdfGlyph: return create(text_sdf_default_table);
    case UiShaderKind::ColorGlyph: return create(text_color_default_table);
    case UiShaderKind::Composite: return create(composite_default_table);
    case UiShaderKind::Effect: return create(effect_default_table);
    case UiShaderKind::Blur: return create(blur_default_table);
    case UiShaderKind::DropShadow: return create(drop_shadow_default_table);
    case UiShaderKind::BoxShadow: return create(box_shadow_default_table);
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
        !create_shader(*state_, UiShaderKind::BoxShadow, state_->box_shadow_shader) ||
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
        !create_pipeline(*state_, state_->box_shadow_shader, sizeof(TextureVertex),
                         {{0, offsetof(TextureVertex, x), NKGPU_VERTEXFORMAT_FLOAT2},
                          {1, offsetof(TextureVertex, u), NKGPU_VERTEXFORMAT_FLOAT2}},
                         color_options, state_->box_shadow_pipeline) ||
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

bool UiRendererImpl::prepareCommands(const RenderPlan &plan, const FrameResources &resources,
                                      int width, int height) {
    using DrawMesh = State::DrawMesh;
    using KeptRun = State::KeptRun;
    using Batch = State::Batch;
    using KeptBatch = State::KeptBatch;
    using ItemRecord = State::ItemRecord;
    if (!state_->in_frame || state_->in_pass) return fail(*state_, "geometry preparation requires a frame between passes");
    state_->prepared_passes.resize(plan.passes.size());
    for (auto &pass : state_->prepared_passes) pass.prepared = false;
    const auto available = state_->stream_config.memory_budget_bytes - state_->stream_bytes;
    const auto budget = std::min<uint64_t>(4 * 1024 * 1024, std::min<uint64_t>(available,
                                                      state_->stream_config.memory_budget_bytes / 4));
    if (!state_->geometry && budget >= 128 * 1024) state_->geometry = std::make_unique<RetainedGeometry>(budget);
    if (!state_->geometry) return true;
    auto &geometry = *state_->geometry;
    geometry.limit(budget);
    geometry.begin(state_->frame_serial);
    const uint64_t frame = state_->frame_serial;
    const bool verify = render_verification_enabled();
    const bool batching = render_batching_enabled();
    // A kept run gives back its holds when it is made again or goes.
    const auto release = [&](KeptRun &kept) {
        if (kept.valid)
            for (std::size_t index = 0; index < kept.entries.size(); ++index)
                if (kept.entries[index]) geometry.release_hold(kept.entries[index], kept.serials[index]);
        kept = {};
    };

    // Its kept mesh: made now unless one was kept for its placement, or null for a command drawn directly.
    bool ready = true;
    const auto prepare = [&](const RenderCommand &command, const std::array<float, 2> &offset, int pass_width,
                             int pass_height, std::array<float, 2> &shift) -> RetainedGeometry::Entry * {
        if (!command.retained_node_id || !command.content_generation ||
            (command.kind != RenderCommandKind::Path && command.kind != RenderCommandKind::StrokePath &&
             command.kind != RenderCommandKind::GlyphBatch)) return nullptr;
        // A run's command points at what it draws; another's is bound by resource.
        PreparedPathRef run_path{};
        const PreparedPathRef *path = nullptr;
        if (command.kind != RenderCommandKind::GlyphBatch) {
            if (command.prepared) {
                run_path = {&static_cast<const PreparedPath *>(command.prepared)->data(), 0};
                path = &run_path;
            } else path = resources.path(command.resource);
        }
        const auto *glyphs = command.kind == RenderCommandKind::GlyphBatch
            ? (command.prepared ? static_cast<const PreparedGlyphs *>(command.prepared) : resources.text(command.resource))
            : nullptr;
        if ((path && !path->path->textures().empty()) || (!path && !glyphs)) return nullptr;
        GeometryKey key;
        key.generation = command.content_generation; key.kind = static_cast<uint32_t>(command.kind);
        key.width = pass_width; key.height = pass_height;
        const auto placement = kept_placement(command, offset);
        shift = placement.shift;
        const auto &local = placement.local;
        const std::array<float, 11> values{command.x, command.y, command.width, command.height, command.opacity,
            local[0], local[1], local[2], local[3], local[4], local[5]};
        for (std::size_t index = 0; index < values.size(); ++index) key.placement[index] = std::bit_cast<uint32_t>(values[index]);
        auto *entry = geometry.find(key);
        if (entry && !verify) return entry;
        if (!entry && !geometry.admit(key)) return nullptr;
        std::vector<GeometryMesh> meshes;
        state_->preparing = &meshes; state_->prepare_width = pass_width; state_->prepare_height = pass_height;
        state_->prepare_atlas = {};
        const bool made = path ? drawPath(*path->path, path->operation_index, local.data(), command.opacity) :
            drawGlyphs(*glyphs, local.data(), command.x, command.y, command.opacity);
        state_->preparing = nullptr; state_->prepare_atlas = {};
        if (!made) { ready = false; return nullptr; }
        if (entry) {
            if (!geometry.matches(*entry, meshes)) {
                std::fprintf(stderr, "UI retained GPU geometry differs from full preparation: node=%u\n",
                             command.retained_node_id);
                ready = fail(*state_, "retained GPU geometry differs from full preparation");
                return nullptr;
            }
            return entry;
        }
        return geometry.insert(key, meshes);
    };
    // What a command with a kept entry draws, shifted by `shift`; false with nothing added when it is drawn directly.
    const auto draw_meshes = [&](const RenderCommand &command, RetainedGeometry::Entry &entry,
                                 const std::array<float, 2> &shift, std::vector<DrawMesh> &out) {
        std::array<int32_t, 5> scissor{};
        if (entry.meshes.size() > 255 ||
            !scissor_rect(command.has_scissor, command.scissor_x, command.scissor_y, command.scissor_width,
                          command.scissor_height, scissor))
            return false;
        for (std::size_t index = 0; index < entry.meshes.size(); ++index) {
            auto &mesh = entry.meshes[index];
            if (!mesh.count) continue;
            DrawMesh draw;
            draw.pipeline = mesh.pipeline;
            draw.sampler = mesh.sampler;
            draw.image = mesh.image;
            if (mesh.atlas.texture.value) {
                if (mesh.atlas_epoch != state_->atlas_epoch) {
                    const auto atlas = state_->atlases.find(mesh.atlas);
                    if (atlas == state_->atlases.end()) return false;
                    mesh.atlas_image = atlas->second.image;
                    mesh.atlas_epoch = state_->atlas_epoch;
                }
                draw.image = mesh.atlas_image;
            }
            draw.vertex_page = mesh.vertices.page;
            draw.vertex_offset = mesh.vertices.offset;
            draw.index_page = mesh.indices.page;
            draw.index_offset = mesh.indices.offset;
            draw.stride = mesh.stride;
            draw.count = mesh.count;
            draw.indices = reinterpret_cast<const uint32_t *>(geometry.data(mesh.indices));
            draw.vertex_block = mesh.vertex_block;
            draw.fragment_block = mesh.fragment_block;
            draw.placed = mesh.placed;
            draw.scissor = scissor;
            draw.shift = shift;
            draw.identity = (entry.serial << 8) | index;
            out.push_back(draw);
        }
        return true;
    };

    for (std::size_t pass_index = 0; pass_index < plan.passes.size(); ++pass_index) {
        const auto &pass = plan.passes[pass_index];
        auto &out = state_->prepared_passes[pass_index];
        out.steps.clear();
        out.batches.clear();
        const int pass_width = pass.target_descriptor.width > 0 ? pass.target_descriptor.width :
            pass.target_descriptor.logical_width > 0 ? static_cast<int>(std::ceil(pass.target_descriptor.logical_width)) : width;
        const int pass_height = pass.target_descriptor.height > 0 ? pass.target_descriptor.height :
            pass.target_descriptor.logical_height > 0 ? static_cast<int>(std::ceil(pass.target_descriptor.logical_height)) : height;
        uint32_t command_index = 0;

        // Its item records: the last ones with the plan's edits applied when its items continue them, else made
        // afresh, keeping what was made for each run still in it. An inserted record is made below.
        {
            auto &records = out.records;
            const bool continues = pass.continues && pass.continues == out.revision && out.width == pass_width &&
                out.height == pass_height && out.atlas_epoch == state_->atlas_epoch;
            bool applied = continues;
            if (continues && !pass.edits.empty()) {
                // The edits in one pass, in increasing position: each record kept is moved once.
                auto &next = state_->next_records;
                next.clear();
                next.reserve(pass.items.size());
                std::size_t from = 0;
                for (const auto &edit : pass.edits) {
                    if (edit.position < next.size() || edit.position - next.size() > records.size() - from ||
                        edit.erased > records.size() - from - (edit.position - next.size())) {
                        applied = false;
                        break;
                    }
                    while (next.size() < edit.position) next.push_back(std::move(records[from++]));
                    for (uint32_t erased = 0; erased < edit.erased; ++erased) release(records[from++].kept);
                    next.resize(next.size() + edit.inserted);
                }
                if (applied) {
                    while (from < records.size()) next.push_back(std::move(records[from++]));
                    records.swap(next);
                } else
                    // What was not reached keeps its holds until the records are made afresh below.
                    for (auto &record : next) {
                        if (record.run) records.push_back(std::move(record));
                    }
                next.clear();
            }
            if (!applied || records.size() != pass.items.size()) {
                // Made afresh, what was made for a run still drawn is taken over by its new record.
                std::unordered_map<const RenderRun *, KeptRun> before;
                if (out.width == pass_width && out.height == pass_height && out.atlas_epoch == state_->atlas_epoch)
                    for (auto &record : records)
                        if (record.run && record.kept.valid) before.emplace(record.run.get(), std::move(record.kept));
                for (auto &record : records) release(record.kept);
                records.assign(pass.items.size(), ItemRecord{});
                for (std::size_t index = 0; index < records.size(); ++index) {
                    records[index].run = pass.items[index].run;
                    if (!records[index].run) continue;
                    const auto found = before.find(records[index].run.get());
                    if (found == before.end()) continue;
                    records[index].kept = std::move(found->second);
                    before.erase(found);
                }
                for (auto &[run, kept] : before) {
                    (void)run;
                    release(kept);
                }
            } else
                for (std::size_t index = 0; index < records.size(); ++index)
                    if (!records[index].run) records[index].run = pass.items[index].run;
            out.revision = pass.revision;
            out.width = pass_width;
            out.height = pass_height;
            out.atlas_epoch = state_->atlas_epoch;
        }

        // The batch being gathered: the meshes joining it, with their vertices' place after its first's.
        bool gathering = false;
        DrawMesh head;
        auto &links = state_->batch_links;
        std::vector<uint64_t> &identities = state_->batch_identities;
        links.clear();
        auto &members = state_->batch_members;
        members.clear();
        // What a mesh's own draw would emit: its scissor, bindings, and uniforms with its shift written in.
        const auto emitted = [&](const DrawMesh &mesh, std::vector<uint8_t> &uniforms) {
            uniforms = geometry.block(mesh.vertex_block);
            if (mesh.placed && uniforms.size() >= 4 * sizeof(float))
                std::memcpy(uniforms.data() + 2 * sizeof(float), mesh.shift.data(), 2 * sizeof(float));
            const auto &fragment = geometry.block(mesh.fragment_block);
            uniforms.insert(uniforms.end(), fragment.begin(), fragment.end());
        };
        const auto close = [&]() {
            if (!gathering) return true;
            gathering = false;
            // Under verification each mesh of a batch must draw as its own draw would.
            if (verify && members.size() > 1) {
                std::vector<uint8_t> first, other;
                emitted(members.front(), first);
                for (const auto &member : members) {
                    emitted(member, other);
                    if (member.pipeline.id != head.pipeline.id || member.sampler.id != head.sampler.id ||
                        member.image.id != head.image.id || member.vertex_page != head.vertex_page ||
                        member.stride != head.stride || member.scissor != head.scissor || other != first)
                        return fail(*state_, "a batch joins meshes that draw differently");
                }
            }
            members.clear();
            Batch batch;
            batch.head = head;
            if (links.size() == 1) {
                batch.count = links.front().count;
            } else {
                identities.clear();
                uint64_t hash = UINT64_C(1469598103934665603);
                uint64_t total = 0;
                for (const auto &link : links) {
                    identities.push_back(link.identity);
                    hash = (hash ^ link.identity) * UINT64_C(1099511628211);
                    total += link.count;
                }
                if (total > UINT32_MAX / sizeof(uint32_t)) return fail(*state_, "UI mesh batch exceeds the GPU address range");
                batch.count = static_cast<uint32_t>(total);
                auto &built = state_->batch_indices;
                const auto build = [&] {
                    built.resize(total);
                    uint32_t *at = built.data();
                    for (const auto &link : links)
                        for (uint32_t index = 0; index < link.count; ++index) *at++ = link.indices[index] + link.base;
                };
                auto found = state_->kept_batches.find(hash);
                const bool seen = found != state_->kept_batches.end() && found->second.meshes == identities;
                if (seen && found->second.stored) {
                    if (verify) {
                        build();
                        if (std::memcmp(geometry.data(found->second.range), built.data(), total * sizeof(uint32_t)))
                            return fail(*state_, "kept batch indices differ from the batch built afresh");
                    }
                } else {
                    build();
                    RetainedGeometry::Range range{};
                    if (seen && geometry.keep_indices(built.data(), batch.count, range)) {
                        found->second.range = range;
                        found->second.stored = true;
                    } else {
                        // Seen first now, or no room: streamed this frame, kept if drawn again the next.
                        if (found != state_->kept_batches.end() && !seen) {
                            if (found->second.stored) geometry.release(found->second.range);
                            found->second = {identities, {}, false, 0};
                        } else if (found == state_->kept_batches.end())
                            found = state_->kept_batches.emplace(hash, KeptBatch{identities, {}, false, 0}).first;
                        batch.streamed = built;
                    }
                }
                found->second.used = frame;
                if (found->second.stored) {
                    batch.head.index_page = found->second.range.page;
                    batch.head.index_offset = found->second.range.offset;
                }
            }
            links.clear();
            out.steps.push_back({static_cast<uint32_t>(out.batches.size())});
            out.batches.push_back(std::move(batch));
            return true;
        };
        const auto add = [&](const DrawMesh &mesh) {
            const bool joins = gathering && batching && mesh.pipeline.id == head.pipeline.id &&
                mesh.sampler.id == head.sampler.id && mesh.image.id == head.image.id &&
                mesh.vertex_page == head.vertex_page && mesh.stride == head.stride && mesh.stride &&
                mesh.vertex_offset >= head.vertex_offset && (mesh.vertex_offset - head.vertex_offset) % mesh.stride == 0 &&
                mesh.vertex_block == head.vertex_block && mesh.fragment_block == head.fragment_block &&
                mesh.placed == head.placed && (!mesh.placed || mesh.shift == head.shift) && mesh.scissor == head.scissor;
            if (!joins) {
                if (!close()) return false;
                gathering = true;
                head = mesh;
            }
            links.push_back({mesh.identity, mesh.stride ? (mesh.vertex_offset - head.vertex_offset) / mesh.stride : 0,
                             mesh.count, mesh.indices});
            if (verify) members.push_back(mesh);
            return true;
        };
        const auto direct = [&](const RenderCommand &command, const std::array<float, 2> &offset, uint32_t at) {
            if (!close()) return false;
            out.steps.push_back({UINT32_MAX, &command, offset, at});
            return true;
        };
        std::vector<DrawMesh> &scratch = state_->draw_scratch;
        // A command not in a kept run: its kept meshes, or itself drawn directly.
        const auto add_command = [&](const RenderCommand &command, const std::array<float, 2> &offset) {
            const uint32_t at = command_index++;
            std::array<float, 2> shift{};
            auto *entry = prepare(command, offset, pass_width, pass_height, shift);
            if (!ready) return false;
            scratch.clear();
            if (!entry || !draw_meshes(command, *entry, shift, scratch)) return direct(command, offset, at);
            for (const auto &mesh : scratch)
                if (!add(mesh)) return false;
            return true;
        };
        static constexpr std::array<float, 2> none{0.0f, 0.0f};
        const auto add_commands = [&](const std::vector<RenderCommand> &commands) {
            for (const auto &command : commands)
                if (!add_command(command, none)) return false;
            return true;
        };
        // A run's item, drawn from what its record keeps for it; made afresh when it holds nothing, or was made for
        // another part of a pixel. Under verification it is made afresh always and compared with what was kept.
        const auto add_run = [&](const std::shared_ptr<const RenderRun> &run, KeptRun &record) {
            const auto offset = run_offset(pass, *run);
            const std::array<float, 2> whole{std::floor(offset[0]), std::floor(offset[1])};
            const std::array<float, 2> within{offset[0] - whole[0], offset[1] - whole[1]};
            const uint32_t first = command_index;
            const auto draw_kept = [&](const KeptRun &kept) {
                for (const auto &mesh : kept.meshes) {
                    if (mesh.generic >= 0) {
                        if (!direct(run->commands[mesh.generic], offset, first + mesh.generic)) return false;
                        continue;
                    }
                    DrawMesh placed = mesh;
                    placed.shift = {whole[0] + mesh.shift[0], whole[1] + mesh.shift[1]};
                    if (!add(placed)) return false;
                }
                command_index = first + static_cast<uint32_t>(run->commands.size());
                return true;
            };
            const bool current =
                record.valid && std::bit_cast<uint64_t>(record.within) == std::bit_cast<uint64_t>(within);
            if (current && !verify) {
                for (const auto &mesh : record.meshes) geometry.hits += mesh.generic < 0;
                return draw_kept(record);
            }
            KeptRun kept;
            kept.within = within;
            kept.entries.reserve(run->commands.size());
            kept.serials.reserve(run->commands.size());
            bool keepable = true;
            for (std::size_t index = 0; index < run->commands.size(); ++index) {
                const auto &command = run->commands[index];
                std::array<float, 2> shift{};
                auto *entry = prepare(command, offset, pass_width, pass_height, shift);
                if (!ready) return false;
                const std::size_t before = kept.meshes.size();
                if (entry && draw_meshes(command, *entry, shift, kept.meshes)) {
                    for (std::size_t mesh = before; mesh < kept.meshes.size(); ++mesh)
                        kept.meshes[mesh].shift = {kept.meshes[mesh].shift[0] - whole[0],
                                                   kept.meshes[mesh].shift[1] - whole[1]};
                } else {
                    kept.meshes.resize(before);
                    DrawMesh generic;
                    generic.generic = static_cast<int32_t>(index);
                    kept.meshes.push_back(generic);
                    // One that could have a kept mesh but has none yet, first seen this frame, makes the run again.
                    if (command.retained_node_id && command.content_generation &&
                        (command.kind == RenderCommandKind::Path || command.kind == RenderCommandKind::StrokePath ||
                         command.kind == RenderCommandKind::GlyphBatch))
                        keepable = false;
                }
                kept.entries.push_back(entry);
                kept.serials.push_back(entry ? entry->serial : 0);
            }
            // Under verification the kept run, still current, must be what making it afresh made.
            if (current && verify && !same_kept(kept, record)) {
                std::fprintf(stderr, "UI kept run differs from its full preparation: pass=%zu command=%u\n", pass_index, first);
                return fail(*state_, "kept run differs from its full preparation");
            }
            if (!draw_kept(kept)) return false;
            release(record);
            if (keepable) {
                kept.valid = true;
                for (auto *entry : kept.entries)
                    if (entry) geometry.hold(entry);
                record = std::move(kept);
            }
            return true;
        };
        if (!add_commands(pass.commands)) return false;
        for (std::size_t index = 0; index < pass.items.size(); ++index) {
            const auto &item = pass.items[index];
            if (!(item.run ? add_run(item.run, out.records[index].kept) : add_commands(item.commands))) return false;
        }
        if (!close()) return false;
        out.prepared = true;
    }
    // A batch not drawn this frame gives back its kept indices.
    std::erase_if(state_->kept_batches, [&](auto &kept) {
        if (kept.second.used == frame) return false;
        if (kept.second.stored) geometry.release(kept.second.range);
        return true;
    });
    if (!geometry.upload(state_->renderer)) {
        state_->resource_limited = geometry.last_result == NKGPU_ERROR_OUT_OF_MEMORY;
        for (auto &pass : state_->prepared_passes) pass.prepared = false;
        return gpu_result(*state_, geometry.last_result);
    }
    return true;
}

bool UiRendererImpl::preparedPass(std::size_t pass) const {
    return pass < state_->prepared_passes.size() && state_->prepared_passes[pass].prepared;
}

bool UiRendererImpl::drawPreparedPass(std::size_t pass, const PreparedCommandDraw &draw) {
    if (!preparedPass(pass)) return fail(*state_, "pass was not prepared");
    const auto &prepared = state_->prepared_passes[pass];
    for (const auto &step : prepared.steps) {
        if (step.batch == UINT32_MAX) {
            if (!draw(*step.command, step.offset, step.command_index)) return false;
            continue;
        }
        if (!draw_batch(*state_, prepared.batches[step.batch])) return false;
    }
    return true;
}

std::array<uint64_t, 3> UiRendererImpl::geometryCacheStats() const {
    return state_->geometry ? std::array<uint64_t, 3>{state_->geometry->hits, state_->geometry->misses,
                                                     state_->geometry->size_bytes()} : std::array<uint64_t, 3>{};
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
    state_->scissor_known = false;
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
        destroy_cached_raster(*state_, found->second);
        state_->raster_cache.erase(found);
        found = state_->raster_cache.end();
    }
    if (found != state_->raster_cache.end()) {
        found->second.last_used_frame = state_->frame_serial;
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
    entry.last_used_frame = state_->frame_serial;
    state_->target_aliases[target_id.value] = {true, cache_key};
    if (!begin_target_pass(*state_, entry.target, false)) {
        destroy_cached_raster(*state_, entry);
        state_->raster_cache.erase(inserted.first);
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
    return beginTargetPass(target, description.width, description.height, load_existing);
}

bool UiRendererImpl::drawSurfaceMesh(const SurfaceMeshView &mesh) {
    if (!state_->in_pass || mesh.vertices.empty() || mesh.indices.empty())
        return fail(*state_, "invalid surface mesh draw");
    return draw_mesh(*state_, state_->surface_mesh_pipeline, mesh.vertices, mesh.indices, nullptr, 0, {}, {},
                     state_->surface_mesh_vertices, {}, mesh.model_view_projection.data(),
                     sizeof(mesh.model_view_projection));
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
    nkgpu_image paint_image{};
    nkgpu_sampler paint_sampler{};
    PreparedTextureType texture_type = PreparedTextureType::Rgba;
    PreparedImageFlags texture_flags = PreparedImageFlags::None;
    if (!resolve_paint_image(*state_, path, operation.paint.image_token, paint_image, paint_sampler,
                             texture_type, texture_flags))
        return false;
    PathUniforms paint = path_uniforms(operation, transform, opacity, texture_type, texture_flags);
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
            const auto stencil_pipeline = operation.fill_rule == PathFillRule::EvenOdd
                                              ? state_->fill_stencil_even_odd_pipeline
                                              : state_->fill_stencil_pipeline;
            if (!draw_mesh(*state_, stencil_pipeline, fan.vertices, fan.indices,
                           stencil_color.data(), sizeof(stencil_color), {}, {},
                           state_->solid_vertices))
                return false;
        }
        const PathMesh fringe = make_paint_mesh(path, operation, transform, true);
        if (!fringe.indices.empty() &&
            !draw_mesh(*state_, state_->path_fringe_pipeline, fringe.vertices, fringe.indices,
                       &paint, sizeof(paint), paint_image, paint_sampler, state_->solid_vertices))
            return false;
        const auto point = [transform](float x, float y) {
            return PathVertex{x * transform[0] + y * transform[2] + transform[4],
                              x * transform[1] + y * transform[3] + transform[5], 0.5f, 1.0f};
        };
        const std::array<PathVertex, 4> cover{point(operation.bounds[0], operation.bounds[1]),
                                              point(operation.bounds[2], operation.bounds[1]),
                                              point(operation.bounds[2], operation.bounds[3]),
                                              point(operation.bounds[0], operation.bounds[3])};
        paint.coverage[0] = 0.0f;
        return draw_mesh(*state_, state_->path_cover_pipeline, cover, kQuadIndices,
                         &paint, sizeof(paint), paint_image, paint_sampler, state_->solid_vertices);
    }

    const PathMesh mesh = make_paint_mesh(path, operation, transform);
    if (mesh.indices.empty())
        return fail(*state_, "empty prepared path");
    return draw_mesh(*state_, state_->path_pipeline, mesh.vertices, mesh.indices, &paint,
                     sizeof(paint), paint_image, paint_sampler, state_->solid_vertices);
}

bool UiRendererImpl::drawRectBorder(float x, float y, float width, float height,
                                    const float transform[6], float opacity,
                                    const RectBorderDescriptor &border) {
    if (!state_->in_pass || !transform || !std::isfinite(opacity) || opacity < 0.0f || opacity > 1.0f ||
        !valid_rect_border(x, y, width, height, border.width, border.color.data()) ||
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
    const std::array<SolidVertex, 8> vertices{{{left, top}, {right, top}, {right, bottom}, {left, bottom},
                                               {inner_left, inner_top}, {inner_right, inner_top},
                                               {inner_right, inner_bottom}, {inner_left, inner_bottom}}};
    // One nonoverlapping ring: translucent corners are shaded exactly once.
    static constexpr std::array<uint32_t, 24> ring{0, 1, 5, 0, 5, 4, 1, 2, 6, 1, 6, 5,
                                                   2, 3, 7, 2, 7, 6, 3, 0, 4, 3, 4, 7};
    const float alpha = border.color[3] * opacity;
    const std::array<float, 4> color{border.color[0] * alpha, border.color[1] * alpha,
                                   border.color[2] * alpha, alpha};
    return draw_mesh(*state_, state_->solid_pipeline, vertices, ring,
                     color.data(), sizeof(color), {}, {}, state_->solid_vertices);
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
    return draw_mesh(*state_, state_->composite_pipeline, vertices, kQuadIndices, tint.data(),
                     sizeof(tint), gpu_image.image, gpu_image.sampler, state_->composite_vertices);
}

bool UiRendererImpl::drawBoxShadow(float x, float y, float width, float height,
                                   const float transform[6], float opacity,
                                   const BoxShadowDescriptor &shadow) {
    if (!state_->in_pass || !transform || !std::isfinite(opacity) || opacity < 0.0f ||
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
    const auto point = [transform](float px, float py) {
        return TextureVertex{px * transform[0] + py * transform[2] + transform[4],
                             px * transform[1] + py * transform[3] + transform[5], px, py};
    };
    const std::array<TextureVertex, 4> vertices{point(left, top), point(right, top),
                                                point(right, bottom), point(left, bottom)};
    BoxShadowUniforms uniforms{};
    uniforms.value[0] = {x, y, width, height};
    uniforms.value[1] = {shadow.offset_x, shadow.offset_y, shadow.blur_sigma, shadow.spread};
    uniforms.value[2] = shadow.radii;
    uniforms.value[3] = {shadow.color[0], shadow.color[1], shadow.color[2],
                         shadow.color[3] * opacity};
    return draw_mesh(*state_, state_->box_shadow_pipeline, vertices, kQuadIndices, &uniforms,
                     sizeof(uniforms), {}, {}, state_->composite_vertices);
}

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
        // contract. Later updates refresh the full CPU mirror before upload so
        // rotating backend storage cannot lose clean glyphs.
        if (!new_generation) {
            if (upload.dirty)
                ++state_->stats.atlas_full_upload_fallbacks;
            copy_atlas_pixels(found->second, upload, true);
            const uint32_t row_pitch =
                static_cast<uint32_t>(found->second.width) * found->second.bytes_per_pixel;
            if (!gpu_result(*state_, nkgpu_image_update(state_->renderer, found->second.image, 0, 0,
                                                        static_cast<uint32_t>(found->second.width),
                                                        static_cast<uint32_t>(found->second.height),
                                                        found->second.pixels.data(), row_pitch)))
                return false;
        }
        ++state_->stats.atlas_full_uploads;
        ++state_->stats.glyph_uploads;
        const uint64_t uploaded_bytes = found->second.pixels.size();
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

namespace {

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
        const nkgpu_pipeline pipeline =
            batch.mode == GlyphMode::Color ? state_->color_glyph_pipeline
            : batch.mode == GlyphMode::Sdf ? state_->sdf_glyph_pipeline
                                           : state_->alpha_glyph_pipeline;
        // A retained paragraph can contain millions of offscreen glyphs.
        // Cull transformed quads before appending to the bounded GPU streams.
        // A prepared mesh is not culled: it is kept in its own space and
        // placed by each draw's translation, which can bring any of it into
        // view; the compiler windows a line to its clip instead.
        std::vector<GlyphVertex> vertices;
        std::vector<uint32_t> indices;
        vertices.reserve(batch.vertex_count);
        indices.reserve(batch.vertex_count / 4 * 6);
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
            const uint32_t base = static_cast<uint32_t>(vertices.size());
            vertices.insert(vertices.end(), corners.begin(), corners.end());
            const uint32_t quad_indices[] = {base, base + 1, base + 2, base, base + 2, base + 3};
            indices.insert(indices.end(), std::begin(quad_indices), std::end(quad_indices));
        }
        // Linear sampling is exact at aligned texel centers and also handles
        // transformed glyphs correctly; integer zoom alone cannot choose it.
        if (state_->preparing) state_->prepare_atlas = {batch.atlas, batch.atlas_generation};
        if (!draw_mesh(*state_, pipeline, vertices, indices, nullptr, 0, atlas->second.image,
                       state_->glyph_sampler, state_->glyph_vertices))
            return false;
    }
    return true;
}

namespace {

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
        const BlurUniforms uniforms{{effect.color_matrix[0], effect.color_matrix[1],
                                     1.0f / source_width, 1.0f / source_height}};
        return draw_mesh(*state_, state_->blur_pipeline, vertices, kQuadIndices, &uniforms,
                         sizeof(uniforms), {}, state_->surface_sampler, state_->composite_vertices,
                         found->image);
    }
    if (effect.kind == EffectKind::DropShadow) {
        const DropShadowUniforms uniforms{{effect.color_matrix[0], effect.color_matrix[1],
                                           effect.color_matrix[2], effect.color_matrix[3],
                                           effect.color_matrix[4], effect.color_matrix[5],
                                           effect.color_matrix[6], effect.color_matrix[7],
                                           1.0f / source_width, 1.0f / source_height, 0.0f, 0.0f}};
        return draw_mesh(*state_, state_->drop_shadow_pipeline, vertices, kQuadIndices, &uniforms,
                         sizeof(uniforms), {}, state_->surface_sampler, state_->composite_vertices,
                         found->image);
    }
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
