// nkui_layout_session_*: sessions, transaction and patch parsing, retained-tree mutation, text measurement and
// custom paints.

#include "api_internal.h"

#include "layout/layout_cost.h"

#include <algorithm>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <limits>

using namespace nkui_api;

namespace {

bool read_u32(const uint8_t *bytes, size_t size, size_t offset, uint32_t &out) {
    if (!bytes || offset > size || size - offset < sizeof(out))
        return false;
    std::memcpy(&out, bytes + offset, sizeof(out));
    return true;
}

bool read_i32(const uint8_t *bytes, size_t size, size_t offset, int32_t &out) {
    uint32_t value = 0;
    if (!read_u32(bytes, size, offset, value))
        return false;
    std::memcpy(&out, &value, sizeof(out));
    return true;
}

bool read_float(const uint8_t *bytes, size_t size, size_t offset, float &out) {
    uint32_t value = 0;
    if (!read_u32(bytes, size, offset, value))
        return false;
    std::memcpy(&out, &value, sizeof(out));
    return true;
}

bool read_layout_transaction(const uint8_t *bytes, uint32_t byte_count,
                             std::vector<nkui::LayoutNode> &nodes, bool allow_patch = false) {
    size_t header_bytes = NKUI_LAYOUT_TRANSACTION_HEADER_BYTES;
    constexpr size_t record_bytes = NKUI_LAYOUT_NODE_RECORD_BYTES;
    if (!bytes || byte_count < header_bytes || byte_count > NKUI_LAYOUT_MAX_TRANSACTION_BYTES)
        return false;
    const size_t size = byte_count;
    uint32_t version = 0;
    uint32_t node_count = 0;
    uint32_t encoded_record_bytes = 0;
    uint32_t string_offset = 0;
    if (!read_u32(bytes, size, 0, version) || !read_u32(bytes, size, 4, node_count) ||
        !read_u32(bytes, size, 8, encoded_record_bytes) ||
        !read_u32(bytes, size, 12, string_offset) ||
        (version != NKUI_LAYOUT_TRANSACTION_VERSION && !(allow_patch && version == NKUI_LAYOUT_PATCH_VERSION)) ||
        (!node_count && version == NKUI_LAYOUT_TRANSACTION_VERSION) || encoded_record_bytes != record_bytes)
        return false;
    if (version == NKUI_LAYOUT_PATCH_VERSION) header_bytes = NKUI_LAYOUT_PATCH_HEADER_BYTES;
    if (size < header_bytes) return false;
    if (static_cast<size_t>(node_count) >
        (std::numeric_limits<size_t>::max() - header_bytes) / record_bytes)
        return false;
    const size_t records_end = header_bytes + static_cast<size_t>(node_count) * record_bytes;
    if (string_offset < records_end || string_offset > size)
        return false;

    const auto read_node_u32 = [&](size_t record, size_t field, uint32_t &out) {
        return read_u32(bytes, size, record + field, out);
    };
    const auto read_node_i32 = [&](size_t record, size_t field, int32_t &out) {
        return read_i32(bytes, size, record + field, out);
    };
    const auto read_node_float = [&](size_t record, size_t field, float &out) {
        return read_float(bytes, size, record + field, out);
    };
    const auto read_node_color = [&](size_t record, size_t field, nkui::LayoutColor &out) {
        return read_node_float(record, field, out.red) &&
               read_node_float(record, field + sizeof(float), out.green) &&
               read_node_float(record, field + 2 * sizeof(float), out.blue) &&
               read_node_float(record, field + 3 * sizeof(float), out.alpha);
    };
    {
        nodes.clear();
        nodes.reserve(node_count);
        for (uint32_t index = 0; index < node_count; ++index) {
            const size_t record = header_bytes + static_cast<size_t>(index) * record_bytes;
            nkui::LayoutNode node;
            uint32_t id = 0;
            uint32_t visual_kind = 0;
            uint32_t font_family = 0;
            uint32_t text_wrap = 0;
            uint32_t text_alignment = 0;
            uint32_t text_direction = 0;
            uint32_t clip = 0;
            uint32_t text_offset = 0;
            uint32_t text_length = 0;
            uint32_t node_flags = 0;
            int32_t z_index = 0;
            std::array<float, 6> transform{};
            float transform_origin_x = 0.5f;
            float transform_origin_y = 0.5f;
            float baseline = 0.0f;
            auto &placement = node.placement;
            if (!read_node_u32(record, NKUI_LAYOUT_NODE_ID_OFFSET, id) ||
                !read_node_i32(record, NKUI_LAYOUT_NODE_PARENT_OFFSET, node.parent) ||
                !read_node_u32(record, NKUI_LAYOUT_NODE_VISUAL_KIND_OFFSET, visual_kind) ||
                !read_node_u32(record, NKUI_LAYOUT_NODE_FLAGS_OFFSET, node_flags) ||
                !read_node_u32(record, NKUI_LAYOUT_NODE_CLIP_FLAGS_OFFSET, clip) ||
                clip > (NKUI_LAYOUT_CLIP_HORIZONTAL | NKUI_LAYOUT_CLIP_VERTICAL) ||
                !read_node_float(record, NKUI_LAYOUT_NODE_X_OFFSET, placement.bounds.x) ||
                !read_node_float(record, NKUI_LAYOUT_NODE_Y_OFFSET, placement.bounds.y) ||
                !read_node_float(record, NKUI_LAYOUT_NODE_WIDTH_OFFSET, placement.bounds.width) ||
                !read_node_float(record, NKUI_LAYOUT_NODE_HEIGHT_OFFSET, placement.bounds.height) ||
                !read_node_float(record, NKUI_LAYOUT_NODE_TEXT_X_OFFSET, placement.text_x) ||
                !read_node_float(record, NKUI_LAYOUT_NODE_TEXT_Y_OFFSET, placement.text_y) ||
                !read_node_float(record, NKUI_LAYOUT_NODE_TEXT_WIDTH_OFFSET, placement.text_width) ||
                !read_node_float(record, NKUI_LAYOUT_NODE_BASELINE_OFFSET, baseline) ||
                !read_node_float(record, NKUI_LAYOUT_NODE_SCROLL_X_OFFSET, placement.scroll_x) ||
                !read_node_float(record, NKUI_LAYOUT_NODE_SCROLL_Y_OFFSET, placement.scroll_y) ||
                !read_node_color(record, NKUI_LAYOUT_NODE_BACKGROUND_OFFSET, node.style.background) ||
                !read_node_float(record, NKUI_LAYOUT_NODE_RADIUS_TOP_LEFT_OFFSET, node.style.radius_top_left) ||
                !read_node_float(record, NKUI_LAYOUT_NODE_RADIUS_TOP_RIGHT_OFFSET, node.style.radius_top_right) ||
                !read_node_float(record, NKUI_LAYOUT_NODE_RADIUS_BOTTOM_LEFT_OFFSET,
                                 node.style.radius_bottom_left) ||
                !read_node_float(record, NKUI_LAYOUT_NODE_RADIUS_BOTTOM_RIGHT_OFFSET,
                                 node.style.radius_bottom_right) ||
                !read_node_u32(record, NKUI_LAYOUT_NODE_TEXT_OFFSET_OFFSET, text_offset) ||
                !read_node_u32(record, NKUI_LAYOUT_NODE_TEXT_LENGTH_OFFSET, text_length) ||
                !read_node_color(record, NKUI_LAYOUT_NODE_TEXT_COLOR_OFFSET, node.text_color) ||
                !read_node_u32(record, NKUI_LAYOUT_NODE_FONT_FAMILY_OFFSET, font_family) ||
                !read_node_float(record, NKUI_LAYOUT_NODE_FONT_SIZE_OFFSET, node.text_style.font_size) ||
                !read_node_float(record, NKUI_LAYOUT_NODE_LETTER_SPACING_OFFSET, node.text_style.letter_spacing) ||
                !read_node_float(record, NKUI_LAYOUT_NODE_LINE_HEIGHT_OFFSET, node.paragraph_style.line_height) ||
                !read_node_u32(record, NKUI_LAYOUT_NODE_TEXT_WRAP_OFFSET, text_wrap) ||
                !read_node_u32(record, NKUI_LAYOUT_NODE_TEXT_ALIGNMENT_OFFSET, text_alignment) ||
                !read_node_u32(record, NKUI_LAYOUT_NODE_TEXT_DIRECTION_OFFSET, text_direction) ||
                !read_node_u32(record, NKUI_LAYOUT_NODE_TAB_WIDTH_OFFSET, node.paragraph_style.tab_width) ||
                !read_node_float(record, NKUI_LAYOUT_NODE_TRANSFORM_A_OFFSET, transform[0]) ||
                !read_node_float(record, NKUI_LAYOUT_NODE_TRANSFORM_B_OFFSET, transform[1]) ||
                !read_node_float(record, NKUI_LAYOUT_NODE_TRANSFORM_C_OFFSET, transform[2]) ||
                !read_node_float(record, NKUI_LAYOUT_NODE_TRANSFORM_D_OFFSET, transform[3]) ||
                !read_node_float(record, NKUI_LAYOUT_NODE_TRANSFORM_TX_OFFSET, transform[4]) ||
                !read_node_float(record, NKUI_LAYOUT_NODE_TRANSFORM_TY_OFFSET, transform[5]) ||
                !read_node_float(record, NKUI_LAYOUT_NODE_TRANSFORM_ORIGIN_X_OFFSET, transform_origin_x) ||
                !read_node_float(record, NKUI_LAYOUT_NODE_TRANSFORM_ORIGIN_Y_OFFSET, transform_origin_y) ||
                !read_node_i32(record, NKUI_LAYOUT_NODE_Z_INDEX_OFFSET, z_index) ||
                !read_node_u32(record, NKUI_LAYOUT_NODE_CONTENT_REVISION_OFFSET, node.content_revision) ||
                !read_node_u32(record, NKUI_LAYOUT_NODE_GEOMETRY_REVISION_OFFSET, node.geometry_revision) ||
                !read_node_u32(record, NKUI_LAYOUT_NODE_COMPOSITE_REVISION_OFFSET, node.composite_revision) ||
                !read_node_i32(record, NKUI_LAYOUT_NODE_PAINT_RANK_OFFSET, node.paint.rank) ||
                !read_node_u32(record, NKUI_LAYOUT_NODE_PAINT_KEY_OFFSET, node.paint.key) ||
                !read_node_u32(record, NKUI_LAYOUT_NODE_ANCHOR_OFFSET, node.paint.anchor) ||
                !read_node_float(record, NKUI_LAYOUT_NODE_PLACED_A_OFFSET, node.paint.placed.a) ||
                !read_node_float(record, NKUI_LAYOUT_NODE_PLACED_B_OFFSET, node.paint.placed.b) ||
                !read_node_float(record, NKUI_LAYOUT_NODE_PLACED_C_OFFSET, node.paint.placed.c) ||
                !read_node_float(record, NKUI_LAYOUT_NODE_PLACED_D_OFFSET, node.paint.placed.d) ||
                !read_node_float(record, NKUI_LAYOUT_NODE_PLACED_TX_OFFSET, node.paint.placed.tx) ||
                !read_node_float(record, NKUI_LAYOUT_NODE_PLACED_TY_OFFSET, node.paint.placed.ty) ||
                !read_node_u32(record, NKUI_LAYOUT_NODE_CLIP_SOURCE_OFFSET, node.paint.clip_source))
                return false;
            const bool floating = (node_flags & NKUI_LAYOUT_NODE_FLOATING) != 0;
            const bool clip_to_parent = (node_flags & NKUI_LAYOUT_NODE_CLIP_TO_PARENT) != 0;
            const bool overlay = (node_flags & NKUI_LAYOUT_NODE_OVERLAY) != 0;
            const auto finite_rect = [](const nkui::LayoutRect &rect) {
                return std::isfinite(rect.x) && std::isfinite(rect.y) && std::isfinite(rect.width) &&
                       std::isfinite(rect.height) && rect.width >= 0.0f && rect.height >= 0.0f;
            };
            if (visual_kind < NKUI_LAYOUT_VISUAL_BOX || visual_kind > NKUI_LAYOUT_VISUAL_CUSTOM ||
                (node_flags &
                 ~(NKUI_LAYOUT_NODE_VISIBLE | NKUI_LAYOUT_NODE_FLOATING | NKUI_LAYOUT_NODE_CLIP_TO_PARENT |
                   NKUI_LAYOUT_NODE_OVERLAY | NKUI_LAYOUT_NODE_HIDDEN | NKUI_LAYOUT_NODE_SCROLLS |
                   NKUI_LAYOUT_NODE_DRAWN | NKUI_LAYOUT_NODE_CLIPPED_TO_SOURCE)) != 0 ||
                (overlay && !floating) || (clip_to_parent && !floating) ||
                z_index < std::numeric_limits<int16_t>::min() || z_index > std::numeric_limits<int16_t>::max() ||
                !finite_rect(placement.bounds) || !std::isfinite(placement.text_x) ||
                !std::isfinite(placement.text_y) || !std::isfinite(placement.text_width) ||
                placement.text_width < 0.0f || !std::isfinite(placement.scroll_x) ||
                !std::isfinite(placement.scroll_y) || std::isinf(baseline))
                return false;
            if (!std::isfinite(transform_origin_x) || transform_origin_x < 0.0f || transform_origin_x > 1.0f ||
                !std::isfinite(transform_origin_y) || transform_origin_y < 0.0f || transform_origin_y > 1.0f)
                return false;
            const float determinant = transform[0] * transform[3] - transform[1] * transform[2];
            if (std::any_of(transform.begin(), transform.end(), [](float value) { return !std::isfinite(value); }) ||
                !std::isfinite(determinant) || std::abs(determinant) < 0.000001f)
                return false;
            node.id = id;
            node.visual_kind = static_cast<nkui::LayoutVisualKind>(visual_kind);
            node.style.visible = (node_flags & NKUI_LAYOUT_NODE_VISIBLE) != 0;
            placement.hidden = (node_flags & NKUI_LAYOUT_NODE_HIDDEN) != 0;
            placement.scrolls = (node_flags & NKUI_LAYOUT_NODE_SCROLLS) != 0;
            node.paint.drawn = (node_flags & NKUI_LAYOUT_NODE_DRAWN) != 0;
            node.paint.clipped_to_source = (node_flags & NKUI_LAYOUT_NODE_CLIPPED_TO_SOURCE) != 0;
            placement.has_baseline = std::isfinite(baseline);
            placement.baseline = placement.has_baseline ? baseline : 0.0f;
            node.style.transform = {transform[0], transform[1], transform[2], transform[3], transform[4], transform[5]};
            node.style.transform_origin_x = transform_origin_x;
            node.style.transform_origin_y = transform_origin_y;
            node.style.positioning = floating ? nkui::LayoutPositioning::Absolute : nkui::LayoutPositioning::Flow;
            node.style.z_index = z_index;
            node.style.clip_to_parent = clip_to_parent;
            node.style.overlay = overlay;
            node.text_style.family = static_cast<nkui::FontFamily>(font_family);
            node.paragraph_style.wrap = static_cast<nkui::TextWrapMode>(text_wrap);
            node.paragraph_style.alignment = static_cast<nkui::TextAlignment>(text_alignment);
            node.paragraph_style.direction = static_cast<nkui::TextDirection>(text_direction);
            node.style.clip_horizontal = (clip & NKUI_LAYOUT_CLIP_HORIZONTAL) != 0;
            node.style.clip_vertical = (clip & NKUI_LAYOUT_CLIP_VERTICAL) != 0;
            const auto valid_color = [](const nkui::LayoutColor &color) {
                const auto valid = [](float value) { return std::isfinite(value) && value >= 0.0f && value <= 1.0f; };
                return valid(color.red) && valid(color.green) && valid(color.blue) && valid(color.alpha);
            };
            if (!valid_color(node.style.background) || !valid_color(node.text_color) ||
                !std::isfinite(node.style.radius_top_left) || !std::isfinite(node.style.radius_top_right) ||
                !std::isfinite(node.style.radius_bottom_left) || !std::isfinite(node.style.radius_bottom_right) ||
                node.style.radius_top_left < 0.0f || node.style.radius_top_right < 0.0f ||
                node.style.radius_bottom_left < 0.0f || node.style.radius_bottom_right < 0.0f)
                return false;
            if ((font_family != NKUI_FONT_FAMILY_DEFAULT && font_family != NKUI_FONT_FAMILY_EMOJI &&
                 font_family != NKUI_FONT_FAMILY_MONOSPACE) ||
                !std::isfinite(node.text_style.font_size) || node.text_style.font_size <= 0.0f ||
                !std::isfinite(node.text_style.letter_spacing) || !std::isfinite(node.paragraph_style.line_height) ||
                node.paragraph_style.line_height < 0.0f ||
                text_wrap > static_cast<uint32_t>(nkui::TextWrapMode::WordCharacter) ||
                text_alignment > static_cast<uint32_t>(nkui::TextAlignment::End) ||
                text_direction > static_cast<uint32_t>(nkui::TextDirection::Rtl))
                return false;
            if (text_length > size - string_offset || text_offset < string_offset ||
                text_offset - string_offset > size - string_offset - text_length)
                return false;
            node.text.assign(reinterpret_cast<const char *>(bytes + text_offset), text_length);
            nodes.push_back(std::move(node));
        }
    }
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

void release_custom_paint(std::unordered_map<uint32_t, nkui_display_list> &paints,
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

extern "C" nkui_result nkui_layout_session_create(nkui_layout_session *out_session) {
    if (!out_session)
        return NKUI_ERROR_INVALID_ARGUMENT;
    out_session->id = 0;
    std::lock_guard<std::mutex> lock(layout_sessions_mutex);
    {
        for (uint32_t index = 0; index < layout_sessions.size(); ++index) {
            auto &slot = layout_sessions[index];
            if (slot.session)
                continue;
            slot.session = std::make_shared<LayoutSessionState>();
            slot.session->scene = std::make_unique<nkui::PaintScene>();
            if (!slot.session->scene->valid()) {
                slot.session.reset();
                return NKUI_ERROR_RENDERING;
            }
            out_session->id = make_handle(slot.generation, static_cast<uint16_t>(index + 1));
            return NKUI_OK;
        }
        if (layout_sessions.size() >= UINT16_MAX)
            return NKUI_ERROR_OUT_OF_MEMORY;
        LayoutSessionSlot slot;
        slot.session = std::make_shared<LayoutSessionState>();
        slot.session->scene = std::make_unique<nkui::PaintScene>();
        if (!slot.session->scene->valid())
            return NKUI_ERROR_RENDERING;
        layout_sessions.push_back(std::move(slot));
        out_session->id = make_handle(1, static_cast<uint16_t>(layout_sessions.size()));
        return NKUI_OK;
    }
}

extern "C" nkui_result nkui_layout_session_destroy(nkui_layout_session session) {
    std::scoped_lock lock(layout_sessions_mutex, lists_mutex);
    const uint16_t slot_index = static_cast<uint16_t>(session.id);
    auto *state = resolve(session);
    if (!state || !slot_index)
        return NKUI_ERROR_INVALID_HANDLE;
    auto &slot = layout_sessions[slot_index - 1];
    release_custom_paints(*state);
    slot.session.reset();
    slot.generation = static_cast<uint16_t>(slot.generation + 1);
    if (!slot.generation)
        slot.generation = 1;
    return NKUI_OK;
}

extern "C" nkui_result nkui_layout_session_set_font_collection(nkui_layout_session session,
                                                               nkui_resource fonts) {
    std::scoped_lock lock(layout_sessions_mutex, resources_mutex);
    auto *state = resolve(session);
    auto *font_slot = resolve(fonts, nkui::ResourceKind::FontCollection);
    if (!state || !font_slot || state->fonts_configured)
        return NKUI_ERROR_INVALID_HANDLE;
    {
        if (!font_slot->font_collection || !font_slot->font_collection->valid())
            return NKUI_ERROR_INVALID_HANDLE;
        const auto shared_fonts = font_slot->font_collection;
        state->scene = std::make_unique<nkui::PaintScene>(shared_fonts);
        if (!state->scene->valid())
            return NKUI_ERROR_OUT_OF_MEMORY;
        state->frame.clear_runs();
        ++state->render_epoch;
        state->reusable_plan = {};
        state->fonts_configured = true;
    }
    return NKUI_OK;
}

extern "C" nkui_result nkui_layout_session_measure_text(nkui_layout_session session, const char *text,
                                                       float width, const nkui_text_style *text_style,
                                                       const nkui_paragraph_style *paragraph_style,
                                                       nkui_layout_text_measure *out_measure) {
    nkui::TextLayoutOptions options;
    if (!out_measure || !std::isfinite(width) || width < 0.0f ||
        !text_options_from_api(text_style, paragraph_style, options))
        return NKUI_ERROR_INVALID_ARGUMENT;
    std::lock_guard<std::mutex> lock(layout_sessions_mutex);
    auto *state = resolve(session);
    if (!state)
        return NKUI_ERROR_INVALID_HANDLE;
    std::lock_guard<std::mutex> session_lock(state->mutex);
    auto *engine = state->scene->text_engine();
    if (!engine)
        return NKUI_ERROR_INVALID_HANDLE;
    const char *value = text ? text : "";
    nkui_layout_text_measure result{};
    result.struct_size = sizeof(result);
    const bool fixed_lines = options.line_height > 0.0f;
    if (width == 0.0f) {
        options.wrap = nkui::TextWrapMode::None;
        nkui::TextIntrinsicMetrics metrics;
        if (*value && !engine->measure_intrinsic_utf8(value, options, &metrics))
            return NKUI_ERROR_INVALID_ARGUMENT;
        // A requirement for the box, not ink bounds: rounded outwards, so padding cannot leave the text a fraction short.
        result.width = *value ? std::ceil(metrics.bounds.width) : 0.0f;
        result.height = fixed_lines ? options.line_height : (*value ? metrics.bounds.height : 0.0f);
        result.has_baseline = *value && metrics.has_baseline && std::isfinite(metrics.baseline);
        result.baseline = result.has_baseline ? metrics.baseline : 0.0f;
    } else {
        result.width = width;
        result.height = fixed_lines ? options.line_height : 0.0f;
        if (*value) {
            nkui::TextLayoutResult shaped;
            if (!engine->layout_utf8(value, width, options, &shaped) || shaped.id == 0)
                return NKUI_ERROR_INVALID_ARGUMENT;
            result.height = shaped.bounds.height;
            const float baseline = engine->caret({0, 0}).y;
            result.has_baseline = std::isfinite(baseline);
            result.baseline = result.has_baseline ? baseline : 0.0f;
        }
    }
    *out_measure = result;
    return NKUI_OK;
}

extern "C" nkui_result nkui_layout_session_clear_custom_paints(nkui_layout_session session) {
    std::scoped_lock lock(layout_sessions_mutex, lists_mutex);
    auto *state = resolve(session);
    if (!state)
        return NKUI_ERROR_INVALID_HANDLE;
    release_custom_paints(*state);
    return NKUI_OK;
}

extern "C" nkui_result
nkui_layout_session_clear_custom_paint(nkui_layout_session session, uint32_t node_id) {
    if (!node_id)
        return NKUI_ERROR_INVALID_ARGUMENT;
    std::scoped_lock lock(layout_sessions_mutex, lists_mutex);
    auto *state = resolve(session);
    if (!state)
        return NKUI_ERROR_INVALID_HANDLE;
    release_custom_paint(state->custom_paints, node_id);
    state->custom_plan_cache.erase(node_id);
    return NKUI_OK;
}

extern "C" nkui_result
nkui_layout_session_clear_custom_paint_composite(nkui_layout_session session, uint32_t node_id) {
    if (!node_id)
        return NKUI_ERROR_INVALID_ARGUMENT;
    std::scoped_lock lock(layout_sessions_mutex, lists_mutex);
    auto *state = resolve(session);
    if (!state)
        return NKUI_ERROR_INVALID_HANDLE;
    release_custom_paint(state->custom_paint_composites, node_id);
    return NKUI_OK;
}

extern "C" nkui_result nkui_layout_session_set_custom_paint(nkui_layout_session session,
                                                            uint32_t node_id,
                                                            nkui_display_list display_list) {
    if (!node_id || !display_list.id)
        return NKUI_ERROR_INVALID_ARGUMENT;
    std::scoped_lock lock(layout_sessions_mutex, lists_mutex);
    auto *state = resolve(session);
    auto *list = resolve(display_list);
    if (!state || !list)
        return NKUI_ERROR_INVALID_HANDLE;
    const auto *node = state->submitted ? state->scene->find(node_id) : nullptr;
    if (!node || node->record->visual_kind != nkui::LayoutVisualKind::Custom)
        return NKUI_ERROR_INVALID_ARGUMENT;
    const auto existing = state->custom_paints.find(node_id);
    if (existing != state->custom_paints.end() && existing->second.id == display_list.id)
        return NKUI_OK;
    const bool replacing = existing != state->custom_paints.end();
    const nkui_display_list previous_handle = replacing ? existing->second : nkui_display_list{};
    if (list->custom_refs == std::numeric_limits<uint32_t>::max())
        return NKUI_ERROR_OUT_OF_MEMORY;
    if (!replacing)
        state->custom_paints.emplace(node_id, display_list);
    else
        state->custom_paints.find(node_id)->second = display_list;
    ++list->custom_refs;
    if (replacing) {
        auto *previous = resolve(previous_handle);
        if (previous && previous->custom_refs)
            --previous->custom_refs;
    }
    return NKUI_OK;
}

extern "C" nkui_result nkui_layout_session_set_custom_paint_composite(
    nkui_layout_session session, uint32_t node_id, nkui_display_list display_list) {
    if (!node_id || !display_list.id)
        return NKUI_ERROR_INVALID_ARGUMENT;
    std::scoped_lock lock(layout_sessions_mutex, lists_mutex);
    auto *state = resolve(session);
    auto *list = resolve(display_list);
    if (!state || !list)
        return NKUI_ERROR_INVALID_HANDLE;
    const auto *node = state->submitted ? state->scene->find(node_id) : nullptr;
    if (!node || node->record->visual_kind != nkui::LayoutVisualKind::Custom)
        return NKUI_ERROR_INVALID_ARGUMENT;
    const auto existing = state->custom_paint_composites.find(node_id);
    if (existing != state->custom_paint_composites.end() && existing->second.id == display_list.id)
        return NKUI_OK;
    const bool replacing = existing != state->custom_paint_composites.end();
    const nkui_display_list previous_handle =
        replacing ? existing->second : nkui_display_list{};
    if (list->custom_refs == std::numeric_limits<uint32_t>::max())
        return NKUI_ERROR_OUT_OF_MEMORY;
    if (!replacing)
        state->custom_paint_composites.emplace(node_id, display_list);
    else
        state->custom_paint_composites.find(node_id)->second = display_list;
    ++list->custom_refs;
    if (replacing) {
        auto *previous = resolve(previous_handle);
        if (previous && previous->custom_refs)
            --previous->custom_refs;
    }
    return NKUI_OK;
}

nkui_result set_cache_policy(LayoutSessionState *state, uint32_t node_id,
                             nkui_layout_cache_policy policy, bool custom_only) {
    if (!state || !state->submitted)
        return NKUI_ERROR_INVALID_HANDLE;
    const auto *node = state->scene->find(node_id);
    if (!node || (custom_only && node->record->visual_kind != nkui::LayoutVisualKind::Custom))
        return NKUI_ERROR_INVALID_ARGUMENT;
    if (policy == NKUI_LAYOUT_CACHE_NONE)
        state->cache_policies.erase(node_id);
    else
        state->cache_policies[node_id] = policy;
    return NKUI_OK;
}

extern "C" nkui_result
nkui_layout_session_set_custom_paint_cache_policy(nkui_layout_session session, uint32_t node_id,
                                                  nkui_layout_cache_policy policy) {
    if (!node_id || policy > NKUI_LAYOUT_CACHE_RASTER)
        return NKUI_ERROR_INVALID_ARGUMENT;
    std::lock_guard<std::mutex> lock(layout_sessions_mutex);
    return set_cache_policy(resolve(session), node_id, policy, true);
}

extern "C" nkui_result nkui_layout_session_set_cache_policy(nkui_layout_session session,
                                                            uint32_t node_id,
                                                            nkui_layout_cache_policy policy) {
    if (!node_id || policy > NKUI_LAYOUT_CACHE_RASTER)
        return NKUI_ERROR_INVALID_ARGUMENT;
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
    std::unordered_set<uint32_t> added;
    std::vector<LayoutSessionState::RetainedNode *> removed;
    uint64_t epoch = 0;
    nkui::LayoutInputChanges &changes;
    /* A full submit lists no changes: it changed nothing when every record is the one in its place before. */
    bool unchanged = false;

    LayoutMutation(LayoutSessionState &state, bool full) : state(state), full(full), changes(state.input_changes) {
        changes.topology = true; changes.ids.clear(); changes.removed.clear(); changes.children.clear();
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
        } else for (auto &node : state.parsed_updates) {
            if (added.contains(node.id)) {
                state.release_node(state.node_storage.at(node.id)); state.node_storage.erase(node.id);
            } else std::swap(*state.node_storage.at(node.id)->value, node);
        }
    }

    bool apply(const uint8_t *bytes, uint32_t size) {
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
            for (auto &node : updates) {
                const auto parent = node.parent;
                if (unchanged)
                    unchanged = *state.ordered_nodes[order.size()] == node;
                if (storage.contains(node.id)) return false;
                auto *slot = state.acquire_node(std::move(node));
                storage.emplace(slot->value->id, slot);
                order.push_back(slot->value); state.pending_slots.push_back(slot);
                parents.push_back(parent);
            }
            return true;
        }
        uint32_t removed_count = 0, child_words = 0, final_count = 0, reserved = 0, string_offset = 0;
        if (!state.submitted || !read_u32(bytes, size, 12, string_offset) ||
            !read_u32(bytes, size, 16, removed_count) || !read_u32(bytes, size, 20, child_words) ||
            !read_u32(bytes, size, 24, final_count) || !read_u32(bytes, size, 28, reserved) || reserved || !final_count)
            return false;
        const uint64_t metadata = NKUI_LAYOUT_PATCH_HEADER_BYTES + uint64_t(updates.size()) * NKUI_LAYOUT_NODE_RECORD_BYTES;
        if (metadata + uint64_t(removed_count) * 4 + uint64_t(child_words) * 4 != string_offset) return false;
        epoch = ++state.visit_epoch;
        removed.reserve(removed_count);
        changes.topology = removed_count || child_words;
        for (const auto &node : updates) {
            if (!node.id) return false;
            changes.ids.push_back(node.id);
            const auto found = storage.find(node.id);
            if (found == storage.end()) {
                if (!changes.topology) return false;
                if (!added.insert(node.id).second) return false;
            } else {
                if (found->second->updated == epoch) return false;
                found->second->updated = epoch;
            }
        }
        size_t cursor = static_cast<size_t>(metadata);
        for (uint32_t index = 0; index < removed_count; ++index, cursor += 4) {
            uint32_t id = 0;
            if (!read_u32(bytes, size, cursor, id)) return false;
            const auto found = storage.find(id);
            if (found == storage.end() || found->second->updated == epoch || found->second->removed == epoch) return false;
            found->second->removed = epoch;
            removed.push_back(found->second);
            changes.removed.push_back(id);
        }
        const auto child_end = cursor + size_t(child_words) * 4;
        while (cursor < child_end) {
            uint32_t parent = 0, count = 0;
            if (!read_u32(bytes, size, cursor, parent) || !read_u32(bytes, size, cursor + 4, count) ||
                changes.children.contains(parent) || (parent && ((!storage.contains(parent) && !added.contains(parent)) || (storage.contains(parent) && storage.at(parent)->removed == epoch))))
                return false;
            cursor += 8;
            if (cursor > child_end || count > (child_end - cursor) / 4) return false;
            auto &list = changes.children[parent];
            list.reserve(count);
            for (uint32_t index = 0; index < count; ++index, cursor += 4) {
                uint32_t id = 0;
                if (!read_u32(bytes, size, cursor, id)) return false;
                list.push_back(id);
            }
        }
        if (final_count != storage.size() + added.size() - removed.size()) return false;
        active = true;
        for (auto &node : updates) {
            node.parent = added.contains(node.id) ? -1 : storage.at(node.id)->value->parent;
            if (added.contains(node.id)) storage.emplace(node.id, state.acquire_node(std::move(node)));
            else std::swap(*storage.at(node.id)->value, node);
        }
        if (!changes.topology) return true;
        // The tree the patch leaves, checked from what it lists: each listed child placed once, every new node placed,
        // what leaves a list removed or placed elsewhere, a moved node's old list sent too, and no node placed below
        // itself. The rest of the tree is as it was, and was whole.
        auto &placed = state.placed_parents;
        placed.clear();
        const auto live = [&](uint32_t id) {
            const auto found = storage.find(id);
            return found != storage.end() && found->second->removed != epoch;
        };
        for (const auto &[parent, list] : changes.children)
            for (const uint32_t id : list) {
                if (!placed.emplace(id, parent).second || (!live(id) && !added.contains(id))) return false;
            }
        for (const uint32_t id : added)
            if (!placed.contains(id)) return false;
        const auto accounted = [&](const LayoutSessionState::RetainedNode *node) {
            return node->removed == epoch || placed.contains(node->value->id);
        };
        for (const auto &[parent, list] : changes.children) {
            (void)list;
            if (!parent) {
                if (list.size() != 1) return false;
                if (state.root && !accounted(state.root)) return false;
                continue;
            }
            const auto found = storage.find(parent);
            if (found != storage.end())
                for (const auto *child : found->second->children)
                    if (!accounted(child)) return false;
        }
        for (const auto *node : removed) {
            if (placed.contains(node->value->id)) return false;
            for (const auto *child : node->children)
                if (!accounted(child)) return false;
        }
        if (state.root && state.root->removed == epoch && !changes.children.contains(0)) return false;
        const auto parent_of = [&](uint32_t id) -> uint32_t {
            const auto found = placed.find(id);
            if (found != placed.end()) return found->second;
            const auto *node = storage.at(id);
            return node->parent ? node->parent->value->id : 0;
        };
        for (const auto &[id, parent] : placed) {
            const auto existing = storage.find(id);
            const bool fresh = added.contains(id);
            const uint32_t before = fresh ? 0 : existing->second->parent ? existing->second->parent->value->id : 0;
            if (!fresh && before == parent && (parent || existing->second == state.root)) continue;
            // It moved, or is new: its old list must be in the patch, and it must not end up below itself.
            if (!fresh && !changes.children.contains(before) && !(existing->second->parent &&
                existing->second->parent->removed == epoch))
                return false;
            std::size_t steps = 0;
            for (uint32_t at = parent; at; at = parent_of(at)) {
                if (at == id || !(live(at) || added.contains(at)) || ++steps > final_count) return false;
            }
        }
        return true;
    }

    /* Every record in tree order, which only a full submit has. */
    nkui::LayoutNodeView view() const { return nkui::LayoutNodeView(full ? state.pending_nodes : no_nodes); }
    static inline const std::vector<const nkui::LayoutNode *> no_nodes{};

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
            for (const auto &[parent, list] : changes.children) {
                if (!parent) {
                    state.root = state.node_storage.at(list[0]);
                    state.root->parent = nullptr;
                    continue;
                }
                auto *owner = state.node_storage.at(parent);
                owner->children.clear();
                for (const auto id : list) {
                    auto *child = state.node_storage.at(id);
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

extern "C" nkui_result nkui_layout_session_submit(nkui_layout_session session,
                                                  const uint8_t *transaction,
                                                  uint32_t transaction_bytes,
                                                  const nkui_layout_frame_input *frame) {
    if (!frame || frame->struct_size < sizeof(*frame))
        return NKUI_ERROR_INVALID_ARGUMENT;
    std::shared_ptr<LayoutSessionState> pinned_state;
    {
        std::lock_guard<std::mutex> lock(layout_sessions_mutex);
        auto *resolved = resolve(session);
        if (!resolved)
            return NKUI_ERROR_INVALID_HANDLE;
        const auto slot = static_cast<uint16_t>(session.id);
        pinned_state = layout_sessions[slot - 1].session;
    }
    auto *state = pinned_state.get();
    std::unique_lock<std::mutex> session_lock(state->mutex);
    const double parse_started = nkui::layout_cost_time();
    uint32_t version = 0;
    if (!read_u32(transaction, transaction_bytes, 0, version))
        return NKUI_ERROR_INVALID_TRANSACTION;
    const bool patch = version == NKUI_LAYOUT_PATCH_VERSION;
    auto &updates = state->parsed_updates;
    if (!read_layout_transaction(transaction, transaction_bytes, updates, patch))
        return NKUI_ERROR_INVALID_TRANSACTION;
    LayoutMutation mutation(*state, !patch);
    if (!mutation.apply(transaction, transaction_bytes)) return NKUI_ERROR_INVALID_TRANSACTION;
    const auto nodes = mutation.view();
    const double parse_finished = nkui::layout_cost_time();
    // The records this submit set: every one for a full submit, a patch's by ID.
    const auto &changed = state->input_changes;
    std::vector<const nkui::LayoutNode *> set;
    if (patch) {
        set.reserve(changed.ids.size());
        for (const auto id : changed.ids) set.push_back(state->node_storage.at(id)->value);
    } else {
        set.reserve(nodes.size());
        for (const auto &node : nodes) set.push_back(&node);
    }
    for (const auto *node : set)
        if (node->visual_kind == nkui::LayoutVisualKind::Text && !node->text.empty() && !state->fonts_configured)
            return NKUI_ERROR_INVALID_ARGUMENT;
    nkui::LayoutError error{};
    // A failed update left the scene to be made again from every record, as the tree is before this patch.
    if (patch && state->scene->needs_rebuild()) {
        state->ensure_order();
        if (!state->scene->ensure(nkui::LayoutNodeView(state->ordered_nodes), frame->width, frame->height))
            return NKUI_ERROR_INVALID_TRANSACTION;
    }
    if (!state->scene->update(nodes, set, changed.removed, changed.children, !patch, frame->width, frame->height,
                              &error)) {
        std::fprintf(stderr, "UIKit layout rejected node %zu: %s\n", error.node_index,
                     error.message ? error.message : "unknown layout error");
        return NKUI_ERROR_INVALID_TRANSACTION;
    }
    const double index_started = nkui::layout_cost_time();
    mutation.publish();
    const double index_seconds = nkui::layout_cost_time() - index_started;
    state->submitted = true;
    // The plan made for the last submit is reused until what it was made from changes: a patch lists every record it
    // set, added or removed, a full submit is compared with the records it replaces, and the frame is the one other
    // input.
    const bool records_changed =
        patch ? changed.topology || !changed.ids.empty() || !changed.removed.empty() : !mutation.unchanged;
    if (records_changed || state->snapshot_width != frame->width || state->snapshot_height != frame->height)
        ++state->render_epoch;
    state->snapshot_width = frame->width;
    state->snapshot_height = frame->height;
    if (nkui::layout_cost_enabled())
        std::fprintf(stderr, "layout-cost native nodes=%zu parse=%.9f scene=%.9f\n", state->node_storage.size(),
                     parse_finished - parse_started + index_seconds, index_started - parse_finished);
    std::lock_guard<std::mutex> lists_lock(lists_mutex);
    for (auto it = state->custom_paints.begin(); it != state->custom_paints.end();) {
        const auto *node = state->scene->find(it->first);
        if (node && node->record->visual_kind == nkui::LayoutVisualKind::Custom) {
            ++it;
            continue;
        }
        auto *list = resolve(it->second);
        if (list && list->custom_refs)
            --list->custom_refs;
        it = state->custom_paints.erase(it);
    }
    for (auto it = state->custom_paint_composites.begin();
         it != state->custom_paint_composites.end();) {
        const auto *node = state->scene->find(it->first);
        if (node && node->record->visual_kind == nkui::LayoutVisualKind::Custom) {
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
    return NKUI_OK;
}

extern "C" nkui_result nkui_layout_session_verify_tree(nkui_layout_session session,
                                                       const uint8_t *transaction, uint32_t bytes) {
    std::lock_guard<std::mutex> lock(layout_sessions_mutex);
    auto *state = resolve(session);
    if (!state) return NKUI_ERROR_INVALID_HANDLE;
    std::lock_guard<std::mutex> session_lock(state->mutex);
    std::vector<nkui::LayoutNode> reference;
    if (!state->submitted || !read_layout_transaction(transaction, bytes, reference))
        return NKUI_ERROR_INVALID_TRANSACTION;
    state->ensure_order();
    if (reference.size() != state->ordered_nodes.size()) return NKUI_ERROR_INVALID_TRANSACTION;
    for (std::size_t index = 0; index < reference.size(); ++index) {
        const auto parent = reference[index].parent;
        const auto &retained = *state->ordered_nodes[index];
        if (reference[index] == retained && parent == state->ordered_parents[index]) continue;
        std::fprintf(stderr, "UIKit incremental tree differs from full encode: node=%zu id=%u/%u parent=%d/%d style=%d text=%d placement=%d revisions=%u,%u,%u/%u,%u,%u\n",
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
        return NKUI_ERROR_INVALID_TRANSACTION;
    }
    // What native keeps for painting (ADR 0010, section 7) against the records it was made from; a scene a refused
    // submit left to be rebuilt is rebuilt first, as the next submit or frame would.
    if (state->scene->needs_rebuild() &&
        !state->scene->ensure(nkui::LayoutNodeView(state->ordered_nodes), state->snapshot_width,
                              state->snapshot_height)) {
        std::fprintf(stderr, "UIKit paint scene could not be rebuilt from the records\n");
        return NKUI_ERROR_INVALID_TRANSACTION;
    }
    if (const char *difference = state->scene->difference(nkui::LayoutNodeView(state->ordered_nodes))) {
        std::fprintf(stderr, "UIKit paint scene differs from the records: %s\n", difference);
        return NKUI_ERROR_INVALID_TRANSACTION;
    }
    return NKUI_OK;
}
