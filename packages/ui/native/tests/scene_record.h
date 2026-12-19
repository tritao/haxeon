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
#include <string>
#include <vector>

/*
 * The framework lays its trees out and writes each node's record into its session's scene store (ADR 0009); the native
 * tests build their scenes as values with this, place their fixture nodes themselves, and write them into the store.
 */
namespace fixture {

/** A scene as a test builds it: what the framework writes into a session's store, held as values. */
struct Scene {
    nkui_layout_scene_kind kind = NKUI_LAYOUT_SCENE_FULL;
    std::vector<nkui_layout_scene_node> nodes;
    /** A patch's removed IDs, and its child lists: for each parent its ID, its child count and its children's IDs. */
    std::vector<uint32_t> removed;
    std::vector<uint32_t> children;
    /** The number of nodes in the tree a patch leaves. */
    uint32_t final_count = 0;
    /** The records' UTF-8 text, at their offsets. */
    std::string text;
    /** The records' run tables, at their offsets. */
    std::vector<uint32_t> runs;
    /** The header's version, which a test may set wrong. */
    uint32_t version = NKUI_LAYOUT_SCENE_VERSION;
};

/** Gives record `index` of `scene` the text `value`, appended to the scene's text. */
inline void set_text(Scene &scene, std::size_t index, const std::string &value) {
    scene.nodes[index].text_offset = static_cast<uint32_t>(scene.text.size());
    scene.nodes[index].text_length = static_cast<uint32_t>(value.size());
    scene.text += value;
}

/** Gives record `index` of `scene` run tables: its shaping styles and runs and its paint runs. */
inline void set_runs(Scene &scene, std::size_t index, const std::vector<nkui_layout_text_shaping_style> &styles,
                     const std::vector<nkui_layout_text_run> &runs,
                     const std::vector<nkui_layout_text_paint_run> &paints = {}) {
    auto &record = scene.nodes[index];
    record.run_offset = static_cast<uint32_t>(scene.runs.size());
    record.shaping_style_count = static_cast<uint32_t>(styles.size());
    record.shaping_run_count = static_cast<uint32_t>(runs.size());
    record.paint_run_count = static_cast<uint32_t>(paints.size());
    const auto append = [&](const auto &values) {
        const std::size_t words = values.size() * sizeof(values[0]) / sizeof(uint32_t);
        const std::size_t at = scene.runs.size();
        scene.runs.resize(at + words);
        if (words) std::memcpy(scene.runs.data() + at, values.data(), words * sizeof(uint32_t));
    };
    append(styles);
    append(runs);
    append(paints);
}

/** Writes `scene` into `session`'s scene store, as the framework writes its own in place. */
inline nkcanvas_result write(nkui_layout_session session, const Scene &scene) {
    const auto words = scene.removed.size() + scene.children.size();
    const nkcanvas_result reserved = nkui_layout_session_reserve_scene(session, static_cast<uint32_t>(scene.nodes.size()),
                                                                   static_cast<uint32_t>(words),
                                                                   static_cast<uint32_t>(scene.text.size()),
                                                                   static_cast<uint32_t>(scene.runs.size()));
    if (reserved != NKCANVAS_OK) return reserved;
    auto *bytes = reinterpret_cast<uint8_t *>(nkui_layout_session_scene(session));
    auto *header = reinterpret_cast<nkui_layout_scene_header *>(bytes);
    if (!scene.nodes.empty())
        std::memcpy(bytes + header->nodes_offset, scene.nodes.data(), scene.nodes.size() * sizeof(scene.nodes[0]));
    auto *out = reinterpret_cast<uint32_t *>(bytes + header->words_offset);
    std::copy(scene.removed.begin(), scene.removed.end(), out);
    std::copy(scene.children.begin(), scene.children.end(), out + scene.removed.size());
    if (!scene.text.empty()) std::memcpy(bytes + header->text_offset, scene.text.data(), scene.text.size());
    if (!scene.runs.empty())
        std::memcpy(bytes + header->runs_offset, scene.runs.data(), scene.runs.size() * sizeof(uint32_t));
    header->version = scene.version;
    header->kind = scene.kind;
    header->node_count = static_cast<uint32_t>(scene.nodes.size());
    header->removed_count = static_cast<uint32_t>(scene.removed.size());
    header->child_words = static_cast<uint32_t>(scene.children.size());
    header->final_count = scene.final_count;
    header->text_bytes = static_cast<uint32_t>(scene.text.size());
    header->run_words = static_cast<uint32_t>(scene.runs.size());
    return NKCANVAS_OK;
}

/** Writes `scene` into `session`'s store and commits it. */
inline nkcanvas_result commit(nkui_layout_session session, const Scene &scene, const nkui_layout_frame_input *frame) {
    const nkcanvas_result written = write(session, scene);
    return written == NKCANVAS_OK ? nkui_layout_session_commit(session, frame) : written;
}

/** Writes the full `scene` into `session`'s store and checks the session's retained tree against it. */
inline nkcanvas_result verify(nkui_layout_session session, const Scene &scene) {
    const nkcanvas_result written = write(session, scene);
    return written == NKCANVAS_OK ? nkui_layout_session_verify(session) : written;
}

/**
 * Writes a node's geometry into `record`: its bounds in layout coordinates, its text's width (its text starts at its
 * top-left corner), and its baseline in layout coordinates, NaN for none.
 */
inline void place(nkui_layout_scene_node &record, float x, float y, float width, float height,
                  float text_width = 0.0f, float baseline = std::nanf("")) {
    record.x = x;
    record.y = y;
    record.width = width;
    record.height = height;
    record.text_x = 0.0f;
    record.text_y = 0.0f;
    record.text_width = text_width;
    record.baseline = baseline;
    record.scroll_x = 0.0f;
    record.scroll_y = 0.0f;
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

/** Writes where each node of the full `scene` paints, by `paint`. Call it once the records are otherwise complete. */
inline void publish_paint(Scene &scene) {
    std::vector<PaintSource> nodes(scene.nodes.size());
    for (std::size_t index = 0; index < scene.nodes.size(); ++index) {
        const auto &at = scene.nodes[index];
        auto &node = nodes[index];
        node.id = at.id;
        node.parent = at.parent;
        node.x = at.x;
        node.y = at.y;
        node.width = at.width;
        node.height = at.height;
        node.transform = {at.transform.a, at.transform.b, at.transform.c,
                          at.transform.d, at.transform.tx, at.transform.ty};
        node.origin_x = at.transform_origin_x;
        node.origin_y = at.transform_origin_y;
        node.scroll_x = at.scroll_x;
        node.scroll_y = at.scroll_y;
        node.visible = at.flags & NKUI_LAYOUT_NODE_VISIBLE;
        node.hidden = at.flags & NKUI_LAYOUT_NODE_HIDDEN;
        node.floating = at.flags & NKUI_LAYOUT_NODE_FLOATING;
        node.overlay = at.flags & NKUI_LAYOUT_NODE_OVERLAY;
        node.clip_to_parent = at.flags & NKUI_LAYOUT_NODE_CLIP_TO_PARENT;
        node.scrolls = at.flags & NKUI_LAYOUT_NODE_SCROLLS;
        node.clips = at.clip_flags != 0;
        node.z_index = at.z_index;
    }
    const auto results = paint(nodes);
    for (std::size_t index = 0; index < scene.nodes.size(); ++index) {
        auto &at = scene.nodes[index];
        const auto &result = results[index];
        at.paint_rank = result.rank;
        at.paint_key = result.key;
        at.anchor = result.anchor;
        at.clip_source = result.clip_source;
        at.placed = {result.placed[0], result.placed[1], result.placed[2],
                     result.placed[3], result.placed[4], result.placed[5]};
        uint32_t flags = at.flags & ~(NKUI_LAYOUT_NODE_DRAWN | NKUI_LAYOUT_NODE_CLIPPED_TO_SOURCE);
        if (result.drawn) flags |= NKUI_LAYOUT_NODE_DRAWN;
        if (result.clipped_to_source) flags |= NKUI_LAYOUT_NODE_CLIPPED_TO_SOURCE;
        at.flags = flags;
    }
}

/** Commits `scene` as the framework would: a full scene with what `publish_paint` writes of where each node paints. */
inline nkcanvas_result submit_published(nkui_layout_session session, const Scene &scene,
                                    const nkui_layout_frame_input *frame) {
    if (scene.kind != NKUI_LAYOUT_SCENE_FULL) return commit(session, scene, frame);
    Scene published = scene;
    publish_paint(published);
    return commit(session, published, frame);
}

} // namespace fixture

#endif
