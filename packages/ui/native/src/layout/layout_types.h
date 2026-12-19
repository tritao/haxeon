#ifndef NATIVEKIT_UI_LAYOUT_TYPES_H
#define NATIVEKIT_UI_LAYOUT_TYPES_H

#include "prepare/text_engine.h"
#include "prepare/text_types.h"

#include <algorithm>
#include <cstdint>
#include <cstddef>
#include <functional>
#include <optional>
#include <string>
#include <unordered_map>
#include <vector>

namespace nkcanvas {

/** Flat CSR child-list updates from a layout patch: `(parent, offset, count)` slices into `ids`. */
struct LayoutChildLists {
    struct Range {
        uint32_t parent = 0;
        uint32_t offset = 0;
        uint32_t count = 0;
    };
    std::vector<Range> ranges;
    std::vector<uint32_t> ids;

    void clear() {
        ranges.clear();
        ids.clear();
    }
};

/**
 * What a submit changed: whether the tree's shape did, whether any record was updated, the IDs removed, and
 * the child lists it set, by parent ID (0 for the root's).
 */
struct LayoutInputChanges {
    bool topology = true;
    bool has_updates = false;
    std::vector<uint32_t> removed;
    LayoutChildLists children;
};

enum class LayoutVisualKind : uint8_t {
    Box = 1,
    Text,
    Image,
    Custom,
};

enum class LayoutPositioning : uint8_t {
    Flow = 0,
    Absolute,
};

struct LayoutColor {
    bool operator==(const LayoutColor &) const = default;
    float red = 0.0f;
    float green = 0.0f;
    float blue = 0.0f;
    float alpha = 0.0f;
};

struct LayoutTransform {
    bool operator==(const LayoutTransform &) const = default;
    float a = 1.0f;
    float b = 0.0f;
    float c = 0.0f;
    float d = 1.0f;
    float tx = 0.0f;
    float ty = 0.0f;
};

struct LayoutRect {
    bool operator==(const LayoutRect &) const = default;
    float x = 0.0f;
    float y = 0.0f;
    float width = 0.0f;
    float height = 0.0f;
};

/** How a node paints and stacks; where it is comes from its placement. */
struct LayoutStyle {
    bool operator==(const LayoutStyle &) const = default;
    LayoutPositioning positioning = LayoutPositioning::Flow;
    int32_t z_index = 0;
    bool clip_to_parent = true;
    bool overlay = false;
    LayoutColor background{};
    float radius_top_left = 0.0f;
    float radius_top_right = 0.0f;
    float radius_bottom_left = 0.0f;
    float radius_bottom_right = 0.0f;
    LayoutColor border_color{};
    float border_width = 0.0f;
    LayoutColor shadow_color{};
    float shadow_offset_x = 0.0f;
    float shadow_offset_y = 0.0f;
    float shadow_blur_sigma = 0.0f;
    float shadow_spread = 0.0f;
    bool clip_horizontal = false;
    bool clip_vertical = false;
    bool visible = true;
    LayoutTransform transform{};
    float transform_origin_x = 0.5f;
    float transform_origin_y = 0.5f;
};

/**
 * Where the framework laid one node out (ADR 0009): its bounds in layout coordinates, where its text goes relative to
 * them, its first baseline in layout coordinates when it has one, and the scroll offset of a scroll container's content.
 */
struct LayoutPlacement {
    bool operator==(const LayoutPlacement &) const = default;
    LayoutRect bounds{};
    float text_x = 0.0f;
    float text_y = 0.0f;
    float text_width = 0.0f;
    float baseline = 0.0f;
    bool has_baseline = false;
    /** How far a scroll container's content moves left and up, ahead of its own transform. */
    float scroll_x = 0.0f;
    float scroll_y = 0.0f;
    /** Whether layout hid it: it is neither drawn nor hit. */
    bool hidden = false;
    /** Whether it is a scroll container's content, which what is below it renders placed against. */
    bool scrolls = false;
};

/**
 * Where a node paints, as Haxe resolved it (ADR 0010, section 7): its place in paint order, its transform relative to
 * its anchor, where its clip comes from and whether it is drawn.
 */
struct LayoutPaint {
    bool operator==(const LayoutPaint &) const = default;
    /** Its stacking context's rank, then its order within the context; lower paints first. */
    int32_t rank = 0;
    uint32_t key = 0;
    /** The anchor's node ID, or 0 for the window. */
    uint32_t anchor = 0;
    /** From its layout space to its anchor's: its world transform is the anchor's after this one. */
    LayoutTransform placed{};
    /** The node whose clip it inherits, or 0 for the window; clipped by its bounds on both axes when `clipped_to_source`. */
    uint32_t clip_source = 0;
    bool clipped_to_source = false;
    bool drawn = false;
};

struct LayoutNode {
    bool operator==(const LayoutNode &) const = default;
    uint32_t id = 0;
    int32_t parent = -1;
    LayoutVisualKind visual_kind = LayoutVisualKind::Box;
    LayoutStyle style{};
    std::string text;
    LayoutColor text_color{1.0f, 1.0f, 1.0f, 1.0f};
    TextStyle text_style{};
    ParagraphStyle paragraph_style{};
    /** Its text's shaping runs, none when `text_style` shapes all of it, and its paint runs (ADR 0048). */
    TextShapingRuns shaping_runs;
    TextPaintRuns paint_runs;
    /** Where the framework laid it out (ADR 0009). */
    LayoutPlacement placement{};
    /** Paint/text revision supplied by the retained scene owner. */
    uint32_t content_revision = 0;
    /** Resolved bounds/transform/clip revision supplied by the retained scene owner. */
    uint32_t geometry_revision = 0;
    /** Opacity/effects revision supplied by the retained scene owner. */
    uint32_t composite_revision = 0;
    LayoutPaint paint{};
};

/** Borrowed ordered nodes and parent indices. Retained sessions keep node storage stable across topology edits. */
class LayoutNodeView {
  public:
    explicit LayoutNodeView(const std::vector<const LayoutNode *> &nodes) : nodes_(nodes) {}
    std::size_t size() const { return nodes_.size(); }
    bool empty() const { return nodes_.empty(); }
    const LayoutNode &operator[](std::size_t index) const { return *nodes_[index]; }
    int32_t parent(std::size_t index) const { return nodes_[index]->parent; }
    struct Iterator {
        const LayoutNodeView *view;
        std::size_t index;
        const LayoutNode &operator*() const { return (*view)[index]; }
        Iterator &operator++() { ++index; return *this; }
        bool operator!=(const Iterator &other) const { return index != other.index; }
    };
    Iterator begin() const { return {this, 0}; }
    Iterator end() const { return {this, size()}; }
  private:
    const std::vector<const LayoutNode *> &nodes_;
};

struct LayoutError {
    std::size_t node_index = 0;
    const char *message = nullptr;
};

struct LayoutTextLine {
    bool operator==(const LayoutTextLine &) const = default;
    std::size_t text_offset = 0;
    std::size_t text_length = 0;
    LayoutRect bounds{};
};

struct LayoutTextLayout {
    bool operator==(const LayoutTextLayout &) const = default;
    TextLayoutId id = 0;
    uint32_t node_id = 0;
    std::string text;
    float width = 0.0f;
    float height = 0.0f;
    float first_line_baseline = 0.0f;
    bool has_baseline = false;
    TextStyle text_style{};
    ParagraphStyle paragraph_style{};
    std::vector<LayoutTextLine> lines;
};

} // namespace nkcanvas

#endif
