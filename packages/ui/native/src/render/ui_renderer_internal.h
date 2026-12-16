#pragma once

// Private to the UI renderer's translation units: the implementation class and its state, the vertex
// layouts its pipelines are built for, and the command emission every draw goes through. Emission,
// stream reservation and draw_mesh stay inline here because every draw calls them.

#include "ui_renderer.h"
#include "compositor/render_plan.h"
#include "render/frame_resources.h"
#include "render/intrusive_lru.h"
#include "render/render_cost.h"
#include "render/retained_geometry.h"

#include "adapter_internal.h"
#include "nativekit_gpu.h"

#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <cstring>
#include <initializer_list>
#include <iterator>
#include <memory>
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

namespace ui_renderer_detail {

/*
 * ui_quad.glsl's instance: one primitive, the two triangles (c0, c1, c2) and (c0, c2, c3) of its corners, with its
 * color, shadow parameters and clip carried once instead of with each vertex (ADR 0010, section 6). A shadow's `uv`
 * is its uv rectangle (left, top, right, bottom) and then its casting box. `clip` is whole pixels as signed
 * normalized 16-bit values, which the vertex stage rounds back exactly.
 */
struct QuadInstance {
    std::array<float, 8> corners;
    std::array<float, 8> uv;
    std::array<float, 4> color;
    std::array<float, 4> params;
    std::array<float, 4> radii;
    std::array<int16_t, 4> clip;
};
static_assert(sizeof(QuadInstance) == 120 && offsetof(QuadInstance, corners) == 0);

} // namespace ui_renderer_detail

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
        uint64_t key = 0;
        uint64_t last_used_frame = 0;
        IntrusiveLru<EffectCacheEntry>::Link lru{};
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
        uint32_t vertex_offset = 0, index_offset = 0, stride = 0, count = 0, vertex_count = 0;
        const uint32_t *indices = nullptr;
        uint32_t vertex_block = 0, fragment_block = 0;
        bool placed = false;
        /* Drawn as ui_quad instances: `count` and `vertex_count` are its instances, and it has no indices. */
        bool instanced = false;
        /* What it paints depends on its vertices' positions alone, so a copy moved by whole pixels draws it moved. */
        bool movable = false;
        /* A ui_quad mesh whose instances carry what its scissor lets through of it (or which its scissor does not cut):
           drawn under any scissor that lets through all it paints, so batches need no scissor of their own. */
        bool clipped = false;
        std::array<int32_t, 5> scissor{};
        std::array<float, 2> shift{};
        /* Before its shift, the edges of the whole pixels it can paint, and of those it leaves as they are (none when
           empty). */
        std::array<float, 4> cover{}, inside{};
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
        /* Its meshes drawn from kept entries, as a geometry cache hit each when it is drawn as kept. */
        uint32_t kept_meshes = 0;
        /* Whether every mesh is placed and none drawn directly, so `reach` bounds all it can paint: the union of the
           meshes' covers moved by their shifts, before its anchor's whole pixels. A run whose reach falls outside the
           target paints nothing, and is passed over without visiting its meshes. */
        bool bounded = false;
        std::array<double, 4> reach{};
    };
    /* An item of a prepared pass: its run, or none for the pass's own commands, and what the run draws. */
    struct ItemRecord {
        std::shared_ptr<const RenderRun> run;
        KeptRun kept;
    };
    /*
     * Meshes drawn as one (ADR 0010, section 6): from the one mesh's own indices, or from indices joined over its
     * members' vertices in place, or over a copy of their vertices moved by their own whole pixels; the joined
     * indices, and a copy, kept in pages or streamed. ui_quad meshes have no indices: their instances are drawn in
     * place when the members follow one another in a page, and from a copy otherwise. `head` holds the bindings,
     * uniforms, scissor and the shift it is drawn with, and where its vertices and indices are.
     */
    struct Batch {
        DrawMesh head;
        /* Its indices, or for ui_quad its instances. */
        uint32_t count = 0;
        /* Streamed this frame: where its joined indices, and a copy's vertices, are in its pass's streamed bytes. */
        bool streamed = false;
        std::size_t streamed_indices = 0, streamed_vertices = 0, streamed_vertex_bytes = 0;
        /* Anchor ID if every member came from a single anchor (0 when unanchored). */
        uint32_t anchor = 0;
        bool single_anchor = true;
    };
    /* A step of a prepared pass: a batch, or a command drawn directly. */
    struct Step {
        uint32_t batch = UINT32_MAX;
        const RenderCommand *command = nullptr;
        std::array<float, 2> offset{};
        uint32_t command_index = 0;
    };
    /*
     * Kept ui_quad meshes a scissor cuts, copied with that scissor's pixels in each instance's clip, by the mesh's
     * identity and those pixels: a scroll moves the mesh, not its scissor, so the copy stays what it was. Given back
     * after a few frames undrawn, as kept batches are.
     */
    struct ClipKey {
        uint64_t identity = 0;
        std::array<int32_t, 4> clip{};
        bool operator==(const ClipKey &) const = default;
    };
    struct ClipKeyHash {
        std::size_t operator()(const ClipKey &key) const {
            uint64_t hash = key.identity * UINT64_C(0x9e3779b97f4a7c15);
            for (const auto value : key.clip) hash = (hash ^ static_cast<uint32_t>(value)) * UINT64_C(1099511628211);
            return hash;
        }
    };
    struct ClippedMesh {
        RetainedGeometry::Range vertices{};
        /* Its identity as a batch member: apart from every kept mesh's, and new for each copy made. */
        uint64_t identity = 0;
        uint64_t used = 0;
    };
    /*
     * Where a draw can paint, in whole pixels (left, top, right, bottom, right and bottom exclusive), less a hole it
     * leaves as it is.
     */
    struct Area {
        std::array<int32_t, 4> rect{}, hole{};
    };
    /*
     * A step being gathered (ADR 0010, section 6): a command drawn directly, or a batch of meshes, each a member with
     * its own whole pixels beyond the batch's shift, what it paints and its place in paint order. A step's areas are
     * its draws', and `bounds` holds them all.
     */
    struct Member {
        DrawMesh mesh;
        std::array<float, 2> own{};
        uint32_t order = 0;
    };
    struct Gathered {
        bool batch = false;
        const RenderCommand *command = nullptr;
        std::array<float, 2> offset{};
        uint32_t command_index = 0, order = 0;
        DrawMesh head;
        /* The batch's shift, its scissor as pixels in its target, and whether its vertices are copied. */
        std::array<float, 2> shift{};
        std::array<int32_t, 4> clip{};
        bool copied = false;
        uint64_t copy_bytes = 0;
        uint32_t anchor = 0;
        bool single_anchor = true;
        std::vector<Member> members;
        std::array<int32_t, 4> bounds{};
        std::vector<Area> areas;
    };
    /*
     * Cached prefix of a continuing pass (`items[0 .. item_count - 1]`): steps before the lookback window are
     * finalized into `steps`/`batches`/`kept_keys`, while the last `<= lookback` steps stay in `tail_gathered` so
     * items from `item_count` onward see the exact same lookback window and merge/overlap identically.
     */
    struct PreparedPrefix {
        std::size_t item_count = 0;
        uint32_t command_index = 0;
        uint32_t order = 0;
        uint64_t kept_meshes = 0;
        std::vector<Step> steps;
        std::vector<Batch> batches;
        std::vector<uint64_t> kept_keys;
        std::vector<Gathered> tail_gathered;
        std::vector<std::pair<ClipKey, uint64_t>> clipped_keys;
        void clear() {
            item_count = 0;
            command_index = 0;
            order = 0;
            kept_meshes = 0;
            steps.clear();
            batches.clear();
            kept_keys.clear();
            tail_gathered.clear();
            clipped_keys.clear();
        }
    };
    struct RenderBand {
        uint32_t first_step = 0;
        uint32_t step_count = 0;
        uint32_t anchor = 0;
        bool single_anchor = false;
    };
    struct PreparedPass {
        bool prepared = false;
        std::vector<Step> steps;
        std::vector<Batch> batches;
        std::vector<RenderBand> bands;
        /* The joined indices and copied vertices of its batches streamed this frame, end to end. */
        std::vector<uint32_t> streamed_indices;
        std::vector<uint8_t> streamed_vertices;
        /* The kept batch each of its batches drew from, by place, as last prepared (0 for none). */
        std::vector<uint64_t> kept_keys;
        /* Its items as last prepared: the revision the plan gave them, with what they were made for. */
        uint64_t revision = 0;
        int width = 0, height = 0;
        uint64_t atlas_epoch = 0;
        bool batching = false;
        std::vector<RenderAnchor> anchors;
        std::vector<ItemRecord> records;
        PreparedPrefix prefix;
        std::vector<std::pair<ClipKey, uint64_t>> pass_clipped_keys;
        bool pass_clips_valid = false;
    };
    std::vector<PreparedPass> prepared_passes;
    /*
     * The batches of more than one mesh drawn in recent frames, by a hash of the meshes they join: one drawn again
     * within a few frames is given its indices (and a copy, its vertices) kept in pages, so drawing it uploads nothing.
     */
    struct KeptBatch {
        /* Its members' identities, and for a copy each member's own whole pixels, as bits. */
        std::vector<uint64_t> meshes;
        RetainedGeometry::Range range{}, vertices{};
        bool stored = false, copied = false;
        uint64_t used = 0;
        /* A copy of instances: each member's count, so a member replaced by one of as many is rewritten in place. */
        std::vector<uint32_t> counts;
        // Byte offset of the live instances inside a reserved range for a translated batch.
        uint32_t start = 0, stride = 0;
    };
    std::unordered_map<uint64_t, KeptBatch> kept_batches;
    std::unordered_map<ClipKey, ClippedMesh, ClipKeyHash> clipped_meshes;
    uint64_t clipped_serial = 0;
    std::vector<uint8_t> clip_scratch;
    std::vector<Gathered> gathered;
    std::vector<uint64_t> batch_identities, next_kept_keys;
    std::vector<uint32_t> batch_counts;
    std::vector<DrawMesh> draw_scratch;
    std::vector<ItemRecord> next_records;
    std::vector<uint8_t> placed_uniforms;
    std::vector<GeometryMesh> scratch_meshes;
    std::vector<ui_renderer_detail::QuadInstance> scratch_glyph_quads;
    std::vector<GeometryMesh> *preparing = nullptr;
    int prepare_width = 0, prepare_height = 0;
    AtlasTextureKey prepare_atlas{};

    nkgpu_renderer renderer{};
    nkgpu_shader solid_shader{};
    nkgpu_shader path_shader{};
    nkgpu_shader composite_shader{};
    nkgpu_shader effect_shader{};
    nkgpu_shader blur_shader{};
    nkgpu_shader drop_shadow_shader{};
    nkgpu_shader ui_fill_shader{};
    nkgpu_shader ui_glyph_shader{};
    nkgpu_shader ui_shadow_shader{};
    nkgpu_shader mask_shader{};
    nkgpu_shader surface_mesh_shader{};
    nkgpu_pipeline solid_pipeline{};
    /* Writes its color without blending: an offscreen target's clear on GL (see begin_target_pass). */
    nkgpu_pipeline clear_pipeline{};
    nkgpu_pipeline fill_stencil_pipeline{};
    nkgpu_pipeline fill_stencil_even_odd_pipeline{};
    nkgpu_pipeline fill_cover_pipeline{};
    nkgpu_pipeline path_pipeline{};
    nkgpu_pipeline path_cover_pipeline{};
    nkgpu_pipeline path_fringe_pipeline{};
    nkgpu_pipeline composite_pipeline{};
    nkgpu_pipeline effect_pipeline{};
    nkgpu_pipeline blur_pipeline{};
    nkgpu_pipeline drop_shadow_pipeline{};
    nkgpu_pipeline ui_fill_pipeline{};
    nkgpu_pipeline ui_glyph_pipeline{};
    nkgpu_pipeline ui_shadow_pipeline{};
    nkgpu_pipeline mask_pipeline{};
    nkgpu_pipeline surface_mesh_pipeline{};
    nkgpu_sampler sampler{};
    nkgpu_sampler glyph_sampler{};
    nkgpu_sampler surface_sampler{};
    nkgpu_sampler white_sampler{};
    nkgpu_image white_image{};
    nkgpu_buffer solid_vertices{};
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
    std::array<StreamPool, 4> streams;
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
    IntrusiveLru<EffectCacheEntry> raster_lru;
    uint64_t raster_cache_bytes = 0;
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
    bool supports_base_instance = false;
    bool in_frame = false;
    bool in_pass = false;
    /* Last GPU state emitted in the active pass so identical state is not re-emitted between batches. */
    struct PassEmitState {
        bool scissor_known = false;
        std::array<int32_t, 5> scissor{};
        nkgpu_pipeline pipeline{};
        nkgpu_buffer vertex_buffer0{};
        uint32_t vertex_offset0 = 0;
        bool vertex_buffer0_known = false;
        std::array<nkgpu_image, 2> images{};
        std::array<nk_graphics_image, 2> graphics_images{};
        std::array<nkgpu_sampler, 2> samplers{};
        std::array<uint8_t, 64> vertex_uniforms{};
        uint32_t vertex_uniform_size = 0;
        std::array<uint8_t, 64> fragment_uniforms{};
        uint32_t fragment_uniform_size = 0;
        void reset() {
            scissor_known = false;
            pipeline = {};
            vertex_buffer0 = {};
            vertex_offset0 = 0;
            vertex_buffer0_known = false;
            images = {};
            graphics_images = {};
            samplers = {};
            vertex_uniform_size = 0;
            fragment_uniform_size = 0;
        }
    };
    PassEmitState emit_state{};
    /* Sealed-submission recording for the frame in progress. */
    nkgpu_batch batch{};
    bool recording = false;
    bool encoding_pass = false;
    std::vector<uint8_t> record_commands;
    nk_surface_frame_target frame_target{};
    bool has_frame_target = false;
};

namespace ui_renderer_detail {

bool ensure_composite_pipeline(UiRendererImpl::State &state);
bool ensure_clear_pipeline(UiRendererImpl::State &state);
bool ensure_fill_stencil_pipeline(UiRendererImpl::State &state, bool even_odd);
bool ensure_path_pipeline(UiRendererImpl::State &state);
bool ensure_path_cover_pipeline(UiRendererImpl::State &state);
bool ensure_path_fringe_pipeline(UiRendererImpl::State &state);
bool ensure_effect_pipeline(UiRendererImpl::State &state);
bool ensure_blur_pipeline(UiRendererImpl::State &state);
bool ensure_drop_shadow_pipeline(UiRendererImpl::State &state);
bool ensure_mask_pipeline(UiRendererImpl::State &state);
bool ensure_surface_mesh_pipeline(UiRendererImpl::State &state);

struct TextureVertex {
    float x;
    float y;
    float u;
    float v;
};

struct SolidVertex {
    float x;
    float y;
};

struct PathVertex {
    float x;
    float y;
    float u;
    float v;
};

/* Glyph atlas modes in a ui_quad instance's `params.z` (see ui_quad.glsl). */
inline constexpr float kQuadAlphaGlyph = -2.0f, kQuadSdfGlyph = -3.0f, kQuadColorGlyph = -4.0f;

/*
 * A clip no target reaches: what a mesh carries when nothing but a scissor, if any, clips it. Targets are narrower
 * than the 16-bit range, so every pixel a target has is inside it.
 */
inline constexpr std::array<int16_t, 4> kNoClip{-32767, -32767, 32767, 32767};

/* A clip's pixel edges (left, top, right, bottom) as an instance carries them; edges of a target's pixels fit. */
inline std::array<int16_t, 4> quad_clip(const std::array<int32_t, 4> &pixels) {
    std::array<int16_t, 4> clip{};
    for (std::size_t index = 0; index < 4; ++index)
        clip[index] = static_cast<int16_t>(std::clamp<int32_t>(pixels[index], -32767, 32767));
    return clip;
}

inline bool fail(UiRendererImpl::State &state, const char *message) {
    state.error = message;
    return false;
}

inline bool gpu_result(UiRendererImpl::State &state, nkgpu_result result) {
    if (result == NKGPU_OK)
        return true;
    state.error = nkgpu_last_error();
    if (state.error.empty())
        state.error = "NativeKit GPU operation failed";
    return false;
}

/*
 * Command emission. A recorded frame collects packed command records in place
 * of applying them, and nkgpu_batch_append_command() validates and retains
 * every record when the pass closes. Nothing here touches GPU state, which is
 * what lets a frame be recorded while resources are still created eagerly.
 */
// Grows the stream once per record and returns its bytes for the caller to fill.
inline uint8_t *append_bytes(std::vector<uint8_t> &bytes, std::size_t size) {
    const std::size_t offset = bytes.size();
    bytes.resize(offset + size);
    return bytes.data() + offset;
}

inline uint8_t *write_u32(uint8_t *out, uint32_t value) {
    std::memcpy(out, &value, sizeof(value));
    return out + sizeof(value);
}

inline void append_record(std::vector<uint8_t> &bytes, uint32_t opcode,
                   std::initializer_list<uint32_t> payload) {
    const auto size = static_cast<uint32_t>(8 + payload.size() * sizeof(uint32_t));
    uint8_t *out = write_u32(write_u32(append_bytes(bytes, size), opcode), size);
    for (const uint32_t word : payload)
        out = write_u32(out, word);
}

inline std::vector<uint8_t> &command_bytes(UiRendererImpl::State &state) { return state.record_commands; }

inline bool emit_pipeline(UiRendererImpl::State &state, nkgpu_pipeline pipeline) {
    if (state.emit_state.pipeline.id == pipeline.id) return true;
    state.emit_state.pipeline = pipeline;
    // Uniforms belong to the bound pipeline's shader program, so a pipeline switch invalidates them.
    state.emit_state.vertex_uniform_size = 0;
    state.emit_state.fragment_uniform_size = 0;
    if (state.recording || state.encoding_pass) {
        append_record(command_bytes(state), NKGPU_COMMAND_APPLY_PIPELINE, {pipeline.id});
        return true;
    }
    return gpu_result(state, nkgpu_apply_pipeline(state.renderer, pipeline));
}

inline bool emit_vertex_buffer(UiRendererImpl::State &state, uint32_t slot, nkgpu_buffer buffer,
                        uint32_t offset) {
    if (slot == 0) {
        if (state.emit_state.vertex_buffer0_known &&
            state.emit_state.vertex_buffer0.id == buffer.id &&
            state.emit_state.vertex_offset0 == offset)
            return true;
        state.emit_state.vertex_buffer0 = buffer;
        state.emit_state.vertex_offset0 = offset;
        state.emit_state.vertex_buffer0_known = true;
    }
    if (state.recording || state.encoding_pass) {
        append_record(command_bytes(state), NKGPU_COMMAND_APPLY_VERTEX_BUFFER,
                      {slot, buffer.id, offset});
        return true;
    }
    return gpu_result(state, nkgpu_apply_vertex_buffer(state.renderer, slot, buffer, offset));
}

inline bool emit_index_buffer(UiRendererImpl::State &state, nkgpu_buffer buffer, uint32_t offset) {
    if (state.recording || state.encoding_pass) {
        append_record(command_bytes(state), NKGPU_COMMAND_APPLY_INDEX_BUFFER, {buffer.id, offset});
        return true;
    }
    return gpu_result(state, nkgpu_apply_index_buffer(state.renderer, buffer, offset));
}

inline bool emit_image(UiRendererImpl::State &state, uint32_t slot, nkgpu_image image) {
    if (slot < 2) {
        if (state.emit_state.images[slot].id == image.id && !state.emit_state.graphics_images[slot].id)
            return true;
        state.emit_state.images[slot] = image;
        state.emit_state.graphics_images[slot] = {};
    }
    if (state.recording || state.encoding_pass) {
        append_record(command_bytes(state), NKGPU_COMMAND_APPLY_IMAGE, {slot, image.id});
        return true;
    }
    return gpu_result(state, nkgpu_apply_image(state.renderer, slot, image));
}

inline bool emit_graphics_image(UiRendererImpl::State &state, uint32_t slot, nk_graphics_image image) {
    if (slot < 2) {
        if (state.emit_state.graphics_images[slot].id == image.id && !state.emit_state.images[slot].id)
            return true;
        state.emit_state.graphics_images[slot] = image;
        state.emit_state.images[slot] = {};
    }
    if (state.recording || state.encoding_pass) {
        append_record(command_bytes(state), NKGPU_COMMAND_APPLY_GRAPHICS_IMAGE, {slot, image.id});
        return true;
    }
    return gpu_result(state, nkgpu_apply_graphics_image(state.renderer, slot, image));
}

inline bool emit_sampler(UiRendererImpl::State &state, uint32_t slot, nkgpu_sampler sampler) {
    if (slot < 2) {
        if (state.emit_state.samplers[slot].id == sampler.id) return true;
        state.emit_state.samplers[slot] = sampler;
    }
    if (state.recording || state.encoding_pass) {
        append_record(command_bytes(state), NKGPU_COMMAND_APPLY_SAMPLER, {slot, sampler.id});
        return true;
    }
    return gpu_result(state, nkgpu_apply_sampler(state.renderer, slot, sampler));
}

inline bool emit_uniforms(UiRendererImpl::State &state, uint32_t slot, const uint8_t *data,
                   uint32_t size) {
    if (slot == 0 && size <= state.emit_state.vertex_uniforms.size()) {
        if (state.emit_state.vertex_uniform_size == size &&
            (size == 0 || std::memcmp(state.emit_state.vertex_uniforms.data(), data, size) == 0))
            return true;
        state.emit_state.vertex_uniform_size = size;
        if (size) std::memcpy(state.emit_state.vertex_uniforms.data(), data, size);
    } else if (slot == 1 && size <= state.emit_state.fragment_uniforms.size()) {
        if (state.emit_state.fragment_uniform_size == size &&
            (size == 0 || std::memcmp(state.emit_state.fragment_uniforms.data(), data, size) == 0))
            return true;
        state.emit_state.fragment_uniform_size = size;
        if (size) std::memcpy(state.emit_state.fragment_uniforms.data(), data, size);
    } else if (slot == 0) {
        state.emit_state.vertex_uniform_size = 0;
    } else if (slot == 1) {
        state.emit_state.fragment_uniform_size = 0;
    }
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

inline bool emit_scissor(UiRendererImpl::State &state, uint32_t enabled, int32_t x, int32_t y,
                  int32_t width, int32_t height) {
    const std::array<int32_t, 5> scissor{static_cast<int32_t>(enabled), x, y, width, height};
    if (state.emit_state.scissor_known && state.emit_state.scissor == scissor) return true;
    state.emit_state.scissor_known = true;
    state.emit_state.scissor = scissor;
    if (state.recording || state.encoding_pass) {
        append_record(command_bytes(state), NKGPU_COMMAND_APPLY_SCISSOR,
                      {enabled, static_cast<uint32_t>(x), static_cast<uint32_t>(y),
                       static_cast<uint32_t>(width), static_cast<uint32_t>(height)});
        return true;
    }
    return gpu_result(state, nkgpu_apply_scissor(state.renderer, enabled, x, y, width, height));
}

inline bool emit_draw(UiRendererImpl::State &state, uint32_t base, uint32_t count, uint32_t instances) {
    if (render_cost_enabled()) ++render_cost_draw_count();
    if (state.recording || state.encoding_pass) {
        append_record(command_bytes(state), NKGPU_COMMAND_DRAW, {base, count, instances});
        return true;
    }
    return gpu_result(state, nkgpu_draw(state.renderer, base, count, instances));
}

inline bool emit_draw_ex(UiRendererImpl::State &state, uint32_t base, uint32_t count, uint32_t instances,
                         uint32_t base_vertex, uint32_t base_instance) {
    if (render_cost_enabled()) ++render_cost_draw_count();
    if (state.recording || state.encoding_pass) {
        append_record(command_bytes(state), NKGPU_COMMAND_DRAW_EX,
                      {base, count, instances, base_vertex, base_instance});
        return true;
    }
    return gpu_result(state, nkgpu_draw_ex(state.renderer, base, count, instances, base_vertex, base_instance));
}

inline bool reserve_stream(UiRendererImpl::State &state, nkgpu_buffer base, uint32_t bytes,
                    nkgpu_buffer &selected);

inline bool reserve_stream(UiRendererImpl::State &state, nkgpu_buffer base, uint32_t bytes,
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

inline constexpr std::array<uint32_t, 6> kQuadIndices{0, 1, 2, 0, 2, 3};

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

/**
 * Draws ui_quad primitives, one instance each, from one draw of the unit quad's six vertices; kept as an instanced
 * mesh while preparing. Only glyphs need an atlas binding.
 */
inline bool draw_quads(UiRendererImpl::State &state, nkgpu_pipeline pipeline,
                       std::span<const QuadInstance> quads, nkgpu_image image = {},
                       nkgpu_sampler sampler = {}) {
    if (quads.empty()) return true;
    if ((!state.in_pass && !state.preparing) || quads.size() > UINT32_MAX / sizeof(QuadInstance))
        return fail(state, "invalid UI mesh or pass state");
    const auto *data = reinterpret_cast<const uint8_t *>(quads.data());
    const auto bytes = static_cast<uint32_t>(quads.size_bytes());
    if (state.preparing) {
        GeometryMesh mesh;
        mesh.pipeline = pipeline; mesh.sampler = sampler; mesh.image = image;
        mesh.atlas = state.prepare_atlas; mesh.stride = sizeof(QuadInstance); mesh.instanced = true;
        mesh.vertices.assign(data, data + bytes);
        const std::array<float, 4> viewport{static_cast<float>(state.prepare_width),
                                            static_cast<float>(state.prepare_height), 0, 0};
        const auto *uniforms = reinterpret_cast<const uint8_t *>(viewport.data());
        mesh.vertex_uniforms.assign(uniforms, uniforms + sizeof(viewport));
        mesh.placed = true;
        state.preparing->push_back(std::move(mesh));
        return true;
    }
    nkgpu_buffer page{};
    uint32_t offset = 0;
    if (!reserve_stream(state, state.solid_vertices, bytes, page) ||
        !gpu_result(state, nkgpu_buffer_append(state.renderer, page, data, bytes, &offset)))
        return false;
    const std::array<float, 4> viewport{static_cast<float>(state.width), static_cast<float>(state.height), 0, 0};
    if (!emit_pipeline(state, pipeline) || !emit_vertex_buffer(state, 0, page, offset) ||
        (image.id && !emit_image(state, 0, image)) || (sampler.id && !emit_sampler(state, 0, sampler)) ||
        !emit_uniforms(state, 0, reinterpret_cast<const uint8_t *>(viewport.data()), sizeof(viewport)) ||
        !emit_draw(state, 0, 6, static_cast<uint32_t>(quads.size())))
        return false;
    if (!state.encoding_pass) {
        ++state.stats.pipeline_changes;
        ++state.stats.binding_changes;
    }
    ++state.stats.draws;
    state.stats.transient_bytes += bytes;
    return true;
}

// Shared between the renderer's units; each is defined in the unit named above it.

// ui_renderer_passes.cpp
size_t pooled_transient_target_count(const UiRendererImpl::State &state);
uint64_t pooled_transient_target_bytes(const UiRendererImpl::State &state);
void trim_surfaces(UiRendererImpl::State &state);
void recycle_transient_targets(UiRendererImpl::State &state);
uint64_t cached_effect_bytes(const UiRendererImpl::State &state);
uint64_t cached_raster_bytes(const UiRendererImpl::State &state);
void destroy_cached_effect(UiRendererImpl::State &state,
                           UiRendererImpl::State::EffectCacheEntry &entry);
std::unordered_map<uint64_t, UiRendererImpl::State::EffectCacheEntry>::iterator
erase_raster_cache_entry(
    UiRendererImpl::State &state,
    std::unordered_map<uint64_t, UiRendererImpl::State::EffectCacheEntry>::iterator it);
UiRendererImpl::State::Target *resolve_target(UiRendererImpl::State &state, ResourceId id);
void trim_depth_scratch(UiRendererImpl::State &state);
uint64_t cache_resources(const UiRendererImpl::State &state);

// ui_renderer_draw.cpp
bool scissor_rect(bool enabled, float x, float y, float width, float height, std::array<int32_t, 5> &out);
bool upload_texture(UiRendererImpl::State &state, const PreparedTexture &source,
                    UiRendererImpl::State::PaintImage &image);
void trim_image_cache(UiRendererImpl::State &state);

// ui_renderer_glyphs.cpp
void trim_atlas_cache(UiRendererImpl::State &state);

} // namespace ui_renderer_detail

} // namespace nkui
