// Browser Canvas 2D text backend for Emscripten (NKUI_WEB_CANVAS_TEXT).
// Replaces HarfBuzz/Skribidi/SheenBidi/libunibreak with CanvasRenderingContext2D measurement
// and run-level R8Mask rasterization into a shelf-packed atlas consumed by UiRenderer.

#include "prepare/text_engine.h"
#include "prepare/text_raster.h"

#include <emscripten/em_js.h>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <limits>
#include <list>
#include <memory>
#include <string>
#include <unordered_map>
#include <utility>
#include <vector>

namespace {

EM_JS(void, nkui_canvas_register_font,
      (const char *family_ptr, int family_len, const uint8_t *data_ptr, int byte_len), {
          if (typeof FontFace === "undefined" || typeof document === "undefined" || !document.fonts)
              return;
          var state = Module._nkuiText || (Module._nkuiText = {});
          if (!state.td) state.td = new TextDecoder("utf-8");
          var family = state.td.decode(HEAPU8.subarray(family_ptr, family_ptr + family_len));
          var copy = HEAPU8.slice(data_ptr, data_ptr + byte_len);
          try {
              var face = new FontFace(family, copy.buffer);
              document.fonts.add(face);
              face.load().then(function() {
                  Module._nkuiFontEpoch = ((Module._nkuiFontEpoch || 0) + 1) | 0;
                  if (typeof Module["haxeonWake"] === "function") Module["haxeonWake"]();
              }).catch(function() {});
          } catch (e) {}
      });

EM_JS(uint32_t, nkui_canvas_font_epoch, (), {
    return (Module._nkuiFontEpoch || 0) >>> 0;
});

EM_JS(int, nkui_canvas_grapheme_step,
      (const char *utf8_ptr, int utf8_len, int cp_offset, int dir), {
          if (typeof Intl === "undefined" || typeof Intl.Segmenter !== "function") return -1;
          var state = Module._nkuiText || (Module._nkuiText = {});
          if (!state.td) state.td = new TextDecoder("utf-8");
          if (!state.graphemeSeg) state.graphemeSeg = new Intl.Segmenter(undefined, {granularity: "grapheme"});
          var text = state.td.decode(HEAPU8.subarray(utf8_ptr, utf8_ptr + utf8_len));
          var cp = 0;
          var prev = 0;
          for (var seg of state.graphemeSeg.segment(text)) {
              var len = 0;
              for (var _ of seg.segment) ++len;
              var next = cp + len;
              if (dir > 0) {
                  if (cp_offset < next) return next;
              } else if (dir < 0) {
                  if (cp_offset <= next) return cp_offset > cp ? cp : prev;
              } else {
                  if (cp_offset < next) return cp;
              }
              prev = cp;
              cp = next;
          }
          if (dir < 0) return prev;
          return cp;
      });

EM_JS(int, nkui_canvas_word_range,
      (const char *utf8_ptr, int utf8_len, int cp_offset, int *out_start, int *out_end), {
          if (typeof Intl === "undefined" || typeof Intl.Segmenter !== "function") return 0;
          var state = Module._nkuiText || (Module._nkuiText = {});
          if (!state.td) state.td = new TextDecoder("utf-8");
          if (!state.wordSeg) state.wordSeg = new Intl.Segmenter(undefined, {granularity: "word"});
          var text = state.td.decode(HEAPU8.subarray(utf8_ptr, utf8_ptr + utf8_len));
          var cp = 0;
          for (var seg of state.wordSeg.segment(text)) {
              var len = 0;
              for (var _ of seg.segment) ++len;
              var next = cp + len;
              if (cp_offset < next) {
                  HEAP32[out_start >> 2] = cp;
                  HEAP32[out_end >> 2] = next;
                  return 1;
              }
              cp = next;
          }
          HEAP32[out_start >> 2] = cp;
          HEAP32[out_end >> 2] = cp;
          return 1;
      });

EM_JS(void, nkui_canvas_measure_run,
      (const char *font_ptr, int font_len, float letter_spacing, const char *text_ptr, int text_len,
       float *out_width, float *out_ascent, float *out_descent),
      {
          var state = Module._nkuiText || (Module._nkuiText = {});
          if (!state.ctx) {
              var c = document.createElement("canvas");
              c.width = 4;
              c.height = 4;
              state.canvas = c;
              state.ctx = c.getContext("2d", {willReadFrequently: true});
              state.font = "";
              state.ls = 0;
              state.td = new TextDecoder("utf-8");
          }
          var ctx = state.ctx;
          var font = state.td.decode(HEAPU8.subarray(font_ptr, font_ptr + font_len));
          if (state.font !== font) {
              ctx.font = font;
              state.font = font;
          }
          if (state.ls !== letter_spacing) {
              if ("letterSpacing" in ctx) ctx.letterSpacing = letter_spacing + "px";
              state.ls = letter_spacing;
          }
          var text = text_len > 0 ? state.td.decode(HEAPU8.subarray(text_ptr, text_ptr + text_len)) : "M";
          var m = ctx.measureText(text);
          var w = text_len > 0 ? m.width : 0;
          var asc = m.fontBoundingBoxAscent;
          var desc = m.fontBoundingBoxDescent;
          if (!(asc > 0)) asc = m.actualBoundingBoxAscent > 0 ? m.actualBoundingBoxAscent : 12;
          if (!(desc >= 0)) desc = m.actualBoundingBoxDescent >= 0 ? m.actualBoundingBoxDescent : 4;
          HEAPF32[out_width >> 2] = w;
          HEAPF32[out_ascent >> 2] = asc;
          HEAPF32[out_descent >> 2] = desc;
      });

EM_JS(int, nkui_canvas_rasterize_run,
      (const char *font_ptr, int font_len, float letter_spacing, const char *text_ptr, int text_len,
       float scale, int pad, uint8_t *out_alpha, int max_bytes, int *out_w, int *out_h,
       float *out_ox, float *out_oy),
      {
          var state = Module._nkuiText || (Module._nkuiText = {});
          if (!state.ctx) {
              var c = document.createElement("canvas");
              c.width = 4;
              c.height = 4;
              state.canvas = c;
              state.ctx = c.getContext("2d", {willReadFrequently: true});
              state.font = "";
              state.ls = 0;
              state.td = new TextDecoder("utf-8");
          }
          var canvas = state.canvas;
          var ctx = state.ctx;
          var font = state.td.decode(HEAPU8.subarray(font_ptr, font_ptr + font_len));
          var text = state.td.decode(HEAPU8.subarray(text_ptr, text_ptr + text_len));
          ctx.setTransform(1, 0, 0, 1, 0, 0);
          if (state.font !== font) {
              ctx.font = font;
              state.font = font;
          }
          if (state.ls !== letter_spacing) {
              if ("letterSpacing" in ctx) ctx.letterSpacing = letter_spacing + "px";
              state.ls = letter_spacing;
          }
          var m = ctx.measureText(text);
          var leftPx = Math.ceil(Math.max(0, (m.actualBoundingBoxLeft || 0) * scale)) + pad;
          var rightPx = Math.ceil(Math.max(m.width, m.actualBoundingBoxRight || m.width) * scale) + pad;
          var ascVal = Math.max(m.actualBoundingBoxAscent || 0, m.fontBoundingBoxAscent || 0);
          var descVal = Math.max(m.actualBoundingBoxDescent || 0, m.fontBoundingBoxDescent || 0);
          if (!(ascVal > 0)) ascVal = 14;
          if (!(descVal >= 0)) descVal = 4;
          var ascPx = Math.ceil(ascVal * scale) + pad;
          var descPx = Math.ceil(descVal * scale) + pad;
          var w = Math.max(1, leftPx + rightPx);
          var h = Math.max(1, ascPx + descPx);
          if (w * h > max_bytes) {
              w = Math.min(w, Math.floor(max_bytes / Math.max(1, h)));
              if (w < 1) return 0;
          }
          if (canvas.width < w || canvas.height < h) {
              canvas.width = Math.max(canvas.width, w);
              canvas.height = Math.max(canvas.height, h);
              // Resizing resets canvas context state.
              ctx.font = font;
              state.font = font;
              if ("letterSpacing" in ctx) ctx.letterSpacing = letter_spacing + "px";
              state.ls = letter_spacing;
          }
          ctx.setTransform(1, 0, 0, 1, 0, 0);
          ctx.clearRect(0, 0, w, h);
          ctx.setTransform(scale, 0, 0, scale, leftPx, ascPx);
          ctx.fillStyle = "#fff";
          ctx.textAlign = "left";
          ctx.textBaseline = "alphabetic";
          ctx.fillText(text, 0, 0);
          var data = ctx.getImageData(0, 0, w, h).data;
          var n = w * h;
          for (var i = 0; i < n; ++i) {
              HEAPU8[out_alpha + i] = data[(i << 2) + 3];
          }
          HEAP32[out_w >> 2] = w;
          HEAP32[out_h >> 2] = h;
          HEAPF32[out_ox >> 2] = -leftPx / scale;
          HEAPF32[out_oy >> 2] = -ascPx / scale;
          return 1;
      });

constexpr int32_t kAtlasSize = 1024;
constexpr int32_t kMaxAtlasPages = 8;
constexpr int32_t kAtlasPad = 1;
constexpr int32_t kRunScratchBytes = 1024 * 256;
constexpr std::size_t kMaxMeasureCache = 4096;

struct Utf8Text {
    std::string utf8;
    std::vector<uint32_t> codepoints;
    std::vector<std::size_t> byte_offsets; // size = codepoints.size() + 1

    void set(const char *text) {
        utf8 = text ? text : "";
        codepoints.clear();
        byte_offsets.clear();
        const std::size_t n = utf8.size();
        std::size_t i = 0;
        while (i < n) {
            byte_offsets.push_back(i);
            const uint8_t c = static_cast<uint8_t>(utf8[i]);
            uint32_t cp = c;
            std::size_t len = 1;
            if ((c & 0x80u) == 0) {
                cp = c;
            } else if ((c & 0xE0u) == 0xC0u && i + 1 < n) {
                cp = ((c & 0x1Fu) << 6) | (static_cast<uint8_t>(utf8[i + 1]) & 0x3Fu);
                len = 2;
            } else if ((c & 0xF0u) == 0xE0u && i + 2 < n) {
                cp = ((c & 0x0Fu) << 12) |
                     ((static_cast<uint8_t>(utf8[i + 1]) & 0x3Fu) << 6) |
                     (static_cast<uint8_t>(utf8[i + 2]) & 0x3Fu);
                len = 3;
            } else if ((c & 0xF8u) == 0xF0u && i + 3 < n) {
                cp = ((c & 0x07u) << 18) |
                     ((static_cast<uint8_t>(utf8[i + 1]) & 0x3Fu) << 12) |
                     ((static_cast<uint8_t>(utf8[i + 2]) & 0x3Fu) << 6) |
                     (static_cast<uint8_t>(utf8[i + 3]) & 0x3Fu);
                len = 4;
            }
            codepoints.push_back(cp);
            i += len;
        }
        byte_offsets.push_back(n);
    }

    int32_t count() const { return static_cast<int32_t>(codepoints.size()); }

    std::size_t byte_at(int32_t cp_index) const {
        if (cp_index <= 0) return 0;
        if (cp_index >= count()) return utf8.size();
        return byte_offsets[static_cast<std::size_t>(cp_index)];
    }
};

bool is_whitespace_cp(uint32_t cp) {
    return cp == ' ' || cp == '\t' || cp == '\n' || cp == '\r' || cp == 0x00A0u;
}

bool is_word_cp(uint32_t cp) {
    return (cp >= '0' && cp <= '9') || (cp >= 'A' && cp <= 'Z') || (cp >= 'a' && cp <= 'z') ||
           cp == '_' || cp >= 0x00C0u;
}

bool is_hard_break_cp(uint32_t cp) {
    return cp == '\n' || cp == '\r';
}

uint64_t mix64(uint64_t seed, uint64_t value) {
    return seed ^ (value + 0x9e3779b97f4a7c15ull + (seed << 6) + (seed >> 2));
}

nkui::AtlasTextureIdSequence &atlas_id_sequence() {
    static nkui::AtlasTextureIdSequence seq;
    return seq;
}

} // namespace

namespace nkui {

bool valid_glyph_color_ranges(const std::vector<GlyphColorRange> &ranges) {
    int32_t previous_end = 0;
    for (const auto &range : ranges) {
        if (range.start < previous_end || range.end <= range.start)
            return false;
        previous_end = range.end;
    }
    return true;
}

void apply_glyph_colors(PreparedGlyphs &glyphs, GlyphTint base,
                        const std::vector<GlyphColorRange> &ranges) {
    const auto paint = [](GlyphVertex &vertex, GlyphTint tint) {
        vertex.red = tint.red;
        vertex.green = tint.green;
        vertex.blue = tint.blue;
        vertex.alpha = tint.alpha;
    };
    for (auto &vertex : glyphs.vertices)
        paint(vertex, base);
    for (const auto &source : glyphs.source_ranges) {
        auto range = std::upper_bound(
            ranges.begin(), ranges.end(), source.start,
            [](int32_t offset, const GlyphColorRange &candidate) { return offset < candidate.start; });
        if (range == ranges.begin())
            continue;
        --range;
        if (source.start >= range->end)
            continue;
        for (uint32_t index = source.first_vertex;
             index < source.first_vertex + source.vertex_count; ++index)
            paint(glyphs.vertices[index], range->tint);
    }
}

struct FontCollection::State {
    uint64_t generation = 1;
    uint32_t load_count = 0;
    std::string default_family;
    std::string mono_family;
    std::string emoji_family;
    uint32_t next_font_id = 1;

    std::string css_font(FontFamily family, float font_size) const {
        char buf[32];
        std::snprintf(buf, sizeof(buf), "%.3fpx ", font_size);
        std::string out(buf);
        switch (family) {
        case FontFamily::Monospace:
            if (!mono_family.empty()) out += "\"" + mono_family + "\", ";
            out += "ui-monospace, SFMono-Regular, Menlo, Consolas, monospace";
            break;
        case FontFamily::Emoji:
            if (!emoji_family.empty()) out += "\"" + emoji_family + "\", ";
            out += "\"Apple Color Emoji\", \"Segoe UI Emoji\", \"Noto Color Emoji\", sans-serif";
            break;
        case FontFamily::Default:
        default:
            if (!default_family.empty()) out += "\"" + default_family + "\", ";
            out += "system-ui, -apple-system, BlinkMacSystemFont, \"Segoe UI\", Roboto, sans-serif";
            break;
        }
        return out;
    }
};

FontCollection::FontCollection() : state_(new State()) {}
FontCollection::~FontCollection() { delete state_; }
bool FontCollection::valid() const { return state_ != nullptr; }

bool FontCollection::add_font(const char *path, FontFamily family) {
    if (!state_ || !path) return false;
    ++state_->generation;
    ++state_->load_count;
    (void)family;
    return true;
}

bool FontCollection::add_font_from_shared_data(const char *name,
                                               const std::shared_ptr<std::vector<uint8_t>> &data,
                                               FontFamily family) {
    if (!state_ || !data || data->empty()) return false;
    (void)name;
    char fam[32];
    const int fam_len = std::snprintf(fam, sizeof(fam), "nkui_f_%u", state_->next_font_id++);
    nkui_canvas_register_font(fam, fam_len, data->data(), static_cast<int>(data->size()));
    switch (family) {
    case FontFamily::Monospace: state_->mono_family = fam; break;
    case FontFamily::Emoji: state_->emoji_family = fam; break;
    case FontFamily::Default:
    default: state_->default_family = fam; break;
    }
    ++state_->generation;
    ++state_->load_count;
    return true;
}

bool FontCollection::add_system_fallbacks() {
    if (!state_) return false;
    return true;
}

uint64_t FontCollection::generation() const {
    return state_ ? state_->generation + static_cast<uint64_t>(nkui_canvas_font_epoch()) : 0;
}
uint32_t FontCollection::font_load_count() const { return state_ ? state_->load_count : 0; }

namespace {

struct CachedMeasure {
    float width = 0.0f;
    float ascent = 12.0f;
    float descent = 4.0f;
};

struct AtlasPage {
    AtlasTextureId id;
    uint32_t generation = 1;
    uint64_t dirty_epoch = 0;
    std::shared_ptr<const void> owner;
    std::vector<uint8_t> pixels;
    int32_t cursor_x = 0;
    int32_t cursor_y = 0;
    int32_t shelf_h = 0;
    bool dirty = false;
    int32_t dirty_x0 = kAtlasSize;
    int32_t dirty_y0 = kAtlasSize;
    int32_t dirty_x1 = 0;
    int32_t dirty_y1 = 0;

    void init() {
        id = atlas_id_sequence().allocate();
        generation = 1;
        dirty_epoch = 1;
        owner = std::make_shared<int>(1);
        pixels.assign(static_cast<std::size_t>(kAtlasSize) * kAtlasSize, 0);
        reset_packer();
        dirty = true;
        dirty_x0 = 0;
        dirty_y0 = 0;
        dirty_x1 = kAtlasSize;
        dirty_y1 = kAtlasSize;
    }

    void reset_packer() {
        cursor_x = 1;
        cursor_y = 1;
        shelf_h = 0;
    }

    bool allocate(int32_t w, int32_t h, int32_t &out_x, int32_t &out_y) {
        if (w + 2 > kAtlasSize || h + 2 > kAtlasSize) return false;
        if (cursor_x + w + 1 > kAtlasSize) {
            cursor_x = 1;
            cursor_y += shelf_h + 1;
            shelf_h = 0;
        }
        if (cursor_y + h + 1 > kAtlasSize) return false;
        out_x = cursor_x;
        out_y = cursor_y;
        cursor_x += w + 1;
        if (h > shelf_h) shelf_h = h;
        return true;
    }

    void mark_dirty(int32_t x, int32_t y, int32_t w, int32_t h) {
        if (!dirty) {
            dirty = true;
            dirty_x0 = x;
            dirty_y0 = y;
            dirty_x1 = x + w;
            dirty_y1 = y + h;
        } else {
            dirty_x0 = std::min(dirty_x0, x);
            dirty_y0 = std::min(dirty_y0, y);
            dirty_x1 = std::max(dirty_x1, x + w);
            dirty_y1 = std::max(dirty_y1, y + h);
        }
        ++dirty_epoch;
    }
};

struct CachedRun {
    uint8_t page_index = 0;
    uint32_t generation = 0;
    int32_t x = 0;
    int32_t y = 0;
    int32_t w = 0;
    int32_t h = 0;
    float ox = 0.0f;
    float oy = 0.0f;
};

struct LineRecord {
    int32_t cp_start = 0;
    int32_t cp_end = 0;     // excluding trailing hard break
    int32_t cp_raw_end = 0; // including trailing hard break
    float x = 0.0f;
    float y = 0.0f;
    float width = 0.0f;
    float height = 0.0f;
    float baseline = 0.0f;
    float ascent = 0.0f;
    float descent = 0.0f;
};

struct RetainedLayout {
    TextLayoutId id = 0;
    uint64_t generation = 1;
    uint64_t font_generation = 0;
    uint64_t grid_revision = 0;
    TextLayoutOptions options{};
    float layout_width = 0.0f;
    Utf8Text text;
    std::vector<LineRecord> lines;
    std::vector<uint64_t> line_revisions;
    std::vector<float> grid_positions;
    TextLayoutResult result;
    uint32_t hold_count = 0;
    std::string cache_key;
    std::list<TextLayoutId>::iterator unheld_it;
    bool in_unheld = false;
};

} // namespace

struct TextEngine::State {
    std::shared_ptr<FontCollection> font_collection;
    TextLayoutMutability mutability = TextLayoutMutability::Editable;
    bool code_word_boundaries = false;
    bool resource_limited = false;
    TextLayoutId next_layout_id = 1;
    TextLayoutId active_id = 0;
    uint64_t next_line_revision = 1;
    uint64_t atlas_generation_key = 1;
    uint32_t layout_builds = 0;
    uint32_t scale_gen = 1;
    int32_t last_scale_key = 0;
    uint32_t observed_font_epoch = 0;
    TextEngineStats stats{};

    std::unordered_map<TextLayoutId, std::unique_ptr<RetainedLayout>> layouts;
    std::unordered_map<std::string, TextLayoutId> layout_by_key;
    std::list<TextLayoutId> unheld_lru;

    std::unordered_map<std::string, CachedMeasure> measure_cache;
    std::vector<AtlasPage> pages;
    std::unordered_map<std::string, CachedRun> run_cache;
    std::vector<uint8_t> scratch_alpha;
    std::unordered_map<uint64_t, std::weak_ptr<const PreparedGlyphs>> published_weak;
    std::vector<std::shared_ptr<const PreparedGlyphs>> published_recent;
    std::size_t published_recent_cursor = 0;

    State(std::shared_ptr<FontCollection> fonts, TextLayoutMutability mut)
        : font_collection(fonts ? std::move(fonts) : std::make_shared<FontCollection>()),
          mutability(mut),
          observed_font_epoch(nkui_canvas_font_epoch()),
          scratch_alpha(kRunScratchBytes, 0) {}

    void sync_font_epoch() {
        const uint32_t epoch = nkui_canvas_font_epoch();
        if (epoch == observed_font_epoch) return;
        observed_font_epoch = epoch;
        measure_cache.clear();
        run_cache.clear();
        for (auto &page : pages) {
            ++page.generation;
            std::fill(page.pixels.begin(), page.pixels.end(), 0);
            page.reset_packer();
            page.dirty = false;
            page.mark_dirty(0, 0, kAtlasSize, kAtlasSize);
        }
        ++atlas_generation_key;
    }

    CachedMeasure measure(const std::string &font_css, float letter_spacing, const char *utf8_ptr,
                          std::size_t utf8_len) {
        sync_font_epoch();
        std::string key;
        key.reserve(font_css.size() + utf8_len + 12);
        key.append(font_css);
        key.push_back('\0');
        const int32_t ls_key = static_cast<int32_t>(std::lround(letter_spacing * 64.0f));
        key.append(reinterpret_cast<const char *>(&ls_key), sizeof(ls_key));
        key.append(utf8_ptr, utf8_len);
        auto it = measure_cache.find(key);
        if (it != measure_cache.end()) return it->second;
        if (measure_cache.size() >= kMaxMeasureCache) measure_cache.clear();
        CachedMeasure m{};
        nkui_canvas_measure_run(font_css.c_str(), static_cast<int>(font_css.size()), letter_spacing,
                                utf8_ptr, static_cast<int>(utf8_len), &m.width, &m.ascent,
                                &m.descent);
        measure_cache.emplace(std::move(key), m);
        return m;
    }

    const CachedRun *rasterize_or_get(const std::string &font_css, float letter_spacing,
                                      const char *utf8_ptr, std::size_t utf8_len,
                                      TextRasterScale scale) {
        sync_font_epoch();
        if (utf8_len == 0) return nullptr;
        if (last_scale_key != scale.key) {
            last_scale_key = scale.key;
            ++scale_gen;
        }
        std::string key;
        key.reserve(font_css.size() + utf8_len + 16);
        key.append(font_css);
        key.push_back('\0');
        const int32_t ls_key = static_cast<int32_t>(std::lround(letter_spacing * 64.0f));
        key.append(reinterpret_cast<const char *>(&ls_key), sizeof(ls_key));
        key.append(reinterpret_cast<const char *>(&scale.key), sizeof(scale.key));
        key.append(utf8_ptr, utf8_len);
        auto found = run_cache.find(key);
        if (found != run_cache.end()) {
            const auto &run = found->second;
            if (run.page_index < pages.size() && pages[run.page_index].generation == run.generation)
                return &run;
            run_cache.erase(found);
        }

        ++stats.glyph_cache_misses;
        int w = 0, h = 0;
        float ox = 0.0f, oy = 0.0f;
        if (!nkui_canvas_rasterize_run(font_css.c_str(), static_cast<int>(font_css.size()),
                                       letter_spacing, utf8_ptr, static_cast<int>(utf8_len),
                                       scale.value, kAtlasPad, scratch_alpha.data(),
                                       static_cast<int>(scratch_alpha.size()), &w, &h, &ox, &oy))
            return nullptr;
        if (w <= 0 || h <= 0) return nullptr;

        int32_t px = 0, py = 0;
        int page_idx = -1;
        for (std::size_t i = 0; i < pages.size(); ++i) {
            if (pages[i].allocate(w, h, px, py)) {
                page_idx = static_cast<int>(i);
                break;
            }
        }
        if (page_idx < 0) {
            if (static_cast<int32_t>(pages.size()) < kMaxAtlasPages) {
                pages.emplace_back();
                pages.back().init();
                ++atlas_generation_key;
                page_idx = static_cast<int>(pages.size() - 1);
                if (!pages[page_idx].allocate(w, h, px, py)) return nullptr;
            } else {
                // Recycle page 0 with a new generation.
                page_idx = 0;
                auto &page = pages[0];
                ++page.generation;
                ++atlas_generation_key;
                std::fill(page.pixels.begin(), page.pixels.end(), 0);
                page.reset_packer();
                page.dirty = false;
                page.mark_dirty(0, 0, kAtlasSize, kAtlasSize);
                for (auto it = run_cache.begin(); it != run_cache.end();) {
                    if (it->second.page_index == 0) it = run_cache.erase(it);
                    else ++it;
                }
                if (!page.allocate(w, h, px, py)) return nullptr;
            }
        }

        auto &page = pages[static_cast<std::size_t>(page_idx)];
        for (int row = 0; row < h; ++row) {
            std::memcpy(page.pixels.data() + static_cast<std::size_t>(py + row) * kAtlasSize + px,
                        scratch_alpha.data() + static_cast<std::size_t>(row) * w,
                        static_cast<std::size_t>(w));
        }
        page.mark_dirty(px, py, w, h);
        ++stats.glyphs_rasterized;
        stats.atlas_pages = pages.size();
        stats.atlas_bytes = pages.size() * static_cast<uint64_t>(kAtlasSize) * kAtlasSize;

        CachedRun run{};
        run.page_index = static_cast<uint8_t>(page_idx);
        run.generation = page.generation;
        run.x = px;
        run.y = py;
        run.w = w;
        run.h = h;
        run.ox = ox;
        run.oy = oy;
        auto [it, _] = run_cache.emplace(std::move(key), run);
        return &it->second;
    }

    RetainedLayout *find_layout(TextLayoutId id) const {
        auto it = layouts.find(id);
        return it == layouts.end() ? nullptr : it->second.get();
    }

    RetainedLayout *active_layout() const { return active_id ? find_layout(active_id) : nullptr; }

    void touch_unheld(RetainedLayout &layout) {
        if (layout.hold_count > 0) {
            if (layout.in_unheld) {
                unheld_lru.erase(layout.unheld_it);
                layout.in_unheld = false;
            }
            return;
        }
        if (layout.in_unheld) unheld_lru.erase(layout.unheld_it);
        unheld_lru.push_back(layout.id);
        layout.unheld_it = std::prev(unheld_lru.end());
        layout.in_unheld = true;
    }

    void build_lines(RetainedLayout &layout) {
        layout.lines.clear();
        layout.line_revisions.clear();
        layout.result.lines.clear();

        const auto font_css = font_collection->state_->css_font(layout.options.family, layout.options.font_size);
        const float ls = layout.options.letter_spacing;
        const auto metrics_m = measure(font_css, ls, "M", 1);
        const float ascent = metrics_m.ascent;
        const float descent = metrics_m.descent;
        const float natural_h = std::max(1.0f, ascent + descent);
        const float line_h = layout.options.line_height > 0.0f ? layout.options.line_height : std::ceil(natural_h);
        const float baseline_off = ascent + (line_h - natural_h) * 0.5f;

        const bool wrap = layout.options.wrap != TextWrapMode::None &&
                          std::isfinite(layout.layout_width) && layout.layout_width > 0.0f;
        const float max_w = layout.layout_width;
        const auto &t = layout.text;
        const int32_t total = t.count();

        auto push_line = [&](int32_t s, int32_t e, int32_t raw_e, float w) {
            LineRecord rec{};
            rec.cp_start = s;
            rec.cp_end = e;
            rec.cp_raw_end = raw_e;
            rec.width = w;
            rec.height = line_h;
            rec.ascent = ascent;
            rec.descent = descent;
            rec.baseline = baseline_off;
            layout.lines.push_back(rec);
        };

        int32_t pos = 0;
        if (total == 0) {
            push_line(0, 0, 0, 0.0f);
        } else {
            while (pos < total) {
                int32_t para_end = pos;
                while (para_end < total && !is_hard_break_cp(t.codepoints[static_cast<std::size_t>(para_end)]))
                    ++para_end;
                int32_t next_pos = para_end;
                if (next_pos < total) {
                    if (t.codepoints[static_cast<std::size_t>(next_pos)] == '\r' &&
                        next_pos + 1 < total &&
                        t.codepoints[static_cast<std::size_t>(next_pos + 1)] == '\n')
                        next_pos += 2;
                    else
                        next_pos += 1;
                }

                if (para_end == pos) {
                    push_line(pos, pos, next_pos, 0.0f);
                } else {
                    int32_t line_start = pos;
                    while (line_start < para_end) {
                        const std::size_t b0 = t.byte_at(line_start);
                        const std::size_t b1 = t.byte_at(para_end);
                        const float full_w = measure(font_css, ls, t.utf8.data() + b0, b1 - b0).width;
                        if (!wrap || full_w <= max_w) {
                            push_line(line_start, para_end, next_pos, full_w);
                            line_start = para_end;
                            break;
                        }
                        // Binary search largest prefix <= max_w.
                        int32_t lo = line_start + 1, hi = para_end;
                        while (lo < hi) {
                            const int32_t mid = lo + ((hi - lo + 1) >> 1);
                            const std::size_t bm = t.byte_at(mid);
                            if (measure(font_css, ls, t.utf8.data() + b0, bm - b0).width <= max_w)
                                lo = mid;
                            else
                                hi = mid - 1;
                        }
                        int32_t break_at = lo;
                        if (layout.options.wrap == TextWrapMode::Word ||
                            layout.options.wrap == TextWrapMode::WordCharacter) {
                            int32_t ws = break_at;
                            while (ws > line_start && !is_whitespace_cp(t.codepoints[static_cast<std::size_t>(ws - 1)]))
                                --ws;
                            if (ws > line_start) break_at = ws;
                        }
                        int32_t vis_end = break_at;
                        while (vis_end > line_start && is_whitespace_cp(t.codepoints[static_cast<std::size_t>(vis_end - 1)]))
                            --vis_end;
                        const std::size_t bv = t.byte_at(vis_end);
                        const float lw = vis_end > line_start
                                             ? measure(font_css, ls, t.utf8.data() + b0, bv - b0).width
                                             : 0.0f;
                        push_line(line_start, vis_end, break_at == para_end ? next_pos : break_at, lw);
                        line_start = break_at;
                    }
                }
                pos = next_pos;
                if (pos == total && total > 0 && is_hard_break_cp(t.codepoints[static_cast<std::size_t>(total - 1)]))
                    push_line(total, total, total, 0.0f);
            }
        }

        float max_line_w = 0.0f;
        for (const auto &l : layout.lines) max_line_w = std::max(max_line_w, l.width);
        const float box_w = std::isfinite(layout.layout_width) && layout.layout_width > 0.0f
                                ? layout.layout_width
                                : max_line_w;

        float y = 0.0f;
        for (auto &l : layout.lines) {
            if (layout.options.alignment == TextAlignment::Center)
                l.x = (box_w - l.width) * 0.5f;
            else if (layout.options.alignment == TextAlignment::End)
                l.x = box_w - l.width;
            else
                l.x = 0.0f;
            l.y = y;
            y += l.height;
            layout.line_revisions.push_back(next_line_revision++);
            TextLayoutLine out_line{};
            out_line.text_offset = static_cast<std::size_t>(l.cp_start);
            out_line.text_length = static_cast<std::size_t>(l.cp_raw_end - l.cp_start);
            out_line.bounds = {l.x, l.y, l.width, l.height};
            layout.result.lines.push_back(out_line);
        }

        layout.result.id = layout.id;
        layout.result.bounds = {0.0f, 0.0f, max_line_w, y};
        layout.result.baseline = layout.lines.empty() ? 0.0f : layout.lines[0].baseline;
        layout.result.has_baseline = !layout.lines.empty();
    }
};

TextEngine::TextEngine() : TextEngine(nullptr, TextLayoutMutability::Editable) {}

TextEngine::TextEngine(std::shared_ptr<FontCollection> fonts, TextLayoutMutability mutability)
    : state_(new State(std::move(fonts), mutability)) {}

TextEngine::~TextEngine() { delete state_; }

bool TextEngine::valid() const { return state_ != nullptr && state_->font_collection && state_->font_collection->valid(); }
bool TextEngine::resource_limited() const { return state_ ? state_->resource_limited : false; }
TextLayoutMutability TextEngine::layout_mutability() const { return state_ ? state_->mutability : TextLayoutMutability::Editable; }
uint64_t TextEngine::atlas_generation_key() const { return state_ ? state_->atlas_generation_key : 0; }

bool TextEngine::add_font(const char *path, FontFamily family) {
    return valid() && state_->font_collection->add_font(path, family);
}

bool TextEngine::add_font_from_data(const char *name, const void *data, std::size_t bytes,
                                    FontFamily family) {
    if (!valid() || !data || bytes == 0) return false;
    auto shared = std::make_shared<std::vector<uint8_t>>(
        static_cast<const uint8_t *>(data), static_cast<const uint8_t *>(data) + bytes);
    return state_->font_collection->add_font_from_shared_data(name, shared, family);
}

bool TextEngine::add_font_from_shared_data(const char *name,
                                           const std::shared_ptr<std::vector<uint8_t>> &data,
                                           FontFamily family) {
    return valid() && state_->font_collection->add_font_from_shared_data(name, data, family);
}

bool TextEngine::add_system_fallbacks() {
    return valid() && state_->font_collection->add_system_fallbacks();
}

bool TextEngine::measure_intrinsic_utf8(const char *text, const TextLayoutOptions &options,
                                        TextIntrinsicMetrics *result) {
    if (!valid() || !result || !std::isfinite(options.font_size) || options.font_size <= 0.0f)
        return false;
    const auto font_css = state_->font_collection->state_->css_font(options.family, options.font_size);
    const char *s = text ? text : "";
    const std::size_t n = std::strlen(s);
    const auto m_ref = state_->measure(font_css, options.letter_spacing, "M", 1);
    const float natural_h = std::max(1.0f, m_ref.ascent + m_ref.descent);
    const float line_h = options.line_height > 0.0f ? options.line_height : std::ceil(natural_h);
    const float baseline_off = m_ref.ascent + (line_h - natural_h) * 0.5f;

    float max_w = 0.0f;
    float last_w = 0.0f;
    int lines = 0;
    std::size_t pos = 0;
    while (pos <= n) {
        std::size_t end = pos;
        while (end < n && s[end] != '\n' && s[end] != '\r') ++end;
        const float w = end > pos ? state_->measure(font_css, options.letter_spacing, s + pos, end - pos).width : 0.0f;
        max_w = std::max(max_w, w);
        last_w = w;
        ++lines;
        if (end >= n) break;
        pos = (s[end] == '\r' && end + 1 < n && s[end + 1] == '\n') ? end + 2 : end + 1;
    }
    result->bounds = {0.0f, 0.0f, max_w, line_h * static_cast<float>(lines)};
    result->advance_x = last_w;
    result->baseline = baseline_off;
    result->has_baseline = true;
    return true;
}

bool TextEngine::layout_utf8(const char *text, float width, float font_size) {
    TextLayoutOptions opts{};
    opts.font_size = font_size;
    return layout_utf8(text, width, opts, nullptr);
}

bool TextEngine::layout_utf8(const char *text, float width, const TextLayoutOptions &options) {
    return layout_utf8(text, width, options, nullptr);
}

bool TextEngine::layout_utf8(const char *text, float width, const TextLayoutOptions &options,
                             TextLayoutResult *result) {
    if (!valid() || !std::isfinite(options.font_size) || options.font_size <= 0.0f)
        return false;
    const char *s = text ? text : "";
    const uint64_t fgen = state_->font_collection->generation();

    std::string key;
    if (state_->mutability == TextLayoutMutability::Immutable) {
        const float w_key = std::isfinite(width) ? width : -1.0f;
        key.reserve(std::strlen(s) + 48);
        key.append(reinterpret_cast<const char *>(&fgen), sizeof(fgen));
        key.append(reinterpret_cast<const char *>(&w_key), sizeof(w_key));
        key.append(reinterpret_cast<const char *>(&options.font_size), sizeof(options.font_size));
        key.append(reinterpret_cast<const char *>(&options.letter_spacing), sizeof(options.letter_spacing));
        key.append(reinterpret_cast<const char *>(&options.line_height), sizeof(options.line_height));
        const uint32_t packed = static_cast<uint32_t>(options.family) |
                                (static_cast<uint32_t>(options.wrap) << 4) |
                                (static_cast<uint32_t>(options.alignment) << 8) |
                                (static_cast<uint32_t>(options.direction) << 12);
        key.append(reinterpret_cast<const char *>(&packed), sizeof(packed));
        key.append(s);
        auto hit = state_->layout_by_key.find(key);
        if (hit != state_->layout_by_key.end()) {
            if (auto *existing = state_->find_layout(hit->second)) {
                ++state_->stats.text_layout_cache_hits;
                state_->active_id = existing->id;
                state_->touch_unheld(*existing);
                if (result) *result = existing->result;
                return true;
            }
            state_->layout_by_key.erase(hit);
        }
    }

    ++state_->stats.text_layout_cache_misses;
    ++state_->layout_builds;
    auto layout = std::make_unique<RetainedLayout>();
    layout->id = state_->next_layout_id++;
    layout->generation = 1;
    layout->font_generation = fgen;
    layout->options = options;
    layout->layout_width = width;
    layout->text.set(s);
    layout->cache_key = key;
    state_->build_lines(*layout);

    const TextLayoutId id = layout->id;
    auto *raw = layout.get();
    state_->layouts.emplace(id, std::move(layout));
    if (!key.empty()) state_->layout_by_key[key] = id;
    state_->active_id = id;
    state_->touch_unheld(*raw);
    if (result) *result = raw->result;
    return true;
}

bool TextEngine::edit_utf8(int32_t start, int32_t end, const char *replacement,
                           TextLayoutResult *result) {
    if (!valid() || state_->mutability == TextLayoutMutability::Immutable) return false;
    auto *layout = state_->active_layout();
    if (!layout) return false;
    const int32_t count = layout->text.count();
    const int32_t s = std::clamp(start, 0, count);
    const int32_t e = std::clamp(end, s, count);
    const std::size_t b0 = layout->text.byte_at(s);
    const std::size_t b1 = layout->text.byte_at(e);
    std::string updated;
    updated.reserve(layout->text.utf8.size() - (b1 - b0) + (replacement ? std::strlen(replacement) : 0));
    updated.append(layout->text.utf8, 0, b0);
    if (replacement) updated.append(replacement);
    updated.append(layout->text.utf8, b1, std::string::npos);
    layout->text.set(updated.c_str());
    layout->grid_positions.clear();
    ++layout->generation;
    state_->build_lines(*layout);
    ++state_->stats.edit_layout_fallbacks;
    if (result) *result = layout->result;
    return true;
}

void TextEngine::retain_layout(TextLayoutId id) {
    if (!state_) return;
    if (auto *layout = state_->find_layout(id)) {
        ++layout->hold_count;
        state_->touch_unheld(*layout);
    }
}

void TextEngine::release_layout(TextLayoutId id) {
    if (!state_) return;
    if (auto *layout = state_->find_layout(id)) {
        if (layout->hold_count > 0) --layout->hold_count;
        state_->touch_unheld(*layout);
    }
}

void TextEngine::trim_layout_cache(std::size_t max_unheld) {
    if (!state_) return;
    const uint64_t fgen = state_->font_collection->generation();
    for (auto it = state_->unheld_lru.begin(); it != state_->unheld_lru.end();) {
        const TextLayoutId id = *it;
        auto *layout = state_->find_layout(id);
        if (!layout) {
            it = state_->unheld_lru.erase(it);
            continue;
        }
        if (id != state_->active_id && (layout->font_generation != fgen || state_->unheld_lru.size() > max_unheld)) {
            it = state_->unheld_lru.erase(it);
            if (!layout->cache_key.empty()) state_->layout_by_key.erase(layout->cache_key);
            state_->layouts.erase(id);
        } else {
            ++it;
        }
    }
}

bool TextEngine::has_layout(TextLayoutId id) const { return state_ && state_->find_layout(id) != nullptr; }

bool TextEngine::prepare_glyph_atlas(TextLayoutId id, int32_t line_index, float pixel_scale, GlyphMode mode) {
    PreparedGlyphs tmp;
    const auto *layout = state_ ? state_->find_layout(id) : nullptr;
    if (!layout) return false;
    if (line_index < 0)
        return prepare_glyphs_internal(id, 0.0f, 0.0f, pixel_scale, mode, tmp, 0,
                                       static_cast<int32_t>(layout->lines.size()), 0.0f, 0.0f);
    return prepare_glyphs_for_line(id, static_cast<uint32_t>(line_index), 0.0f, 0.0f, pixel_scale, mode, tmp);
}

bool TextEngine::prepare_glyphs(float origin_x, float origin_y, float pixel_scale, GlyphMode mode,
                                PreparedGlyphs &output) {
    const auto *layout = state_ ? state_->active_layout() : nullptr;
    if (!layout) return false;
    return prepare_glyphs_internal(layout->id, origin_x, origin_y, pixel_scale, mode, output, 0,
                                   static_cast<int32_t>(layout->lines.size()), 0.0f, 0.0f);
}

std::pair<uint32_t, uint32_t> TextEngine::visible_lines(float min_y, float max_y) const {
    const auto *layout = state_ ? state_->active_layout() : nullptr;
    if (!layout || layout->lines.empty()) return {0, 0};
    uint32_t first = static_cast<uint32_t>(layout->lines.size());
    uint32_t end = 0;
    for (uint32_t i = 0; i < layout->lines.size(); ++i) {
        const auto &l = layout->lines[i];
        if (l.y + l.height >= min_y && l.y <= max_y) {
            if (first > i) first = i;
            end = i + 1;
        }
    }
    return first < end ? std::make_pair(first, end) : std::make_pair(0u, 0u);
}

TextRect TextEngine::line_bounds(uint32_t index) const {
    const auto *layout = state_ ? state_->active_layout() : nullptr;
    if (!layout || index >= layout->lines.size()) return {};
    const auto &l = layout->lines[index];
    return {l.x, l.y, l.width, l.height};
}

std::vector<TextRect> TextEngine::line_rects(int32_t start, int32_t end, float min_y, float max_y) const {
    std::vector<TextRect> rects;
    const auto *layout = state_ ? state_->active_layout() : nullptr;
    if (!layout) return rects;
    for (const auto &l : layout->lines) {
        if (l.y + l.height < min_y || l.y > max_y) continue;
        if (l.cp_raw_end < start || l.cp_start > end) continue;
        rects.push_back({l.x, l.y, l.width, l.height});
    }
    return rects;
}

bool TextEngine::prepare_glyphs_for_lines(uint32_t first, uint32_t end, float origin_x, float origin_y,
                                          float pixel_scale, GlyphMode mode, PreparedGlyphs &output) {
    const auto *layout = state_ ? state_->active_layout() : nullptr;
    if (!layout || first > end || end > layout->lines.size()) return false;
    return prepare_glyphs_internal(layout->id, origin_x, origin_y, pixel_scale, mode, output,
                                   static_cast<int32_t>(first), static_cast<int32_t>(end), 0.0f, 0.0f,
                                   static_cast<int32_t>(first), static_cast<int32_t>(end));
}

bool TextEngine::prepare_glyphs_for_line(uint32_t line_index, float origin_x, float origin_y,
                                         float pixel_scale, GlyphMode mode, PreparedGlyphs &output) {
    const auto *layout = state_ ? state_->active_layout() : nullptr;
    if (!layout) return false;
    return prepare_glyphs_for_line(layout->id, line_index, origin_x, origin_y, pixel_scale, mode, output);
}

bool TextEngine::prepare_glyphs_for_line(TextLayoutId id, uint32_t line_index, float origin_x,
                                         float origin_y, float pixel_scale, GlyphMode mode,
                                         PreparedGlyphs &output, GlyphPreparation preparation,
                                         GlyphWindow window) {
    const auto *layout = state_ ? state_->find_layout(id) : nullptr;
    if (!layout || line_index >= layout->lines.size()) return false;
    return prepare_glyphs_internal(id, origin_x, origin_y, pixel_scale, mode, output,
                                   static_cast<int32_t>(line_index),
                                   static_cast<int32_t>(line_index + 1), 0.0f, 0.0f,
                                   static_cast<int32_t>(line_index), -1, preparation, window);
}

std::shared_ptr<const PreparedGlyphs> TextEngine::published_glyphs(
    TextLayoutId id, float origin_x, float origin_y, float pixel_scale, GlyphMode mode,
    GlyphTint tint, const std::vector<GlyphColorRange> &ranges, GlyphPreparation preparation) {
    return publish_glyphs(id, -1, origin_x, origin_y, pixel_scale, mode, tint, ranges, -1, preparation);
}

std::shared_ptr<const PreparedGlyphs> TextEngine::published_glyphs_for_lines(
    TextLayoutId id, uint32_t first, uint32_t end, float origin_x, float origin_y,
    float pixel_scale, GlyphMode mode, GlyphTint tint, const std::vector<GlyphColorRange> &ranges) {
    return publish_glyphs(id, static_cast<int32_t>(first), origin_x, origin_y, pixel_scale, mode,
                          tint, ranges, static_cast<int32_t>(end));
}

std::shared_ptr<const PreparedGlyphs> TextEngine::published_glyphs_for_line(
    TextLayoutId id, uint32_t line_index, float origin_x, float origin_y, float pixel_scale,
    GlyphMode mode, GlyphTint tint, const std::vector<GlyphColorRange> &ranges,
    GlyphPreparation preparation, GlyphWindow window) {
    return publish_glyphs(id, static_cast<int32_t>(line_index), origin_x, origin_y, pixel_scale,
                          mode, tint, ranges, -1, preparation, window);
}

std::shared_ptr<const PreparedGlyphs> TextEngine::publish_glyphs(
    TextLayoutId id, int32_t line_index, float origin_x, float origin_y, float pixel_scale,
    GlyphMode mode, GlyphTint tint, const std::vector<GlyphColorRange> &ranges, int32_t end_line,
    GlyphPreparation preparation, GlyphWindow window) {
    if (!valid()) return {};
    const auto *layout = state_->find_layout(id);
    const auto raster_scale = text_raster_scale(pixel_scale);
    if (!layout || raster_scale.key <= 0 || !valid_glyph_color_ranges(ranges)) return {};

    const int32_t first = line_index < 0 ? 0 : line_index;
    const int32_t last = line_index < 0 ? static_cast<int32_t>(layout->lines.size())
                                        : (end_line < 0 ? line_index + 1 : end_line);
    if (first < 0 || last < first || last > static_cast<int32_t>(layout->lines.size())) return {};

    uint64_t key = mix64(0, static_cast<uint64_t>(id));
    key = mix64(key, layout->generation);
    key = mix64(key, state_->font_collection->generation());
    key = mix64(key, state_->atlas_generation_key);
    key = mix64(key, static_cast<uint64_t>(raster_scale.key));
    key = mix64(key, static_cast<uint64_t>(first));
    key = mix64(key, static_cast<uint64_t>(last));
    uint32_t ox_bits = 0, oy_bits = 0;
    std::memcpy(&ox_bits, &origin_x, 4);
    std::memcpy(&oy_bits, &origin_y, 4);
    key = mix64(key, ox_bits);
    key = mix64(key, oy_bits);
    key = mix64(key, (uint64_t(tint.red) << 24) | (uint64_t(tint.green) << 16) |
                         (uint64_t(tint.blue) << 8) | uint64_t(tint.alpha));
    for (const auto &r : ranges) {
        key = mix64(key, static_cast<uint64_t>(r.start));
        key = mix64(key, static_cast<uint64_t>(r.end));
        key = mix64(key, (uint64_t(r.tint.red) << 24) | (uint64_t(r.tint.green) << 16) |
                             (uint64_t(r.tint.blue) << 8) | uint64_t(r.tint.alpha));
    }

    auto cached = state_->published_weak.find(key);
    if (cached != state_->published_weak.end()) {
        if (auto locked = cached->second.lock()) {
            if (prepared_glyphs_current(*locked)) return locked;
        }
    }

    auto snapshot = std::make_shared<PreparedGlyphs>();
    snapshot->origin_x = origin_x;
    snapshot->origin_y = origin_y;
    snapshot->pixel_scale = raster_scale.value;
    snapshot->mode = GlyphMode::Alpha;
    snapshot->layout_id = id;
    snapshot->layout_generation = layout->generation;
    snapshot->grid_revision = layout->grid_revision;
    snapshot->first_line = line_index;
    snapshot->end_line = end_line;
    if (line_index >= 0 && end_line < 0 && static_cast<std::size_t>(line_index) < layout->line_revisions.size())
        snapshot->line_revision = layout->line_revisions[static_cast<std::size_t>(line_index)];

    const auto font_css = state_->font_collection->state_->css_font(layout->options.family, layout->options.font_size);
    const float ls = layout->options.letter_spacing;
    const auto &t = layout->text;

    auto emit_segment = [&](int32_t seg_start, int32_t seg_end, float run_x, float baseline_y) {
        if (seg_end <= seg_start) return;
        const std::size_t b0 = t.byte_at(seg_start);
        const std::size_t b1 = t.byte_at(seg_end);
        const auto *run = state_->rasterize_or_get(font_css, ls, t.utf8.data() + b0, b1 - b0, raster_scale);
        if (!run) return;
        const auto &page = state_->pages[run->page_index];
        const uint32_t v0 = static_cast<uint32_t>(snapshot->vertices.size());
        const uint32_t i0 = static_cast<uint32_t>(snapshot->indices.size());
        const float x0 = origin_x + run_x + run->ox;
        const float y0 = origin_y + baseline_y + run->oy;
        const float x1 = x0 + static_cast<float>(run->w) / raster_scale.value;
        const float y1 = y0 + static_cast<float>(run->h) / raster_scale.value;
        const float inv = 1.0f / static_cast<float>(kAtlasSize);
        const float u0 = static_cast<float>(run->x) * inv;
        const float v_top = static_cast<float>(run->y) * inv;
        const float u1 = static_cast<float>(run->x + run->w) * inv;
        const float v_bot = static_cast<float>(run->y + run->h) * inv;

        snapshot->vertices.push_back({x0, y0, u0, v_top, 255, 255, 255, 255});
        snapshot->vertices.push_back({x1, y0, u1, v_top, 255, 255, 255, 255});
        snapshot->vertices.push_back({x1, y1, u1, v_bot, 255, 255, 255, 255});
        snapshot->vertices.push_back({x0, y1, u0, v_bot, 255, 255, 255, 255});
        snapshot->indices.push_back(v0 + 0);
        snapshot->indices.push_back(v0 + 1);
        snapshot->indices.push_back(v0 + 2);
        snapshot->indices.push_back(v0 + 0);
        snapshot->indices.push_back(v0 + 2);
        snapshot->indices.push_back(v0 + 3);
        snapshot->source_ranges.push_back({v0, 4, seg_start, seg_end});

        if (!snapshot->batches.empty() &&
            snapshot->batches.back().atlas.value == page.id.value &&
            snapshot->batches.back().atlas_generation == page.generation &&
            snapshot->batches.back().mode == GlyphMode::Alpha) {
            snapshot->batches.back().vertex_count += 4;
            snapshot->batches.back().index_count += 6;
        } else {
            snapshot->batches.push_back({page.id, page.generation, GlyphMode::Alpha, v0, 4, i0, 6});
        }
    };

    for (int32_t li = first; li < last; ++li) {
        const auto &line = layout->lines[static_cast<std::size_t>(li)];
        if (line.cp_end <= line.cp_start) continue;
        const float by = line.y + line.baseline;
        if (ranges.empty()) {
            emit_segment(line.cp_start, line.cp_end, line.x, by);
        } else {
            // Split line at any overlapping GlyphColorRange boundaries so HighlightedText works per-run.
            std::vector<int32_t> cuts;
            cuts.push_back(line.cp_start);
            for (const auto &r : ranges) {
                if (r.start > line.cp_start && r.start < line.cp_end) cuts.push_back(r.start);
                if (r.end > line.cp_start && r.end < line.cp_end) cuts.push_back(r.end);
            }
            cuts.push_back(line.cp_end);
            std::sort(cuts.begin(), cuts.end());
            cuts.erase(std::unique(cuts.begin(), cuts.end()), cuts.end());
            const std::size_t line_b0 = t.byte_at(line.cp_start);
            for (std::size_t ci = 0; ci + 1 < cuts.size(); ++ci) {
                const int32_t s = cuts[ci], e = cuts[ci + 1];
                const std::size_t sb = t.byte_at(s);
                const float prefix_w = s > line.cp_start
                                           ? state_->measure(font_css, ls, t.utf8.data() + line_b0, sb - line_b0).width
                                           : 0.0f;
                emit_segment(s, e, line.x + prefix_w, by);
            }
        }
    }

    (void)mode;
    (void)preparation;
    (void)window;
    apply_glyph_colors(*snapshot, tint, ranges);
    snapshot->publication_key = key;
    ++state_->stats.prepared_batch_count;

    if (state_->published_weak.size() > 1024) {
        for (auto it = state_->published_weak.begin(); it != state_->published_weak.end();) {
            if (it->second.expired()) it = state_->published_weak.erase(it);
            else ++it;
        }
    }
    state_->published_weak[key] = snapshot;
    if (state_->published_recent.size() < 256)
        state_->published_recent.push_back(snapshot);
    else {
        state_->published_recent[state_->published_recent_cursor] = snapshot;
        state_->published_recent_cursor = (state_->published_recent_cursor + 1) & 255;
    }
    return snapshot;
}

bool TextEngine::prepare_glyphs_internal(TextLayoutId id, float origin_x, float origin_y,
                                         float pixel_scale, GlyphMode mode, PreparedGlyphs &output,
                                         int32_t line_start, int32_t line_end, float, float,
                                         int32_t line_index, int32_t end_line,
                                         GlyphPreparation preparation, GlyphWindow window) {
    auto snap = publish_glyphs(id, line_index < 0 ? line_start : line_index, origin_x, origin_y,
                               pixel_scale, mode, {}, {},
                               line_index < 0 ? line_end : end_line, preparation, window);
    if (!snap) return false;
    output = *snap;
    return true;
}

bool TextEngine::prepared_glyphs_current(const PreparedGlyphs &glyphs) const {
    if (!state_) return false;
    const auto *layout = state_->find_layout(glyphs.layout_id);
    if (!layout || layout->generation != glyphs.layout_generation) return false;
    for (const auto &batch : glyphs.batches) {
        bool ok = false;
        for (const auto &page : state_->pages) {
            if (page.id.value == batch.atlas.value && page.generation == batch.atlas_generation) {
                ok = true;
                break;
            }
        }
        if (!ok) return false;
    }
    return true;
}

bool TextEngine::set_grid_positions(const std::vector<float> &positions, bool *changed) {
    auto *layout = state_ ? state_->active_layout() : nullptr;
    if (!layout) return false;
    const bool diff = layout->grid_positions != positions;
    if (diff) {
        layout->grid_positions = positions;
        ++layout->grid_revision;
    }
    if (changed) *changed = diff;
    return true;
}

int32_t TextEngine::text_count() const {
    const auto *layout = state_ ? state_->active_layout() : nullptr;
    return layout ? layout->text.count() : 0;
}

TextRect TextEngine::bounds() const {
    const auto *layout = state_ ? state_->active_layout() : nullptr;
    return layout ? layout->result.bounds : TextRect{};
}

TextPosition TextEngine::hit_test(float x, float y) const {
    const auto *layout = state_ ? state_->active_layout() : nullptr;
    if (!layout || layout->lines.empty()) return {};
    std::size_t li = 0;
    for (std::size_t i = 0; i < layout->lines.size(); ++i) {
        li = i;
        if (y < layout->lines[i].y + layout->lines[i].height) break;
    }
    const auto &line = layout->lines[li];
    if (line.cp_end <= line.cp_start) return {line.cp_start, 0};
    const auto font_css = state_->font_collection->state_->css_font(layout->options.family, layout->options.font_size);
    const float ls = layout->options.letter_spacing;
    const std::size_t b0 = layout->text.byte_at(line.cp_start);
    const float local_x = x - line.x;
    if (local_x <= 0.0f) return {line.cp_start, 0};
    float prev_w = 0.0f;
    for (int32_t cp = line.cp_start + 1; cp <= line.cp_end; ++cp) {
        const std::size_t bc = layout->text.byte_at(cp);
        const float w = state_->measure(font_css, ls, layout->text.utf8.data() + b0, bc - b0).width;
        if (local_x < (prev_w + w) * 0.5f) return {cp - 1, 0};
        prev_w = w;
    }
    return {line.cp_end, 0};
}

int32_t TextEngine::offset_from_position(TextPosition position) const {
    return std::clamp(position.offset, 0, text_count());
}

TextCaret TextEngine::caret(TextPosition position) const {
    const auto *layout = state_ ? state_->active_layout() : nullptr;
    if (!layout || layout->lines.empty()) return {};
    const int32_t offset = std::clamp(position.offset, 0, layout->text.count());
    const LineRecord *target = &layout->lines.back();
    for (const auto &l : layout->lines) {
        if (offset >= l.cp_start && offset <= l.cp_end) {
            target = &l;
            break;
        }
    }
    float x = target->x;
    if (!layout->grid_positions.empty() && static_cast<std::size_t>(offset) < layout->grid_positions.size()) {
        x = layout->grid_positions[static_cast<std::size_t>(offset)];
    } else if (offset > target->cp_start) {
        const auto font_css = state_->font_collection->state_->css_font(layout->options.family, layout->options.font_size);
        const std::size_t b0 = layout->text.byte_at(target->cp_start);
        const std::size_t b1 = layout->text.byte_at(offset);
        x += state_->measure(font_css, layout->options.letter_spacing, layout->text.utf8.data() + b0, b1 - b0).width;
    }
    return {x, target->y + target->baseline, -target->ascent, target->descent, 0.0f, 0};
}

void TextEngine::set_code_word_boundaries(bool enabled) {
    if (state_) state_->code_word_boundaries = enabled;
}

TextPosition TextEngine::word_start(TextPosition position) const {
    auto r = word_range_at(position.offset);
    return {r.start, 0};
}

TextPosition TextEngine::word_end(TextPosition position) const {
    auto r = word_range_at(position.offset);
    return {r.end, 0};
}

int32_t TextEngine::next_grapheme(int32_t offset) const {
    const auto *layout = state_ ? state_->active_layout() : nullptr;
    if (!layout) return 0;
    const int32_t n = layout->text.count();
    const int32_t clamped = std::clamp(offset, 0, n);
    if (clamped >= n) return n;
    const int next = nkui_canvas_grapheme_step(layout->text.utf8.data(),
                                               static_cast<int>(layout->text.utf8.size()), clamped, 1);
    return next >= 0 ? std::clamp(next, 0, n) : std::min(n, clamped + 1);
}

int32_t TextEngine::previous_grapheme(int32_t offset) const {
    const auto *layout = state_ ? state_->active_layout() : nullptr;
    if (!layout) return 0;
    const int32_t n = layout->text.count();
    const int32_t clamped = std::clamp(offset, 0, n);
    if (clamped <= 0) return 0;
    const int prev = nkui_canvas_grapheme_step(layout->text.utf8.data(),
                                               static_cast<int>(layout->text.utf8.size()), clamped, -1);
    return prev >= 0 ? std::clamp(prev, 0, n) : std::max(0, clamped - 1);
}

int32_t TextEngine::align_grapheme(int32_t offset) const {
    const auto *layout = state_ ? state_->active_layout() : nullptr;
    if (!layout) return 0;
    const int32_t n = layout->text.count();
    const int32_t clamped = std::clamp(offset, 0, n);
    if (clamped <= 0 || clamped >= n) return clamped;
    const int aligned = nkui_canvas_grapheme_step(layout->text.utf8.data(),
                                                  static_cast<int>(layout->text.utf8.size()), clamped, 0);
    return aligned >= 0 ? std::clamp(aligned, 0, n) : clamped;
}

TextRange TextEngine::word_range_at(int32_t offset) const {
    const auto *layout = state_ ? state_->active_layout() : nullptr;
    if (!layout) return {0, 0};
    const int32_t n = layout->text.count();
    if (n == 0) return {0, 0};
    const int32_t p = std::clamp(offset, 0, n - 1);
    if (!state_->code_word_boundaries) {
        int s = 0, e = 0;
        if (nkui_canvas_word_range(layout->text.utf8.data(),
                                   static_cast<int>(layout->text.utf8.size()), p, &s, &e))
            return {std::clamp(s, 0, n), std::clamp(e, 0, n)};
    }
    const bool word = is_word_cp(layout->text.codepoints[static_cast<std::size_t>(p)]);
    int32_t s = p, e = p + 1;
    while (s > 0 && is_word_cp(layout->text.codepoints[static_cast<std::size_t>(s - 1)]) == word) --s;
    while (e < n && is_word_cp(layout->text.codepoints[static_cast<std::size_t>(e)]) == word) ++e;
    return {s, e};
}

TextRange TextEngine::line_range_at(int32_t offset) const {
    const auto *layout = state_ ? state_->active_layout() : nullptr;
    if (!layout || layout->lines.empty()) return {0, 0};
    const int32_t p = std::clamp(offset, 0, layout->text.count());
    for (const auto &l : layout->lines) {
        if (p >= l.cp_start && p <= l.cp_end) return {l.cp_start, l.cp_end};
    }
    const auto &last = layout->lines.back();
    return {last.cp_start, last.cp_end};
}

int32_t TextEngine::move_word(int32_t offset, int32_t direction, bool) const {
    const auto *layout = state_ ? state_->active_layout() : nullptr;
    if (!layout) return 0;
    const int32_t n = layout->text.count();
    int32_t p = std::clamp(offset, 0, n);
    if (direction > 0) {
        while (p < n && is_whitespace_cp(layout->text.codepoints[static_cast<std::size_t>(p)])) ++p;
        while (p < n && is_word_cp(layout->text.codepoints[static_cast<std::size_t>(p)])) ++p;
    } else if (direction < 0) {
        while (p > 0 && is_whitespace_cp(layout->text.codepoints[static_cast<std::size_t>(p - 1)])) --p;
        while (p > 0 && is_word_cp(layout->text.codepoints[static_cast<std::size_t>(p - 1)])) --p;
    }
    return p;
}

int32_t TextEngine::move_paragraph(int32_t offset, int32_t direction, bool) const {
    const auto *layout = state_ ? state_->active_layout() : nullptr;
    if (!layout) return 0;
    const int32_t n = layout->text.count();
    int32_t p = std::clamp(offset, 0, n);
    if (direction > 0) {
        while (p < n && !is_hard_break_cp(layout->text.codepoints[static_cast<std::size_t>(p)])) ++p;
        if (p < n) ++p;
    } else if (direction < 0) {
        if (p > 0) --p;
        while (p > 0 && !is_hard_break_cp(layout->text.codepoints[static_cast<std::size_t>(p - 1)])) --p;
    }
    return p;
}

std::vector<TextRect> TextEngine::selection_rects(TextPosition start, TextPosition end) const {
    std::vector<TextRect> out;
    const auto *layout = state_ ? state_->active_layout() : nullptr;
    if (!layout) return out;
    int32_t a = std::clamp(start.offset, 0, layout->text.count());
    int32_t b = std::clamp(end.offset, 0, layout->text.count());
    if (a > b) std::swap(a, b);
    if (a == b) return out;
    const auto font_css = state_->font_collection->state_->css_font(layout->options.family, layout->options.font_size);
    const float ls = layout->options.letter_spacing;
    for (const auto &l : layout->lines) {
        const int32_t s = std::max(a, l.cp_start);
        const int32_t e = std::min(b, l.cp_end);
        if (e < s || (e == s && b <= l.cp_end)) continue;
        const std::size_t lb0 = layout->text.byte_at(l.cp_start);
        const std::size_t sb = layout->text.byte_at(s);
        const std::size_t eb = layout->text.byte_at(e);
        const float x0 = l.x + (s > l.cp_start ? state_->measure(font_css, ls, layout->text.utf8.data() + lb0, sb - lb0).width : 0.0f);
        const float x1 = l.x + (e > l.cp_start ? state_->measure(font_css, ls, layout->text.utf8.data() + lb0, eb - lb0).width : 0.0f);
        out.push_back({x0, l.y, std::max(0.0f, x1 - x0), l.height});
    }
    return out;
}

uint64_t TextEngine::font_collection_generation() const {
    return state_ && state_->font_collection ? state_->font_collection->generation() : 0;
}

uint64_t TextEngine::layout_generation() const {
    const auto *layout = state_ ? state_->active_layout() : nullptr;
    return layout ? layout->generation : 0;
}

TextLayoutId TextEngine::active_layout_id() const { return state_ ? state_->active_id : 0; }
uint32_t TextEngine::layout_build_count() const { return state_ ? state_->layout_builds : 0; }
uint32_t TextEngine::atlas_texture_count() const { return state_ ? static_cast<uint32_t>(state_->pages.size()) : 0; }
uint32_t TextEngine::scale_generation() const { return state_ ? state_->scale_gen : 0; }
TextEngineStats TextEngine::stats() const { return state_ ? state_->stats : TextEngineStats{}; }

std::vector<AtlasUpload> TextEngine::pending_atlas_uploads() const { return atlas_uploads(false); }

std::vector<AtlasUpload> TextEngine::atlas_uploads(bool include_clean) const {
    std::vector<AtlasUpload> out;
    if (!state_) return out;
    for (std::size_t i = 0; i < state_->pages.size(); ++i) {
        const auto &page = state_->pages[i];
        if (!include_clean && !page.dirty) continue;
        AtlasUpload u{};
        u.texture = page.id;
        u.texture_index = static_cast<uint8_t>(i);
        u.format = AtlasTextureFormat::R8Mask;
        u.bytes_per_pixel = 1;
        u.texture_width = kAtlasSize;
        u.texture_height = kAtlasSize;
        u.row_pitch = kAtlasSize;
        if (page.dirty) {
            u.x = page.dirty_x0;
            u.y = page.dirty_y0;
            u.width = page.dirty_x1 - page.dirty_x0;
            u.height = page.dirty_y1 - page.dirty_y0;
        } else {
            u.x = 0;
            u.y = 0;
            u.width = kAtlasSize;
            u.height = kAtlasSize;
        }
        u.pixels = page.pixels.data();
        u.dirty = page.dirty;
        u.generation = page.generation;
        u.dirty_epoch = page.dirty_epoch;
        u.owner = page.owner;
        out.push_back(std::move(u));
    }
    return out;
}

bool TextEngine::acknowledge_atlas_upload(AtlasTextureId texture, uint64_t dirty_epoch) {
    if (!state_) return false;
    for (auto &page : state_->pages) {
        if (page.id.value == texture.value) {
            if (page.dirty_epoch == dirty_epoch) {
                page.dirty = false;
                return true;
            }
            return false;
        }
    }
    return false;
}

} // namespace nkui
