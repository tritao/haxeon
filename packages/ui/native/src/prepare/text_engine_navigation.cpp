// Text engine navigation: hit testing, carets, grapheme, word, line and paragraph movement, and
// selection geometry.

#include "text_engine_internal.h"

#include <SheenBidi/SBCodepoint.h>

#include <algorithm>
#include <cmath>

namespace nkui {

using namespace text_engine_detail;

TextPosition TextEngine::hit_test(float x, float y) const {
    const auto *layout = active_layout(*state_);
    if (!layout)
        return {};
    if (!layout->grid_positions.empty()) {
        const auto &grid = layout->grid_positions;
        auto end = std::upper_bound(grid.begin(), grid.end(), x);
        const size_t first = end == grid.begin() ? 0 : static_cast<size_t>(end - grid.begin() - 1);
        const size_t next = std::min(first + 1, grid.size() - 1);
        const float span = grid[next] - grid[first];
        const float fraction = span > 0 ? std::clamp((x - grid[first]) / span, 0.0f, 1.0f) : 0.0f;
        x = layout->grid_source_positions[first] + fraction *
            (layout->grid_source_positions[next] - layout->grid_source_positions[first]);
    }
    const skb_text_position_t value = skb_layout_hit_test(layout->layout.get(), SKB_MOVEMENT_CARET, x, y);
    return {value.offset, static_cast<uint8_t>(value.affinity)};
}

int32_t TextEngine::offset_from_position(TextPosition position) const {
    const auto *layout = active_layout(*state_);
    if (!layout)
        return 0;
    const skb_text_position_t value = {position.offset,
                                       static_cast<skb_caret_affinity_t>(position.affinity)};
    return skb_layout_get_offset_from_text_position(layout->layout.get(), value);
}

TextCaret TextEngine::caret(TextPosition position) const {
    const auto *layout = active_layout(*state_);
    if (!layout)
        return {};
    const skb_text_position_t value = {position.offset,
                                       static_cast<skb_caret_affinity_t>(position.affinity)};
    const skb_caret_info_t result = skb_layout_get_caret_info_at(layout->layout.get(), value);
    const int32_t offset = skb_layout_get_offset_from_text_position(layout->layout.get(), value);
    const float x = !layout->grid_positions.empty() && offset >= 0 &&
        static_cast<size_t>(offset) < layout->grid_positions.size() ? layout->grid_positions[offset] : result.x;
    return {x, result.y, result.ascender, result.descender, result.slope, result.direction};
}

// Code selection is lexical rather than natural-language word segmentation.
// Classify whole graphemes: combining marks and emoji sequences stay intact.
enum class CodeWordClass { Identifier, Whitespace, Punctuation, AtomicSymbol };

static CodeWordClass code_word_class(const skb_layout_t *layout, int32_t offset) {
    const auto props = skb_layout_get_text_property_at(layout, offset);
    const uint32_t scalar = skb_layout_get_text_at(layout, offset);
    if ((props.flags & SKB_TEXT_PROP_EMOJI) != 0)
        return CodeWordClass::AtomicSymbol;
    const auto category = SBCodepointGetGeneralCategory(scalar);
    if (category == SBGeneralCategorySO) return CodeWordClass::AtomicSymbol;
    if (SBGeneralCategoryIsSeparator(category) || scalar == '\t' || scalar == '\n' || scalar == '\r' ||
        scalar == '\v' || scalar == '\f')
        return CodeWordClass::Whitespace;
    if (SBGeneralCategoryIsLetter(category) || SBGeneralCategoryIsMark(category) ||
        SBGeneralCategoryIsNumber(category) || category == SBGeneralCategoryPC)
        return CodeWordClass::Identifier;
    return CodeWordClass::Punctuation;
}

static TextRange code_word_range(const skb_layout_t *layout, int32_t offset) {
    const int32_t count = skb_layout_get_text_count(layout);
    if (count == 0) return {};
    int32_t start = std::clamp(offset, 0, count);
    if (start == count) start = skb_layout_get_prev_grapheme_offset(layout, start);
    // Align to the containing grapheme, rather than rounding to its nearest edge.
    if (start > 0)
        start = skb_layout_get_prev_grapheme_offset(layout,
                    skb_layout_get_next_grapheme_offset(layout, start));
    int32_t end = skb_layout_get_next_grapheme_offset(layout, start);
    const auto kind = code_word_class(layout, start);
    if (kind == CodeWordClass::AtomicSymbol) return {start, end};
    while (start > 0) {
        const auto previous = skb_layout_get_prev_grapheme_offset(layout, start);
        if (code_word_class(layout, previous) != kind) break;
        start = previous;
    }
    while (end < count && code_word_class(layout, end) == kind)
        end = skb_layout_get_next_grapheme_offset(layout, end);
    return {start, end};
}

void TextEngine::set_code_word_boundaries(bool enabled) {
    state_->code_word_boundaries = enabled;
}

TextPosition TextEngine::word_start(TextPosition position) const {
    if (state_->code_word_boundaries) return {word_range_at(position.offset).start, SKB_AFFINITY_TRAILING};
    const auto *layout = active_layout(*state_);
    if (!layout)
        return {};
    const skb_text_position_t input = {position.offset,
                                       static_cast<skb_caret_affinity_t>(position.affinity)};
    const skb_text_position_t result = skb_layout_get_word_start_at(layout->layout.get(), input);
    return {result.offset, static_cast<uint8_t>(result.affinity)};
}

TextPosition TextEngine::word_end(TextPosition position) const {
    if (state_->code_word_boundaries) return {word_range_at(position.offset).end, SKB_AFFINITY_TRAILING};
    const auto *layout = active_layout(*state_);
    if (!layout)
        return {};
    const skb_text_position_t input = {position.offset,
                                       static_cast<skb_caret_affinity_t>(position.affinity)};
    const skb_text_position_t result = skb_layout_get_word_end_at(layout->layout.get(), input);
    return {result.offset, static_cast<uint8_t>(result.affinity)};
}

int32_t TextEngine::next_grapheme(int32_t offset) const {
    const auto *layout = active_layout(*state_);
    return layout ? skb_layout_get_next_grapheme_offset(layout->layout.get(), offset) : 0;
}

int32_t TextEngine::previous_grapheme(int32_t offset) const {
    const auto *layout = active_layout(*state_);
    return layout ? skb_layout_get_prev_grapheme_offset(layout->layout.get(), offset) : 0;
}

int32_t TextEngine::align_grapheme(int32_t offset) const {
    const auto *layout = active_layout(*state_);
    return layout ? skb_layout_align_grapheme_offset(layout->layout.get(), offset) : 0;
}

TextRange TextEngine::word_range_at(int32_t offset) const {
    const auto *retained = active_layout(*state_);
    if (!retained)
        return {};
    const skb_layout_t *layout = retained->layout.get();
    const int32_t text_count = skb_layout_get_text_count(layout);
    if (text_count <= 0)
        return {};

    if (state_->code_word_boundaries) return code_word_range(layout, offset);
    const int32_t safe_offset = std::clamp(offset, 0, text_count);
    const skb_text_position_t position{safe_offset, SKB_AFFINITY_LEADING};
    const skb_text_position_t start = skb_layout_get_word_start_at(layout, position);
    const skb_text_position_t inclusive_end = skb_layout_get_word_end_at(layout, position);
    const int32_t end = inclusive_end.offset < text_count
                            ? skb_layout_get_next_grapheme_offset(layout, inclusive_end.offset)
                            : text_count;
    return {std::min(start.offset, end), std::max(start.offset, end)};
}

TextRange TextEngine::line_range_at(int32_t offset) const {
    const auto *retained = active_layout(*state_);
    if (!retained)
        return {};
    const skb_layout_t *layout = retained->layout.get();
    const int32_t text_count = skb_layout_get_text_count(layout);
    if (text_count <= 0)
        return {};

    const int32_t safe_offset = std::clamp(offset, 0, text_count);
    const skb_text_position_t position{safe_offset, SKB_AFFINITY_LEADING};
    const skb_text_position_t start = skb_layout_get_line_start_at(layout, position);
    const skb_text_position_t inclusive_end = skb_layout_get_line_end_at(layout, position);
    const int32_t end = inclusive_end.offset < text_count
                            ? skb_layout_get_next_grapheme_offset(layout, inclusive_end.offset)
                            : text_count;
    return {std::min(start.offset, end), std::max(start.offset, end)};
}

int32_t TextEngine::move_word(int32_t offset, int32_t direction, bool mac_style) const {
    const auto *retained = active_layout(*state_);
    if (!retained || direction == 0)
        return offset;

    const skb_layout_t *layout = retained->layout.get();
    const int32_t text_count = skb_layout_get_text_count(layout);
    if (text_count <= 0)
        return 0;

    int32_t next = std::clamp(offset, 0, text_count);
    const auto next_grapheme = [layout](int32_t value) {
        return skb_layout_get_next_grapheme_offset(layout, value);
    };
    const auto previous_grapheme = [layout](int32_t value) {
        return skb_layout_get_prev_grapheme_offset(layout, value);
    };
    if (state_->code_word_boundaries) {
        if (direction > 0) {
            if (mac_style) {
                while (next < text_count && code_word_class(layout, next) == CodeWordClass::Whitespace)
                    next = next_grapheme(next);
            }
            if (next < text_count) next = code_word_range(layout, next).end;
            if (!mac_style) {
                while (next < text_count && code_word_class(layout, next) == CodeWordClass::Whitespace)
                    next = next_grapheme(next);
            }
        } else {
            while (next > 0 && code_word_class(layout, previous_grapheme(next)) == CodeWordClass::Whitespace)
                next = previous_grapheme(next);
            if (next > 0) next = code_word_range(layout, previous_grapheme(next)).start;
        }
        return next;
    }
    constexpr uint8_t word_break = SKB_TEXT_PROP_WORD_BREAK;
    constexpr uint8_t whitespace = SKB_TEXT_PROP_WHITESPACE;
    constexpr uint8_t punctuation = SKB_TEXT_PROP_PUNCTUATION;

    if (direction > 0) {
        if (mac_style) {
            while (next < text_count &&
                   (skb_layout_get_text_property_at(layout, next).flags & (whitespace | punctuation)) != 0)
                next++;
            while (next < text_count) {
                if ((skb_layout_get_text_property_at(layout, next).flags & word_break) != 0) {
                    next = next_grapheme(next);
                    break;
                }
                next++;
            }
        } else {
            while (next < text_count) {
                if ((skb_layout_get_text_property_at(layout, next).flags & word_break) != 0) {
                    const int32_t after_boundary = next_grapheme(next);
                    if (after_boundary >= text_count ||
                        (skb_layout_get_text_property_at(layout, after_boundary).flags & whitespace) == 0) {
                        next = after_boundary;
                        break;
                    }
                }
                next++;
            }
        }
    } else {
        if (mac_style) {
            while (next > 0 &&
                   (skb_layout_get_text_property_at(layout, next - 1).flags & (whitespace | punctuation)) != 0)
                next--;
        }
        if (next > 0)
            next = previous_grapheme(next);
        while (next > 0) {
            if ((skb_layout_get_text_property_at(layout, next - 1).flags & word_break) != 0) {
                const int32_t after_boundary = next_grapheme(next - 1);
                if (mac_style || after_boundary >= text_count ||
                    (skb_layout_get_text_property_at(layout, after_boundary).flags & whitespace) == 0) {
                    next = after_boundary;
                    break;
                }
            }
            next--;
        }
    }

    return std::clamp(skb_layout_align_grapheme_offset(layout, next), 0, text_count);
}

int32_t TextEngine::move_paragraph(int32_t offset, int32_t direction, bool mac_style) const {
    const auto *retained = active_layout(*state_);
    if (!retained || direction == 0)
        return offset;

    const skb_layout_t *layout = retained->layout.get();
    const int32_t text_count = skb_layout_get_text_count(layout);
    if (text_count <= 0)
        return 0;
    const int32_t current = std::clamp(offset, 0, text_count);
    int32_t paragraph_start = 0;
    for (int32_t index = 0; index < current; ++index) {
        if ((skb_layout_get_text_property_at(layout, index).flags & SKB_TEXT_PROP_MUST_LINE_BREAK) != 0)
            paragraph_start = index + 1;
    }

    int32_t paragraph_end = text_count;
    for (int32_t index = current; index < text_count; ++index) {
        if ((skb_layout_get_text_property_at(layout, index).flags & SKB_TEXT_PROP_MUST_LINE_BREAK) != 0) {
            paragraph_end = index;
            break;
        }
    }

    if (mac_style)
        return direction < 0 ? paragraph_start : paragraph_end;
    if (direction > 0)
        return paragraph_end < text_count ? paragraph_end + 1 : text_count;

    int32_t previous_start = 0;
    for (int32_t index = 0; index + 1 < paragraph_start; ++index) {
        if ((skb_layout_get_text_property_at(layout, index).flags & SKB_TEXT_PROP_MUST_LINE_BREAK) != 0)
            previous_start = index + 1;
    }
    return previous_start;
}

std::vector<TextRect> TextEngine::selection_rects(TextPosition start, TextPosition end) const {
    std::vector<TextRect> rectangles;
    const auto *layout = active_layout(*state_);
    if (!layout)
        return rectangles;
    const auto generation = skb_layout_get_generation(layout->layout.get());
    if (state_->selection_layout_id == state_->active_layout_id &&
        state_->selection_layout_generation == generation &&
        state_->selection_start.offset == start.offset &&
        state_->selection_start.affinity == start.affinity &&
        state_->selection_end.offset == end.offset &&
        state_->selection_end.affinity == end.affinity)
        return state_->selection_rectangles;
    const skb_text_range_t range = {
        {start.offset, static_cast<skb_caret_affinity_t>(start.affinity)},
        {end.offset, static_cast<skb_caret_affinity_t>(end.affinity)}};
    const auto collect = [](skb_rect2_t rect, void *context) {
        static_cast<std::vector<TextRect> *>(context)->push_back(
            {rect.x, rect.y, rect.width, rect.height});
    };
    skb_layout_iterate_text_range_bounds(layout->layout.get(), range, collect, &rectangles);

    // Replace font-dependent control-character advances with a compact marker.
    // This affects selection painting only; offsets, shaping and caret geometry
    // continue to include the original line-break grapheme (including CRLF).
    struct BreakSpan {
        float left, right, top;
        TextRect marker;
    };
    std::vector<BreakSpan> break_spans;
    struct BreakSelectionContext {
        const skb_layout_t *layout;
        skb_range_t selected;
        std::vector<BreakSpan> *spans;
    } breaks{layout->layout.get(),
             skb_layout_get_offset_range_from_text_range(layout->layout.get(), range),
             &break_spans};
    const auto collect_break = [](const skb_layout_render_glyph_t *glyph, void *context) {
        auto &value = *static_cast<BreakSelectionContext *>(context);
        if (glyph->text_range.end <= value.selected.start ||
            glyph->text_range.start >= value.selected.end ||
            !is_line_break_glyph(value.layout, *glyph))
            return true;
        const auto position = skb_text_position_t{glyph->text_range.start,
                                                  static_cast<skb_caret_affinity_t>(0)};
        const auto line = skb_layout_get_line_at(value.layout,
                                                 skb_layout_get_line_index(value.layout, position));
        const float top = line.baseline + line.ascender;
        const float height = line.descender - line.ascender;
        const float left = glyph->offset_x;
        const float right = left + std::max(0.0f, glyph->advance_x);
        const float marker_width = std::max(1.0f, glyph->font_size * 0.25f);
        const float marker_x = skb_is_rtl(static_cast<skb_text_direction_t>(glyph->direction)) ? right - marker_width : left;
        value.spans->push_back({left, right, top, {marker_x, top, marker_width, height}});
        return true;
    };
    const int32_t first_line = skb_layout_get_line_index(layout->layout.get(), range.start);
    const int32_t last_line = skb_layout_get_line_index(layout->layout.get(), range.end);
    skb_layout_iterate_render_glyphs_range(layout->layout.get(),
        {std::min(first_line, last_line), std::max(first_line, last_line) + 1},
        collect_break, &breaks);
    if (!break_spans.empty()) {
        std::sort(break_spans.begin(), break_spans.end(), [](const BreakSpan &a, const BreakSpan &b) {
            return a.top != b.top ? a.top < b.top : a.left < b.left;
        });
        std::vector<TextRect> text_rectangles;
        text_rectangles.reserve(rectangles.size() + break_spans.size());
        constexpr float epsilon = 0.01f;
        for (const auto &rect : rectangles) {
            auto span = std::lower_bound(break_spans.begin(), break_spans.end(), rect.y - epsilon,
                [](const BreakSpan &item, float top) { return item.top < top; });
            float cursor = rect.x;
            const float right = rect.x + rect.width;
            for (; span != break_spans.end() && span->top <= rect.y + epsilon; ++span) {
                if (span->right <= cursor || span->left >= right) continue;
                if (span->left > cursor)
                    text_rectangles.push_back({cursor, rect.y, span->left - cursor, rect.height});
                cursor = std::min(right, std::max(cursor, span->right));
            }
            if (cursor < right)
                text_rectangles.push_back({cursor, rect.y, right - cursor, rect.height});
        }
        for (const auto &span : break_spans)
            text_rectangles.push_back(span.marker);
        rectangles = std::move(text_rectangles);
    }

    // Glyph ascenders/descenders exclude the row's leading. Selection backgrounds
    // cover the logical row instead, so adjacent lines share the same boundary.
    // Keep fractional layout coordinates: independent rounding or overlapping
    // rectangles would introduce seams or double-blended selection colors.
    struct SelectionRow {
        float glyph_top;
        float top;
        float height;
    };
    std::vector<SelectionRow> selection_rows;
    const int32_t line_count = skb_layout_get_lines_count(layout->layout.get());
    const int32_t row_start = std::max(0, std::min(first_line, last_line));
    const int32_t row_end = std::min(line_count, std::max(first_line, last_line) + 1);
    selection_rows.reserve(row_end - row_start);
    for (int32_t index = row_start; index < row_end; ++index) {
        const auto line = skb_layout_get_line_at(layout->layout.get(), index);
        selection_rows.push_back({line.baseline + line.ascender,
                                  line.bounds.y, line.bounds.height});
    }
    std::sort(selection_rows.begin(), selection_rows.end(),
        [](const SelectionRow &a, const SelectionRow &b) { return a.glyph_top < b.glyph_top; });
    constexpr float row_epsilon = 0.01f;
    for (auto &rect : rectangles) {
        const auto row = std::lower_bound(selection_rows.begin(), selection_rows.end(),
            rect.y - row_epsilon,
            [](const SelectionRow &item, float top) { return item.glyph_top < top; });
        if (row != selection_rows.end() && std::abs(row->glyph_top - rect.y) <= row_epsilon) {
            rect.y = row->top;
            rect.height = row->height;
        }
    }

    // Visual runs in mixed-direction text may produce touching or overlapping
    // bounds on the same line. Returning those independently causes translucent
    // selection colors to be composited more than once at run boundaries.
    std::sort(rectangles.begin(), rectangles.end(),
              [](const TextRect &left, const TextRect &right) {
                  if (left.y != right.y)
                      return left.y < right.y;
                  return left.x < right.x;
              });
    std::vector<TextRect> normalized;
    constexpr float epsilon = 0.01f;
    for (const TextRect &rect : rectangles) {
        if (!std::isfinite(rect.x) || !std::isfinite(rect.y) || !std::isfinite(rect.width) ||
            !std::isfinite(rect.height) || rect.width <= 0.0f || rect.height <= 0.0f)
            continue;
        if (!normalized.empty()) {
            TextRect &previous = normalized.back();
            const bool same_line = std::abs(previous.y - rect.y) <= epsilon &&
                                   std::abs(previous.height - rect.height) <= epsilon;
            const float previous_right = previous.x + previous.width;
            if (same_line && rect.x <= previous_right + epsilon) {
                previous.width = std::max(previous_right, rect.x + rect.width) - previous.x;
                continue;
            }
        }
        normalized.push_back(rect);
    }
    constexpr std::size_t maximum_cached_selection_rectangles = 256;
    if (normalized.size() <= maximum_cached_selection_rectangles) {
        state_->selection_layout_id = state_->active_layout_id;
        state_->selection_layout_generation = generation;
        state_->selection_start = start;
        state_->selection_end = end;
        state_->selection_rectangles = normalized;
    } else {
        state_->selection_layout_id = 0;
        state_->selection_rectangles.clear();
    }
    return normalized;
}

} // namespace nkui
