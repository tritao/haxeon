// Text engine: construction, shaping and layout, edits, the layout cache, line queries and stats.

#include "text_engine_internal.h"
#include "text_raster.h"

#include "image_decode.h"

#include <SheenBidi/SBCodepoint.h>

#include <algorithm>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <iterator>

namespace nkui {

using namespace text_engine_detail;

namespace {

// Bitmap color glyphs (CBDT, sbix) carry PNG images; Skribidi leaves decoding to its embedder.
uint8_t *decode_glyph_image(void *, const uint8_t *data, int32_t size, int32_t *out_width, int32_t *out_height) {
    DecodedImage image;
    if (size <= 0 || !default_image_decoder().decode_memory(data, static_cast<size_t>(size), image))
        return nullptr;
    auto *pixels = static_cast<uint8_t *>(std::malloc(image.rgba8.size()));
    if (!pixels)
        return nullptr;
    std::memcpy(pixels, image.rgba8.data(), image.rgba8.size());
    *out_width = static_cast<int32_t>(image.width);
    *out_height = static_cast<int32_t>(image.height);
    return pixels;
}

void free_glyph_image(void *, uint8_t *pixels) { std::free(pixels); }

bool trace_ascii_edit() {
    static const bool enabled = std::getenv("NKUI_TRACE_ASCII_EDIT") != nullptr;
    return enabled;
}

std::vector<std::size_t> utf8_codepoint_offsets(const char *text) {
    std::vector<std::size_t> offsets;
    if (!text)
        return offsets;
    const auto continuation = [](unsigned char value) { return (value & 0xC0u) == 0x80u; };
    const std::size_t length = std::strlen(text);
    offsets.reserve(length + 1);
    std::size_t index = 0;
    while (index < length) {
        offsets.push_back(index);
        const unsigned char first = static_cast<unsigned char>(text[index]);
        std::size_t sequence_length = 1;
        if (first >= 0xC2u && first <= 0xDFu)
            sequence_length = 2;
        else if (first >= 0xE0u && first <= 0xEFu)
            sequence_length = 3;
        else if (first >= 0xF0u && first <= 0xF4u)
            sequence_length = 4;
        if (sequence_length > 1 &&
            (index + sequence_length > length ||
             !std::all_of(text + index + 1, text + index + sequence_length, [&](char value) {
                 return continuation(static_cast<unsigned char>(value));
             })))
            sequence_length = 1;
        index += sequence_length;
    }
    offsets.push_back(length);
    return offsets;
}

bool utf8_byte_range(const std::string &text, int32_t start, int32_t end,
                     std::size_t &byte_start, std::size_t &byte_end) {
    if (start < 0 || end < start)
        return false;
    const auto continuation = [](unsigned char value) { return (value & 0xC0u) == 0x80u; };
    std::size_t index = 0;
    int32_t offset = 0;
    while (offset <= end) {
        if (offset == start)
            byte_start = index;
        if (offset == end) {
            byte_end = index;
            return true;
        }
        if (index >= text.size())
            return false;
        const unsigned char first = static_cast<unsigned char>(text[index]);
        std::size_t sequence_length = 1;
        if (first >= 0xC2u && first <= 0xDFu)
            sequence_length = 2;
        else if (first >= 0xE0u && first <= 0xEFu)
            sequence_length = 3;
        else if (first >= 0xF0u && first <= 0xF4u)
            sequence_length = 4;
        if (sequence_length > 1 &&
            (index + sequence_length > text.size() ||
             !std::all_of(text.data() + index + 1,
                          text.data() + index + sequence_length,
                          [&](char value) {
                              return continuation(static_cast<unsigned char>(value));
                          })))
            sequence_length = 1;
        index += sequence_length;
        ++offset;
    }
    return false;
}

} // namespace

static std::shared_ptr<const skb_layout_t> own_native_layout(
    skb_layout_t *layout, const std::shared_ptr<FontCollection> &fonts) {
    if (!layout)
        return {};
    // The mutable constructor transfers ownership once; every retained reader
    // thereafter sees a const generation. Fonts outlive its native destruction.
    return std::shared_ptr<skb_layout_t>(layout, [fonts](skb_layout_t *value) {
        skb_layout_destroy(value);
        (void)fonts;
    });
}

TextEngine::TextEngine() : TextEngine(std::make_shared<FontCollection>()) {}

TextEngine::TextEngine(std::shared_ptr<FontCollection> fonts, TextLayoutMutability mutability) : state_(new State) {
    state_->font_collection = std::move(fonts);
    state_->mutability = mutability;
    // Small paragraph engines grow on demand; avoid a half-megabyte floor per chunk.
    state_->temporary = skb_temp_alloc_create(32 * 1024);
    auto rasterizer_config = skb_rasterizer_get_default_config();
    rasterizer_config.decode_image = decode_glyph_image;
    rasterizer_config.free_image = free_glyph_image;
    state_->rasterizer = skb_rasterizer_create(&rasterizer_config);
    // Most engines shape a small editor chunk. Start compact and let Skribidi
    // expand atlas pages to its normal limits as additional glyphs are needed.
    auto atlas_config = skb_image_atlas_get_default_config();
    atlas_config.init_width = 256;
    atlas_config.init_height = 256;
    atlas_config.expand_size = 256;
    // Whole-point rounding rasterizes e.g. a 14px font at 110% as 16px,
    // then shrinks that bitmap to 15.4px. Keep zoomed alpha glyphs at their
    // device size so the renderer can align texels without resampling.
    atlas_config.glyph_alpha.rounding = kAlphaGlyphSizeStep;
    state_->atlas = skb_image_atlas_create(&atlas_config);
    if (state_->atlas)
        skb_image_atlas_set_create_texture_callback(state_->atlas, atlas_texture_created, state_);
}

TextEngine::~TextEngine() {
    state_->layouts.clear();
    state_->unheld.clear();
    state_->layout_index.clear();
    if (state_->atlas)
        skb_image_atlas_destroy(state_->atlas);
    if (state_->rasterizer)
        skb_rasterizer_destroy(state_->rasterizer);
    if (state_->temporary)
        skb_temp_alloc_destroy(state_->temporary);
    delete state_;
}

bool TextEngine::valid() const {
    return state_->font_collection && state_->font_collection->valid() && state_->temporary &&
           state_->rasterizer && state_->atlas;
}

bool TextEngine::resource_limited() const { return state_->atlas_identity_exhausted; }

// Wide enough that no line of an unwrapped measurement is cut by the layout width.
static constexpr float kIntrinsicLayoutWidth = 1000000.0f;

bool TextEngine::measure_intrinsic_utf8(const char *text, const TextLayoutOptions &options,
                                        TextIntrinsicMetrics *result) {
    if (!valid() || !text || !std::isfinite(options.font_size) || options.font_size <= 0.0f ||
        !std::isfinite(options.letter_spacing) || !std::isfinite(options.line_height) ||
        options.line_height < 0.0f)
        return false;

    constexpr std::size_t max_cached_measurements = 8192;
    const uint64_t font_generation = state_->font_collection->generation();
    if (state_->intrinsic_cache_generation != font_generation) {
        state_->intrinsic_cache.clear();
        state_->intrinsic_cache_generation = font_generation;
    }
    std::string cache_key(text);
    cache_key.push_back('\0');
    const float key_floats[] = {options.font_size, options.letter_spacing, options.line_height};
    cache_key.append(reinterpret_cast<const char *>(key_floats), sizeof(key_floats));
    cache_key.append(reinterpret_cast<const char *>(&options.tab_width), sizeof(options.tab_width));
    const uint32_t key_family = static_cast<uint32_t>(options.family);
    cache_key.append(reinterpret_cast<const char *>(&key_family), sizeof(key_family));
    const uint32_t key_direction = static_cast<uint32_t>(options.direction);
    cache_key.append(reinterpret_cast<const char *>(&key_direction), sizeof(key_direction));
    if (const auto cached = state_->intrinsic_cache.find(cache_key);
        cached != state_->intrinsic_cache.end()) {
        if (result)
            *result = cached->second;
        return true;
    }
    // The unwrapped layout stays in the layout cache: a text laid out at a width its lines fit reuses it.
    TextLayoutOptions unwrapped = options;
    unwrapped.wrap = TextWrapMode::None;
    unwrapped.alignment = TextAlignment::Start;
    // Measuring leaves the active layout, which glyph preparation and caret queries read, as it was.
    const TextLayoutId active = state_->active_layout_id;
    TextLayoutResult shaped;
    const bool laid_out = layout_utf8(text, kIntrinsicLayoutWidth, unwrapped, &shaped);
    state_->active_layout_id = active;
    if (!laid_out || shaped.id == 0)
        return false;
    const auto retained = state_->layouts.find(shaped.id);
    if (retained == state_->layouts.end() || !retained->second->layout)
        return false;
    const skb_layout_t *layout = retained->second->layout.get();
    const float advance_x = skb_layout_get_caret_info_at(layout,
        {skb_layout_get_text_count(layout), SKB_AFFINITY_NONE}).x;
    const TextIntrinsicMetrics metrics{shaped.bounds, advance_x, shaped.baseline, shaped.has_baseline};
    if (state_->intrinsic_cache.size() >= max_cached_measurements)
        state_->intrinsic_cache.clear();
    state_->intrinsic_cache.emplace(std::move(cache_key), metrics);
    if (result)
        *result = metrics;
    return true;
}

bool TextEngine::layout_utf8(const char *text, float width, float font_size) {
    TextLayoutOptions options;
    options.font_size = font_size;
    return layout_utf8(text, width, options);
}

bool TextEngine::layout_utf8(const char *text, float width, const TextLayoutOptions &options) {
    return layout_utf8(text, width, options, nullptr);
}

bool TextEngine::layout_utf8(const char *text, float width, const TextLayoutOptions &options,
                             TextLayoutResult *result) {
    if (!valid() || !text || !std::isfinite(width) || width <= 0.0f ||
        !std::isfinite(options.font_size) || options.font_size <= 0.0f ||
        !std::isfinite(options.letter_spacing) || !std::isfinite(options.line_height) ||
        options.line_height < 0.0f)
        return false;
    TextScratchScope scratch(state_->temporary);
    const uint64_t font_generation = state_->font_collection->generation();
    const std::string_view key_text(text);
    auto [first_candidate, last_candidate] =
        state_->layout_index.equal_range(State::layout_key(key_text, options, font_generation));
    // A layout of the same text shaped the same way, at another width, wrap mode or alignment: a miss lays it out
    // again from its shaping instead of shaping the text again.
    std::shared_ptr<const skb_layout_t> reflow_source;
    for (auto candidate = first_candidate; candidate != last_candidate; ++candidate) {
        const auto found = state_->layouts.find(candidate->second);
        if (found == state_->layouts.end())
            continue;
        auto &entry = *found;
        auto &cached = *entry.second;
        const bool same_shaping = cached.font_generation == font_generation && cached.text == text &&
            cached.options.font_size == options.font_size &&
            cached.options.letter_spacing == options.letter_spacing &&
            cached.options.line_height == options.line_height &&
            cached.options.tab_width == options.tab_width && cached.options.family == options.family &&
            cached.options.direction == options.direction;
        if (same_shaping && !reflow_source)
            reflow_source = cached.layout;
        const bool same_placement = cached.width == width && cached.options.wrap == options.wrap &&
            cached.options.alignment == options.alignment;
        // The same lines at another width or wrap mode; centered, end-aligned, RTL and wrapped layouts reflow.
        const bool fits = cached.fits_any_width && options.alignment == TextAlignment::Start &&
            (options.wrap == TextWrapMode::None || cached.widest_line <= width);
        if (same_shaping && (same_placement || fits)) {
            if (cached.fits_any_width) cached.place(width, options.wrap);
            state_->touch(cached);
            state_->active_layout_id = entry.first;
            if (result)
                *result = cached.result;
            ++state_->layout_cache_hits;
            return true;
        }
    }
    ++state_->layout_cache_misses;
    float tab_increment = 0.0f;
    if (options.tab_width > 0 &&
        (state_->mutability != TextLayoutMutability::Immutable || std::memchr(key_text.data(), '\t', key_text.size()) != nullptr)) {
        auto space_options = options;
        space_options.tab_width = 0;
        TextIntrinsicMetrics space;
        if (!measure_intrinsic_utf8(" ", space_options, &space)) return false;
        tab_increment = space.advance_x * options.tab_width;
        if (!std::isfinite(tab_increment) || tab_increment <= 0.0f) return false;
    }
    const skb_text_wrap_t wrap = options.wrap == TextWrapMode::None   ? SKB_WRAP_NONE
                                 : options.wrap == TextWrapMode::Word ? SKB_WRAP_WORD
                                                                      : SKB_WRAP_WORD_CHAR;
    const skb_align_t align = options.alignment == TextAlignment::Center ? SKB_ALIGN_CENTER
                              : options.alignment == TextAlignment::End  ? SKB_ALIGN_END
                                                                         : SKB_ALIGN_START;
    const skb_line_height_t line_height_type =
        options.line_height > 0.0f ? SKB_LINE_HEIGHT_ABSOLUTE : SKB_LINE_HEIGHT_NORMAL;
    const skb_text_direction_t base_direction =
        options.direction == TextDirection::Ltr   ? SKB_DIRECTION_LTR
        : options.direction == TextDirection::Rtl ? SKB_DIRECTION_RTL
                                                  : SKB_DIRECTION_AUTO;
    const skb_attribute_t attributes[] = {
        skb_attribute_make_font_size(options.font_size),
        skb_attribute_make_font_family(static_cast<uint8_t>(options.family)),
        skb_attribute_make_letter_spacing(options.letter_spacing),
        skb_attribute_make_line_height(line_height_type, options.line_height),
        skb_attribute_make_paint_color(SKB_PAINT_TEXT, SKB_PAINT_STATE_DEFAULT,
                                       skb_rgba(255, 255, 255, 255))};
    const skb_attribute_t layout_attributes[] = {
        skb_attribute_make_text_wrap(wrap), skb_attribute_make_horizontal_align(align),
        skb_attribute_make_text_base_direction(base_direction),
        skb_attribute_make_tab_stop_increment(tab_increment)};
    // Every layout keeps its shaping, so a later width, wrap mode or alignment reflows it instead of shaping again.
    const skb_layout_params_t params = {.font_collection = state_->font_collection->state_->fonts,
                                        .layout_width = width,
                                        .flags = SKB_LAYOUT_PARAMS_KEEP_SHAPE,
                                        .layout_attributes =
                                            SKB_ATTRIBUTE_SET_FROM_STATIC_ARRAY(layout_attributes)};
    auto retained = std::make_unique<State::RetainedLayout>();
    skb_layout_t *native = reflow_source
        ? skb_layout_create_reflowed(reflow_source.get(), state_->temporary, &params) : nullptr;
    if (native)
        ++state_->layout_reflows;
    else
        native = skb_layout_create_utf8(state_->temporary, &params, text, -1,
                                        SKB_ATTRIBUTE_SET_FROM_STATIC_ARRAY(attributes));
    retained->layout = own_native_layout(native, state_->font_collection);
    if (!retained->layout)
        return false;
    retained->text = text;
    retained->width = width;
    retained->options = options;
    retained->font_generation = font_generation;
    retained->last_used = ++state_->layout_use_sequence;
    TextLayoutResult layout_result;
    layout_result.id = state_->next_layout_id++;
    if (!layout_result.id)
        layout_result.id = state_->next_layout_id++;
    const TextLayoutId layout_id = layout_result.id;
    const skb_rect2_t layout_bounds = skb_layout_get_bounds(retained->layout.get());
    layout_result.bounds = {layout_bounds.x, layout_bounds.y, layout_bounds.width,
                            layout_bounds.height};
    const auto offsets = utf8_codepoint_offsets(text);
    const int32_t lines_count = skb_layout_get_lines_count(retained->layout.get());
    const float native_baseline = lines_count > 0 ? skb_layout_get_line_at(retained->layout.get(), 0).baseline : 0.0f;
    layout_result.has_baseline = lines_count > 0 && std::isfinite(native_baseline);
    layout_result.baseline = layout_result.has_baseline ? native_baseline - layout_bounds.y : 0.0f;
    layout_result.lines.reserve(static_cast<std::size_t>(std::max(lines_count, 0)));
    retained->line_ranges.reserve(static_cast<std::size_t>(std::max(lines_count, 0)));
    const int32_t text_count = skb_layout_get_text_count(retained->layout.get());
    for (int32_t index = 0; index < lines_count; ++index) {
        const auto line = skb_layout_get_line_at(retained->layout.get(), index);
        if (line.text_range.start < 0 || line.text_range.end < line.text_range.start ||
            line.text_range.end > text_count ||
            static_cast<std::size_t>(line.text_range.end) >= offsets.size())
            return false;
        const std::size_t start = offsets[static_cast<std::size_t>(line.text_range.start)];
        const std::size_t end = offsets[static_cast<std::size_t>(line.text_range.end)];
        retained->line_ranges.push_back(line.text_range);
        retained->line_revisions.push_back(++state_->line_revision_sequence);
        const float top = std::min(line.bounds.y, line.culling_bounds.y);
        const float bottom = std::max(line.bounds.y + line.bounds.height,
                                       line.culling_bounds.y + line.culling_bounds.height);
        retained->prefix_bottoms.push_back(index == 0 ? bottom
            : std::max(bottom, retained->prefix_bottoms.back()));
        retained->suffix_tops.push_back(top);
        layout_result.lines.push_back(
            {start,
             end - start,
             {line.bounds.x, line.bounds.y, line.bounds.width, line.bounds.height}});
    }
    for (int32_t i = lines_count - 2; i >= 0; --i)
        retained->suffix_tops[i] = std::min(retained->suffix_tops[i], retained->suffix_tops[i + 1]);
    int32_t hard_lines = 1;
    bool has_tab = false;
    for (const char *cursor = text; *cursor; ++cursor) {
        hard_lines += *cursor == '\n';
        has_tab = has_tab || *cursor == '\t';
    }
    // A line the text breaks only where it must; other mandatory breaks count as soft, which only loses reuse.
    retained->fits_any_width = options.alignment == TextAlignment::Start && lines_count == hard_lines &&
        !(has_tab && options.tab_width > 0) &&
        skb_layout_get_resolved_direction(retained->layout.get()) == SKB_DIRECTION_LTR;
    for (const TextLayoutLine &line : layout_result.lines)
        retained->widest_line = std::max(retained->widest_line, line.bounds.width);
    retained->native_width = width;
    retained->native_wrap = options.wrap;
    retained->result = std::move(layout_result);
    state_->active_layout_id = layout_id;
    if (result)
        *result = retained->result;
    state_->index_layout(layout_id, *retained);
    retained->unheld_at = state_->unheld.insert(state_->unheld.end(), layout_id);
    state_->layouts.emplace(layout_id, std::move(retained));
    ++state_->layout_builds;
    return true;
}

static bool same_rendered_line(const skb_layout_t *previous, const skb_layout_t *next,
                               int32_t old_index, int32_t new_index) {
    const auto a = skb_layout_get_line_at(previous, old_index);
    const auto b = skb_layout_get_line_at(next, new_index);
    const auto same_bounds = [](skb_rect2_t x, skb_rect2_t y) {
        return x.x == y.x && x.y == y.y && x.width == y.width && x.height == y.height;
    };
    // Require exact row-local geometry. Fractional origin subtraction can
    // differ after movement; those rows conservatively receive new revisions.
    const int32_t count = a.text_range.end - a.text_range.start;
    if (count != b.text_range.end - b.text_range.start ||
        a.bounds.width != b.bounds.width || a.bounds.height != b.bounds.height ||
        a.baseline - a.bounds.y != b.baseline - b.bounds.y ||
        a.layout_run_range.end - a.layout_run_range.start !=
            b.layout_run_range.end - b.layout_run_range.start)
        return false;
    for (int32_t i = 0; i < count; ++i) {
        if (skb_layout_get_text_at(previous, a.text_range.start + i) !=
            skb_layout_get_text_at(next, b.text_range.start + i))
            return false;
    }
    for (int32_t run = 0; run < a.layout_run_range.end - a.layout_run_range.start; ++run) {
        const auto x = skb_layout_get_layout_run_at(previous, a.layout_run_range.start + run);
        const auto y = skb_layout_get_layout_run_at(next, b.layout_run_range.start + run);
        auto old_bounds = x.bounds;
        auto new_bounds = y.bounds;
        old_bounds.x -= a.bounds.x;
        old_bounds.y -= a.bounds.y;
        new_bounds.x -= b.bounds.x;
        new_bounds.y -= b.bounds.y;
        if ((x.type != SKB_CONTENT_RUN_UTF8 && x.type != SKB_CONTENT_RUN_UTF32) ||
            x.type != y.type || x.direction != y.direction || x.script != y.script ||
            x.bidi_level != y.bidi_level || x.font_handle != y.font_handle ||
            x.font_size != y.font_size || x.flags != y.flags ||
            x.ref_baseline - a.bounds.y != y.ref_baseline - b.bounds.y ||
            !same_bounds(old_bounds, new_bounds) ||
            x.glyph_range.end - x.glyph_range.start != y.glyph_range.end - y.glyph_range.start)
            return false;
        for (int32_t glyph = 0; glyph < x.glyph_range.end - x.glyph_range.start; ++glyph) {
            const auto p = skb_layout_get_glyph_at(previous, x.glyph_range.start + glyph);
            const auto q = skb_layout_get_glyph_at(next, y.glyph_range.start + glyph);
            if (p.gid != q.gid || p.advance_x != q.advance_x ||
                p.offset_x - a.bounds.x != q.offset_x - b.bounds.x ||
                p.offset_y - a.bounds.y != q.offset_y - b.bounds.y ||
                p.cluster_idx < 0 || q.cluster_idx < 0 ||
                p.cluster_idx >= skb_layout_get_clusters_count(previous) ||
                q.cluster_idx >= skb_layout_get_clusters_count(next))
                return false;
            const auto pc = skb_layout_get_cluster_at(previous, p.cluster_idx);
            const auto qc = skb_layout_get_cluster_at(next, q.cluster_idx);
            if (pc.text_offset - a.text_range.start != qc.text_offset - b.text_range.start ||
                pc.text_count != qc.text_count || pc.glyphs_count != qc.glyphs_count)
                return false;
        }
    }
    return true;
}

bool TextEngine::edit_utf8(int32_t start, int32_t end, const char *replacement,
                           TextLayoutResult *result) {
    if (state_->mutability == TextLayoutMutability::Immutable)
        return false;
    auto *current = active_layout(*state_);
    if (!current || start < 0 || end < start || !replacement)
        return false;
    TextScratchScope scratch(state_->temporary);
    std::size_t byte_start = 0;
    std::size_t byte_end = 0;
    if (!utf8_byte_range(current->text, start, end, byte_start, byte_end))
        return false;
    std::string edited;
    edited.reserve(current->text.size() + std::strlen(replacement));
    edited.append(current->text, 0, byte_start);
    edited.append(replacement);
    edited.append(current->text, byte_end, std::string::npos);
    // A layout reused at another width or wrap mode relays out in full: the edit would break lines as built.
    const bool placed_as_built = current->width == current->native_width &&
        current->options.wrap == current->native_wrap;
    auto edited_layout = placed_as_built
        ? own_native_layout(skb_layout_create_ascii_edit(current->layout.get(), state_->temporary,
                                                         start, end, replacement, -1), state_->font_collection)
        : nullptr;
    if (edited_layout) {
        // Edited text may now wrap; it is reused at other widths again once laid out anew.
        current->fits_any_width = false;
        current->layout = std::move(edited_layout);
        state_->unindex_layout(state_->active_layout_id, *current);
        std::string previous_text = std::move(current->text);
        current->text = std::move(edited);
        state_->index_layout(state_->active_layout_id, *current);
        state_->touch(*current);
        auto &layout_result = current->result;
        const skb_rect2_t bounds = skb_layout_get_bounds(current->layout.get());
        layout_result.bounds = {bounds.x, bounds.y, bounds.width, bounds.height};
        const int32_t line_count = skb_layout_get_lines_count(current->layout.get());
        const float native_baseline = line_count > 0 ? skb_layout_get_line_at(current->layout.get(), 0).baseline : 0.0f;
        layout_result.has_baseline = line_count > 0 && std::isfinite(native_baseline);
        layout_result.baseline = layout_result.has_baseline ? native_baseline - bounds.y : 0.0f;
        std::vector<uint64_t> next_line_revisions;
        next_line_revisions.reserve(static_cast<std::size_t>(line_count));
        for (int32_t index = 0; index < line_count; ++index) {
            const auto line = skb_layout_get_line_at(current->layout.get(), index);
            const auto &old_range = index < static_cast<int32_t>(current->line_ranges.size())
                ? current->line_ranges[index] : line.text_range;
            const bool unchanged_text = line.text_range.start >= 0 &&
                line.text_range.end >= line.text_range.start &&
                old_range.start >= 0 && old_range.end >= old_range.start &&
                line.text_range.end - line.text_range.start == old_range.end - old_range.start &&
                static_cast<std::size_t>(old_range.end) <= previous_text.size() &&
                static_cast<std::size_t>(line.text_range.end) <= current->text.size() &&
                std::memcmp(previous_text.data() + old_range.start,
                            current->text.data() + line.text_range.start,
                            static_cast<std::size_t>(line.text_range.end - line.text_range.start)) == 0;
            const bool reusable = index < static_cast<int32_t>(current->line_ranges.size()) &&
                index < static_cast<int32_t>(current->line_revisions.size()) &&
                index < static_cast<int32_t>(layout_result.lines.size()) &&
                unchanged_text &&
                line.bounds.x == layout_result.lines[index].bounds.x &&
                line.bounds.y == layout_result.lines[index].bounds.y &&
                line.bounds.width == layout_result.lines[index].bounds.width &&
                line.bounds.height == layout_result.lines[index].bounds.height;
            next_line_revisions.push_back(reusable ? current->line_revisions[index]
                : ++state_->line_revision_sequence);
        }
        current->line_revisions = std::move(next_line_revisions);
        layout_result.lines.clear();
        current->line_ranges.clear();
        current->prefix_bottoms.clear();
        current->suffix_tops.clear();
        layout_result.lines.reserve(static_cast<std::size_t>(line_count));
        current->line_ranges.reserve(static_cast<std::size_t>(line_count));
        for (int32_t index = 0; index < line_count; ++index) {
            const auto line = skb_layout_get_line_at(current->layout.get(), index);
            current->line_ranges.push_back(line.text_range);
            const float top = std::min(line.bounds.y, line.culling_bounds.y);
            const float bottom = std::max(line.bounds.y + line.bounds.height,
                                           line.culling_bounds.y + line.culling_bounds.height);
            current->prefix_bottoms.push_back(index == 0 ? bottom
                : std::max(bottom, current->prefix_bottoms.back()));
            current->suffix_tops.push_back(top);
            // The guarded native path accepts only one-byte lowercase ASCII.
            layout_result.lines.push_back({static_cast<std::size_t>(line.text_range.start),
                static_cast<std::size_t>(line.text_range.end - line.text_range.start),
                {line.bounds.x, line.bounds.y, line.bounds.width, line.bounds.height}});
        }
        for (int32_t index = line_count - 2; index >= 0; --index)
            current->suffix_tops[index] = std::min(current->suffix_tops[index],
                                                    current->suffix_tops[index + 1]);
        ++state_->incremental_ascii_edits;
        ++state_->layout_builds;
        if (trace_ascii_edit())
            std::fprintf(stderr, "nkui edit: reused ASCII shaping, %d codepoints, %d rows\n",
                         skb_layout_get_text_count(current->layout.get()), line_count);
        if (result)
            *result = layout_result;
        return true;
    }
    ++state_->edit_layout_fallbacks;
    if (trace_ascii_edit())
        std::fprintf(stderr, "nkui edit: full-layout fallback\n");
    if (!layout_utf8(edited.c_str(), current->width, current->options, result))
        return false;
    auto *rebuilt = active_layout(*state_);
    if (rebuilt && rebuilt->font_generation == current->font_generation) {
        const int32_t delta = skb_layout_get_text_count(rebuilt->layout.get()) -
                              skb_layout_get_text_count(current->layout.get());
        for (std::size_t row = 0; row < rebuilt->line_ranges.size(); ++row) {
            const auto range = rebuilt->line_ranges[row];
            const bool prefix = range.end <= start;
            const bool suffix = range.start >= end + delta;
            if (!prefix && !suffix)
                continue;
            const int32_t shift = prefix ? 0 : delta;
            const int32_t old_start = range.start - shift;
            const auto found = std::lower_bound(current->line_ranges.begin(),
                current->line_ranges.end(), old_start,
                [](skb_range_t line, int32_t offset) { return line.start < offset; });
            if (found == current->line_ranges.end() || found->start != old_start ||
                found->end != range.end - shift)
                continue;
            const auto old_row = static_cast<std::size_t>(found - current->line_ranges.begin());
            if (same_rendered_line(current->layout.get(), rebuilt->layout.get(),
                                   static_cast<int32_t>(old_row), static_cast<int32_t>(row)))
                rebuilt->line_revisions[row] = current->line_revisions[old_row];
        }
    }
    return true;
}

void TextEngine::retain_layout(TextLayoutId id) {
    const auto found = state_->layouts.find(id);
    if (found == state_->layouts.end()) return;
    auto &layout = *found->second;
    if (!layout.holds++) state_->unheld.erase(layout.unheld_at);
}

void TextEngine::release_layout(TextLayoutId id) {
    const auto found = state_->layouts.find(id);
    if (found == state_->layouts.end() || !found->second->holds) return;
    auto &layout = *found->second;
    if (!--layout.holds) layout.unheld_at = state_->unheld.insert(state_->unheld.end(), id);
}

void TextEngine::trim_layout_cache(std::size_t max_unheld) {
    const uint64_t font_generation = state_->font_collection->generation();
    if (state_->trimmed_font_generation != font_generation) {
        state_->trimmed_font_generation = font_generation;
        for (auto at = state_->unheld.begin(); at != state_->unheld.end();) {
            const auto found = state_->layouts.find(*at);
            if (found != state_->layouts.end() &&
                (found->second->font_generation == font_generation || *at == state_->active_layout_id)) {
                ++at;
                continue;
            }
            const TextLayoutId id = *at;
            at = state_->unheld.erase(at);
            state_->drop(id);
        }
    }
    // The active layout, which queries read, is kept as if held.
    auto at = state_->unheld.begin();
    for (std::size_t over = state_->unheld.size() > max_unheld ? state_->unheld.size() - max_unheld : 0;
         over && at != state_->unheld.end(); --over) {
        if (*at == state_->active_layout_id) ++at;
        if (at == state_->unheld.end()) break;
        const TextLayoutId id = *at;
        at = state_->unheld.erase(at);
        state_->drop(id);
    }
}

TextLayoutMutability TextEngine::layout_mutability() const {
    return state_->mutability;
}

bool TextEngine::has_layout(TextLayoutId id) const {
    return id != 0 && find_layout(*state_, id) != nullptr;
}

std::pair<uint32_t, uint32_t> TextEngine::visible_lines(float min_y, float max_y) const {
    const auto *layout = active_layout(*state_);
    if (!layout || max_y <= min_y)
        return {0, 0};
    const auto first = std::upper_bound(layout->prefix_bottoms.begin(),
                                         layout->prefix_bottoms.end(), min_y);
    const auto end = std::lower_bound(layout->suffix_tops.begin(),
                                       layout->suffix_tops.end(), max_y);
    const auto begin_index = static_cast<uint32_t>(first - layout->prefix_bottoms.begin());
    return {begin_index, std::max(begin_index,
        static_cast<uint32_t>(end - layout->suffix_tops.begin()))};
}

std::vector<TextRect> TextEngine::line_rects(int32_t start, int32_t end, float min_y,
                                             float max_y) const {
    std::vector<TextRect> rectangles;
    const auto *layout = active_layout(*state_);
    if (!layout || start >= end || max_y <= min_y)
        return rectangles;
    const auto [first, last] = visible_lines(min_y, max_y);
    rectangles.reserve(last - first);
    for (uint32_t index = first; index < last; ++index) {
        const auto range = layout->line_ranges[index];
        if (range.end <= start || range.start >= end)
            continue;
        rectangles.push_back(layout->result.lines[index].bounds);
    }
    return rectangles;
}

TextRect TextEngine::line_bounds(uint32_t index) const {
    const auto *layout = active_layout(*state_);
    return layout && index < layout->result.lines.size()
        ? layout->result.lines[index].bounds : TextRect{};
}

int32_t TextEngine::text_count() const {
    const auto *layout = find_layout(*state_, active_layout_id());
    return layout ? skb_layout_get_text_count(layout->layout.get()) : 0;
}

TextRect TextEngine::bounds() const {
    const auto *layout = active_layout(*state_);
    if (!layout)
        return {};
    // The stored bounds, which follow the placement a reused layout was last asked for.
    const TextRect value = layout->result.bounds;
    return {layout->grid_positions.empty() ? value.x : 0.0f, value.y,
            layout->grid_positions.empty() ? value.width : layout->grid_positions.back(), value.height};
}

bool TextEngine::set_grid_positions(const std::vector<float> &positions, bool *changed) {
    if (changed) *changed = false;
    if (state_->mutability == TextLayoutMutability::Immutable)
        return false;
    auto *layout = active_layout(*state_);
    if (!layout) return false;
    if (!positions.empty()) {
        if (layout->result.lines.size() > 1 || positions.size() != static_cast<size_t>(text_count()) + 1)
            return false;
        float previous = 0;
        for (float x : positions) {
            if (!std::isfinite(x) || x < previous) return false;
            previous = x;
        }
    }
    if (positions == layout->grid_positions) return true;
    layout->grid_positions = positions;
    layout->grid_source_positions.assign(positions.size(), 0.0f);
    if (!positions.empty()) {
        std::vector<bool> assigned(positions.size(), false);
        auto iterator = skb_caret_iterator_make(layout->layout.get(), 0);
        float x = 0, advance = 0, midpoint = 0;
        skb_caret_iterator_result_t left{}, right{};
        while (skb_caret_iterator_next(&iterator, &x, &advance, &midpoint, &left, &right)) {
            for (const auto &candidate : {left, right}) {
                if (candidate.layout_run_idx == SKB_INVALID_INDEX) continue;
                const auto offset = static_cast<size_t>(skb_layout_get_offset_from_text_position(
                    layout->layout.get(), candidate.text_position));
                if (offset < positions.size() && !assigned[offset]) {
                    layout->grid_source_positions[offset] = x;
                    assigned[offset] = true;
                }
            }
        }
        for (size_t offset = 1; offset < positions.size(); ++offset)
            if (!assigned[offset]) layout->grid_source_positions[offset] = layout->grid_source_positions[offset - 1];
    }
    layout->grid_revision = ++state_->line_revision_sequence;
    state_->published_glyphs.clear();
    state_->selection_layout_id = 0;
    if (changed) *changed = true;
    return true;
}

uint64_t TextEngine::layout_generation() const {
    const auto *layout = active_layout(*state_);
    return layout ? skb_layout_get_generation(layout->layout.get()) : 0;
}

TextLayoutId TextEngine::active_layout_id() const {
    return active_layout(*state_) ? state_->active_layout_id : 0;
}

uint32_t TextEngine::layout_build_count() const {
    return state_->layout_builds;
}

TextEngineStats TextEngine::stats() const {
    if (!state_->atlas)
        return {};
    const auto scratch = skb_temp_alloc_stats(state_->temporary);
    const skb_image_atlas_stats_t atlas_stats = skb_image_atlas_get_stats(state_->atlas);
    TextEngineStats result{};
    result.scratch_allocated_bytes = scratch.allocated;
    result.scratch_used_bytes = scratch.used;
    result.glyph_cache_misses = atlas_stats.glyph_cache_misses;
    result.glyphs_rasterized = atlas_stats.glyphs_rasterized;
    result.prepared_batch_count = state_->prepared_batch_count;
    result.text_layout_cache_hits = state_->layout_cache_hits;
    result.text_layout_cache_misses = state_->layout_cache_misses;
    result.text_layout_reflows = state_->layout_reflows;
    result.incremental_ascii_edits = state_->incremental_ascii_edits;
    result.edit_layout_fallbacks = state_->edit_layout_fallbacks;
    result.atlas_pages = atlas_texture_count();
    result.scale_generation = state_->scale_generation;
    for (const auto &upload : atlas_uploads(true))
        result.atlas_bytes += static_cast<uint64_t>(upload.texture_width) * upload.texture_height *
                              upload.bytes_per_pixel;
    return result;
}

} // namespace nkui
