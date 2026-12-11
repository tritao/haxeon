#ifndef NATIVEKIT_UI_RENDERER_H
#define NATIVEKIT_UI_RENDERER_H

#include "nativekit_graphics.h"
#include "nativekit_gpu.h"
#include "display_list/display_list.h"
#include "prepare/nanovg_path.h"
#include "prepare/text_engine.h"

#include <array>
#include <cstdint>
#include <functional>
#include <memory>
#include <span>

namespace nkui {

struct RenderPlan;
struct RenderCommand;
class FrameResources;


struct SurfaceDescriptor;

/** Native-owned shader sources and execution contract for one custom effect. */
struct CustomEffectRegistration {
    uint32_t registration_id = 0;
    const char *name = nullptr;
    const char *glsl410_fragment = nullptr;
    const char *glsl300es_fragment = nullptr;
    const char *hlsl5_fragment = nullptr;
    const char *metal_macos_fragment = nullptr;
    uint32_t parameter_components = 0;
    uint32_t pass_count = 1;
    uint32_t sampling_inputs = 1;
    std::array<float, 4> ink_overflow{};
};

struct UiGpuStats {
    uint64_t frames = 0;
    uint64_t passes = 0;
    uint64_t draw_calls = 0;
    uint64_t buffers_live = 0;
    uint64_t images_live = 0;
    uint64_t samplers_live = 0;
    uint64_t shaders_live = 0;
    uint64_t pipelines_live = 0;
    uint64_t render_targets_live = 0;
    uint64_t buffer_bytes = 0;
    uint64_t image_bytes = 0;
    uint64_t render_target_bytes = 0;
    uint64_t upload_bytes = 0;
    uint64_t resource_creations = 0;
    uint64_t resource_destructions = 0;
    uint64_t surface_recreations = 0;
    uint64_t device_losses = 0;
    uint64_t failed_allocations = 0;
};

struct UiRendererStats {
    uint32_t passes = 0;
    uint32_t draws = 0;
    /** State records actually submitted: an encoded pass counts them after redundant-state removal. */
    uint32_t pipeline_changes = 0;
    uint32_t binding_changes = 0;
    uint32_t uniform_changes = 0;
    uint64_t submitted_command_bytes = 0;
    uint32_t image_uploads = 0;
    uint64_t uploaded_bytes = 0;
    uint32_t atlas_full_uploads = 0;
    uint32_t atlas_subregion_uploads = 0;
    uint32_t atlas_full_upload_fallbacks = 0;
    uint32_t atlas_reallocations = 0;
    uint64_t atlas_dirty_bytes = 0;
    uint64_t atlas_dirty_capacity_bytes = 0;
    uint64_t atlas_subregion_bytes = 0;
    uint64_t atlas_uploaded_bytes = 0;
    uint64_t transient_bytes = 0;
    uint32_t gpu_resources = 0;
    uint64_t render_plan_commands = 0;
    uint64_t display_list_count = 0;
    uint64_t display_list_bytes = 0;
    /** Frames recorded into a sealed submission batch instead of drawn inline. */
    uint64_t recorded_frames = 0;
    uint64_t atlas_pages = 0;
    uint64_t atlas_bytes = 0;
    uint64_t glyph_uploads = 0;
    uint64_t glyphs_rasterized = 0;
    uint64_t atlas_rebuilds = 0;
    uint64_t atlas_partial_updates = 0;
    uint64_t atlas_dirty_upload_bytes = 0;
    uint64_t atlas_scale_generation = 0;
    uint64_t text_layout_cache_hits = 0;
    uint64_t text_layout_cache_misses = 0;
    uint64_t custom_paint_nodes = 0;
    uint64_t custom_paint_bytes = 0;
    uint64_t transient_target_pool_hits = 0;
    uint64_t transient_target_pool_misses = 0;
    uint64_t transient_target_pool_count = 0;
    uint64_t transient_target_pool_bytes = 0;
    uint64_t effect_cache_hits = 0;
    uint64_t effect_cache_misses = 0;
    uint64_t effect_cache_entries = 0;
    uint64_t effect_cache_bytes = 0;
    uint64_t raster_cache_hits = 0;
    uint64_t raster_cache_misses = 0;
    uint64_t raster_cache_entries = 0;
    uint64_t surface_targets_live = 0;
    uint64_t raster_cache_bytes = 0;
    uint64_t cache_resources = 0;
    UiGpuStats gpu{};
};

struct SurfaceMeshVertex {
    float x;
    float y;
    float z;
    uint8_t red;
    uint8_t green;
    uint8_t blue;
    uint8_t alpha;
};

struct SurfaceMeshView {
    std::span<const SurfaceMeshVertex> vertices;
    std::span<const uint32_t> indices;
    std::array<float, 16> model_view_projection{};
};

/** Stream pages are retained and reused; this budget excludes images and targets. */
struct UiStreamBufferConfig {
    uint32_t vertex_page_bytes = 4 * 1024 * 1024;
    uint32_t index_page_bytes = 4 * 1024 * 1024;
    uint32_t small_vertex_page_bytes = 1024 * 1024;
    uint64_t memory_budget_bytes = 64 * 1024 * 1024;
};

class UiRenderer {
  public:
    virtual ~UiRenderer() = default;
    /** Encode backend commands per pass while the executor exclusively owns the frame. */
    virtual bool encodePassCommands() { return true; }
    virtual bool prepareCommands(const RenderPlan &, const FrameResources &, int, int) { return true; }
    /** Draws a command of a prepared pass that is drawn directly: the command, its offset and its index in the pass. */
    using PreparedCommandDraw = std::function<bool(const RenderCommand &, const std::array<float, 2> &, uint32_t)>;
    /** Whether `prepareCommands` prepared pass `pass` of the plan, to be drawn by `drawPreparedPass`. */
    virtual bool preparedPass(std::size_t) const { return false; }
    /** Draws a prepared pass: its kept meshes in batches, and each command drawn directly through `draw`. */
    virtual bool drawPreparedPass(std::size_t, const PreparedCommandDraw &) { return false; }
    virtual std::array<uint64_t, 3> geometryCacheStats() const { return {}; }

    virtual bool initialize() = 0;
    virtual bool valid() const = 0;
    virtual bool lost() const = 0;
    virtual nkgpu_renderer gpuRenderer() const = 0;
    /**
     * Starts a frame. When `record` is set the frame is recorded into a sealed
     * submission batch and replayed by endFrame(); otherwise it is drawn inline.
     * Frames that composite a live surface producer cannot be recorded, because
     * the producer renders through callbacks rather than recorded commands.
     */
    virtual bool beginFrame(bool record, const nk_surface_frame_target *frame_target = nullptr) = 0;
    virtual bool beginWindowPass(int width, int height, bool clear) = 0;
    virtual bool beginTargetPass(ResourceId target, int width, int height, bool load_existing) = 0;
    /** Begin an effect output pass, reusing a persistent cached result when its key matches. */
    virtual bool beginEffectPass(ResourceId target, uint64_t cache_key, int width, int height,
                                 bool &cache_hit) = 0;
    /** Begin a cached raster pass containing ordinary draw commands. */
    virtual bool beginRasterPass(ResourceId target, uint64_t cache_key, int width, int height,
                                 bool &cache_hit) = 0;
    virtual bool beginSurfacePass(ResourceId target, const SurfaceDescriptor &description,
                                  bool load_existing) = 0;
    virtual bool drawSurfaceMesh(const SurfaceMeshView &mesh) = 0;
    virtual bool surfaceHasContent(ResourceId target) const = 0;
    virtual bool surfaceIsCurrent(ResourceId target, uint32_t generation,
                                  const SurfaceDescriptor &description) const = 0;
    /* `owner` lives as long as the surface's resource: once it expires, the renderer releases the surface's target. */
    virtual void markSurfaceCurrent(ResourceId target, uint32_t generation,
                                    const SurfaceDescriptor &description,
                                    std::weak_ptr<const void> owner) = 0;
    virtual bool setScissor(bool enabled, float x = 0.0f, float y = 0.0f, float width = 0.0f,
                            float height = 0.0f) = 0;
    virtual bool drawPath(const PreparedPathData &path, uint32_t operation_index,
                          float opacity = 1.0f) = 0;
    virtual bool drawPath(const PreparedPathData &path, uint32_t operation_index,
                          const float transform[6], float opacity = 1.0f) = 0;
    virtual bool drawImage(const PreparedTexture &image, float x, float y, float width,
                           float height, const float transform[6], float opacity = 1.0f) = 0;
    /** Paints a geometry-aware rounded-rectangle shadow without filtering a subtree. */
    virtual bool drawBoxShadow(float x, float y, float width, float height,
                               const float transform[6], float opacity,
                               const BoxShadowDescriptor &shadow) = 0;
    /** Insets and aligns rectangular borders in final device space. */
    virtual bool drawRectBorder(float, float, float, float, const float[6], float,
                                const RectBorderDescriptor &) = 0;
    /** Uploads dirty atlas regions and any `(texture, generation)` pages missing from this renderer; `include_clean` forces re-uploading already-present clean pages. */
    virtual bool uploadAtlases(TextEngine &engine, bool include_clean = false) = 0;
    virtual bool drawGlyphs(const PreparedGlyphs &glyphs, float opacity = 1.0f) = 0;
    virtual bool drawGlyphs(const PreparedGlyphs &glyphs, const float transform[6], float origin_x,
                            float origin_y, float opacity = 1.0f) = 0;
    virtual bool compositeImage(ResourceId target, float x, float y, float width, float height,
                                const float transform[6], float opacity,
                                const std::array<float, 2> &source_uv_extent = {1, 1}) = 0;
    virtual bool compositeImage(nk_graphics_image image, float x, float y, float width,
                                float height, const float transform[6], float opacity,
                                const std::array<float, 2> &source_uv_extent = {1, 1}) = 0;
    /** Applies one backend-neutral effect to the currently active target. */
    virtual bool applyEffect(ResourceId source, const EffectDescriptor &effect) = 0;
    /** Applies an effect while sampling a bounded source rectangle, used by backdrop capture. */
    virtual bool applyEffectRegion(ResourceId source, const EffectDescriptor &effect, float x,
                                   float y, float width, float height) {
        (void)x;
        (void)y;
        (void)width;
        (void)height;
        return applyEffect(source, effect);
    }
    /** Applies a registered custom effect; shader and pipeline ownership stays native. */
    virtual bool applyCustomEffect(ResourceId source, const CustomEffectDescriptor &effect) {
        (void)source;
        (void)effect;
        return false;
    }
    /** Region variant used by bounded capture passes. */
    virtual bool applyCustomEffectRegion(ResourceId source, const CustomEffectDescriptor &effect,
                                         float x, float y, float width, float height) {
        (void)x;
        (void)y;
        (void)width;
        (void)height;
        return applyCustomEffect(source, effect);
    }
    /** Registers a backend-specific shader implementation for a custom effect. */
    virtual bool registerCustomEffect(const CustomEffectRegistration &registration) {
        (void)registration;
        return false;
    }
    /** Applies a separate source-alpha mask to the currently active target. */
    virtual bool applyMask(ResourceId source, const MaskDescriptor &mask,
                           const PreparedTexture *image) = 0;
    virtual bool endPass() = 0;
    virtual bool endFrame() = 0;
    /** Discards incomplete recorded commands without presenting a partial frame. */
    virtual void abortFrame() { endFrame(); }
    virtual bool resourceLimited() const { return false; }
    virtual UiRendererStats stats() const = 0;
    virtual const char *lastError() const = 0;
};

std::unique_ptr<UiRenderer> create_ui_renderer(nk_surface surface);
std::unique_ptr<UiRenderer> create_ui_renderer(nk_surface surface,
                                               const nk_surface_frame_target *frame_target);
std::unique_ptr<UiRenderer> create_ui_renderer(nk_surface surface,
    const nk_surface_frame_target *frame_target, const UiStreamBufferConfig &streams);

} // namespace nkui

#endif
