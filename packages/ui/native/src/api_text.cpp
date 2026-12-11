// nkui_text_layout_*: shaped text layouts, their styling, measurement, hit testing and caret navigation.

#include "api_internal.h"

#include <cmath>
#include <cstddef>
#include <cstdio>
#include <cstdlib>
#include <cstring>

using namespace nkui_api;

namespace nkui_api {

void tint_text_glyphs(nkui::PreparedGlyphs &glyphs, const nkui_color &color,
                       const std::vector<nkui::GlyphColorRange> &ranges) {
    const nkui::GlyphTint tint{static_cast<uint8_t>(std::lround(color.red * 255.0f)),
                               static_cast<uint8_t>(std::lround(color.green * 255.0f)),
                               static_cast<uint8_t>(std::lround(color.blue * 255.0f)),
                               static_cast<uint8_t>(std::lround(color.alpha * 255.0f))};
    nkui::apply_glyph_colors(glyphs, tint, ranges);
}

/**
 * Converts a resource's text color into the tint TextEngine::published_glyphs expects.
 *
 * A default-constructed GlyphTint is opaque white, so a published/owned glyph
 * snapshot silently renders untinted unless the caller threads the layout's
 * current color through explicitly.
 */
nkui::GlyphTint glyph_tint_from_color(const nkui_color &color) {
    return nkui::GlyphTint{static_cast<uint8_t>(std::lround(color.red * 255.0f)),
                           static_cast<uint8_t>(std::lround(color.green * 255.0f)),
                           static_cast<uint8_t>(std::lround(color.blue * 255.0f)),
                           static_cast<uint8_t>(std::lround(color.alpha * 255.0f))};
}

bool text_options_from_api(const nkui_text_style *text_style,
                           const nkui_paragraph_style *paragraph_style,
                           nkui::TextLayoutOptions &out) {
    if (!text_style || !paragraph_style || text_style->struct_size < sizeof(*text_style) ||
        paragraph_style->struct_size < offsetof(nkui_paragraph_style, tab_width))
        return false;
    if (text_style->family < NKUI_FONT_FAMILY_DEFAULT ||
        (text_style->family != NKUI_FONT_FAMILY_DEFAULT && text_style->family != NKUI_FONT_FAMILY_EMOJI && text_style->family != NKUI_FONT_FAMILY_MONOSPACE) ||
        paragraph_style->wrap < NKUI_TEXT_WRAP_NONE ||
        paragraph_style->wrap > NKUI_TEXT_WRAP_WORD_CHARACTER ||
        paragraph_style->alignment < NKUI_TEXT_ALIGN_START ||
        paragraph_style->alignment > NKUI_TEXT_ALIGN_END ||
        paragraph_style->direction < NKUI_TEXT_DIRECTION_AUTO ||
        paragraph_style->direction > NKUI_TEXT_DIRECTION_RTL ||
        !std::isfinite(text_style->font_size) || text_style->font_size <= 0.0f ||
        !std::isfinite(text_style->letter_spacing) ||
        !std::isfinite(paragraph_style->line_height) || paragraph_style->line_height < 0.0f)
        return false;
    out.family = static_cast<nkui::FontFamily>(text_style->family);
    out.font_size = text_style->font_size;
    out.letter_spacing = text_style->letter_spacing;
    out.line_height = paragraph_style->line_height;
    out.tab_width = paragraph_style->struct_size >= sizeof(*paragraph_style) ? paragraph_style->tab_width : 0;
    out.wrap = static_cast<nkui::TextWrapMode>(paragraph_style->wrap);
    out.alignment = static_cast<nkui::TextAlignment>(paragraph_style->alignment);
    out.direction = static_cast<nkui::TextDirection>(paragraph_style->direction);
    return true;
}

} // namespace nkui_api

namespace {

bool valid_text_color(const nkui_color &color) {
    return std::isfinite(color.red) && std::isfinite(color.green) &&
           std::isfinite(color.blue) && std::isfinite(color.alpha) &&
           color.red >= 0.0f && color.red <= 1.0f &&
           color.green >= 0.0f && color.green <= 1.0f &&
           color.blue >= 0.0f && color.blue <= 1.0f &&
           color.alpha >= 0.0f && color.alpha <= 1.0f;
}

// Opt-in developer diagnostics. Keep failing inputs and native resources alive
// for a debugger/core dump instead of returning into managed exception cleanup.
nkui_result text_layout_failure(nkui_result status, const char *stage, nkui_resource fonts,
                                float width, const nkui::TextLayoutOptions &options,
                                uint32_t layout_id = 0) {
    const char *dump = std::getenv("NKUI_DUMP_ON_TEXT_LAYOUT_FAILURE");
    if (dump && std::strcmp(dump, "1") == 0) {
        std::fprintf(stderr, "NativeKit UI text layout failure: stage=%s status=%d "
                             "fonts=%u layout=%u slot=%u width=%g font_size=%g "
                             "letter_spacing=%g line_height=%g tab_width=%u\n",
                     stage, static_cast<int>(status), fonts.id, layout_id,
                     layout_id & 0xFFFF, width, options.font_size,
                     options.letter_spacing, options.line_height, options.tab_width);
        std::fflush(stderr);
        std::abort();
    }
    return status;
}

nkui_result create_text_layout_locked(nkui_resource fonts, const char *text, float width,
                                      const nkui::TextLayoutOptions &options,
                                      nkui_resource *out_layout) {
    auto *font_slot = resolve(fonts, nkui::ResourceKind::FontCollection);
    if (!font_slot || (font_slot->fonts.empty() && !font_slot->system_fallbacks))
        return text_layout_failure(NKUI_ERROR_INVALID_HANDLE, "font-collection", fonts, width, options);
    if (!font_slot->font_collection || !font_slot->font_collection->valid())
        return text_layout_failure(NKUI_ERROR_INVALID_HANDLE, "font-collection", fonts, width, options);
    const auto shared_fonts = font_slot->font_collection;
    ResourceSlot *layout_slot = nullptr;
    const nkui_result allocated =
        allocate_resource(nkui::ResourceKind::TextLayout, out_layout, &layout_slot);
    if (allocated != NKUI_OK)
        return text_layout_failure(allocated, "resource-allocation", fonts, width, options);
    layout_slot->text = std::make_shared<nkui::TextEngine>(shared_fonts);
    const bool engine_valid = layout_slot->text->valid();
    const bool shaped = engine_valid && layout_slot->text->layout_utf8(text, width, options);
    // Measurement and caret queries do not need rasterized glyphs. Prepare
    // them only when a render command references this layout.
    if (!shaped) {
        const auto status = text_layout_failure(NKUI_ERROR_INVALID_ARGUMENT,
            !engine_valid ? "text-engine" : "text-shaping",
            fonts, width, options, out_layout->id);
        release_resource_slot(*layout_slot);
        out_layout->id = 0;
        return status;
    }
    layout_slot->text_width = width;
    layout_slot->text_options = options;
    tint_text_glyphs(layout_slot->text_glyphs, layout_slot->text_color);
    return NKUI_OK;
}

void show_text_layout(ResourceSlot &slot, nkui::TextLayoutId id) {
    slot.text->retain_layout(id);
    if (slot.text_layout_held) slot.text->release_layout(slot.text_layout_held);
    slot.text_layout_held = id;
    slot.text->trim_layout_cache(0);
}

} // namespace

extern "C" nkui_result nkui_text_layout_create(nkui_resource fonts, const char *text, float width,
                                               float font_size, nkui_resource *out_layout) {
    if (!out_layout || !std::isfinite(width) || !std::isfinite(font_size) || width <= 0.0f ||
        font_size <= 0.0f) {
        nkui::TextLayoutOptions invalid;
        invalid.font_size = font_size;
        return text_layout_failure(NKUI_ERROR_INVALID_ARGUMENT, "arguments", fonts, width, invalid);
    }
    std::lock_guard<std::mutex> lock(resources_mutex);
    nkui::TextLayoutOptions options;
    options.font_size = font_size;
    return create_text_layout_locked(fonts, text ? text : "", width, options, out_layout);
}

extern "C" nkui_result nkui_text_layout_create_styled(nkui_resource fonts, const char *text,
                                                      float width,
                                                      const nkui_text_style *text_style,
                                                      const nkui_paragraph_style *paragraph_style,
                                                      nkui_resource *out_layout) {
    nkui::TextLayoutOptions options;
    if (!out_layout || !std::isfinite(width) || width <= 0.0f)
        return text_layout_failure(NKUI_ERROR_INVALID_ARGUMENT, "arguments", fonts, width, options);
    if (!text_options_from_api(text_style, paragraph_style, options))
        return text_layout_failure(NKUI_ERROR_INVALID_ARGUMENT, "styles", fonts, width, options);
    std::lock_guard<std::mutex> lock(resources_mutex);
    return create_text_layout_locked(fonts, text ? text : "", width, options, out_layout);
}

extern "C" nkui_result nkui_text_layout_update(nkui_resource layout, const char *text, float width,
                                               const nkui_text_style *text_style,
                                               const nkui_paragraph_style *paragraph_style) {
    if (!std::isfinite(width) || width <= 0.0f)
        return NKUI_ERROR_INVALID_ARGUMENT;
    nkui::TextLayoutOptions options;
    if (!text_options_from_api(text_style, paragraph_style, options))
        return NKUI_ERROR_INVALID_ARGUMENT;
    std::lock_guard<std::mutex> lock(resources_mutex);
    auto *slot = resolve(layout, nkui::ResourceKind::TextLayout);
    if (!slot || !slot->text)
        return NKUI_ERROR_INVALID_HANDLE;
    nkui::TextLayoutResult shaped;
    if (!slot->text->layout_utf8(text ? text : "", width, options, &shaped))
        return NKUI_ERROR_INVALID_ARGUMENT;
    slot->text_width = width;
    slot->text_options = options;
    slot->text->set_grid_positions({});
    slot->text_color_ranges.clear();
    ++slot->text_content_revision;
    slot->text_glyphs = {};
    slot->scaled_text_glyphs.clear();
    slot->visible_text_glyphs.clear();
    slot->visible_line_glyphs.clear();
    show_text_layout(*slot, shaped.id);
    return NKUI_OK;
}

extern "C" nkui_result nkui_text_layout_set_text(nkui_resource layout, const char *text) {
    std::lock_guard<std::mutex> lock(resources_mutex);
    auto *slot = resolve(layout, nkui::ResourceKind::TextLayout);
    if (!slot || !slot->text || slot->text_width <= 0.0f)
        return NKUI_ERROR_INVALID_HANDLE;
    nkui::TextLayoutResult shaped;
    if (!slot->text->layout_utf8(text ? text : "", slot->text_width, slot->text_options, &shaped))
        return NKUI_ERROR_INVALID_ARGUMENT;
    slot->text->set_grid_positions({});
    slot->text_color_ranges.clear();
    ++slot->text_content_revision;
    slot->text_glyphs = {};
    slot->scaled_text_glyphs.clear();
    slot->visible_text_glyphs.clear();
    slot->visible_line_glyphs.clear();
    show_text_layout(*slot, shaped.id);
    return NKUI_OK;
}

extern "C" nkui_result nkui_text_layout_edit(nkui_resource layout, int32_t start, int32_t end,
                                               const char *replacement) {
    std::lock_guard<std::mutex> lock(resources_mutex);
    auto *slot = resolve(layout, nkui::ResourceKind::TextLayout);
    if (!slot || !slot->text || slot->text_width <= 0.0f)
        return NKUI_ERROR_INVALID_HANDLE;
    nkui::TextLayoutResult shaped;
    if (!slot->text->edit_utf8(start, end, replacement ? replacement : "", &shaped))
        return NKUI_ERROR_INVALID_ARGUMENT;
    slot->text->set_grid_positions({});
    slot->text_color_ranges.clear();
    ++slot->text_content_revision;
    slot->text_glyphs = {};
    slot->scaled_text_glyphs.clear();
    slot->visible_text_glyphs.clear();
    show_text_layout(*slot, shaped.id);
    return NKUI_OK;
}

extern "C" nkui_result nkui_text_layout_set_color_ranges(nkui_resource layout,
    const nkui_text_color_range *ranges, uint32_t count) {
    if ((!ranges && count) || count > 1048576)
        return NKUI_ERROR_INVALID_ARGUMENT;
    std::lock_guard<std::mutex> lock(resources_mutex);
    auto *slot = resolve(layout, nkui::ResourceKind::TextLayout);
    if (!slot || !slot->text)
        return NKUI_ERROR_INVALID_HANDLE;
    std::vector<nkui::GlyphColorRange> colors;
    colors.reserve(count);
    for (uint32_t index = 0; index < count; ++index) {
        const auto &range = ranges[index];
        if (!valid_text_color(range.color) || range.end > slot->text->text_count())
            return NKUI_ERROR_INVALID_ARGUMENT;
        colors.push_back({range.start, range.end, glyph_tint_from_color(range.color)});
    }
    if (!nkui::valid_glyph_color_ranges(colors))
        return NKUI_ERROR_INVALID_ARGUMENT;
    const auto same_range = [](const nkui::GlyphColorRange &a, const nkui::GlyphColorRange &b) {
        return a.start == b.start && a.end == b.end && a.tint.red == b.tint.red &&
               a.tint.green == b.tint.green && a.tint.blue == b.tint.blue && a.tint.alpha == b.tint.alpha;
    };
    if (colors.size() == slot->text_color_ranges.size() &&
        std::equal(colors.begin(), colors.end(), slot->text_color_ranges.begin(), same_range))
        return NKUI_OK;
    ++slot->text_content_revision;
    slot->text_color_ranges = std::move(colors);
    slot->visible_text_glyphs.clear();
    tint_text_glyphs(slot->text_glyphs, slot->text_color, slot->text_color_ranges);
    for (auto &[_, glyphs] : slot->scaled_text_glyphs)
        tint_text_glyphs(glyphs, slot->text_color, slot->text_color_ranges);
    return NKUI_OK;
}

extern "C" nkui_result nkui_text_layout_set_grid_positions(nkui_resource layout,
    const uint8_t *positions, uint32_t position_bytes) {
    if ((!positions && position_bytes) || position_bytes % 4 || position_bytes > 4 * 1048576)
        return NKUI_ERROR_INVALID_ARGUMENT;
    std::lock_guard<std::mutex> lock(resources_mutex);
    auto *slot = resolve(layout, nkui::ResourceKind::TextLayout);
    if (!slot || !slot->text) return NKUI_ERROR_INVALID_HANDLE;
    std::vector<float> grid;
    grid.reserve(position_bytes / 4);
    for (uint32_t index = 0; index < position_bytes; index += 4) {
        uint32_t bits = static_cast<uint32_t>(positions[index]) |
            (static_cast<uint32_t>(positions[index + 1]) << 8) |
            (static_cast<uint32_t>(positions[index + 2]) << 16) |
            (static_cast<uint32_t>(positions[index + 3]) << 24);
        float x;
        std::memcpy(&x, &bits, sizeof(x));
        grid.push_back(x);
    }
    bool changed = false;
    if (!slot->text->set_grid_positions(grid, &changed)) return NKUI_ERROR_INVALID_ARGUMENT;
    if (changed) {
        ++slot->text_content_revision;
        slot->text_glyphs = {};
        slot->scaled_text_glyphs.clear();
        slot->visible_text_glyphs.clear();
        slot->visible_line_glyphs.clear();
    }
    return NKUI_OK;
}

extern "C" nkui_result nkui_text_layout_set_color(nkui_resource layout, nkui_color color) {
    if (!valid_text_color(color))
        return NKUI_ERROR_INVALID_ARGUMENT;
    std::lock_guard<std::mutex> lock(resources_mutex);
    auto *slot = resolve(layout, nkui::ResourceKind::TextLayout);
    if (!slot || !slot->text)
        return NKUI_ERROR_INVALID_HANDLE;
    if (slot->text_color.red == color.red && slot->text_color.green == color.green &&
        slot->text_color.blue == color.blue && slot->text_color.alpha == color.alpha)
        return NKUI_OK;
    ++slot->text_content_revision;
    slot->text_color = color;
    slot->visible_text_glyphs.clear();
    tint_text_glyphs(slot->text_glyphs, color, slot->text_color_ranges);
    for (auto &[_, glyphs] : slot->scaled_text_glyphs)
        tint_text_glyphs(glyphs, color, slot->text_color_ranges);
    return NKUI_OK;
}

extern "C" nkui_result nkui_text_layout_measure(nkui_resource layout,
                                                nkui_text_metrics *out_metrics) {
    if (!out_metrics)
        return NKUI_ERROR_INVALID_ARGUMENT;
    std::lock_guard<std::mutex> lock(resources_mutex);
    auto *slot = resolve(layout, nkui::ResourceKind::TextLayout);
    if (!slot)
        return NKUI_ERROR_INVALID_HANDLE;
    const auto bounds = slot->text->bounds();
    *out_metrics = {sizeof(*out_metrics), bounds.x, bounds.y, bounds.width, bounds.height};
    return NKUI_OK;
}

extern "C" nkui_result nkui_text_layout_hit_test(nkui_resource layout, float x, float y,
                                                 nkui_text_position *out_position) {
    if (!out_position || !std::isfinite(x) || !std::isfinite(y))
        return NKUI_ERROR_INVALID_ARGUMENT;
    std::lock_guard<std::mutex> lock(resources_mutex);
    auto *slot = resolve(layout, nkui::ResourceKind::TextLayout);
    if (!slot)
        return NKUI_ERROR_INVALID_HANDLE;
    const auto position = slot->text->hit_test(x, y);
    *out_position = {position.offset, position.affinity};
    return NKUI_OK;
}

extern "C" nkui_result nkui_text_layout_position_offset(nkui_resource layout,
                                                        nkui_text_position position,
                                                        int32_t *out_offset) {
    if (!out_offset || position.offset < 0 || position.affinity > 4u)
        return NKUI_ERROR_INVALID_ARGUMENT;
    std::lock_guard<std::mutex> lock(resources_mutex);
    auto *slot = resolve(layout, nkui::ResourceKind::TextLayout);
    if (!slot || !slot->text)
        return NKUI_ERROR_INVALID_HANDLE;
    *out_offset = slot->text->offset_from_position(
        {position.offset, static_cast<uint8_t>(position.affinity)});
    return NKUI_OK;
}

extern "C" nkui_result nkui_text_layout_caret(nkui_resource layout, nkui_text_position position,
                                              nkui_text_caret *out_caret) {
    if (!out_caret || position.offset < 0 || position.affinity > 4)
        return NKUI_ERROR_INVALID_ARGUMENT;
    std::lock_guard<std::mutex> lock(resources_mutex);
    auto *slot = resolve(layout, nkui::ResourceKind::TextLayout);
    if (!slot)
        return NKUI_ERROR_INVALID_HANDLE;
    const auto caret =
        slot->text->caret({position.offset, static_cast<uint8_t>(position.affinity)});
    *out_caret = {sizeof(*out_caret), caret.x,     caret.y,        caret.ascender,
                  caret.descender,    caret.slope, caret.direction};
    return NKUI_OK;
}

extern "C" nkui_result nkui_text_layout_get_selection_rects(nkui_resource layout,
                                                            nkui_text_position start,
                                                            nkui_text_position end,
                                                            uint8_t *out_buffer,
                                                            uint32_t *inout_bytes) {
    if (!inout_bytes || start.offset < 0 || end.offset < 0 || start.affinity > 4 ||
        end.affinity > 4)
        return NKUI_ERROR_INVALID_ARGUMENT;
    std::lock_guard<std::mutex> lock(resources_mutex);
    auto *slot = resolve(layout, nkui::ResourceKind::TextLayout);
    if (!slot || !slot->text)
        return NKUI_ERROR_INVALID_HANDLE;
    std::vector<nkui::TextRect> rectangles;
    rectangles = slot->text->selection_rects({start.offset, static_cast<uint8_t>(start.affinity)},
                                             {end.offset, static_cast<uint8_t>(end.affinity)});
    if (rectangles.size() > std::numeric_limits<uint32_t>::max() / sizeof(nkui_text_rect))
        return NKUI_ERROR_OUT_OF_MEMORY;
    const uint32_t required = static_cast<uint32_t>(rectangles.size() * sizeof(nkui_text_rect));
    if (!out_buffer) {
        *inout_bytes = required;
        return NKUI_OK;
    }
    if (*inout_bytes < required) {
        *inout_bytes = required;
        return NKUI_ERROR_BUFFER_TOO_SMALL;
    }
    for (std::size_t index = 0; index < rectangles.size(); ++index) {
        const auto &rect = rectangles[index];
        if (!std::isfinite(rect.x) || !std::isfinite(rect.y) || !std::isfinite(rect.width) ||
            !std::isfinite(rect.height))
            return NKUI_ERROR_RENDERING;
        const nkui_text_rect result{sizeof(nkui_text_rect), rect.x, rect.y, rect.width,
                                    rect.height};
        std::memcpy(out_buffer + index * sizeof(result), &result, sizeof(result));
    }
    *inout_bytes = required;
    return NKUI_OK;
}

extern "C" nkui_result nkui_text_layout_get_line_rects(nkui_resource layout, int32_t start,
    int32_t end, float min_y, float max_y, uint8_t *out_buffer, uint32_t *inout_bytes) {
    if (!inout_bytes || start < 0 || end < start || !std::isfinite(min_y) ||
        !std::isfinite(max_y) || max_y < min_y)
        return NKUI_ERROR_INVALID_ARGUMENT;
    std::lock_guard<std::mutex> lock(resources_mutex);
    auto *slot = resolve(layout, nkui::ResourceKind::TextLayout);
    if (!slot || !slot->text)
        return NKUI_ERROR_INVALID_HANDLE;
    if (end > slot->text->text_count())
        return NKUI_ERROR_INVALID_ARGUMENT;
    const auto rectangles = slot->text->line_rects(start, end, min_y, max_y);
    if (rectangles.size() > std::numeric_limits<uint32_t>::max() / sizeof(nkui_text_rect))
        return NKUI_ERROR_OUT_OF_MEMORY;
    const uint32_t required = static_cast<uint32_t>(rectangles.size() * sizeof(nkui_text_rect));
    if (!out_buffer) {
        *inout_bytes = required;
        return NKUI_OK;
    }
    if (*inout_bytes < required) {
        *inout_bytes = required;
        return NKUI_ERROR_BUFFER_TOO_SMALL;
    }
    for (std::size_t index = 0; index < rectangles.size(); ++index) {
        const auto &rect = rectangles[index];
        if (!std::isfinite(rect.x) || !std::isfinite(rect.y) ||
            !std::isfinite(rect.width) || !std::isfinite(rect.height))
            return NKUI_ERROR_RENDERING;
        const nkui_text_rect packed{sizeof(nkui_text_rect), rect.x, rect.y,
                                    rect.width, rect.height};
        std::memcpy(out_buffer + index * sizeof(packed), &packed, sizeof(packed));
    }
    *inout_bytes = required;
    return NKUI_OK;
}

extern "C" nkui_result nkui_text_layout_next_grapheme(nkui_resource layout, int32_t offset,
                                                      int32_t *out_offset) {
    if (!out_offset || offset < 0)
        return NKUI_ERROR_INVALID_ARGUMENT;
    std::lock_guard<std::mutex> lock(resources_mutex);
    auto *slot = resolve(layout, nkui::ResourceKind::TextLayout);
    if (!slot || !slot->text)
        return NKUI_ERROR_INVALID_HANDLE;
    *out_offset = slot->text->next_grapheme(offset);
    return NKUI_OK;
}

extern "C" nkui_result nkui_text_layout_previous_grapheme(nkui_resource layout, int32_t offset,
                                                          int32_t *out_offset) {
    if (!out_offset || offset < 0)
        return NKUI_ERROR_INVALID_ARGUMENT;
    std::lock_guard<std::mutex> lock(resources_mutex);
    auto *slot = resolve(layout, nkui::ResourceKind::TextLayout);
    if (!slot || !slot->text)
        return NKUI_ERROR_INVALID_HANDLE;
    *out_offset = slot->text->previous_grapheme(offset);
    return NKUI_OK;
}

extern "C" nkui_result nkui_text_layout_align_grapheme(nkui_resource layout, int32_t offset,
                                                       int32_t *out_offset) {
    if (!out_offset || offset < 0)
        return NKUI_ERROR_INVALID_ARGUMENT;
    std::lock_guard<std::mutex> lock(resources_mutex);
    auto *slot = resolve(layout, nkui::ResourceKind::TextLayout);
    if (!slot || !slot->text)
        return NKUI_ERROR_INVALID_HANDLE;
    *out_offset = slot->text->align_grapheme(offset);
    return NKUI_OK;
}

extern "C" nkui_result nkui_text_layout_word_range_at(nkui_resource layout, int32_t offset,
                                                      int32_t *out_start, int32_t *out_end) {
    if (!out_start || !out_end || offset < 0)
        return NKUI_ERROR_INVALID_ARGUMENT;
    std::lock_guard<std::mutex> lock(resources_mutex);
    auto *slot = resolve(layout, nkui::ResourceKind::TextLayout);
    if (!slot || !slot->text)
        return NKUI_ERROR_INVALID_HANDLE;
    const auto range = slot->text->word_range_at(offset);
    *out_start = range.start;
    *out_end = range.end;
    return NKUI_OK;
}

extern "C" nkui_result nkui_text_layout_line_range_at(nkui_resource layout, int32_t offset,
                                                      int32_t *out_start, int32_t *out_end) {
    if (!out_start || !out_end || offset < 0)
        return NKUI_ERROR_INVALID_ARGUMENT;
    std::lock_guard<std::mutex> lock(resources_mutex);
    auto *slot = resolve(layout, nkui::ResourceKind::TextLayout);
    if (!slot || !slot->text)
        return NKUI_ERROR_INVALID_HANDLE;
    const auto range = slot->text->line_range_at(offset);
    *out_start = range.start;
    *out_end = range.end;
    return NKUI_OK;
}

extern "C" nkui_result nkui_text_layout_move_word(nkui_resource layout, int32_t offset,
                                                  int32_t direction,
                                                  nkui_text_navigation_behavior behavior,
                                                  int32_t *out_offset) {
    if (!out_offset || offset < 0 || (direction != -1 && direction != 1) ||
        behavior > NKUI_TEXT_NAVIGATION_BEHAVIOR_MACOS)
        return NKUI_ERROR_INVALID_ARGUMENT;
    std::lock_guard<std::mutex> lock(resources_mutex);
    auto *slot = resolve(layout, nkui::ResourceKind::TextLayout);
    if (!slot || !slot->text)
        return NKUI_ERROR_INVALID_HANDLE;
    *out_offset =
        slot->text->move_word(offset, direction, behavior == NKUI_TEXT_NAVIGATION_BEHAVIOR_MACOS);
    return NKUI_OK;
}

extern "C" nkui_result nkui_text_layout_move_paragraph(nkui_resource layout, int32_t offset,
                                                       int32_t direction,
                                                       nkui_text_navigation_behavior behavior,
                                                       int32_t *out_offset) {
    if (!out_offset || offset < 0 || (direction != -1 && direction != 1) ||
        behavior > NKUI_TEXT_NAVIGATION_BEHAVIOR_MACOS)
        return NKUI_ERROR_INVALID_ARGUMENT;
    std::lock_guard<std::mutex> lock(resources_mutex);
    auto *slot = resolve(layout, nkui::ResourceKind::TextLayout);
    if (!slot || !slot->text)
        return NKUI_ERROR_INVALID_HANDLE;
    *out_offset = slot->text->move_paragraph(offset, direction,
                                             behavior == NKUI_TEXT_NAVIGATION_BEHAVIOR_MACOS);
    return NKUI_OK;
}

extern "C" nkui_result nkui_text_layout_set_code_word_boundaries(nkui_resource layout, uint8_t enabled) {
    if (enabled > 1) return NKUI_ERROR_INVALID_ARGUMENT;
    std::lock_guard<std::mutex> lock(resources_mutex);
    auto *slot = resolve(layout, nkui::ResourceKind::TextLayout);
    if (!slot || !slot->text) return NKUI_ERROR_INVALID_HANDLE;
    slot->text->set_code_word_boundaries(enabled != 0);
    return NKUI_OK;
}

extern "C" nkui_result nkui_text_layout_word_range(nkui_resource layout,
                                                   nkui_text_position position, int32_t *out_start,
                                                   int32_t *out_end) {
    if (!out_start || !out_end || position.offset < 0 || position.affinity > 4u)
        return NKUI_ERROR_INVALID_ARGUMENT;
    std::lock_guard<std::mutex> lock(resources_mutex);
    auto *slot = resolve(layout, nkui::ResourceKind::TextLayout);
    if (!slot || !slot->text)
        return NKUI_ERROR_INVALID_HANDLE;
    const nkui::TextPosition input{position.offset, static_cast<uint8_t>(position.affinity)};
    *out_start = slot->text->offset_from_position(slot->text->word_start(input));
    *out_end = slot->text->offset_from_position(slot->text->word_end(input));
    return NKUI_OK;
}
