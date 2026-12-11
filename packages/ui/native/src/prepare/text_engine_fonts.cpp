// Text engine fonts: font collections and system font fallback.

#include "text_engine_internal.h"
#include "system_fonts.h"

#include <cstdio>
#include <cstring>

namespace nkui {

using namespace text_engine_detail;

namespace {

skb_font_handle_t load_system_font(skb_font_collection_t *fonts, const std::string &path,
                                   uint8_t family, SystemFontFallbackState &state) {
    const std::string key = std::to_string(static_cast<unsigned>(family)) + ":" + path;
    const auto previous = state.fonts.find(key);
    if (previous != state.fonts.end()) return previous->second;
    const auto handle = skb_font_collection_add_font(fonts, path.c_str(), family, nullptr);
    state.fonts.emplace(key, handle);
    return handle;
}

bool system_font_fallback(skb_font_collection_t *font_collection, const char *, uint8_t script,
                          uint8_t font_family, void *context) {
    auto &state = *static_cast<SystemFontFallbackState *>(context);
    const uint32_t script_tag = skb_script_to_iso15924_tag(script);
    const bool emoji = font_family == SKB_FONT_FAMILY_EMOJI;
    if (debug_glyphs())
        std::fprintf(stderr, "fallback request %c%c%c%c family=%u\n",
                     static_cast<char>(script_tag >> 24), static_cast<char>(script_tag >> 16),
                     static_cast<char>(script_tag >> 8), static_cast<char>(script_tag),
                     static_cast<unsigned>(font_family));
    bool added = false;
    const auto &fallbacks = system_font_fallbacks();
    for (int pass = 0; pass < 2 && !added; ++pass) {
        for (const auto &font : fallbacks) {
            if (emoji && ((pass == 0) != font.color))
                continue;
            if (font.emoji != emoji ||
                (!emoji && font.script_tag != 0 && font.script_tag != script_tag))
                continue;
            const std::string key =
                std::to_string(static_cast<unsigned>(font_family)) + ":" + font.path;
            if (state.fonts.find(key) != state.fonts.end())
                continue;
            if (load_system_font(font_collection, font.path, font_family, state)) {
                added = true;
                if (debug_glyphs())
                    std::fprintf(stderr, "fallback font %s color=%u\n", font.path.c_str(),
                                 font.color ? 1u : 0u);
                // Family-only candidates, used by the Windows registry adapter,
                // need to be loaded as a group before font selection is retried.
                if (!emoji && font.script_tag == 0)
                    continue;
                return true;
            }
        }
    }
    return added;
}

skb_font_handle_t system_codepoint_fallback(skb_font_collection_t *fonts, const char *,
                                           uint32_t codepoint, uint8_t family, void *context) {
    auto &state = *static_cast<SystemFontFallbackState *>(context);
    const uint64_t key = (static_cast<uint64_t>(family) << 32) | codepoint;
    const auto previous = state.codepoints.find(key);
    if (previous != state.codepoints.end()) return previous->second;
    const auto candidates = system_font_fallbacks_for_codepoint(codepoint,
        family == SKB_FONT_FAMILY_MONOSPACE, family == SKB_FONT_FAMILY_EMOJI);
    skb_font_handle_t resolved = 0;
    for (const auto &font : candidates) {
        const auto handle = load_system_font(fonts, font.path, family, state);
        if (handle && skb_font_collection_font_has_codepoint(fonts, handle, codepoint)) {
            resolved = handle;
            break;
        }
    }
    // Cache misses too: unsupported characters must not trigger a platform
    // font scan on every row or frame. Each collection owns this cache.
    state.codepoints.emplace(key, resolved);
    return resolved;
}

} // namespace

FontCollection::FontCollection() : state_(new State) {
    state_->fonts = skb_font_collection_create();
}

FontCollection::~FontCollection() {
    if (state_->fonts)
        skb_font_collection_destroy(state_->fonts);
    delete state_;
}

bool FontCollection::valid() const {
    return state_ && state_->fonts;
}

bool FontCollection::add_font(const char *path, FontFamily family) {
    const uint8_t skb_family =
        family == FontFamily::Monospace ? SKB_FONT_FAMILY_MONOSPACE :
        family == FontFamily::Emoji ? SKB_FONT_FAMILY_EMOJI : SKB_FONT_FAMILY_DEFAULT;
    if (!path || !skb_font_collection_add_font(state_->fonts, path, skb_family, nullptr))
        return false;
    ++state_->font_load_count;
    state_->system_fonts.codepoints.clear();
    return true;
}

bool FontCollection::add_font_from_shared_data(const char *name,
                                               const std::shared_ptr<std::vector<uint8_t>> &data,
                                               FontFamily family) {
    const uint8_t skb_family =
        family == FontFamily::Monospace ? SKB_FONT_FAMILY_MONOSPACE :
        family == FontFamily::Emoji ? SKB_FONT_FAMILY_EMOJI : SKB_FONT_FAMILY_DEFAULT;
    if (!name || !*name || !data || data->empty() || !valid() ||
        !skb_font_collection_add_font_from_data(state_->fonts, name, data->data(), data->size(),
                                                nullptr, nullptr, skb_family, nullptr))
        return false;
    state_->font_data.push_back(data);
    ++state_->font_load_count;
    state_->system_fonts.codepoints.clear();
    return true;
}

bool FontCollection::add_system_fallbacks() {
    if (!valid())
        return false;
    skb_font_collection_set_on_font_fallback(state_->fonts, system_font_fallback,
                                             &state_->system_fonts);
    skb_font_collection_set_on_codepoint_fallback(state_->fonts, system_codepoint_fallback,
                                                 &state_->system_fonts);
    return true;
}

uint64_t FontCollection::generation() const {
    return valid() ? skb_font_collection_get_generation(state_->fonts) : 0;
}

uint32_t FontCollection::font_load_count() const {
    return state_ ? state_->font_load_count : 0;
}

bool TextEngine::add_font(const char *path, FontFamily family) {
    return state_->font_collection->add_font(path, family);
}

bool TextEngine::add_font_from_data(const char *name, const void *data, std::size_t bytes,
                                    FontFamily family) {
    if (!name || !*name || !data || !bytes || !valid())
        return false;
    auto owned = std::make_shared<std::vector<uint8_t>>(static_cast<const uint8_t *>(data),
                                                        static_cast<const uint8_t *>(data) + bytes);
    return add_font_from_shared_data(name, owned, family);
}

bool TextEngine::add_font_from_shared_data(const char *name,
                                           const std::shared_ptr<std::vector<uint8_t>> &data,
                                           FontFamily family) {
    if (!name || !*name || !data || data->empty() || !valid())
        return false;
    return state_->font_collection->add_font_from_shared_data(name, data, family);
}

bool TextEngine::add_system_fallbacks() {
    if (!valid())
        return false;
    return state_->font_collection->add_system_fallbacks();
}

uint64_t TextEngine::font_collection_generation() const {
    return state_->font_collection ? state_->font_collection->generation() : 0;
}

} // namespace nkui
