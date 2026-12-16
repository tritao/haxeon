#ifndef NATIVEKIT_UI_LAYOUT_RENDER_COMPILER_H
#define NATIVEKIT_UI_LAYOUT_RENDER_COMPILER_H

#include "compositor/render_plan.h"
#include "layout/layout_types.h"
#include "layout/paint_scene.h"
#include "render/frame_resources.h"

#include <cstddef>
#include <cstdint>
#include <memory>
#include <string>
#include <unordered_map>
#include <unordered_set>
#include <vector>

namespace nkcanvas {

struct LayoutRenderCompileError {
    /** The node the compiler stopped at, or 0. */
    uint32_t node_id = 0;
    const char *message = nullptr;
};

/**
 * Owns the prepared resources referenced by one layout render plan, and each node's run: the commands it was last
 * compiled to and what they were prepared with (ADR 0010, section 7). A node whose record and placement are as before
 * is drawn from its run without being compiled again.
 *
 * The frame must remain alive until its plan has finished executing because FrameResources deliberately stores
 * non-owning references to prepared data.
 */
class LayoutRenderFrame {
  public:
    LayoutRenderFrame() = default;
    ~LayoutRenderFrame() = default;
    LayoutRenderFrame(const LayoutRenderFrame &) = delete;
    LayoutRenderFrame &operator=(const LayoutRenderFrame &) = delete;

    /** Forgets every node's run, and with them the kept pass: the next compile makes everything afresh. */
    void clear_runs() {
        runs_.clear();
        keepable_ = false;
    }
    /** Commands drawn from a kept run, and commands compiled, by the last compile. */
    std::size_t reused_segments() const { return reused_segments_; }
    std::size_t compiled_segments() const { return compiled_segments_; }

    const RenderPlan &plan() const { return plan_; }
    RenderPlan &plan() { return plan_; }
    const FrameResources &resources() const { return resources_; }
    FrameResources &resources() { return resources_; }
    /**
     * Immutable bindings of the same resources, filled alongside the borrowed
     * set so the frame can be sealed. Stay empty when sealable() is false.
     */
    const OwnedFrameResources &owned_resources() const { return owned_resources_; }
    OwnedFrameResources &owned_resources() { return owned_resources_; }
    /** False when the frame references something that cannot be sealed. */
    bool sealable() const { return sealable_; }
    void set_sealable(bool value) { sealable_ = value; }
    /** The text engine of the scene the plan was compiled from; it must outlive the plan's atlas uploads. */
    TextEngine *text_engine() { return text_engine_; }
    const TextEngine *text_engine() const { return text_engine_; }

  private:
    friend class LayoutRenderCompiler;

    /* Starts a frame: what the last plan used goes, and with `keep_passes` false its passes do too. */
    void reset(bool keep_passes = false);
    void append_pass(RenderPass pass);
    /* Moves the commands a pass holds of its own into an item after its runs so far. */
    void own_commands_to_item(RenderPass &pass);

    /* One command of a run, with what it was prepared from. */
    struct Part {
        uint8_t kind = 0;
        uint32_t line = 0;
        RenderCommand command{};
        std::shared_ptr<const PreparedPath> path;
        std::shared_ptr<const PreparedGlyphs> glyphs;
        GlyphWindow window{};
        uint64_t atlas_generation = 0;
    };
    /* What a node was compiled to, valid while its record (its revision), the pixel scale, the linear part of where it
       is drawn and the fonts are as they were. */
    struct Run {
        uint32_t node_id = 0;
        uint64_t revision = 0;
        float pixel_scale = 0.0f;
        LayoutTransform linear{};
        uint64_t font_generation = 0;
        /* The scale its text was rasterized at, which its linear part and the pixel scale decide. */
        float raster_scale = 0.0f;
        std::vector<Part> parts;
        /* What the pass refers to, and where it was placed and clipped when compiled: drawn again as it is while
           those hold. */
        std::shared_ptr<const RenderRun> published;
        uint32_t anchor = 0;
        std::array<float, 2> relative{};
        bool has_clip = false;
        LayoutRect clip{};
        std::array<float, 2> window_base{};
        /* Whether `published` is an item of the kept pass, at the paint position it was given; and whether its custom
           paint is, at the position given to that. */
        bool listed = false;
        int32_t listed_rank = 0;
        uint32_t listed_key = 0;
        bool custom_listed = false;
        int32_t custom_rank = 0;
        uint32_t custom_key = 0;
    };
    /* Where an item of the kept pass is: its node's paint position, then its run before its custom paint. */
    struct ListedKey {
        int32_t rank = 0;
        uint32_t key = 0;
        uint8_t part = 0;
        auto operator<=>(const ListedKey &) const = default;
    };
    std::vector<Run> runs_;
    /*
     * The main pass kept from the last compile when it was one pass of runs only (ADR 0010, section 7): the next
     * compile edits its items for the nodes it looks at instead of making them again. Each item's paint position, in
     * the items' order.
     */
    bool keepable_ = false;
    std::vector<ListedKey> listed_keys_;
    /* The items and keys a merge replaced, emptied and kept for their capacity: the next merge fills them. */
    std::vector<RenderPassItem> merged_items_;
    std::vector<ListedKey> merged_keys_;
    /* The slots whose custom paint is an item of the kept pass. */
    std::vector<uint32_t> custom_slots_;
    /* The commands of the main pass's runs, kept with its items. */
    std::size_t listed_commands_ = 0;
    uint64_t revisions_ = 0;
    /* The nodes the compile looks at, in the order it reached them. */
    std::vector<const PaintNode *> looked_;
    std::size_t reused_segments_ = 0;
    std::size_t compiled_segments_ = 0;

    RenderPlan plan_;
    std::vector<std::vector<RenderCommand>> command_buffers_;
    FrameResources resources_;
    OwnedFrameResources owned_resources_;
    bool sealable_ = true;
    TextEngine *text_engine_ = nullptr;
    /* Per node slot, kept for its capacity. */
    struct Placement {
        LayoutTransform draw{};
        std::size_t raster_root = 0;
        float raster_scale = 0.0f;
        /* Whether the node's run is current: drawn from as it is, its text needing nothing from the atlas. */
        bool current = false;
        /* Whether this compile looks at the node; one it does not is drawn from its run as it is. */
        bool look = false;
    };
    std::vector<Placement> placements_;
    /* What the last incremental compile was made with: a change to any of it looks at every node again. */
    float compiled_scale_ = 0.0f;
    uint64_t compiled_fonts_ = 0;
    uint64_t compiled_atlas_ = 0;
    float compiled_width_ = -1.0f;
    float compiled_height_ = -1.0f;
    /* Each anchor's device transform at the last compile, indexed by node slot. */
    std::vector<std::array<float, 6>> anchor_devices_;
    std::vector<uint64_t> anchor_round_;
    std::vector<RenderAnchor> anchor_table_;
    std::vector<const PaintNode *> sources_;
    /* Per slot, the compile that looks at the node: the ones something it draws from reached. */
    std::vector<uint64_t> look_round_;
    uint64_t compile_round_ = 0;
};

/** Compiles a session's painted nodes into the backend-neutral render plan. */
class LayoutRenderCompiler {
  public:
    using CustomPaintPlans = std::unordered_map<uint32_t, const RenderPlan *>;
    using CustomPaintComposites = std::unordered_map<uint32_t, const DisplayList *>;
    using RasterPaintNodes = std::unordered_set<uint32_t>;

    /**
     * Compiles `scene` in paint order. With `incremental`, a node whose run is current is drawn from it; with `verify`
     * as well, the plan is compared with a full compile of the same scene.
     */
    bool compile(PaintScene &scene, ResourceId main_target, float pixel_scale, LayoutRenderFrame &out,
                 LayoutRenderCompileError *error = nullptr, bool load_existing = false,
                 const CustomPaintPlans *custom_paints = nullptr,
                 const RasterPaintNodes *raster_paint_nodes = nullptr,
                 const CustomPaintComposites *custom_composites = nullptr,
                 bool incremental = false, bool verify = false) const;
};

} // namespace nkcanvas

#endif
