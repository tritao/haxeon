// State and helpers shared by the C API translation units (api*.cpp): the handle tables, their slot types, and the
// helpers one unit defines for another. Internal to the library; nothing here is exported. Each unit opens the namespace
// with a file-scope using-directive, so unqualified lookup in the units is the same as inside an anonymous namespace.
#pragma once

#include "nativekit_ui.h"
#include "nativekit_ui_layout.h"

#include "nativekit_graphics.h"

#include "compositor/compositor.h"
#include "display_list/display_list.h"
#include "layout/flat_id_map.h"
#include "layout/layout_render_compiler.h"
#include "layout/paint_scene.h"
#include "prepare/nanovg_path.h"
#include "prepare/text_engine.h"
#include "render/frame_resources.h"
#include "render/sealed_render_plan.h"
#include "render/ui_renderer.h"

#include <array>
#include <cstdint>
#include <deque>
#include <list>
#include <map>
#include <memory>
#include <mutex>
#include <shared_mutex>
#include <string>
#include <tuple>
#include <unordered_map>
#include <utility>
#include <vector>

namespace nkui_api {

struct DisplayListSlot {
    std::unique_ptr<nkui::DisplayList> list;
    std::vector<nkui::ResourceId> resources;
    uint32_t custom_refs = 0;
    uint16_t generation = 1;
    uint64_t revision = 1;
    /** Hash of the commands last submitted, so resubmitting identical commands is not seen as a change. */
    uint64_t content_hash = 0;
};

struct FontEntry {
    std::string path;
    nkui::FontFamily family = nkui::FontFamily::Default;
    std::shared_ptr<std::vector<uint8_t>> data;
};

struct ResourceSlot {
    nkui::ResourceKind kind{};
    uint16_t generation = 1;
    bool externally_alive = true;
    uint32_t display_refs = 0;
    std::vector<FontEntry> fonts;
    std::shared_ptr<nkui::FontCollection> font_collection;
    bool system_fallbacks = false;
    std::shared_ptr<nkui::TextEngine> text;
    // Shared so a frame binds it with its lifetime: the renderers release its target once it is gone.
    std::shared_ptr<nkui::SurfaceProducer> surface;
    nk_graphics_image graphics_image{};
    std::map<std::tuple<int32_t, uint32_t, uint32_t>, std::shared_ptr<nkui::PreparedGlyphs>> visible_text_glyphs;
    std::map<std::pair<int32_t, uint32_t>, std::shared_ptr<const nkui::PreparedGlyphs>> visible_line_glyphs;
    nkui::PreparedGlyphs text_glyphs;
    std::unordered_map<int32_t, nkui::PreparedGlyphs> scaled_text_glyphs;
    nkui_color text_color{1.0f, 1.0f, 1.0f, 1.0f};
    std::vector<nkui::GlyphColorRange> text_color_ranges;
    // A row texture is useful only when placement repeats. Moving text keeps
    // the direct glyph path instead of creating one-use render targets.
    bool row_placement_known = false;
    std::array<float, 6> row_placement{};
    // Admit only repeated row contents, not a new GPU target for every edit.
    // Track publications rather than line indices so edits can move cached rows.
    // Entries are pruned to the current visible rows (at most 96).
    std::unordered_map<uint64_t, bool> row_raster_candidates;
    uint64_t text_content_revision = 1;
    float text_width = 0.0f;
    /* The layout this text-layout resource shows, which its engine holds. */
    nkui::TextLayoutId text_layout_held = 0;
    nkui::TextLayoutOptions text_options{};
    std::unique_ptr<nkui::NanoVGPath> path;
    nkui_color color{};
    nkui::PreparedPaintKind paint_kind = nkui::PreparedPaintKind::Solid;
    std::array<float, 2> gradient_start{};
    std::array<float, 2> gradient_end{};
    std::vector<nkui_gradient_stop> gradient_stops;
    uint32_t image_width = 0;
    uint32_t image_height = 0;
    nkui_image_format image_format = NKUI_IMAGE_FORMAT_INVALID;
    nkui_image_filter image_filter = NKUI_IMAGE_FILTER_LINEAR;
    std::vector<uint8_t> pixels;
};

struct PathCacheKey {
    uint32_t path = 0;
    std::array<uint32_t, 6> transform{};
    uint32_t pixel_scale = 0;
    uint32_t kind = 0;
    uint32_t stroke_width = 0;
    uint32_t line_cap = 0;
    uint32_t line_join = 0;
    uint32_t miter_limit = 0;

    bool operator==(const PathCacheKey &other) const {
        return path == other.path && transform == other.transform &&
               pixel_scale == other.pixel_scale && kind == other.kind &&
               stroke_width == other.stroke_width && line_cap == other.line_cap &&
               line_join == other.line_join && miter_limit == other.miter_limit;
    }
};

struct PathCacheKeyHash {
    size_t operator()(const PathCacheKey &key) const {
        size_t hash = key.path * 0x9E3779B1u;
        for (const uint32_t value : key.transform)
            hash = (hash * 0x9E3779B1u) ^ value;
        hash = (hash * 0x9E3779B1u) ^ key.pixel_scale;
        hash = (hash * 0x9E3779B1u) ^ key.kind;
        hash = (hash * 0x9E3779B1u) ^ key.stroke_width;
        hash = (hash * 0x9E3779B1u) ^ key.line_cap;
        hash = (hash * 0x9E3779B1u) ^ key.line_join;
        return (hash * 0x9E3779B1u) ^ key.miter_limit;
    }
};

struct PreparedPathCacheEntry {
    std::list<PathCacheKey>::iterator recency;
    std::shared_ptr<const nkui::PreparedGeometry> geometry;
};

struct CustomEffectRegistrationStorage {
    uint32_t registration_id = 0;
    std::string name;
    std::string glsl410_fragment;
    std::string glsl300es_fragment;
    std::string hlsl5_fragment;
    std::string metal_macos_fragment;
    uint32_t parameter_components = 0;
    uint32_t pass_count = 1;
    uint32_t sampling_inputs = 1;
    std::array<float, 4> ink_overflow{};

    nkui::CustomEffectRegistration native() const {
        return {registration_id,
                name.c_str(),
                glsl410_fragment.empty() ? nullptr : glsl410_fragment.c_str(),
                glsl300es_fragment.empty() ? nullptr : glsl300es_fragment.c_str(),
                hlsl5_fragment.empty() ? nullptr : hlsl5_fragment.c_str(),
                metal_macos_fragment.empty() ? nullptr : metal_macos_fragment.c_str(),
                parameter_components,
                pass_count,
                sampling_inputs,
                ink_overflow};
    }
};

struct RendererSlot {
    std::unique_ptr<nkui::UiRenderer> renderer;
    nk_graphics_api backend_api = 0;
    nk_graphics_device backend_device{};
    uint64_t backend_native_device = 0;
    uint64_t backend_native_context = 0;
    uint32_t backend_context_generation = 0;
    bool active = false;
    /* Frame steps registered and not yet run, which still use the backend: destroy waits for them. */
    uint32_t steps_to_run = 0;
    nkui::Compositor compositor;
    std::unordered_map<PathCacheKey, PreparedPathCacheEntry, PathCacheKeyHash> paths;
    std::list<PathCacheKey> path_recency;
    std::vector<CustomEffectRegistrationStorage> custom_effects;
    std::size_t registered_custom_effects = 0;
    nkui::UiGpuStats retired_gpu{};
    nkui_renderer_stats stats{};
    /* Set by nkui_renderer_set_gpu_frame_timing, and handed to each backend renderer the slot gets. */
    bool gpu_frame_timing = false;
    /* The newest GPU frame time, published by the render thread after each frame so a poll never waits for one. */
    uint64_t gpu_last_frame_ns = 0;
    uint64_t gpu_timed_frames = 0;
    uint16_t generation = 1;
};

struct LayoutSessionState : std::enable_shared_from_this<LayoutSessionState> {
    std::mutex mutex;
    std::unique_ptr<nkui::PaintScene> scene;
    nkui::LayoutRenderCompiler compiler;
    nkui::LayoutRenderFrame frame;
    struct RetainedNode {
        nkui::LayoutNode *value = nullptr;
        RetainedNode *parent = nullptr;
        uint64_t visit = 0;
        uint64_t removed = 0;
        uint64_t updated = 0;
        uint64_t added_epoch = 0;
        uint64_t children_epoch = 0;
        uint64_t placed_epoch = 0;
        uint64_t verified_epoch = 0;
        uint32_t placed_parent = 0;
        RetainedNode *placed_parent_node = nullptr;
        std::vector<RetainedNode *> children;
    };
    struct NodeChunk {
        std::array<nkui::LayoutNode, 128> values;
        std::array<RetainedNode, 128> nodes;
    };
    std::vector<std::unique_ptr<NodeChunk>> node_chunks;
    std::vector<RetainedNode *> free_nodes;
    RetainedNode *acquire_node(nkui::LayoutNode &&value) {
        if (free_nodes.empty()) {
            auto chunk = std::make_unique<NodeChunk>();
            for (std::size_t index = chunk->nodes.size(); index > 0; --index) {
                chunk->nodes[index - 1].value = &chunk->values[index - 1];
                free_nodes.push_back(&chunk->nodes[index - 1]);
            }
            node_chunks.push_back(std::move(chunk));
        }
        auto *node = free_nodes.back(); free_nodes.pop_back();
        *node->value = std::move(value);
        node->parent = nullptr;
        node->visit = 0;
        node->removed = 0;
        node->updated = 0;
        node->added_epoch = 0;
        node->children_epoch = 0;
        node->placed_epoch = 0;
        node->verified_epoch = 0;
        node->placed_parent = 0;
        node->placed_parent_node = nullptr;
        node->children.clear();
        return node;
    }
    void release_node(RetainedNode *node) {
        if (node->value->text.capacity() > 256)
            std::string{}.swap(node->value->text);
        else
            node->value->text.clear();
        node->children.clear();
        free_nodes.push_back(node);
    }
    nkui::FlatIdMap<RetainedNode *> node_storage;
    RetainedNode *root = nullptr;
    /* The nodes in tree order with their parents' positions, made when something reads them (a full submit, a rebuild
       of the paint scene, verification): a patch changes only the child lists it carries. */
    std::vector<const nkui::LayoutNode *> ordered_nodes;
    std::vector<RetainedNode *> ordered_slots;
    std::vector<int32_t> ordered_parents;
    bool ordered_current = true;
    void ensure_order() {
        if (ordered_current) return;
        ordered_nodes.clear();
        ordered_slots.clear();
        ordered_parents.clear();
        std::vector<std::pair<RetainedNode *, int32_t>> stack;
        if (root) stack.push_back({root, -1});
        while (!stack.empty()) {
            const auto [slot, parent] = stack.back();
            stack.pop_back();
            const auto index = static_cast<int32_t>(ordered_nodes.size());
            slot->value->parent = parent;
            ordered_nodes.push_back(slot->value);
            ordered_slots.push_back(slot);
            ordered_parents.push_back(parent);
            for (auto child = slot->children.rbegin(); child != slot->children.rend(); ++child)
                stack.push_back({*child, index});
        }
        ordered_current = true;
    }
    std::vector<const nkui::LayoutNode *> pending_nodes;
    std::vector<RetainedNode *> pending_slots;
    std::vector<int32_t> pending_parents;
    /* Patch validation/publish scratch buffers kept across commits to avoid per-frame hash-node allocations. */
    struct ParentRange {
        RetainedNode *owner = nullptr;
        std::size_t offset = 0;
        std::size_t count = 0;
    };
    std::vector<RetainedNode *> scratch_update_slots;
    std::vector<RetainedNode *> scratch_added_nodes;
    std::vector<RetainedNode *> scratch_placed;
    std::vector<RetainedNode *> scratch_child_slots;
    std::vector<ParentRange> scratch_parent_ranges;
    std::vector<RetainedNode *> scratch_removed;
    std::vector<const nkui::LayoutNode *> scratch_set;
    uint64_t visit_epoch = 0;
    /* The scene store the framework writes its records into (nkui_layout_session_scene): a header, then records, words
       and text at the offsets it gives. Native owns it so that every target addresses it the same way; the capacities
       kept here, not the header's copies, bound what a commit reads. */
    struct SceneStore {
        std::unique_ptr<uint32_t[]> memory;
        std::size_t words = 0;
        uint32_t node_capacity = 0, nodes_offset = 0;
        uint32_t word_capacity = 0, words_offset = 0;
        uint32_t text_capacity = 0, text_offset = 0;
    } scene_store;
    std::vector<nkui::LayoutNode> parsed_updates;
    nkui::LayoutInputChanges input_changes;
    std::unordered_map<uint32_t, nkui_display_list> custom_paints;
    std::unordered_map<uint32_t, nkui_display_list> custom_paint_composites;
    std::unordered_map<uint32_t, nkui_layout_cache_policy> cache_policies;
    struct CustomPlanCacheEntry {
        uint32_t list_handle = 0;
        uint64_t list_revision = 0;
        nkui::ResourceId compile_target{};
        nkui::RenderPlan plan;
    };
    std::unordered_map<uint32_t, CustomPlanCacheEntry> custom_plan_cache;
    bool fonts_configured = false;
    bool submitted = false;
    /* Counts the layout results this session has published; a render plan made from one stays valid until it changes. */
    uint64_t render_epoch = 1;

    /* What a sealed frame read from a mutable resource when it was built: the resource and its state then. */
    struct PlanDependency {
        nkui_resource handle{};
        std::array<uint64_t, 6> state{};
    };
    /* The last sealed frame, kept so a frame whose inputs did not change submits it again instead of compiling the
       plan and publishing its glyphs a second time. */
    struct ReusablePlan {
        bool valid = false;
        /* Set once two builds in a row saw the same inputs, so one-frame promotions such as row textures have settled. */
        bool settled = false;
        bool borrowed = false;
        uint64_t epoch = 0;
        uint64_t frame_key = 0;
        uint64_t lists_key = 0;
        std::shared_ptr<const nkui::SealedRenderPlan> plan;
        std::vector<nkui::TextEngine *> text_engines;
        std::vector<std::shared_ptr<nkui::TextEngine>> text_engine_owners;
        std::vector<PlanDependency> dependencies;
        uint64_t render_plan_commands = 0;
        uint64_t custom_paint_bytes = 0;
        uint64_t session_atlas_key = 0;
        uint64_t session_layout_generation = 0;
        uint64_t session_font_generation = 0;
    } reusable_plan;
    /* The frame the last submit was made for: the window clips to it, so it is an input beside the records. */
    float snapshot_width = -1.0f;
    float snapshot_height = -1.0f;
};

struct LayoutSessionSlot {
    std::shared_ptr<LayoutSessionState> session;
    uint16_t generation = 1;
};

struct RenderSubmission {
    nkui_renderer renderer{};
    nk_surface surface = NK_INVALID_HANDLE;
    nk_surface_frame frame = NK_INVALID_HANDLE;
    nk_surface_frame_target frame_target{};
    std::shared_ptr<const nkui::SealedRenderPlan> plan;
    std::vector<nkui::TextEngine *> text_engines;
    std::vector<std::shared_ptr<nkui::TextEngine>> text_engine_owners;
    std::shared_ptr<LayoutSessionState> session_owner;
    uint64_t acquired_at_ns = 0;
    uint64_t enqueued_at_ns = 0;
    uint64_t build_time_ns = 0;
    bool render_failed = false;
    /* Counted in its renderer's steps_to_run until it has run, or is released without running. */
    bool counted = false;
};

extern std::mutex lists_mutex;
extern std::vector<DisplayListSlot> &lists;
extern std::mutex resources_mutex;
extern std::vector<ResourceSlot> &resources;
extern std::mutex renderers_mutex;
extern std::deque<RendererSlot> &renderers;
extern std::mutex layout_sessions_mutex;
extern std::vector<LayoutSessionSlot> &layout_sessions;
extern std::shared_mutex renderer_execution_mutex;
extern std::mutex renderer_cpu_mutex;

inline uint32_t make_handle(uint16_t generation, uint16_t slot) {
    return (static_cast<uint32_t>(generation) << 16) | slot;
}

inline DisplayListSlot *resolve(nkui_display_list handle) {
    const uint16_t slot = static_cast<uint16_t>(handle.id);
    const uint16_t generation = static_cast<uint16_t>(handle.id >> 16);
    if (!slot || slot > lists.size())
        return nullptr;
    auto &entry = lists[slot - 1];
    return entry.list && entry.generation == generation ? &entry : nullptr;
}

inline ResourceSlot *resolve(nkui_resource handle, nkui::ResourceKind expected) {
    const nkui::ResourceId id{handle.id};
    if (!nkui::is_resource_id(id, expected))
        return nullptr;
    const uint16_t slot = static_cast<uint16_t>(handle.id);
    const uint16_t generation = static_cast<uint16_t>((handle.id >> 16) & 0x0FFF);
    if (!slot || slot > resources.size())
        return nullptr;
    auto &entry = resources[slot - 1];
    return entry.kind == expected && entry.generation == generation && entry.externally_alive
               ? &entry
               : nullptr;
}

inline ResourceSlot *resolve_retained(nkui_resource handle, nkui::ResourceKind expected) {
    const nkui::ResourceId id{handle.id};
    if (!nkui::is_resource_id(id, expected))
        return nullptr;
    const uint16_t slot = static_cast<uint16_t>(handle.id);
    const uint16_t generation = static_cast<uint16_t>((handle.id >> 16) & 0x0FFF);
    if (!slot || slot > resources.size())
        return nullptr;
    auto &entry = resources[slot - 1];
    return entry.kind == expected && entry.generation == generation ? &entry : nullptr;
}

inline RendererSlot *resolve(nkui_renderer handle) {
    const uint16_t slot = static_cast<uint16_t>(handle.id);
    const uint16_t generation = static_cast<uint16_t>(handle.id >> 16);
    if (!slot || slot > renderers.size())
        return nullptr;
    auto &entry = renderers[slot - 1];
    return entry.active && entry.generation == generation ? &entry : nullptr;
}

inline LayoutSessionState *resolve(nkui_layout_session handle) {
    const uint16_t slot = static_cast<uint16_t>(handle.id);
    const uint16_t generation = static_cast<uint16_t>(handle.id >> 16);
    if (!slot || slot > layout_sessions.size())
        return nullptr;
    auto &entry = layout_sessions[slot - 1];
    return entry.session && entry.generation == generation ? entry.session.get() : nullptr;
}

inline uint64_t elapsed_ns(uint64_t start, uint64_t end) noexcept {
    return end >= start ? end - start : 0;
}

// api_resources.cpp
nkui_result allocate_resource(nkui::ResourceKind kind, nkui_resource *out, ResourceSlot **out_slot);
void release_resource_slot(ResourceSlot &slot);

// api_text.cpp
void tint_text_glyphs(nkui::PreparedGlyphs &glyphs, const nkui_color &color,
                       const std::vector<nkui::GlyphColorRange> &ranges = {});
nkui::GlyphTint glyph_tint_from_color(const nkui_color &color);
bool text_options_from_api(const nkui_text_style *text_style,
                           const nkui_paragraph_style *paragraph_style,
                           nkui::TextLayoutOptions &out);

// api_render.cpp
nkui_result map_surface_status(nk_result status);
nkui_result map_renderer_failure(const nkui::UiRenderer *renderer);
void discard_stale_renderer(RendererSlot &slot, const nk_surface_frame_target &target);
nkui_result register_custom_effects(RendererSlot &slot);
void retain_text_engine(const std::shared_ptr<nkui::TextEngine> &engine,
                        std::vector<nkui::TextEngine *> &engines,
                        std::vector<std::shared_ptr<nkui::TextEngine>> &owners);
nkui_result register_ui_frame_step(std::unique_ptr<RenderSubmission> submission,
                                  nk_surface_frame_step *out_step);
bool submit_standalone_frame(std::unique_ptr<RenderSubmission> submission);

// api_frame_prepare.cpp
nkui_result text_resource_failure(nkui_result fallback);
void add_effect_cache_pixel_scale(nkui::RenderPlan &plan, float pixel_scale);
PathCacheKey path_cache_key(nkui_resource path, const std::array<float, 6> &transform,
                            float pixel_scale, const nkui::RenderCommand &command);
std::pair<uint32_t, uint32_t> visible_text_line_range(
    ResourceSlot &layout, const nkui::RenderCommand &command,
    const std::array<float, 6> &transform, const nkui_frame_info &frame,
    const nkui::RenderTargetDescriptor &target);
nkui::GlyphWindow visible_text_window(
    const nkui::RenderCommand &command, const std::array<float, 6> &transform,
    const nkui_frame_info &frame, const nkui::RenderTargetDescriptor &target);
nkui::GlyphWindow row_window(nkui::GlyphWindow window, float row_x);
std::shared_ptr<nkui::PreparedGlyphs> prepare_visible_text(
    ResourceSlot &layout, const nkui::RenderCommand &command,
    const std::array<float, 6> &transform, const nkui_frame_info &frame,
    const nkui::RenderTargetDescriptor &target, int32_t scale_key, float scale);
nkui::ResourceId backdrop_root_target();
void append_backdrop_window_composite(nkui::RenderPlan &plan, nkui::ResourceId root_target,
                                      nkui::ResourceId window_target, bool load_existing);
void accumulate_render_plan_stats(nkui_renderer_stats &stats, const nkui::RenderPlan &plan);
std::array<float, 6> tessellation_transform(const std::array<float, 6> &transform);
std::array<float, 6> placement_transform(const std::array<float, 6> &transform);
PreparedPathCacheEntry *prepare_cached_path(RendererSlot &renderer, nkui_resource path_handle,
                                            const ResourceSlot &path,
                                            const std::array<float, 6> &transform,
                                            float pixel_scale, const nkui::RenderCommand &command);
nkui::PreparedPaint paint_color(ResourceSlot *paint, const std::array<float, 6> &tessellation);

} // namespace nkui_api
