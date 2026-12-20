// nkui_layout_session_*: sessions, the scene store and its commits, retained-tree mutation, text measurement and
// custom paints.

#include "layout/api_layout_internal.h"

#include "layout/layout_cost.h"

#include <algorithm>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <limits>

namespace nkcanvas_api {
std::mutex layout_sessions_mutex;
std::vector<LayoutSessionSlot> &layout_sessions = *new std::vector<LayoutSessionSlot>();
} // namespace nkcanvas_api

using namespace nkcanvas_api;

namespace {

static_assert(sizeof(nkui_layout_scene_header) == 64 && alignof(nkui_layout_scene_header) == 4,
              "the scene store header is sixteen words on every target");
static_assert(sizeof(nkui_layout_text_shaping_style) == 28 && sizeof(nkui_layout_text_run) == 16 &&
                  sizeof(nkui_layout_text_paint_run) == 24,
              "run table entries are whole words, read in place from the run region");
static_assert(sizeof(nkui_layout_scene_node) == 312 && alignof(nkui_layout_scene_node) == 4 &&
                  offsetof(nkui_layout_scene_node, background) == 60 &&
                  offsetof(nkui_layout_scene_node, border_color) == 92 &&
                  offsetof(nkui_layout_scene_node, shadow_color) == 112 &&
                  offsetof(nkui_layout_scene_node, text_color) == 152 &&
                  offsetof(nkui_layout_scene_node, transform) == 208 &&
                  offsetof(nkui_layout_scene_node, placed) == 268 &&
                  offsetof(nkui_layout_scene_node, clip_source) == 292 &&
                  offsetof(nkui_layout_scene_node, run_offset) == 296,
              "a scene record is four-byte fields only, laid out alike on every target");

using SceneStore = LayoutSessionState::SceneStore;

// What a new store holds; each region doubles from there as the scenes written into it grow.
constexpr uint32_t kInitialSceneNodes = 64;
constexpr uint32_t kInitialSceneWords = 256;
constexpr uint32_t kInitialSceneText = 4096;
constexpr uint32_t kInitialSceneRuns = 256;

/* Grows `store` to hold at least the counts given, keeping each region's contents; false past the size limit or when
   memory runs out, leaving the store as it was. */
bool reserve_scene(SceneStore &store, uint32_t nodes, uint32_t words, uint32_t text_bytes, uint32_t run_words) {
    if (store.memory && nodes <= store.node_capacity && words <= store.word_capacity &&
        text_bytes <= store.text_capacity && run_words <= store.run_capacity)
        return true;
    const auto grow = [](uint32_t current, uint32_t wanted, uint32_t initial) {
        uint64_t capacity = std::max(current, initial);
        while (capacity < wanted) capacity *= 2;
        return capacity;
    };
    const uint64_t node_capacity = grow(store.node_capacity, nodes, kInitialSceneNodes);
    const uint64_t word_capacity = grow(store.word_capacity, words, kInitialSceneWords);
    const uint64_t text_capacity = grow(store.text_capacity, text_bytes, kInitialSceneText);
    const uint64_t run_capacity = grow(store.run_capacity, run_words, kInitialSceneRuns);
    const uint64_t nodes_offset = sizeof(nkui_layout_scene_header);
    const uint64_t words_offset = nodes_offset + node_capacity * sizeof(nkui_layout_scene_node);
    const uint64_t text_offset = words_offset + word_capacity * sizeof(uint32_t);
    const uint64_t runs_offset = text_offset + ((text_capacity + 3) & ~uint64_t{3});
    const uint64_t total = runs_offset + run_capacity * sizeof(uint32_t);
    if (total > NKUI_LAYOUT_SCENE_MAX_BYTES) return false;
    std::unique_ptr<uint32_t[]> memory(new (std::nothrow) uint32_t[total / sizeof(uint32_t)]());
    if (!memory) return false;
    auto *bytes = reinterpret_cast<uint8_t *>(memory.get());
    if (store.memory) {
        const auto *old = reinterpret_cast<const uint8_t *>(store.memory.get());
        std::memcpy(bytes, old, sizeof(nkui_layout_scene_header));
        std::memcpy(bytes + nodes_offset, old + store.nodes_offset,
                    std::size_t{store.node_capacity} * sizeof(nkui_layout_scene_node));
        std::memcpy(bytes + words_offset, old + store.words_offset, std::size_t{store.word_capacity} * sizeof(uint32_t));
        std::memcpy(bytes + text_offset, old + store.text_offset, store.text_capacity);
        std::memcpy(bytes + runs_offset, old + store.runs_offset, std::size_t{store.run_capacity} * sizeof(uint32_t));
    }
    store.memory = std::move(memory);
    store.words = static_cast<std::size_t>(total / sizeof(uint32_t));
    store.node_capacity = static_cast<uint32_t>(node_capacity);
    store.nodes_offset = static_cast<uint32_t>(nodes_offset);
    store.word_capacity = static_cast<uint32_t>(word_capacity);
    store.words_offset = static_cast<uint32_t>(words_offset);
    store.text_capacity = static_cast<uint32_t>(text_capacity);
    store.text_offset = static_cast<uint32_t>(text_offset);
    store.run_capacity = static_cast<uint32_t>(run_capacity);
    store.runs_offset = static_cast<uint32_t>(runs_offset);
    auto *header = reinterpret_cast<nkui_layout_scene_header *>(bytes);
    header->version = NKUI_LAYOUT_SCENE_VERSION;
    header->node_capacity = store.node_capacity;
    header->nodes_offset = store.nodes_offset;
    header->word_capacity = store.word_capacity;
    header->words_offset = store.words_offset;
    header->text_capacity = store.text_capacity;
    header->text_offset = store.text_offset;
    header->run_capacity = store.run_capacity;
    header->runs_offset = store.runs_offset;
    return true;
}

/* The scene in `store`: its header, checked against the capacities native keeps, and its regions. */
struct SceneView {
    nkui_layout_scene_header header{};
    const nkui_layout_scene_node *nodes = nullptr;
    const uint32_t *words = nullptr;
    const uint8_t *text = nullptr;
    const uint32_t *runs = nullptr;
};

bool read_scene(const SceneStore &store, SceneView &view, bool allow_patch) {
    if (!store.memory) return false;
    const auto *bytes = reinterpret_cast<const uint8_t *>(store.memory.get());
    auto &header = view.header;
    std::memcpy(&header, bytes, sizeof(header));
    const bool patch = header.kind == NKUI_LAYOUT_SCENE_PATCH;
    if (header.version != NKUI_LAYOUT_SCENE_VERSION ||
        (header.kind != NKUI_LAYOUT_SCENE_FULL && !(allow_patch && patch)) ||
        header.run_words > store.run_capacity || header.node_count > store.node_capacity ||
        header.removed_count > store.word_capacity || header.child_words > store.word_capacity - header.removed_count ||
        header.text_bytes > store.text_capacity ||
        (!patch && (!header.node_count || header.removed_count || header.child_words || header.final_count)))
        return false;
    view.nodes = reinterpret_cast<const nkui_layout_scene_node *>(bytes + store.nodes_offset);
    view.words = reinterpret_cast<const uint32_t *>(bytes + store.words_offset);
    view.text = bytes + store.text_offset;
    view.runs = reinterpret_cast<const uint32_t *>(bytes + store.runs_offset);
    return true;
}

constexpr uint32_t kMaxRunOffset = static_cast<uint32_t>(std::numeric_limits<int32_t>::max());

nkcanvas::GlyphTint tint_from_rgba(uint32_t rgba) {
    return {static_cast<uint8_t>(rgba >> 24), static_cast<uint8_t>(rgba >> 16), static_cast<uint8_t>(rgba >> 8),
            static_cast<uint8_t>(rgba)};
}

/* Reads a record's run tables into `node`'s runs, false when they lie outside what was written or a value is out of
   range. That the shaping runs cover the text is the text engine's check, when it shapes them. */
bool read_text_runs(const nkui_layout_scene_node &record, const SceneView &view, nkcanvas::LayoutNode &node) {
    node.shaping_runs.clear();
    node.paint_runs.clear();
    const uint64_t words = uint64_t{record.shaping_style_count} * (sizeof(nkui_layout_text_shaping_style) / 4) +
                           uint64_t{record.shaping_run_count} * (sizeof(nkui_layout_text_run) / 4) +
                           uint64_t{record.paint_run_count} * (sizeof(nkui_layout_text_paint_run) / 4);
    if (!words) return true;
    if (record.run_offset > view.header.run_words || words > view.header.run_words - record.run_offset ||
        (record.shaping_run_count && !record.shaping_style_count) ||
        (record.shaping_style_count && !record.shaping_run_count))
        return false;
    const uint32_t *cursor = view.runs + record.run_offset;
    const auto *styles = reinterpret_cast<const nkui_layout_text_shaping_style *>(cursor);
    const auto *runs = reinterpret_cast<const nkui_layout_text_run *>(styles + record.shaping_style_count);
    const auto *paints = reinterpret_cast<const nkui_layout_text_paint_run *>(runs + record.shaping_run_count);
    node.shaping_runs.reserve(record.shaping_run_count);
    for (uint32_t index = 0; index < record.shaping_run_count; ++index) {
        const nkui_layout_text_run run = runs[index];
        if ((run.kind != NKUI_LAYOUT_TEXT_RUN_TEXT && run.kind != NKUI_LAYOUT_TEXT_RUN_OBJECT) ||
            run.style >= record.shaping_style_count || run.start > kMaxRunOffset || run.end > kMaxRunOffset)
            return false;
        const nkui_layout_text_shaping_style style = styles[run.style];
        // An object's run takes a style with a box, and a text run one without; the engine checks the box itself.
        const bool object = run.kind == NKUI_LAYOUT_TEXT_RUN_OBJECT;
        if ((style.font_family != NKCANVAS_FONT_FAMILY_DEFAULT && style.font_family != NKCANVAS_FONT_FAMILY_EMOJI &&
             style.font_family != NKCANVAS_FONT_FAMILY_MONOSPACE) ||
            !std::isfinite(style.font_size) || style.font_size <= 0.0f || !std::isfinite(style.letter_spacing) ||
            style.font_weight < 100 || style.font_weight > 900 || style.font_style > NKCANVAS_FONT_STYLE_ITALIC ||
            object != (style.object_width > 0.0f) || (!object && style.object_height != 0.0f))
            return false;
        node.shaping_runs.push_back({static_cast<int32_t>(run.start), static_cast<int32_t>(run.end), style.font_size,
                                     style.letter_spacing, static_cast<uint16_t>(style.font_weight),
                                     static_cast<nkcanvas::FontStyle>(style.font_style),
                                     static_cast<nkcanvas::FontFamily>(style.font_family), style.object_width,
                                     style.object_height});
    }
    node.paint_runs.reserve(record.paint_run_count);
    for (uint32_t index = 0; index < record.paint_run_count; ++index) {
        const nkui_layout_text_paint_run paint = paints[index];
        if (paint.start > kMaxRunOffset || paint.end > kMaxRunOffset ||
            paint.flags > 0xffu)
            return false;
        node.paint_runs.push_back({static_cast<int32_t>(paint.start), static_cast<int32_t>(paint.end),
                                   static_cast<uint8_t>(paint.flags), tint_from_rgba(paint.color),
                                   tint_from_rgba(paint.decoration_color), tint_from_rgba(paint.mark_color)});
    }
    return nkcanvas::valid_paint_runs(node.paint_runs);
}

/* Reads one record into `node`, false when a value is out of range. The record is copied first, so what is checked is
   what is kept whatever writes the store meanwhile. */
bool read_scene_node(const nkui_layout_scene_node &stored, const SceneView &view, nkcanvas::LayoutNode &node) {
    const nkui_layout_scene_node record = stored;
    const bool floating = (record.flags & NKUI_LAYOUT_NODE_FLOATING) != 0;
    const bool clip_to_parent = (record.flags & NKUI_LAYOUT_NODE_CLIP_TO_PARENT) != 0;
    const bool overlay = (record.flags & NKUI_LAYOUT_NODE_OVERLAY) != 0;
    const auto all_finite = [](auto... values) { return (... && std::isfinite(values)); };
    const auto valid_color = [](const nkcanvas_color &color) {
        const auto valid = [](float value) { return std::isfinite(value) && value >= 0.0f && value <= 1.0f; };
        return valid(color.red) && valid(color.green) && valid(color.blue) && valid(color.alpha);
    };
    const auto &transform = record.transform;
    const float determinant = transform.a * transform.d - transform.b * transform.c;
    if (record.visual_kind < NKUI_LAYOUT_VISUAL_BOX || record.visual_kind > NKUI_LAYOUT_VISUAL_CUSTOM ||
        record.clip_flags > (NKUI_LAYOUT_CLIP_HORIZONTAL | NKUI_LAYOUT_CLIP_VERTICAL) ||
        (record.flags &
         ~(NKUI_LAYOUT_NODE_VISIBLE | NKUI_LAYOUT_NODE_FLOATING | NKUI_LAYOUT_NODE_CLIP_TO_PARENT |
           NKUI_LAYOUT_NODE_OVERLAY | NKUI_LAYOUT_NODE_HIDDEN | NKUI_LAYOUT_NODE_SCROLLS | NKUI_LAYOUT_NODE_DRAWN |
           NKUI_LAYOUT_NODE_CLIPPED_TO_SOURCE)) != 0 ||
        (overlay && !floating) || (clip_to_parent && !floating) ||
        record.z_index < std::numeric_limits<int16_t>::min() || record.z_index > std::numeric_limits<int16_t>::max() ||
        !all_finite(record.x, record.y, record.width, record.height, record.text_x, record.text_y, record.text_width,
                    record.scroll_x, record.scroll_y) ||
        record.width < 0.0f || record.height < 0.0f || record.text_width < 0.0f || std::isinf(record.baseline))
        return false;
    if (!std::isfinite(record.transform_origin_x) || record.transform_origin_x < 0.0f ||
        record.transform_origin_x > 1.0f || !std::isfinite(record.transform_origin_y) ||
        record.transform_origin_y < 0.0f || record.transform_origin_y > 1.0f)
        return false;
    if (!all_finite(transform.a, transform.b, transform.c, transform.d, transform.tx, transform.ty) ||
        !std::isfinite(determinant) || std::abs(determinant) < 0.000001f)
        return false;
    if (!valid_color(record.background) || !valid_color(record.border_color) ||
        !valid_color(record.shadow_color) || !valid_color(record.text_color) ||
        !all_finite(record.radius_top_left, record.radius_top_right, record.radius_bottom_left,
                    record.radius_bottom_right) ||
        !all_finite(record.border_width, record.shadow_offset_x, record.shadow_offset_y,
                    record.shadow_blur_sigma, record.shadow_spread) ||
        record.border_width < 0.0f || record.shadow_blur_sigma < 0.0f ||
        record.radius_top_left < 0.0f || record.radius_top_right < 0.0f || record.radius_bottom_left < 0.0f ||
        record.radius_bottom_right < 0.0f)
        return false;
    if ((record.font_family != NKCANVAS_FONT_FAMILY_DEFAULT && record.font_family != NKCANVAS_FONT_FAMILY_EMOJI &&
         record.font_family != NKCANVAS_FONT_FAMILY_MONOSPACE) ||
        !std::isfinite(record.font_size) || record.font_size <= 0.0f || !std::isfinite(record.letter_spacing) ||
        record.font_weight < 100 || record.font_weight > 900 || record.font_style > NKCANVAS_FONT_STYLE_ITALIC ||
        !std::isfinite(record.line_height) || record.line_height < 0.0f ||
        record.text_wrap > static_cast<uint32_t>(nkcanvas::TextWrapMode::WordCharacter) ||
        record.text_alignment > static_cast<uint32_t>(nkcanvas::TextAlignment::End) ||
        record.text_direction > static_cast<uint32_t>(nkcanvas::TextDirection::Rtl))
        return false;
    if (record.text_offset > view.header.text_bytes || record.text_length > view.header.text_bytes - record.text_offset)
        return false;
    if (!read_text_runs(record, view, node)) return false;
    node.id = record.id;
    node.parent = record.parent;
    node.visual_kind = static_cast<nkcanvas::LayoutVisualKind>(record.visual_kind);
    auto &placement = node.placement;
    placement.bounds = {record.x, record.y, record.width, record.height};
    placement.text_x = record.text_x;
    placement.text_y = record.text_y;
    placement.text_width = record.text_width;
    placement.scroll_x = record.scroll_x;
    placement.scroll_y = record.scroll_y;
    placement.hidden = (record.flags & NKUI_LAYOUT_NODE_HIDDEN) != 0;
    placement.scrolls = (record.flags & NKUI_LAYOUT_NODE_SCROLLS) != 0;
    placement.has_baseline = std::isfinite(record.baseline);
    placement.baseline = placement.has_baseline ? record.baseline : 0.0f;
    auto &style = node.style;
    style.background = {record.background.red, record.background.green, record.background.blue,
                        record.background.alpha};
    style.radius_top_left = record.radius_top_left;
    style.radius_top_right = record.radius_top_right;
    style.radius_bottom_left = record.radius_bottom_left;
    style.radius_bottom_right = record.radius_bottom_right;
    style.border_color = {record.border_color.red, record.border_color.green,
                          record.border_color.blue, record.border_color.alpha};
    style.border_width = record.border_width;
    style.shadow_color = {record.shadow_color.red, record.shadow_color.green,
                          record.shadow_color.blue, record.shadow_color.alpha};
    style.shadow_offset_x = record.shadow_offset_x;
    style.shadow_offset_y = record.shadow_offset_y;
    style.shadow_blur_sigma = record.shadow_blur_sigma;
    style.shadow_spread = record.shadow_spread;
    style.visible = (record.flags & NKUI_LAYOUT_NODE_VISIBLE) != 0;
    style.transform = {transform.a, transform.b, transform.c, transform.d, transform.tx, transform.ty};
    style.transform_origin_x = record.transform_origin_x;
    style.transform_origin_y = record.transform_origin_y;
    style.positioning = floating ? nkcanvas::LayoutPositioning::Absolute : nkcanvas::LayoutPositioning::Flow;
    style.z_index = record.z_index;
    style.clip_to_parent = clip_to_parent;
    style.overlay = overlay;
    style.clip_horizontal = (record.clip_flags & NKUI_LAYOUT_CLIP_HORIZONTAL) != 0;
    style.clip_vertical = (record.clip_flags & NKUI_LAYOUT_CLIP_VERTICAL) != 0;
    node.text_color = {record.text_color.red, record.text_color.green, record.text_color.blue,
                       record.text_color.alpha};
    node.text_style.family = static_cast<nkcanvas::FontFamily>(record.font_family);
    node.text_style.font_size = record.font_size;
    node.text_style.letter_spacing = record.letter_spacing;
    node.text_style.font_weight = static_cast<uint16_t>(record.font_weight);
    node.text_style.font_style = static_cast<nkcanvas::FontStyle>(record.font_style);
    node.paragraph_style.line_height = record.line_height;
    node.paragraph_style.wrap = static_cast<nkcanvas::TextWrapMode>(record.text_wrap);
    node.paragraph_style.alignment = static_cast<nkcanvas::TextAlignment>(record.text_alignment);
    node.paragraph_style.direction = static_cast<nkcanvas::TextDirection>(record.text_direction);
    node.paragraph_style.tab_width = record.tab_width;
    node.content_revision = record.content_revision;
    node.geometry_revision = record.geometry_revision;
    node.composite_revision = record.composite_revision;
    auto &paint = node.paint;
    paint.rank = record.paint_rank;
    paint.key = record.paint_key;
    paint.anchor = record.anchor;
    paint.placed = {record.placed.a, record.placed.b, record.placed.c, record.placed.d, record.placed.tx,
                    record.placed.ty};
    paint.clip_source = record.clip_source;
    paint.drawn = (record.flags & NKUI_LAYOUT_NODE_DRAWN) != 0;
    paint.clipped_to_source = (record.flags & NKUI_LAYOUT_NODE_CLIPPED_TO_SOURCE) != 0;
    if (record.text_length)
        node.text.assign(reinterpret_cast<const char *>(view.text + record.text_offset), record.text_length);
    else
        node.text.clear();
    return true;
}

/* Reads every record of `view` into `nodes`. */
bool read_scene_nodes(const SceneView &view, std::vector<nkcanvas::LayoutNode> &nodes) {
    nodes.resize(view.header.node_count);
    for (uint32_t index = 0; index < view.header.node_count; ++index)
        if (!read_scene_node(view.nodes[index], view, nodes[index])) return false;
    return true;
}

void release_custom_paints(LayoutSessionState &session) {
    for (const auto &[node_id, handle] : session.custom_paints) {
        (void)node_id;
        auto *list = resolve(handle);
        if (list && list->custom_refs)
            --list->custom_refs;
    }
    for (const auto &[node_id, handle] : session.custom_paint_composites) {
        (void)node_id;
        auto *list = resolve(handle);
        if (list && list->custom_refs)
            --list->custom_refs;
    }
    session.custom_paints.clear();
    session.custom_paint_composites.clear();
    session.cache_policies.clear();
    session.custom_plan_cache.clear();
}

void release_custom_paint(std::unordered_map<uint32_t, nkcanvas_display_list> &paints,
                          uint32_t node_id) {
    const auto found = paints.find(node_id);
    if (found == paints.end())
        return;
    auto *list = resolve(found->second);
    if (list && list->custom_refs)
        --list->custom_refs;
    paints.erase(found);
}

} // namespace

extern "C" nkcanvas_result nkui_layout_session_create(nkui_layout_session *out_session) {
    if (!out_session)
        return NKCANVAS_ERROR_INVALID_ARGUMENT;
    out_session->id = 0;
    std::lock_guard<std::mutex> lock(layout_sessions_mutex);
    {
        for (uint32_t index = 0; index < layout_sessions.size(); ++index) {
            auto &slot = layout_sessions[index];
            if (slot.session)
                continue;
            slot.session = std::make_shared<LayoutSessionState>();
            slot.session->scene = std::make_unique<nkcanvas::PaintScene>();
            if (!slot.session->scene->valid()) {
                slot.session.reset();
                return NKCANVAS_ERROR_RENDERING;
            }
            if (!reserve_scene(slot.session->scene_store, 0, 0, 0, 0)) {
                slot.session.reset();
                return NKCANVAS_ERROR_OUT_OF_MEMORY;
            }
            out_session->id = make_handle(slot.generation, static_cast<uint16_t>(index + 1));
            return NKCANVAS_OK;
        }
        if (layout_sessions.size() >= UINT16_MAX)
            return NKCANVAS_ERROR_OUT_OF_MEMORY;
        LayoutSessionSlot slot;
        slot.session = std::make_shared<LayoutSessionState>();
        slot.session->scene = std::make_unique<nkcanvas::PaintScene>();
        if (!slot.session->scene->valid())
            return NKCANVAS_ERROR_RENDERING;
        if (!reserve_scene(slot.session->scene_store, 0, 0, 0, 0))
            return NKCANVAS_ERROR_OUT_OF_MEMORY;
        layout_sessions.push_back(std::move(slot));
        out_session->id = make_handle(1, static_cast<uint16_t>(layout_sessions.size()));
        return NKCANVAS_OK;
    }
}

extern "C" nkcanvas_result nkui_layout_session_destroy(nkui_layout_session session) {
    std::scoped_lock lock(layout_sessions_mutex, lists_mutex);
    const uint16_t slot_index = static_cast<uint16_t>(session.id);
    auto *state = resolve(session);
    if (!state || !slot_index)
        return NKCANVAS_ERROR_INVALID_HANDLE;
    auto &slot = layout_sessions[slot_index - 1];
    release_custom_paints(*state);
    slot.session.reset();
    slot.generation = static_cast<uint16_t>(slot.generation + 1);
    if (!slot.generation)
        slot.generation = 1;
    return NKCANVAS_OK;
}

extern "C" nkcanvas_result nkui_layout_session_set_font_collection(nkui_layout_session session,
                                                               nkcanvas_resource fonts) {
    std::scoped_lock lock(layout_sessions_mutex, resources_mutex);
    auto *state = resolve(session);
    auto *font_slot = resolve(fonts, nkcanvas::ResourceKind::FontCollection);
    if (!state || !font_slot || state->fonts_configured)
        return NKCANVAS_ERROR_INVALID_HANDLE;
    {
        if (!font_slot->font_collection || !font_slot->font_collection->valid())
            return NKCANVAS_ERROR_INVALID_HANDLE;
        const auto shared_fonts = font_slot->font_collection;
        state->scene = std::make_unique<nkcanvas::PaintScene>(shared_fonts);
        if (!state->scene->valid())
            return NKCANVAS_ERROR_OUT_OF_MEMORY;
        state->frame.clear_runs();
        ++state->render_epoch;
        state->reusable_plan = {};
        state->fonts_configured = true;
    }
    return NKCANVAS_OK;
}

namespace {

/** A text's options and shaping runs from its API style and runs, as the session lays text out; false when invalid. */
bool text_layout_from_api(const char *text, const nkcanvas_text_style *text_style, const nkcanvas_text_run *runs,
                          uint32_t run_count, const nkcanvas_paragraph_style *paragraph_style,
                          nkcanvas::TextLayoutOptions &options, nkcanvas::TextShapingRuns &shaping) {
    if ((run_count && !runs) || !text_options_from_api(text_style, paragraph_style, options))
        return false;
    shaping.reserve(run_count);
    for (uint32_t index = 0; index < run_count; ++index) {
        nkcanvas::TextLayoutOptions run_options;
        if (!text_options_from_api(&runs[index].style, paragraph_style, run_options))
            return false;
        shaping.push_back({runs[index].start, runs[index].end, run_options.font_size, run_options.letter_spacing,
                           run_options.font_weight, run_options.font_style, run_options.family,
                           runs[index].object_width, runs[index].object_height});
    }
    // An empty text's one run gives its style, as nkcanvas_text_layout_create_runs takes it.
    if (!*text && !shaping.empty()) {
        if (shaping.size() != 1 || shaping[0].start != 0 || shaping[0].end != 0)
            return false;
        options.font_size = shaping[0].font_size;
        options.letter_spacing = shaping[0].letter_spacing;
        options.font_weight = shaping[0].font_weight;
        options.font_style = shaping[0].font_style;
        options.family = shaping[0].family;
        shaping.clear();
    }
    return true;
}

} // namespace

extern "C" nkcanvas_result nkui_layout_session_measure_text(nkui_layout_session session, const char *text,
                                                       float width, const nkcanvas_text_style *text_style,
                                                       const nkcanvas_text_run *runs, uint32_t run_count,
                                                       const nkcanvas_paragraph_style *paragraph_style,
                                                       nkui_layout_text_measure *out_measure) {
    const char *value = text ? text : "";
    nkcanvas::TextLayoutOptions options;
    nkcanvas::TextShapingRuns shaping;
    if (!out_measure || !std::isfinite(width) || width < 0.0f ||
        !text_layout_from_api(value, text_style, runs, run_count, paragraph_style, options, shaping))
        return NKCANVAS_ERROR_INVALID_ARGUMENT;
    std::lock_guard<std::mutex> lock(layout_sessions_mutex);
    auto *state = resolve(session);
    if (!state)
        return NKCANVAS_ERROR_INVALID_HANDLE;
    std::lock_guard<std::mutex> session_lock(state->mutex);
    auto *engine = state->scene->text_engine();
    if (!engine)
        return NKCANVAS_ERROR_INVALID_HANDLE;
    nkui_layout_text_measure result{};
    result.struct_size = sizeof(result);
    const bool fixed_lines = options.line_height > 0.0f;
    if (width == 0.0f) {
        options.wrap = nkcanvas::TextWrapMode::None;
        nkcanvas::TextIntrinsicMetrics metrics;
        if (*value && !engine->measure_intrinsic_utf8(value, options, shaping, &metrics))
            return NKCANVAS_ERROR_INVALID_ARGUMENT;
        // A requirement for the box, not ink bounds: rounded outwards, so padding cannot leave the text a fraction short.
        result.width = *value ? std::ceil(metrics.bounds.width) : 0.0f;
        result.height = *value ? metrics.bounds.height : (fixed_lines ? options.line_height : 0.0f);
        result.has_baseline = *value && metrics.has_baseline && std::isfinite(metrics.baseline);
        result.baseline = result.has_baseline ? metrics.baseline : 0.0f;
    } else {
        result.width = width;
        result.height = fixed_lines ? options.line_height : 0.0f;
        if (*value) {
            nkcanvas::TextLayoutResult shaped;
            if (!engine->layout_utf8(value, width, options, shaping, &shaped) || shaped.id == 0)
                return NKCANVAS_ERROR_INVALID_ARGUMENT;
            result.height = shaped.bounds.height;
            result.has_baseline = shaped.has_baseline && std::isfinite(shaped.baseline);
            result.baseline = result.has_baseline ? shaped.baseline : 0.0f;
        }
    }
    *out_measure = result;
    return NKCANVAS_OK;
}

extern "C" nkcanvas_result nkui_layout_session_text_range_rects(
    nkui_layout_session session, const char *text, float width, const nkcanvas_text_style *text_style,
    const nkcanvas_text_run *runs, uint32_t run_count, const nkcanvas_paragraph_style *paragraph_style, int32_t start,
    int32_t end, uint8_t *out_buffer, uint32_t *inout_bytes) {
    const char *value = text ? text : "";
    nkcanvas::TextLayoutOptions options;
    nkcanvas::TextShapingRuns shaping;
    if (!inout_bytes || !std::isfinite(width) || width < 0.0f || start < 0 || end < start ||
        !text_layout_from_api(value, text_style, runs, run_count, paragraph_style, options, shaping))
        return NKCANVAS_ERROR_INVALID_ARGUMENT;
    std::lock_guard<std::mutex> lock(layout_sessions_mutex);
    auto *state = resolve(session);
    if (!state)
        return NKCANVAS_ERROR_INVALID_HANDLE;
    std::lock_guard<std::mutex> session_lock(state->mutex);
    auto *engine = state->scene->text_engine();
    if (!engine)
        return NKCANVAS_ERROR_INVALID_HANDLE;
    std::vector<nkcanvas::TextRect> rectangles;
    // Text laid out where nothing has room for it has no rectangles, as it draws none.
    if (*value && width > 0.0f) {
        nkcanvas::TextLayoutResult shaped;
        if (!engine->layout_utf8(value, width, options, shaping, &shaped) || shaped.id == 0)
            return NKCANVAS_ERROR_INVALID_ARGUMENT;
        // A range of one inline object gives the object's box rather than the line's height across it.
        bool object = false;
        for (uint32_t index = 0; index < run_count && !object; ++index)
            object = runs[index].object_width > 0.0f && runs[index].start == start && runs[index].end == end;
        nkcanvas::TextRect box;
        if (!object)
            rectangles = engine->selection_rects({start, 0}, {end, 0});
        else if (engine->object_rect(start, box))
            rectangles.push_back(box);
    }
    const uint32_t required = static_cast<uint32_t>(rectangles.size() * sizeof(nkcanvas_text_rect));
    if (!out_buffer) {
        *inout_bytes = required;
        return NKCANVAS_OK;
    }
    if (*inout_bytes < required) {
        *inout_bytes = required;
        return NKCANVAS_ERROR_BUFFER_TOO_SMALL;
    }
    for (std::size_t index = 0; index < rectangles.size(); ++index) {
        const auto &rect = rectangles[index];
        if (!std::isfinite(rect.x) || !std::isfinite(rect.y) || !std::isfinite(rect.width) ||
            !std::isfinite(rect.height))
            return NKCANVAS_ERROR_RENDERING;
        const nkcanvas_text_rect record{sizeof(nkcanvas_text_rect), rect.x, rect.y, rect.width, rect.height};
        std::memcpy(out_buffer + index * sizeof(record), &record, sizeof(record));
    }
    *inout_bytes = required;
    return NKCANVAS_OK;
}

extern "C" nkcanvas_result nkui_layout_session_clear_custom_paints(nkui_layout_session session) {
    std::scoped_lock lock(layout_sessions_mutex, lists_mutex);
    auto *state = resolve(session);
    if (!state)
        return NKCANVAS_ERROR_INVALID_HANDLE;
    release_custom_paints(*state);
    return NKCANVAS_OK;
}

extern "C" nkcanvas_result
nkui_layout_session_clear_custom_paint(nkui_layout_session session, uint32_t node_id) {
    if (!node_id)
        return NKCANVAS_ERROR_INVALID_ARGUMENT;
    std::scoped_lock lock(layout_sessions_mutex, lists_mutex);
    auto *state = resolve(session);
    if (!state)
        return NKCANVAS_ERROR_INVALID_HANDLE;
    release_custom_paint(state->custom_paints, node_id);
    state->custom_plan_cache.erase(node_id);
    return NKCANVAS_OK;
}

extern "C" nkcanvas_result
nkui_layout_session_clear_custom_paint_composite(nkui_layout_session session, uint32_t node_id) {
    if (!node_id)
        return NKCANVAS_ERROR_INVALID_ARGUMENT;
    std::scoped_lock lock(layout_sessions_mutex, lists_mutex);
    auto *state = resolve(session);
    if (!state)
        return NKCANVAS_ERROR_INVALID_HANDLE;
    release_custom_paint(state->custom_paint_composites, node_id);
    return NKCANVAS_OK;
}

nkcanvas_result set_custom_paint_entry(nkui_layout_session session, uint32_t node_id,
                                       nkcanvas_display_list display_list, bool composite) {
    if (!node_id || !display_list.id)
        return NKCANVAS_ERROR_INVALID_ARGUMENT;
    std::scoped_lock lock(layout_sessions_mutex, lists_mutex);
    auto *state = resolve(session);
    auto *list = resolve(display_list);
    if (!state || !list)
        return NKCANVAS_ERROR_INVALID_HANDLE;
    const auto *node = state->submitted ? state->scene->find(node_id) : nullptr;
    if (!node || node->record->visual_kind != nkcanvas::LayoutVisualKind::Custom)
        return NKCANVAS_ERROR_INVALID_ARGUMENT;
    auto &table = composite ? state->custom_paint_composites : state->custom_paints;
    auto existing = table.find(node_id);
    if (existing != table.end() && existing->second.id == display_list.id)
        return NKCANVAS_OK;
    const bool replacing = existing != table.end();
    const nkcanvas_display_list previous_handle = replacing ? existing->second : nkcanvas_display_list{};
    if (list->custom_refs == std::numeric_limits<uint32_t>::max())
        return NKCANVAS_ERROR_OUT_OF_MEMORY;
    if (!replacing)
        table.emplace(node_id, display_list);
    else
        existing->second = display_list;
    ++list->custom_refs;
    if (replacing) {
        auto *previous = resolve(previous_handle);
        if (previous && previous->custom_refs)
            --previous->custom_refs;
    }
    return NKCANVAS_OK;
}

extern "C" nkcanvas_result nkui_layout_session_set_custom_paint(nkui_layout_session session,
                                                            uint32_t node_id,
                                                            nkcanvas_display_list display_list) {
    return set_custom_paint_entry(session, node_id, display_list, false);
}

extern "C" nkcanvas_result nkui_layout_session_set_custom_paint_composite(
    nkui_layout_session session, uint32_t node_id, nkcanvas_display_list display_list) {
    return set_custom_paint_entry(session, node_id, display_list, true);
}

nkcanvas_result set_cache_policy(LayoutSessionState *state, uint32_t node_id,
                             nkui_layout_cache_policy policy, bool custom_only) {
    if (!state || !state->submitted)
        return NKCANVAS_ERROR_INVALID_HANDLE;
    const auto *node = state->scene->find(node_id);
    if (!node || (custom_only && node->record->visual_kind != nkcanvas::LayoutVisualKind::Custom))
        return NKCANVAS_ERROR_INVALID_ARGUMENT;
    if (policy == NKUI_LAYOUT_CACHE_NONE)
        state->cache_policies.erase(node_id);
    else
        state->cache_policies[node_id] = policy;
    return NKCANVAS_OK;
}

extern "C" nkcanvas_result
nkui_layout_session_set_custom_paint_cache_policy(nkui_layout_session session, uint32_t node_id,
                                                  nkui_layout_cache_policy policy) {
    if (!node_id || policy > NKUI_LAYOUT_CACHE_RASTER)
        return NKCANVAS_ERROR_INVALID_ARGUMENT;
    std::lock_guard<std::mutex> lock(layout_sessions_mutex);
    return set_cache_policy(resolve(session), node_id, policy, true);
}

extern "C" nkcanvas_result nkui_layout_session_set_cache_policy(nkui_layout_session session,
                                                            uint32_t node_id,
                                                            nkui_layout_cache_policy policy) {
    if (!node_id || policy > NKUI_LAYOUT_CACHE_RASTER)
        return NKCANVAS_ERROR_INVALID_ARGUMENT;
    std::lock_guard<std::mutex> lock(layout_sessions_mutex);
    return set_cache_policy(resolve(session), node_id, policy, false);
}

namespace {

/** Own only the changed values until solve succeeds. Untouched retained nodes never move or get copied. */
struct LayoutMutation {
    LayoutSessionState &state;
    bool full;
    bool active = false;
    bool committed = false;
    decltype(LayoutSessionState::node_storage) old_storage;
    std::vector<LayoutSessionState::RetainedNode *> &update_slots;
    std::vector<LayoutSessionState::RetainedNode *> &added_nodes;
    std::vector<LayoutSessionState::RetainedNode *> &removed;
    uint64_t epoch = 0;
    nkcanvas::LayoutInputChanges &changes;
    /* A full submit lists no changes: it changed nothing when every record is the one in its place before. */
    bool unchanged = false;

    LayoutMutation(LayoutSessionState &state, bool full)
        : state(state), full(full), update_slots(state.scratch_update_slots),
          added_nodes(state.scratch_added_nodes), removed(state.scratch_removed),
          changes(state.input_changes) {
        update_slots.clear();
        added_nodes.clear();
        removed.clear();
        changes.topology = true; changes.has_updates = false; changes.removed.clear(); changes.children.clear();
    }
    ~LayoutMutation() {
        if (!active) return;
        if (committed) {
            if (full) for (const auto &[_, node] : old_storage) state.release_node(node);
            return;
        }
        if (full) {
            for (const auto &[_, node] : state.node_storage) state.release_node(node);
            state.node_storage.swap(old_storage);
        } else {
            for (std::size_t index = update_slots.size(); index > 0; --index) {
                auto *slot = update_slots[index - 1];
                if (slot->added_epoch == epoch) {
                    const uint32_t id = slot->value->id;
                    state.release_node(slot);
                    state.node_storage.erase(id);
                } else {
                    std::swap(*slot->value, state.parsed_updates[index - 1]);
                }
            }
        }
    }

    bool apply(const SceneView &scene) {
        auto &updates = state.parsed_updates;
        auto &storage = state.node_storage;
        auto &order = state.pending_nodes;
        auto &parents = state.pending_parents;
        if (full) {
            state.ensure_order();
            active = true;
            old_storage.swap(storage);
            order.clear(); parents.clear(); state.pending_slots.clear();
            unchanged = state.submitted && state.ordered_nodes.size() == updates.size();
            storage.reserve(updates.size());
            order.reserve(updates.size());
            state.pending_slots.reserve(updates.size());
            parents.reserve(updates.size());
            for (auto &node : updates) {
                const auto parent = node.parent;
                if (unchanged)
                    unchanged = *state.ordered_nodes[order.size()] == node;
                const uint32_t id = node.id;
                auto [it, inserted] = storage.try_emplace(id, nullptr);
                if (!inserted) return false;
                auto *slot = state.acquire_node(std::move(node));
                it->second = slot;
                order.push_back(slot->value); state.pending_slots.push_back(slot);
                parents.push_back(parent);
            }
            return true;
        }
        const uint32_t removed_count = scene.header.removed_count, child_words = scene.header.child_words;
        const uint32_t final_count = scene.header.final_count;
        const uint32_t *words = scene.words;
        if (!state.submitted || !final_count) return false;
        epoch = ++state.visit_epoch;
        removed.reserve(removed_count);
        changes.topology = removed_count || child_words;
        update_slots.reserve(updates.size());
        changes.has_updates = !updates.empty();
        active = true;
        for (auto &node : updates) {
            if (!node.id) return false;
            const uint32_t id = node.id;
            const auto found = storage.find(id);
            if (found == storage.end()) {
                if (!changes.topology) return false;
                node.parent = -1;
                auto *slot = state.acquire_node(std::move(node));
                slot->updated = epoch;
                slot->added_epoch = epoch;
                storage.emplace(id, slot);
                update_slots.push_back(slot);
                added_nodes.push_back(slot);
            } else {
                auto *slot = found->second;
                if (slot->updated == epoch) return false;
                slot->updated = epoch;
                node.parent = slot->value->parent;
                std::swap(*slot->value, node);
                update_slots.push_back(slot);
            }
        }
        std::size_t cursor = 0;
        changes.removed.reserve(removed_count);
        for (uint32_t index = 0; index < removed_count; ++index, ++cursor) {
            const uint32_t id = words[cursor];
            const auto found = storage.find(id);
            if (found == storage.end() || found->second->updated == epoch || found->second->removed == epoch) return false;
            found->second->removed = epoch;
            removed.push_back(found->second);
            changes.removed.push_back(id);
        }
        auto &placed = state.scratch_placed;
        auto &child_slots = state.scratch_child_slots;
        auto &parent_ranges = state.scratch_parent_ranges;
        placed.clear();
        child_slots.clear();
        parent_ranges.clear();
        bool root_children_changed = false;
        const auto child_end = cursor + std::size_t{child_words};
        while (cursor < child_end) {
            if (child_end - cursor < 2) return false;
            const uint32_t parent = words[cursor], count = words[cursor + 1];
            LayoutSessionState::RetainedNode *owner = nullptr;
            if (!parent) {
                if (root_children_changed || count != 1) return false;
                root_children_changed = true;
            } else {
                const auto found = storage.find(parent);
                if (found == storage.end() || found->second->removed == epoch || found->second->children_epoch == epoch)
                    return false;
                owner = found->second;
                owner->children_epoch = epoch;
            }
            cursor += 2;
            if (count > child_end - cursor) return false;
            const uint32_t range_offset = static_cast<uint32_t>(changes.children.ids.size());
            changes.children.ids.insert(changes.children.ids.end(), words + cursor, words + cursor + count);
            changes.children.ranges.push_back({parent, range_offset, count});
            const std::size_t child_offset = child_slots.size();
            for (uint32_t index = 0; index < count; ++index) {
                const uint32_t id = words[cursor + index];
                const auto found = storage.find(id);
                if (found == storage.end() || found->second->removed == epoch || found->second->placed_epoch == epoch)
                    return false;
                auto *child = found->second;
                child->placed_epoch = epoch;
                child->placed_parent = parent;
                child->placed_parent_node = owner;
                placed.push_back(child);
                child_slots.push_back(child);
            }
            parent_ranges.push_back({owner, child_offset, count});
            cursor += count;
        }
        if (final_count != storage.size() - removed.size()) return false;
        if (!changes.topology) return true;
        // The tree the patch leaves, checked from what it lists: each listed child placed once, every new node placed,
        // what leaves a list removed or placed elsewhere, a moved node's old list sent too, and no node placed below
        // itself. The rest of the tree is as it was, and was whole.
        for (const auto *slot : added_nodes)
            if (slot->placed_epoch != epoch) return false;
        const auto accounted = [epoch = this->epoch](const LayoutSessionState::RetainedNode *node) {
            return node->removed == epoch || node->placed_epoch == epoch;
        };
        for (const auto &range : parent_ranges) {
            if (!range.owner) {
                if (state.root && !accounted(state.root)) return false;
                continue;
            }
            for (const auto *child : range.owner->children)
                if (!accounted(child)) return false;
        }
        for (const auto *node : removed) {
            if (node->placed_epoch == epoch) return false;
            for (const auto *child : node->children)
                if (!accounted(child)) return false;
        }
        if (state.root && state.root->removed == epoch && !root_children_changed) return false;
        for (auto *slot : placed) {
            const bool fresh = slot->added_epoch == epoch;
            const uint32_t parent = slot->placed_parent;
            const uint32_t before = fresh ? 0 : (slot->parent ? slot->parent->value->id : 0);
            if (!fresh && before == parent && (parent || slot == state.root)) continue;
            // It moved, or is new: its old list must be in the patch, and it must not end up below itself.
            if (!fresh) {
                const bool old_list_sent = slot->parent ? (slot->parent->children_epoch == epoch) : root_children_changed;
                if (!old_list_sent && !(slot->parent && slot->parent->removed == epoch))
                    return false;
            }
            if (slot->verified_epoch == epoch) continue;
            const uint64_t walk_stamp = ++state.visit_epoch;
            slot->visit = walk_stamp;
            for (auto *at = slot->placed_parent_node; at;) {
                if (at->verified_epoch == epoch) break;
                if (at->visit == walk_stamp || at->removed == epoch) return false;
                at->visit = walk_stamp;
                at = at->placed_epoch == epoch ? at->placed_parent_node : at->parent;
            }
            slot->verified_epoch = epoch;
            for (auto *at = slot->placed_parent_node; at && at->verified_epoch != epoch;) {
                at->verified_epoch = epoch;
                at = at->placed_epoch == epoch ? at->placed_parent_node : at->parent;
            }
        }
        return true;
    }

    /* Every record in tree order, which only a full submit has. */
    nkcanvas::LayoutNodeView view() const { return nkcanvas::LayoutNodeView(full ? state.pending_nodes : no_nodes); }
    static inline const std::vector<const nkcanvas::LayoutNode *> no_nodes{};

    void publish() {
        if (full) {
            for (std::size_t index = 0; index < state.pending_slots.size(); ++index) {
                auto *slot = state.pending_slots[index];
                const auto parent = state.pending_parents[index];
                slot->parent = parent < 0 ? nullptr : state.pending_slots[parent];
                if (parent < 0) state.root = slot;
                else state.pending_slots[parent]->children.push_back(slot);
            }
        } else if (changes.topology) {
            for (const auto &range : state.scratch_parent_ranges) {
                if (!range.owner) {
                    state.root = state.scratch_child_slots[range.offset];
                    state.root->parent = nullptr;
                    continue;
                }
                auto *owner = range.owner;
                owner->children.clear();
                owner->children.reserve(range.count);
                for (std::size_t index = 0; index < range.count; ++index) {
                    auto *child = state.scratch_child_slots[range.offset + index];
                    child->parent = owner;
                    owner->children.push_back(child);
                }
            }
            // The wire retains prior tree order. Release in reverse so the next subtree reuses dense input slots in order.
            for (auto it = removed.rbegin(); it != removed.rend(); ++it) {
                const auto id = (*it)->value->id;
                state.release_node(*it);
                state.node_storage.erase(id);
            }
        }
        if (full) {
            state.ordered_nodes.swap(state.pending_nodes);
            state.ordered_slots.swap(state.pending_slots);
            state.ordered_parents.swap(state.pending_parents);
            state.ordered_current = true;
        } else if (changes.topology)
            state.ordered_current = false;
        committed = true;
    }
};


} // namespace

namespace {

/* The session `session` names, kept alive for the call. */
std::shared_ptr<LayoutSessionState> pin_session(nkui_layout_session session) {
    std::lock_guard<std::mutex> lock(layout_sessions_mutex);
    if (!resolve(session)) return nullptr;
    return layout_sessions[static_cast<uint16_t>(session.id) - 1].session;
}

} // namespace

extern "C" nkcanvas_result nkui_layout_session_reserve_scene(nkui_layout_session session, uint32_t nodes, uint32_t words,
                                                         uint32_t text_bytes, uint32_t run_words) {
    const auto state = pin_session(session);
    if (!state) return NKCANVAS_ERROR_INVALID_HANDLE;
    std::lock_guard<std::mutex> session_lock(state->mutex);
    return reserve_scene(state->scene_store, nodes, words, text_bytes, run_words) ? NKCANVAS_OK
                                                                                 : NKCANVAS_ERROR_OUT_OF_MEMORY;
}

extern "C" size_t nkui_layout_session_scene_words(nkui_layout_session session) {
    const auto state = pin_session(session);
    if (!state) return 0;
    std::lock_guard<std::mutex> session_lock(state->mutex);
    return state->scene_store.words;
}

extern "C" uint32_t *nkui_layout_session_scene(nkui_layout_session session) {
    const auto state = pin_session(session);
    if (!state) return nullptr;
    std::lock_guard<std::mutex> session_lock(state->mutex);
    return state->scene_store.memory.get();
}

extern "C" nkcanvas_result nkui_layout_session_commit(nkui_layout_session session, const nkui_layout_frame_input *frame) {
    if (!frame || frame->struct_size < sizeof(*frame))
        return NKCANVAS_ERROR_INVALID_ARGUMENT;
    const auto pinned_state = pin_session(session);
    if (!pinned_state) return NKCANVAS_ERROR_INVALID_HANDLE;
    auto *state = pinned_state.get();
    std::unique_lock<std::mutex> session_lock(state->mutex);
    const double parse_started = nkcanvas::layout_cost_time();
    SceneView scene;
    if (!read_scene(state->scene_store, scene, true)) return NKCANVAS_ERROR_INVALID_TRANSACTION;
    const bool patch = scene.header.kind == NKUI_LAYOUT_SCENE_PATCH;
    auto &updates = state->parsed_updates;
    if (!read_scene_nodes(scene, updates)) return NKCANVAS_ERROR_INVALID_TRANSACTION;
    LayoutMutation mutation(*state, !patch);
    if (!mutation.apply(scene)) return NKCANVAS_ERROR_INVALID_TRANSACTION;
    const auto nodes = mutation.view();
    const double parse_finished = nkcanvas::layout_cost_time();
    // The records this submit set: every one for a full submit, a patch's by ID.
    const auto &changed = state->input_changes;
    auto &set = state->scratch_set;
    set.clear();
    if (patch) {
        set.reserve(state->scratch_update_slots.size());
        for (const auto *slot : state->scratch_update_slots) set.push_back(slot->value);
    } else {
        set.reserve(nodes.size());
        for (const auto &node : nodes) set.push_back(&node);
    }
    for (const auto *node : set)
        if (node->visual_kind == nkcanvas::LayoutVisualKind::Text && !node->text.empty() && !state->fonts_configured)
            return NKCANVAS_ERROR_INVALID_ARGUMENT;
    nkcanvas::LayoutError error{};
    // A failed update left the scene to be made again from every record, as the tree is before this patch.
    if (patch && state->scene->needs_rebuild()) {
        state->ensure_order();
        if (!state->scene->ensure(nkcanvas::LayoutNodeView(state->ordered_nodes), frame->width, frame->height))
            return NKCANVAS_ERROR_INVALID_TRANSACTION;
    }
    if (!state->scene->update(nodes, set, changed.removed, changed.children, !patch, frame->width, frame->height,
                              &error)) {
        std::fprintf(stderr, "UIKit layout rejected node %zu: %s\n", error.node_index,
                     error.message ? error.message : "unknown layout error");
        return NKCANVAS_ERROR_INVALID_TRANSACTION;
    }
    const double index_started = nkcanvas::layout_cost_time();
    mutation.publish();
    const double index_seconds = nkcanvas::layout_cost_time() - index_started;
    state->submitted = true;
    // The plan made for the last submit is reused until what it was made from changes: a patch lists every record it
    // set, added or removed, a full submit is compared with the records it replaces, and the frame is the one other
    // input.
    const bool records_changed =
        patch ? changed.topology || changed.has_updates || !changed.removed.empty() : !mutation.unchanged;
    if (records_changed || state->snapshot_width != frame->width || state->snapshot_height != frame->height)
        ++state->render_epoch;
    state->snapshot_width = frame->width;
    state->snapshot_height = frame->height;
    if (nkcanvas::layout_cost_enabled())
        std::fprintf(stderr, "layout-cost native nodes=%zu parse=%.9f scene=%.9f\n", state->node_storage.size(),
                     parse_finished - parse_started + index_seconds, index_started - parse_finished);
    if (!state->custom_paints.empty() || !state->custom_paint_composites.empty() ||
        !state->cache_policies.empty()) {
        std::lock_guard<std::mutex> lists_lock(lists_mutex);
        for (auto it = state->custom_paints.begin(); it != state->custom_paints.end();) {
            const auto *node = state->scene->find(it->first);
            if (node && node->record->visual_kind == nkcanvas::LayoutVisualKind::Custom) {
                ++it;
                continue;
            }
            auto *list = resolve(it->second);
            if (list && list->custom_refs)
                --list->custom_refs;
            state->custom_plan_cache.erase(it->first);
            it = state->custom_paints.erase(it);
        }
        for (auto it = state->custom_paint_composites.begin();
             it != state->custom_paint_composites.end();) {
            const auto *node = state->scene->find(it->first);
            if (node && node->record->visual_kind == nkcanvas::LayoutVisualKind::Custom) {
                ++it;
                continue;
            }
            auto *list = resolve(it->second);
            if (list && list->custom_refs)
                --list->custom_refs;
            it = state->custom_paint_composites.erase(it);
        }
        for (auto it = state->cache_policies.begin(); it != state->cache_policies.end();) {
            if (state->scene->find(it->first))
                ++it;
            else
                it = state->cache_policies.erase(it);
        }
    }
    return NKCANVAS_OK;
}

extern "C" nkcanvas_result nkui_layout_session_verify(nkui_layout_session session) {
    const auto state = pin_session(session);
    if (!state) return NKCANVAS_ERROR_INVALID_HANDLE;
    std::lock_guard<std::mutex> session_lock(state->mutex);
    SceneView scene;
    std::vector<nkcanvas::LayoutNode> reference;
    if (!state->submitted || !read_scene(state->scene_store, scene, false) || !read_scene_nodes(scene, reference))
        return NKCANVAS_ERROR_INVALID_TRANSACTION;
    state->ensure_order();
    if (reference.size() != state->ordered_nodes.size()) return NKCANVAS_ERROR_INVALID_TRANSACTION;
    for (std::size_t index = 0; index < reference.size(); ++index) {
        const auto parent = reference[index].parent;
        const auto &retained = *state->ordered_nodes[index];
        if (reference[index] == retained && parent == state->ordered_parents[index]) continue;
        std::fprintf(stderr, "UIKit incremental tree differs from the full scene: node=%zu id=%u/%u parent=%d/%d style=%d text=%d placement=%d revisions=%u,%u,%u/%u,%u,%u\n",
            index, reference[index].id, retained.id, parent, state->ordered_parents[index],
            reference[index].style == retained.style, reference[index].text == retained.text,
            reference[index].placement == retained.placement,
            reference[index].content_revision, reference[index].geometry_revision, reference[index].composite_revision,
            retained.content_revision, retained.geometry_revision, retained.composite_revision);
        const auto &a = reference[index].paint, &b = retained.paint;
        if (!(a == b))
            std::fprintf(stderr, "  paint (full/retained): rank %d/%d key %u/%u anchor %u/%u drawn %d/%d placed %g,%g,%g,%g,%g,%g/%g,%g,%g,%g,%g,%g clip source %u%s/%u%s\n",
                a.rank, b.rank, a.key, b.key, a.anchor, b.anchor, a.drawn, b.drawn, a.placed.a, a.placed.b, a.placed.c,
                a.placed.d, a.placed.tx, a.placed.ty, b.placed.a, b.placed.b, b.placed.c, b.placed.d, b.placed.tx,
                b.placed.ty, a.clip_source, a.clipped_to_source ? " (bounds)" : "", b.clip_source,
                b.clipped_to_source ? " (bounds)" : "");
        return NKCANVAS_ERROR_INVALID_TRANSACTION;
    }
    // What native keeps for painting (ADR 0010, section 7) against the records it was made from; a scene a refused
    // submit left to be rebuilt is rebuilt first, as the next submit or frame would.
    if (state->scene->needs_rebuild() &&
        !state->scene->ensure(nkcanvas::LayoutNodeView(state->ordered_nodes), state->snapshot_width,
                              state->snapshot_height)) {
        std::fprintf(stderr, "UIKit paint scene could not be rebuilt from the records\n");
        return NKCANVAS_ERROR_INVALID_TRANSACTION;
    }
    if (const char *difference = state->scene->difference(nkcanvas::LayoutNodeView(state->ordered_nodes))) {
        std::fprintf(stderr, "UIKit paint scene differs from the records: %s\n", difference);
        return NKCANVAS_ERROR_INVALID_TRANSACTION;
    }
    return NKCANVAS_OK;
}

extern "C" nkcanvas_result NK_CALL nkui_layout_session_get_stats(nkui_layout_session session,
                                                                 nkui_layout_session_stats *out_stats) {
    if (!out_stats)
        return NKCANVAS_ERROR_INVALID_ARGUMENT;
    std::lock_guard<std::mutex> lock(layout_sessions_mutex);
    auto *session_state = resolve(session);
    if (!session_state)
        return NKCANVAS_ERROR_INVALID_HANDLE;
    *out_stats = session_state->stats;
    out_stats->struct_size = sizeof(*out_stats);
    return NKCANVAS_OK;
}
