#ifndef NATIVEKIT_UI_RENDER_PLAN_H
#define NATIVEKIT_UI_RENDER_PLAN_H

#include "display_list/display_list.h"

#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <memory>
#include <unordered_map>
#include <vector>

namespace nkui {

enum class RenderCommandKind : uint8_t {
    Path = 1,
    Image,
    GlyphBatch,
    CompositeTarget,
    StrokePath,
    BoxShadow,
    RectBorder,
};

enum class RenderPassKind : uint8_t {
    Draw = 1,
    Effect,
    Mask,
    Raster,
};

enum class RenderTargetFormat : uint8_t {
    Rgba8 = 1,
};

enum RenderTargetUsage : uint32_t {
    RenderTargetColorAttachment = 1u << 0,
    RenderTargetSampled = 1u << 1,
};

/** Concrete properties used when a render-plan pass realizes a target. */
struct RenderTargetDescriptor {
    // Zero dimensions inherit the current window/frame dimensions at execution time.
    int width = 0;
    int height = 0;
    float logical_width = 0.0f;
    float logical_height = 0.0f;
    /** Logical-space origin represented by a bounded transient target. */
    float origin_x = 0.0f;
    float origin_y = 0.0f;
    RenderTargetFormat format = RenderTargetFormat::Rgba8;
    uint32_t sample_count = 1;
    uint32_t usage = RenderTargetColorAttachment | RenderTargetSampled;
    uint32_t generation = 0;
};

struct RenderCommand {
    RenderCommandKind kind{};
    ResourceId resource{};
    float x = 0.0f;
    float y = 0.0f;
    float width = 0.0f;
    float height = 0.0f;
    float opacity = 1.0f;
    std::array<float, 6> transform{1.0f, 0.0f, 0.0f, 1.0f, 0.0f, 0.0f};
    ResourceId paint{};
    CompositeMode composite = CompositeMode::SourceOver;
    bool has_scissor = false;
    float scissor_x = 0.0f;
    float scissor_y = 0.0f;
    float scissor_width = 0.0f;
    float scissor_height = 0.0f;
    float stroke_width = 1.0f;
    uint32_t line_cap = 0;
    uint32_t line_join = 4;
    float miter_limit = 10.0f;
    /** Set while commands originate from Haxe custom-paint display lists. */
    bool custom_payload = false;
    /** Optional source revision for layout-produced prepared resources. */
    uint64_t content_generation = 0;
    /** Versioned retained-scene owner; zero keeps the immediate geometry path. */
    uint32_t retained_node_id = 0;
    /**
     * A run's command placed relative to the run's anchor (ADR 0010, section 7): its transform's translation is the
     * anchor's added to its own, and a kept mesh of it is drawn with the whole-pixel part of the anchor's, so the meshes
     * a scroll moves together share a draw (section 6). Otherwise its own translation's whole-pixel part.
     */
    bool anchored = false;
    /** A run's command: what it draws, a PreparedPath or PreparedGlyphs by `kind`, kept alive by the run. */
    const void *prepared = nullptr;
    BoxShadowDescriptor box_shadow{};
    RectBorderDescriptor rect_border{};
    /** Logical content excludes the padding from whole-pixel target allocation. */
    std::array<float, 2> source_uv_extent{1.0f, 1.0f};
};

/**
 * One node's commands as compiled (ADR 0010, section 7): immutable once made, so a frame in flight shares it, and owning
 * the prepared data its commands point at. A node changed gets a new run.
 */
struct RenderRun {
    /** The node ID whose placement its commands are relative to, or 0. */
    uint32_t anchor = 0;
    std::vector<RenderCommand> commands;
    std::vector<std::shared_ptr<const void>> owners;
};

/** A part of a pass: a run, or commands of the pass's own. */
struct RenderPassItem {
    std::shared_ptr<const RenderRun> run;
    std::vector<RenderCommand> commands;
};

/** One change to a pass's items: at `position`, `erased` items removed, then `inserted` items of the new pass put. */
struct RenderItemEdit {
    uint32_t position = 0;
    uint32_t erased = 0;
    uint32_t inserted = 0;
};

/** Where an anchor is this frame: its translation, in device pixels, which its runs' commands are placed at. */
struct RenderAnchor {
    uint32_t id = 0;
    float x = 0.0f;
    float y = 0.0f;
};

struct RenderPass {
    ResourceId target{};
    RenderTargetDescriptor target_descriptor{};
    bool load_existing = false;
    /** Its commands, or, for a pass of runs, empty with `items` in their place. */
    std::vector<RenderCommand> commands;
    std::vector<RenderPassItem> items;
    std::vector<RenderAnchor> anchors;
    /**
     * Which items these are (ADR 0010, section 7): `revision` names them, and when `continues` names the items of a
     * pass before, they are those with `edits` applied in order, so a consumer that kept what it made of those changes
     * only what the edits reach. A pass that continues none stands alone.
     */
    uint64_t revision = 0;
    uint64_t continues = 0;
    std::vector<RenderItemEdit> edits;
    RenderPassKind kind = RenderPassKind::Draw;
    ResourceId input_target{};
    EffectDescriptor effect{};
    CustomEffectDescriptor custom_effect{};
    /** Optional source rectangle used by backdrop capture; frame compilers scale it to pixels. */
    bool has_input_rect = false;
    std::array<float, 4> input_rect{};
    /** True when this effect pass filters pixels already rendered below a node. */
    bool backdrop = false;
    MaskDescriptor mask{};
    /** Structural content/effect key; execution adds only reachable resource generations. */
    uint64_t cache_key = 0;
};

/** The translation `run`'s commands are placed at in `pass`: its anchor's, or none. */
inline std::array<float, 2> run_offset(const RenderPass &pass, const RenderRun &run) {
    if (run.anchor)
        for (const auto &anchor : pass.anchors)
            if (anchor.id == run.anchor) return {anchor.x, anchor.y};
    return {0.0f, 0.0f};
}

/**
 * Calls `visit(command, offset)` for each command of `pass` in order, where `offset` is the translation it is placed at
 * beyond its own transform's (its run's anchor's); stops at the first false.
 */
template <class Visit> bool visit_commands(const RenderPass &pass, Visit &&visit) {
    static constexpr std::array<float, 2> none{0.0f, 0.0f};
    if (pass.items.empty()) {
        for (const auto &command : pass.commands)
            if (!visit(command, none)) return false;
        return true;
    }
    for (const auto &item : pass.items) {
        if (item.run) {
            const auto offset = run_offset(pass, *item.run);
            for (const auto &command : item.run->commands)
                if (!visit(command, offset)) return false;
        } else
            for (const auto &command : item.commands)
                if (!visit(command, none)) return false;
    }
    return true;
}

/** Calls `visit(commands)` for each list of a pass's own commands, which can be changed; runs are not. */
template <class Visit> void visit_own_commands(RenderPass &pass, Visit &&visit) {
    visit(pass.commands);
    for (auto &item : pass.items)
        if (!item.run) visit(item.commands);
}

inline std::size_t command_count(const RenderPass &pass) {
    std::size_t count = pass.commands.size();
    for (const auto &item : pass.items) count += item.run ? item.run->commands.size() : item.commands.size();
    return count;
}

/** `command`'s transform placed at `offset`. */
inline std::array<float, 6> placed_transform(const RenderCommand &command, const std::array<float, 2> &offset) {
    auto transform = command.transform;
    transform[4] += offset[0];
    transform[5] += offset[1];
    return transform;
}

/**
 * How a kept mesh of `command`, placed at `offset`, is made and drawn: made at `local`, which depends on the offset's
 * part within a pixel only, and drawn moved by the whole pixels `shift`. A command a scroll moves by whole pixels keeps
 * its mesh, and so does the run it is in.
 */
struct KeptPlacement {
    std::array<float, 2> shift{};
    std::array<float, 6> local{};
};
inline KeptPlacement kept_placement(const RenderCommand &command, const std::array<float, 2> &offset) {
    KeptPlacement placement{{std::floor(offset[0]), std::floor(offset[1])}, command.transform};
    for (std::size_t axis = 0; axis < 2; ++axis) {
        float local = command.transform[4 + axis] + (offset[axis] - placement.shift[axis]);
        // Its own whole pixels move it too, unless the anchor alone moves it.
        if (!command.anchored) {
            const float whole = std::floor(local);
            placement.shift[axis] += whole;
            local -= whole;
        }
        placement.local[4 + axis] = local;
    }
    return placement;
}

struct RenderDependency {
    ResourceId producer{};
    ResourceId consumer{};
};

struct RenderPlan {
    std::vector<RenderPass> passes;
    std::vector<RenderDependency> dependencies;
    uint32_t isolated_layers = 0;
    uint32_t bounded_layers = 0;
};

struct RenderPlanScheduleError {
    uint32_t pass_index = 0;
    const char *message = nullptr;
};

/** Placement and resource mapping used when a plan is embedded in another plan. */
struct RenderPlanEmbedOptions {
    ResourceId source_main_target{};
    ResourceId destination_main_target{};
    std::array<float, 6> placement{1.0f, 0.0f, 0.0f, 1.0f, 0.0f, 0.0f};
    float pixel_scale = 1.0f;
    const std::unordered_map<uint32_t, ResourceId> *target_remap = nullptr;
    /** Optional destination pass when several continuations share a target. */
    std::size_t destination_main_pass = static_cast<std::size_t>(-1);
    bool has_clip = false;
    std::array<float, 4> clip{};
    /** Optional transform prefix for custom commands in the embedded plan's main pass. */
    bool has_command_transform = false;
    std::array<float, 6> command_transform{1.0f, 0.0f, 0.0f, 1.0f, 0.0f, 0.0f};
    /** Keep isolated layer commands local when placement applies to their final composite. */
    bool preserve_bounded_target_local_commands = false;
    /** Optional retained-scene revision that must invalidate embedded caches. */
    uint32_t cache_revision = 0;
    uint32_t retained_node_id = 0;
};

struct RenderPlanEmbedError {
    const char *message = nullptr;
};

/**
 * Appends a local custom-paint plan to a destination plan.
 *
 * Compositor-owned target composites in the source main pass are placed with
 * `placement`; custom draw commands use `command_transform` when supplied.
 * Bounded intermediate targets retain their local drawing coordinates while
 * their logical origin is moved into the destination coordinate space. This
 * keeps rasterization local and makes the final composite responsible for the
 * parent transform.
 */
bool append_embedded_render_plan(const RenderPlan &source, const RenderPlanEmbedOptions &options,
                                 RenderPlan &destination, RenderPlanEmbedError *error = nullptr);

/** Resolves bounded target sampling without stretching allocation padding. */
bool resolve_render_target_sampling(RenderPlan &plan, float pixel_scale);

/** Scales effect, mask, and backdrop-region parameters for a device pixel ratio. */
bool scale_render_plan_parameters(RenderPass &pass, float pixel_scale);

/**
 * Computes a stable execution order for a render plan without changing its
 * semantic command order inside any pass. External producers are intentionally
 * excluded because they are acquired by the render-plan executor.
 */
bool schedule_render_plan(const RenderPlan &plan, std::vector<uint32_t> &order,
                          RenderPlanScheduleError *error = nullptr);

} // namespace nkui

#endif
