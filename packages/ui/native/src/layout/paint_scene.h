#ifndef NATIVEKIT_UI_PAINT_SCENE_H
#define NATIVEKIT_UI_PAINT_SCENE_H

#include "layout/flat_id_map.h"
#include "layout/layout_types.h"
#include "prepare/text_engine.h"

#include <cstddef>
#include <cstdint>
#include <memory>
#include <optional>
#include <string>
#include <unordered_map>
#include <utility>
#include <vector>

namespace nkcanvas {

class FontCollection;

/**
 * A node as native keeps it for painting (ADR 0010, section 7): Haxe's record, the nodes the record names, its shaped
 * text and where it stands in paint order. Where the node is and what clips it are not kept: they are resolved through
 * the references when asked, so a scroll changes the one record that moved.
 */
struct PaintNode {
    const LayoutNode *record = nullptr;
    /** A dense index for what a render frame keeps of the node; reused once the node is gone. */
    uint32_t slot = 0;
    /** Moves each time the node's record is set, so what was made from an earlier record is known to be stale. */
    uint64_t revision = 0;
    /** The paint position it is ordered by, as it was when the order was last updated. */
    int32_t rank = 0;
    uint32_t key = 0;
    const PaintNode *parent = nullptr;
    const PaintNode *anchor = nullptr;
    const PaintNode *clip_source = nullptr;
    /** Its text shaped at the width Haxe gave it, when it has text and room for it. */
    std::optional<LayoutTextLayout> text;
    /** The nodes whose anchor is this one, and those whose clip source is this one. */
    std::vector<PaintNode *> anchored;
    std::vector<PaintNode *> clipped;

  private:
    friend class PaintScene;
    /** What its text was shaped from, so a record set again with the same text keeps the layout. */
    float shaped_width = 0.0f;
    TextLayoutOptions shaped_options{};
    TextShapingRuns shaped_runs;
    uint64_t shaped_fonts = 0;
    /** Whether it has an entry in the paint order, at `rank` and `key`. */
    bool ordered = false;
    /* Where it is in its anchor's and its clip source's lists, and in the scene's anchors. */
    uint32_t anchored_at = 0;
    uint32_t clipped_at = 0;
    int32_t anchors_at = -1;
    /* Whether it is among the nodes set since the last `take_set`. */
    bool pending = false;
    /* Whether its record carries no revisions, so nothing made from it is kept. */
    bool unretained = false;
    /* Resolved values, valid for the scene's epoch they were made in. */
    mutable uint64_t world_epoch = 0;
    mutable LayoutTransform world{};
    mutable uint64_t clip_epoch = 0;
    mutable LayoutRect clip{};
    uint64_t kept_epoch = 0;
};

/** One painted node in paint order. */
struct PaintEntry {
    int32_t rank = 0;
    uint32_t key = 0;
    PaintNode *node = nullptr;
};

/**
 * What native keeps of a retained session's nodes for painting: each node by ID with its shaped text, and the nodes in
 * the paint order Haxe published. A submit updates only the nodes it carries; nothing here is worked out from the tree
 * again (ADR 0010, section 7).
 */
class PaintScene {
  public:
    explicit PaintScene(std::shared_ptr<FontCollection> fonts = {});
    PaintScene(const PaintScene &) = delete;
    PaintScene &operator=(const PaintScene &) = delete;

    bool valid() const { return text_.valid(); }
    TextEngine *text_engine() { return &text_; }
    const TextEngine *text_engine() const { return &text_; }

    /**
     * Applies a submit. For a full submit, `nodes` are every record in tree order and `set` the same records; for a
     * patch, `nodes` is empty, `set` the records it set (added ones included), `removed` the IDs it removed and
     * `children` the child lists it set, by parent ID (0 for the root's), which place every new or moved node. On
     * failure the scene is rebuilt by `ensure`, from every record.
     */
    bool update(const LayoutNodeView &nodes, const std::vector<const LayoutNode *> &set,
                const std::vector<uint32_t> &removed,
                const LayoutChildLists &children, bool full, float width,
                float height, LayoutError *error = nullptr);
    /** Whether a failed update left the scene to be rebuilt from every record. */
    bool needs_rebuild() const { return broken_; }
    /** Rebuilds from `nodes` when a failed update left the scene unusable; false if that fails too. */
    bool ensure(const LayoutNodeView &nodes, float width, float height);

    const std::vector<PaintEntry> &order() const { return order_; }
    const PaintNode *find(uint32_t id) const;
    std::size_t size() const { return nodes_.size(); }
    /** One more than the highest slot a node holds. */
    uint32_t slot_limit() const { return next_slot_; }
    /** The slots of the nodes that left since the last call, so what was kept for them can go. */
    std::vector<uint32_t> take_released_slots() { return std::exchange(released_slots_, {}); }
    /** The nodes whose records were set since the last call, still in the scene. */
    std::vector<PaintNode *> take_set();
    /** The nodes some node is anchored to. */
    const std::vector<PaintNode *> &anchors() const { return anchors_; }
    /** How many nodes have records without revisions: made afresh every frame, as nothing made of them is kept. */
    std::size_t unretained() const { return unretained_; }
    float width() const { return width_; }
    float height() const { return height_; }

    /** Its transform from layout space to the window: its anchor's, after its own placed one. */
    LayoutTransform world(const PaintNode &node) const;
    /** Its bounds in the window. */
    LayoutRect world_bounds(const PaintNode &node) const;
    /** The clip it paints within, in the window: its clip source's, narrowed by the source's bounds. */
    LayoutRect clip(const PaintNode &node) const;
    /**
     * The clip it paints within from clip sources at or below `root`, in the window, or none when nothing there clips
     * it: what a raster-cached subtree keeps, its outer clip being applied where the cache is drawn. An axis nothing
     * there clips spans `extent`.
     */
    std::optional<LayoutRect> clip_within(const PaintNode &node, const PaintNode &root,
                                          const LayoutRect &extent) const;
    /** Whether `node` is `root` or below it. */
    bool within(const PaintNode &node, const PaintNode &root) const;

    /**
     * How the kept scene differs from one made from `nodes` afresh, or null when it does not: the references, the paint
     * order, and the shaped text. Checked under verification after each update.
     */
    const char *difference(const LayoutNodeView &nodes) const;

  private:
    PaintNode *acquire(uint32_t id);
    void release(PaintNode *node);
    bool resolve_references(PaintNode &node, LayoutError *error, std::size_t index);
    void link(PaintNode &node, const PaintNode *anchor, const PaintNode *clip_source);
    void unlink(PaintNode &node);
    bool shape(PaintNode &node);
    bool reorder(const std::vector<PaintNode *> &moved, bool all);
    bool rebuild(const LayoutNodeView &nodes, LayoutError *error);
    LayoutRect clip_of_source(const PaintNode &node) const;

    TextEngine text_;
    std::vector<std::unique_ptr<PaintNode>> pool_;
    std::vector<PaintNode *> free_;
    std::vector<uint32_t> free_slots_;
    std::vector<uint32_t> released_slots_;
    std::vector<PaintNode *> set_since_;
    std::vector<PaintNode *> anchors_;
    std::size_t unretained_ = 0;
    uint32_t next_slot_ = 0;
    FlatIdMap<PaintNode *> nodes_;
    std::vector<PaintEntry> order_;
    uint64_t revision_ = 0;
    /* Moves with every update, invalidating what was resolved before it. */
    uint64_t epoch_ = 1;
    uint64_t fonts_ = 0;
    float width_ = 0.0f;
    float height_ = 0.0f;
    bool broken_ = false;
    /* Scratch kept across updates. */
    std::vector<PaintNode *> touched_;
    std::vector<PaintNode *> released_;
    std::vector<PaintNode *> moved_;
    std::vector<PaintNode *> leaving_;
    std::vector<PaintEntry> incoming_;
    std::vector<PaintEntry> merged_;
};

} // namespace nkcanvas

#endif
