#ifndef NATIVEKIT_UI_TESTS_SCENE_RECORD_H
#define NATIVEKIT_UI_TESTS_SCENE_RECORD_H

#include "nativekit_ui_layout.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <cstring>
#include <functional>
#include <vector>

/*
 * The framework lays its trees out and sends each node's geometry in its record (ADR 0009); the native tests place their
 * fixture nodes themselves with this.
 */
namespace fixture {

/**
 * Writes a node's geometry into the record at `record`: its bounds in layout coordinates, its text's width (its text starts
 * at its top-left corner), and its baseline in layout coordinates, NaN for none.
 */
inline void place(uint8_t *record, float x, float y, float width, float height, float text_width = 0.0f,
                  float baseline = std::nanf("")) {
    const float values[] = {x, y, width, height, 0.0f, 0.0f, text_width, baseline, 0.0f, 0.0f};
    std::memcpy(record + NKUI_LAYOUT_NODE_X_OFFSET, values, sizeof(values));
}

namespace detail {

using Transform = std::array<float, 6>;

inline Transform compose(const Transform &outer, const Transform &inner) {
    return {outer[0] * inner[0] + outer[2] * inner[1], outer[1] * inner[0] + outer[3] * inner[1],
            outer[0] * inner[2] + outer[2] * inner[3], outer[1] * inner[2] + outer[3] * inner[3],
            outer[0] * inner[4] + outer[2] * inner[5] + outer[4], outer[1] * inner[4] + outer[3] * inner[5] + outer[5]};
}

inline Transform inverse(const Transform &t) {
    const float determinant = t[0] * t[3] - t[1] * t[2];
    const float a = t[3] / determinant, b = -t[1] / determinant, c = -t[2] / determinant, d = t[0] / determinant;
    return {a, b, c, d, -(a * t[4] + c * t[5]), -(b * t[4] + d * t[5])};
}

template <class T> T read(const uint8_t *record, std::size_t offset) {
    T value{};
    std::memcpy(&value, record + offset, sizeof(value));
    return value;
}

template <class T> void write(uint8_t *record, std::size_t offset, T value) {
    std::memcpy(record + offset, &value, sizeof(value));
}

} // namespace detail

/** What the framework's paint rules read of a node. */
struct PaintSource {
    uint32_t id = 0;
    int32_t parent = -1;
    float x = 0.0f, y = 0.0f, width = 0.0f, height = 0.0f;
    detail::Transform transform{1, 0, 0, 1, 0, 0};
    float origin_x = 0.5f, origin_y = 0.5f;
    float scroll_x = 0.0f, scroll_y = 0.0f;
    bool visible = true, hidden = false, floating = false, overlay = false, clip_to_parent = true, scrolls = false;
    bool clips = false;
    int32_t z_index = 0;
};

/** What the framework publishes of where a node paints (ADR 0010, section 7). */
struct PaintResult {
    int32_t rank = 0;
    uint32_t key = 0;
    uint32_t anchor = 0;
    detail::Transform placed{1, 0, 0, 1, 0, 0};
    uint32_t clip_source = 0;
    bool clipped_to_source = false;
    bool drawn = false;
};

/**
 * Where each of `nodes` paints, by the framework's rules: its stacking context's rank and a key in tree order, its
 * anchor (the nearest node above it that scrolls or has a transform) and its transform relative to it, its clip source,
 * and whether it is drawn. `nodes` hold one root; parents are indices.
 */
inline std::vector<PaintResult> paint(const std::vector<PaintSource> &nodes) {
    using namespace detail;
    const auto count = static_cast<uint32_t>(nodes.size());
    const auto floating = [&](uint32_t index) { return nodes[index].parent >= 0 && nodes[index].floating; };
    std::vector<std::vector<uint32_t>> children(count);
    uint32_t root = 0;
    for (uint32_t index = 0; index < count; ++index) {
        if (nodes[index].parent < 0) root = index;
        else children[static_cast<uint32_t>(nodes[index].parent)].push_back(index);
    }
    std::vector<PaintResult> out(count);
    std::vector<Transform> world(count);
    std::vector<int32_t> anchor(count, -1), source(count, -1);
    std::vector<bool> anchors(count, false), to_source(count, false);
    uint32_t next_key = 1;
    const std::function<void(uint32_t, const Transform &, bool, int32_t)> visit =
        [&](uint32_t index, const Transform &above, bool parent_drawn, int32_t above_anchor) {
            const PaintSource &node = nodes[index];
            const float origin_x = node.x + node.width * node.origin_x;
            const float origin_y = node.y + node.height * node.origin_y;
            const Transform local = compose(compose({1, 0, 0, 1, origin_x, origin_y}, node.transform),
                                            {1, 0, 0, 1, -origin_x, -origin_y});
            world[index] = compose(above, compose({1, 0, 0, 1, -node.scroll_x, -node.scroll_y}, local));
            out[index].drawn = parent_drawn && node.visible && !node.hidden;
            anchor[index] = above_anchor;
            anchors[index] = (node.scrolls && node.parent >= 0) || node.transform != Transform{1, 0, 0, 1, 0, 0};
            out[index].key = next_key++;
            // A floating node's clip source is its parent when clipped to it, else none; a flow node's is its parent
            // when the parent clips, else the parent's, by the same axes.
            if (node.parent >= 0) {
                const auto up = static_cast<uint32_t>(node.parent);
                if (node.floating) {
                    if (node.clip_to_parent) {
                        source[index] = static_cast<int32_t>(up);
                        to_source[index] = true;
                    }
                } else if (nodes[up].clips)
                    source[index] = static_cast<int32_t>(up);
                else {
                    source[index] = source[up];
                    to_source[index] = to_source[up];
                }
            }
            for (const uint32_t child : children[index])
                visit(child, world[index], out[index].drawn,
                      anchors[index] ? static_cast<int32_t>(index) : anchor[index]);
        };
    visit(root, {1, 0, 0, 1, 0, 0}, true, -1);

    // Stacking contexts in paint order: floating children below zero z-index, the context, floating children at or
    // above zero, then overlays, which belong to the nearest enclosing overlay; equal z-indexes keep tree order.
    std::vector<std::vector<uint32_t>> floats(count), overlays(count);
    const std::function<void(uint32_t, uint32_t, uint32_t)> collect = [&](uint32_t index, uint32_t owner,
                                                                          uint32_t overlay_owner) {
        if (floating(index)) {
            if (nodes[index].overlay) {
                overlays[overlay_owner].push_back(index);
                overlay_owner = index;
            } else floats[owner].push_back(index);
            owner = index;
        }
        for (const uint32_t child : children[index]) collect(child, owner, overlay_owner);
    };
    collect(root, root, root);
    const auto by_z = [&](uint32_t left, uint32_t right) { return nodes[left].z_index < nodes[right].z_index; };
    std::vector<uint32_t> contexts;
    const std::function<void(uint32_t)> order = [&](uint32_t owner) {
        std::stable_sort(floats[owner].begin(), floats[owner].end(), by_z);
        for (const uint32_t child : floats[owner]) if (nodes[child].z_index < 0) order(child);
        contexts.push_back(owner);
        for (const uint32_t child : floats[owner]) if (nodes[child].z_index >= 0) order(child);
        std::stable_sort(overlays[owner].begin(), overlays[owner].end(), by_z);
        for (const uint32_t child : overlays[owner]) order(child);
    };
    order(root);
    std::vector<int32_t> context_rank(count, 0);
    for (std::size_t position = 0; position < contexts.size(); ++position)
        context_rank[contexts[position]] = static_cast<int32_t>(position);
    const std::function<void(uint32_t, int32_t)> assign = [&](uint32_t index, int32_t owner_rank) {
        if (floating(index)) owner_rank = context_rank[index];
        out[index].rank = owner_rank;
        for (const uint32_t child : children[index]) assign(child, owner_rank);
    };
    assign(root, context_rank[root]);

    for (uint32_t index = 0; index < count; ++index) {
        auto &result = out[index];
        result.placed = anchor[index] < 0
                            ? world[index]
                            : compose(inverse(world[static_cast<uint32_t>(anchor[index])]), world[index]);
        result.anchor = anchor[index] < 0 ? 0 : nodes[static_cast<uint32_t>(anchor[index])].id;
        result.clip_source = source[index] < 0 ? 0 : nodes[static_cast<uint32_t>(source[index])].id;
        result.clipped_to_source = to_source[index] && source[index] >= 0;
    }
    return out;
}

/**
 * Writes where each node of the full transaction `bytes` paints, by `paint`. Call it once the records are otherwise
 * complete; patches made from the transaction carry what it wrote.
 */
inline void publish_paint(uint8_t *bytes) {
    using namespace detail;
    const uint32_t count = read<uint32_t>(bytes, 4);
    const uint32_t stride = read<uint32_t>(bytes, 8);
    const auto record = [&](uint32_t index) { return bytes + NKUI_LAYOUT_TRANSACTION_HEADER_BYTES + index * stride; };
    std::vector<PaintSource> nodes(count);
    for (uint32_t index = 0; index < count; ++index) {
        const uint8_t *at = record(index);
        auto &node = nodes[index];
        const uint32_t flags = read<uint32_t>(at, NKUI_LAYOUT_NODE_FLAGS_OFFSET);
        node.id = read<uint32_t>(at, NKUI_LAYOUT_NODE_ID_OFFSET);
        node.parent = read<int32_t>(at, NKUI_LAYOUT_NODE_PARENT_OFFSET);
        node.x = read<float>(at, NKUI_LAYOUT_NODE_X_OFFSET);
        node.y = read<float>(at, NKUI_LAYOUT_NODE_Y_OFFSET);
        node.width = read<float>(at, NKUI_LAYOUT_NODE_WIDTH_OFFSET);
        node.height = read<float>(at, NKUI_LAYOUT_NODE_HEIGHT_OFFSET);
        node.transform = {read<float>(at, NKUI_LAYOUT_NODE_TRANSFORM_A_OFFSET),
                          read<float>(at, NKUI_LAYOUT_NODE_TRANSFORM_B_OFFSET),
                          read<float>(at, NKUI_LAYOUT_NODE_TRANSFORM_C_OFFSET),
                          read<float>(at, NKUI_LAYOUT_NODE_TRANSFORM_D_OFFSET),
                          read<float>(at, NKUI_LAYOUT_NODE_TRANSFORM_TX_OFFSET),
                          read<float>(at, NKUI_LAYOUT_NODE_TRANSFORM_TY_OFFSET)};
        node.origin_x = read<float>(at, NKUI_LAYOUT_NODE_TRANSFORM_ORIGIN_X_OFFSET);
        node.origin_y = read<float>(at, NKUI_LAYOUT_NODE_TRANSFORM_ORIGIN_Y_OFFSET);
        node.scroll_x = read<float>(at, NKUI_LAYOUT_NODE_SCROLL_X_OFFSET);
        node.scroll_y = read<float>(at, NKUI_LAYOUT_NODE_SCROLL_Y_OFFSET);
        node.visible = flags & NKUI_LAYOUT_NODE_VISIBLE;
        node.hidden = flags & NKUI_LAYOUT_NODE_HIDDEN;
        node.floating = flags & NKUI_LAYOUT_NODE_FLOATING;
        node.overlay = flags & NKUI_LAYOUT_NODE_OVERLAY;
        node.clip_to_parent = flags & NKUI_LAYOUT_NODE_CLIP_TO_PARENT;
        node.scrolls = flags & NKUI_LAYOUT_NODE_SCROLLS;
        node.clips = read<uint32_t>(at, NKUI_LAYOUT_NODE_CLIP_FLAGS_OFFSET) != 0;
        node.z_index = read<int32_t>(at, NKUI_LAYOUT_NODE_Z_INDEX_OFFSET);
    }
    const auto results = paint(nodes);
    for (uint32_t index = 0; index < count; ++index) {
        uint8_t *at = record(index);
        const auto &result = results[index];
        write<int32_t>(at, NKUI_LAYOUT_NODE_PAINT_RANK_OFFSET, result.rank);
        write<uint32_t>(at, NKUI_LAYOUT_NODE_PAINT_KEY_OFFSET, result.key);
        write<uint32_t>(at, NKUI_LAYOUT_NODE_ANCHOR_OFFSET, result.anchor);
        write<uint32_t>(at, NKUI_LAYOUT_NODE_CLIP_SOURCE_OFFSET, result.clip_source);
        const std::size_t offsets[] = {NKUI_LAYOUT_NODE_PLACED_A_OFFSET, NKUI_LAYOUT_NODE_PLACED_B_OFFSET,
                                       NKUI_LAYOUT_NODE_PLACED_C_OFFSET, NKUI_LAYOUT_NODE_PLACED_D_OFFSET,
                                       NKUI_LAYOUT_NODE_PLACED_TX_OFFSET, NKUI_LAYOUT_NODE_PLACED_TY_OFFSET};
        for (std::size_t field = 0; field < 6; ++field) write<float>(at, offsets[field], result.placed[field]);
        uint32_t flags = read<uint32_t>(at, NKUI_LAYOUT_NODE_FLAGS_OFFSET) &
                         ~(NKUI_LAYOUT_NODE_DRAWN | NKUI_LAYOUT_NODE_CLIPPED_TO_SOURCE);
        if (result.drawn) flags |= NKUI_LAYOUT_NODE_DRAWN;
        if (result.clipped_to_source) flags |= NKUI_LAYOUT_NODE_CLIPPED_TO_SOURCE;
        write<uint32_t>(at, NKUI_LAYOUT_NODE_FLAGS_OFFSET, flags);
    }
}

/**
 * Submits `bytes` as the framework would: a full transaction with what `publish_paint` writes of where each node
 * paints; anything else as it is.
 */
inline nkui_result submit_published(nkui_layout_session session, const uint8_t *bytes, uint32_t size,
                                    const nkui_layout_frame_input *frame) {
    uint32_t version = 0;
    if (size < NKUI_LAYOUT_TRANSACTION_HEADER_BYTES) return nkui_layout_session_submit(session, bytes, size, frame);
    std::memcpy(&version, bytes, sizeof(version));
    if (version != NKUI_LAYOUT_TRANSACTION_VERSION) return nkui_layout_session_submit(session, bytes, size, frame);
    std::vector<uint8_t> published(bytes, bytes + size);
    publish_paint(published.data());
    return nkui_layout_session_submit(session, published.data(), size, frame);
}

} // namespace fixture

#endif
