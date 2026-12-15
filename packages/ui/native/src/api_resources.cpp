// Resources (paths, paints, images, graphics and mesh surfaces), display lists and font collections.

#include "api_internal.h"

#include "image_decode.h"
#include "render/mesh_surface_producer.h"

#include <algorithm>
#include <cmath>
#include <cstring>

using namespace nkui_api;

namespace nkui_api {

nkui_result allocate_resource(nkui::ResourceKind kind, nkui_resource *out,
                              ResourceSlot **out_slot) {
    if (!out)
        return NKUI_ERROR_INVALID_ARGUMENT;
    out->id = 0;
    const uint32_t slot_limit = kind == nkui::ResourceKind::RenderTarget
                                    ? nkui::kFirstTransientRenderTargetSlot
                                    : UINT16_MAX;
    const uint32_t first_slot = kind == nkui::ResourceKind::RenderTarget ? 1u : 0u;
    const uint32_t reusable_slots = std::min<uint32_t>(resources.size(), slot_limit);
    for (uint32_t index = first_slot; index < reusable_slots; ++index) {
        auto &entry = resources[index];
        if (entry.kind == nkui::ResourceKind{}) {
            entry.kind = kind;
            entry.externally_alive = true;
            entry.display_refs = 0;
            out->id =
                nkui::make_resource_id(kind, entry.generation, static_cast<uint16_t>(index + 1))
                    .value;
            *out_slot = &entry;
            return NKUI_OK;
        }
    }
    if (kind == nkui::ResourceKind::RenderTarget && resources.empty()) {
        resources.emplace_back(); // Slot one is reserved for the window render target.
    }
    if (resources.size() >= slot_limit)
        return NKUI_ERROR_RESOURCE_LIMIT;
    resources.emplace_back();
    resources.back().kind = kind;
    resources.back().externally_alive = true;
    resources.back().display_refs = 0;
    out->id = nkui::make_resource_id(kind, 1, static_cast<uint16_t>(resources.size())).value;
    *out_slot = &resources.back();
    return NKUI_OK;
}

void release_resource_slot(ResourceSlot &slot) {
    if (slot.graphics_image.id) {
        nk_graphics_image_release(slot.graphics_image);
        slot.graphics_image = {};
    }
    slot.surface.reset();
    slot.text.reset();
    slot.text_glyphs = {};
    slot.scaled_text_glyphs.clear();
    slot.visible_text_glyphs.clear();
    slot.visible_line_glyphs.clear();
    slot.text_color = {1.0f, 1.0f, 1.0f, 1.0f};
    slot.text_color_ranges.clear();
    slot.row_placement_known = false;
    slot.row_placement = {};
    slot.row_raster_candidates.clear();
    slot.text_content_revision = 1;
    slot.text_width = 0.0f;
    slot.text_options = {};
    slot.fonts.clear();
    slot.font_collection.reset();
    slot.system_fallbacks = false;
    slot.path.reset();
    slot.paint_kind = nkui::PreparedPaintKind::Solid;
    slot.gradient_start = {};
    slot.gradient_end = {};
    slot.gradient_stops.clear();
    slot.pixels.clear();
    slot.color = {};
    slot.image_width = 0;
    slot.image_height = 0;
    slot.image_format = NKUI_IMAGE_FORMAT_INVALID;
    slot.image_filter = NKUI_IMAGE_FILTER_LINEAR;
    slot.externally_alive = false;
    slot.display_refs = 0;
    slot.kind = {};
    slot.generation = static_cast<uint16_t>((slot.generation % 0x0FFF) + 1);
}

} // namespace nkui_api

namespace {

nkui_result ensure_mutable_font_collection(ResourceSlot &slot) {
    if (!slot.font_collection)
        return NKUI_ERROR_INVALID_HANDLE;
    if (slot.font_collection.use_count() == 1)
        return NKUI_OK;
    {
        auto replacement = std::make_shared<nkui::FontCollection>();
        if (!replacement->valid())
            return NKUI_ERROR_OUT_OF_MEMORY;
        for (const auto &font : slot.fonts) {
            const bool added = font.data ? replacement->add_font_from_shared_data(
                                               font.path.c_str(), font.data, font.family)
                                         : replacement->add_font(font.path.c_str(), font.family);
            if (!added)
                return NKUI_ERROR_INVALID_ARGUMENT;
        }
        if (slot.system_fallbacks && !replacement->add_system_fallbacks())
            return NKUI_ERROR_INVALID_ARGUMENT;
        slot.font_collection = std::move(replacement);
    }
    return NKUI_OK;
}

bool append_path(nkui::NanoVGPath &path, const std::vector<nkui_path_element> &elements) {
    path.reset();
    for (const auto &element : elements) {
        const float *v = element.values;
        switch (element.verb) {
        case NKUI_PATH_MOVE_TO:
            path.move_to(v[0], v[1]);
            break;
        case NKUI_PATH_LINE_TO:
            path.line_to(v[0], v[1]);
            break;
        case NKUI_PATH_BEZIER_TO:
            path.bezier_to(v[0], v[1], v[2], v[3], v[4], v[5]);
            break;
        case NKUI_PATH_QUADRATIC_TO:
            path.quad_to(v[0], v[1], v[2], v[3]);
            break;
        case NKUI_PATH_ARC_TO:
            path.arc_to(v[0], v[1], v[2], v[3], v[4]);
            break;
        case NKUI_PATH_CLOSE:
            path.close();
            break;
        default:
            break;
        }
    }
    return !path.empty();
}

bool retain_display_resource(nkui::ResourceId id) {
    const auto kind = static_cast<nkui::ResourceKind>(id.value >> 28);
    auto *slot = resolve(nkui_resource{id.value}, kind);
    if (!slot)
        return false;
    ++slot->display_refs;
    return true;
}

void release_display_resource(nkui::ResourceId id) {
    const auto kind = static_cast<nkui::ResourceKind>(id.value >> 28);
    auto *slot = resolve_retained(nkui_resource{id.value}, kind);
    if (!slot || !slot->display_refs)
        return;
    --slot->display_refs;
    if (!slot->externally_alive && !slot->display_refs)
        release_resource_slot(*slot);
}

void release_display_resources(DisplayListSlot &list) {
    for (const auto id : list.resources)
        release_display_resource(id);
    list.resources.clear();
}

bool collect_display_resources(const uint8_t *data, size_t size,
                               std::vector<nkui::ResourceId> &out) {
    size_t offset = 0;
    while (offset < size) {
        nkui::CommandHeader header{};
        std::memcpy(&header, data + offset, sizeof(header));
        const auto append = [&](nkui::ResourceId id) {
            const auto found = std::find_if(out.begin(), out.end(), [id](nkui::ResourceId value) {
                return value.value == id.value;
            });
            if (found == out.end())
                out.push_back(id);
        };
        switch (header.opcode) {
        case nkui::CommandOpcode::SetPaint:
            append(reinterpret_cast<const nkui::SetPaintCommand *>(data + offset)->paint);
            break;
        case nkui::CommandOpcode::DrawPath:
            append(reinterpret_cast<const nkui::DrawResourceCommand *>(data + offset)->resource);
            break;
        case nkui::CommandOpcode::StrokePath:
            append(reinterpret_cast<const nkui::StrokePathCommand *>(data + offset)->path);
            break;
        case nkui::CommandOpcode::DrawImage:
        case nkui::CommandOpcode::DrawTextLayout:
        case nkui::CommandOpcode::DrawRenderTarget:
            append(
                reinterpret_cast<const nkui::DrawRectResourceCommand *>(data + offset)->resource);
            break;
        case nkui::CommandOpcode::BeginLayer: {
            const auto *layer = reinterpret_cast<const nkui::BeginLayerCommand *>(data + offset);
            if (header.version == nkui::kLayerCommandVersion &&
                header.size >= sizeof(nkui::BeginLayerCommand) &&
                layer->mask.kind == nkui::MaskKind::Image)
                append(layer->mask.image);
            break;
        }
        default:
            break;
        }
        offset += header.size;
    }
    return true;
}

} // namespace

extern "C" nkui_result nkui_display_list_create(nkui_display_list *out_list) {
    if (!out_list)
        return NKUI_ERROR_INVALID_ARGUMENT;
    std::lock_guard<std::mutex> lock(lists_mutex);
    {
        for (uint32_t index = 0; index < lists.size(); ++index) {
            auto &slot = lists[index];
            if (!slot.list) {
                slot.list = std::make_unique<nkui::DisplayList>();
                out_list->id = make_handle(slot.generation, static_cast<uint16_t>(index + 1));
                return NKUI_OK;
            }
        }
        if (lists.size() >= UINT16_MAX)
            return NKUI_ERROR_OUT_OF_MEMORY;
        lists.push_back({std::make_unique<nkui::DisplayList>(), {}, 0, 1});
        out_list->id = make_handle(1, static_cast<uint16_t>(lists.size()));
        return NKUI_OK;
    }
}

extern "C" nkui_result nkui_display_list_destroy(nkui_display_list list) {
    std::scoped_lock lock(lists_mutex, resources_mutex);
    auto *slot = resolve(list);
    if (!slot)
        return NKUI_ERROR_INVALID_HANDLE;
    if (slot->custom_refs)
        return NKUI_ERROR_INVALID_ARGUMENT;
    release_display_resources(*slot);
    slot->list.reset();
    if (++slot->generation == 0)
        slot->generation = 1;
    return NKUI_OK;
}

extern "C" nkui_result nkui_display_list_reset(nkui_display_list list) {
    std::scoped_lock lock(lists_mutex, resources_mutex);
    auto *slot = resolve(list);
    if (!slot)
        return NKUI_ERROR_INVALID_HANDLE;
    release_display_resources(*slot);
    slot->list->reset();
    slot->content_hash = 0;
    if (++slot->revision == 0)
        slot->revision = 1;
    return NKUI_OK;
}

extern "C" nkui_result nkui_display_list_submit(nkui_display_list list, const uint8_t *commands,
                                                uint32_t command_bytes) {
    if (!nkui::validate_display_list(commands, command_bytes))
        return NKUI_ERROR_INVALID_TRANSACTION;
    std::scoped_lock lock(lists_mutex, resources_mutex);
    auto *slot = resolve(list);
    if (!slot)
        return NKUI_ERROR_INVALID_HANDLE;
    std::vector<nkui::ResourceId> retained;
    collect_display_resources(commands, command_bytes, retained);
    size_t retained_count = 0;
    for (const auto id : retained) {
        if (retain_display_resource(id)) {
            ++retained_count;
            continue;
        }
        for (size_t index = 0; index < retained_count; ++index)
            release_display_resource(retained[index]);
        return NKUI_ERROR_INVALID_HANDLE;
    }
    if (!slot->list->assign_validated(commands, command_bytes)) {
        for (const auto id : retained)
            release_display_resource(id);
        return NKUI_ERROR_OUT_OF_MEMORY;
    }
    release_display_resources(*slot);
    slot->resources = std::move(retained);
    {
        uint64_t hash = UINT64_C(1469598103934665603) ^ command_bytes;
        size_t offset = 0;
        for (; offset + sizeof(uint64_t) <= command_bytes; offset += sizeof(uint64_t)) {
            uint64_t word = 0;
            std::memcpy(&word, commands + offset, sizeof(word));
            hash = (hash ^ word) * UINT64_C(1099511628211);
            hash ^= hash >> 29;
        }
        for (; offset < command_bytes; ++offset)
            hash = (hash ^ commands[offset]) * UINT64_C(1099511628211);
        slot->content_hash = hash;
    }
    if (++slot->revision == 0)
        slot->revision = 1;
    return NKUI_OK;
}

extern "C" nkui_result nkui_display_list_get_info(nkui_display_list list,
                                                  nkui_transaction_info *out_info) {
    if (!out_info)
        return NKUI_ERROR_INVALID_ARGUMENT;
    std::lock_guard<std::mutex> lock(lists_mutex);
    auto *slot = resolve(list);
    if (!slot)
        return NKUI_ERROR_INVALID_HANDLE;
    *out_info = {sizeof(*out_info), NKUI_API_VERSION, static_cast<uint32_t>(slot->list->size()),
                 slot->list->command_count()};
    return NKUI_OK;
}

extern "C" nkui_result nkui_font_collection_create(nkui_resource *out_fonts) {
    std::lock_guard<std::mutex> lock(resources_mutex);
    ResourceSlot *slot = nullptr;
    const auto result = allocate_resource(nkui::ResourceKind::FontCollection, out_fonts, &slot);
    if (result != NKUI_OK)
        return result;
    slot->font_collection = std::make_shared<nkui::FontCollection>();
    if (!slot->font_collection->valid()) {
        release_resource_slot(*slot);
        out_fonts->id = 0;
        return NKUI_ERROR_OUT_OF_MEMORY;
    }
    return NKUI_OK;
}

extern "C" nkui_result nkui_font_collection_add(nkui_resource fonts, const char *path,
                                                nkui_font_family family) {
    if (!path || !*path || (family != NKUI_FONT_FAMILY_DEFAULT && family != NKUI_FONT_FAMILY_EMOJI && family != NKUI_FONT_FAMILY_MONOSPACE))
        return NKUI_ERROR_INVALID_ARGUMENT;
    std::lock_guard<std::mutex> lock(resources_mutex);
    auto *slot = resolve(fonts, nkui::ResourceKind::FontCollection);
    if (!slot || !slot->font_collection)
        return NKUI_ERROR_INVALID_HANDLE;
    const auto mutable_result = ensure_mutable_font_collection(*slot);
    if (mutable_result != NKUI_OK)
        return mutable_result;
    {
        slot->fonts.push_back({path, family == NKUI_FONT_FAMILY_MONOSPACE ? nkui::FontFamily::Monospace : family == NKUI_FONT_FAMILY_EMOJI ? nkui::FontFamily::Emoji
                                                                      : nkui::FontFamily::Default});
        const auto &entry = slot->fonts.back();
        if (!slot->font_collection->add_font(entry.path.c_str(), entry.family)) {
            slot->fonts.pop_back();
            return NKUI_ERROR_INVALID_ARGUMENT;
        }
    }
    return NKUI_OK;
}

extern "C" nkui_result nkui_font_collection_add_data(nkui_resource fonts, const char *name,
                                                     const uint8_t *font_data, uint32_t font_bytes,
                                                     nkui_font_family family) {
    if (!name || !*name || !font_data || !font_bytes ||
        (family != NKUI_FONT_FAMILY_DEFAULT && family != NKUI_FONT_FAMILY_EMOJI && family != NKUI_FONT_FAMILY_MONOSPACE))
        return NKUI_ERROR_INVALID_ARGUMENT;
    std::lock_guard<std::mutex> lock(resources_mutex);
    auto *slot = resolve(fonts, nkui::ResourceKind::FontCollection);
    if (!slot || !slot->font_collection)
        return NKUI_ERROR_INVALID_HANDLE;
    const auto mutable_result = ensure_mutable_font_collection(*slot);
    if (mutable_result != NKUI_OK)
        return mutable_result;
    {
        auto data = std::make_shared<std::vector<uint8_t>>(font_data, font_data + font_bytes);
        slot->fonts.push_back(
            {name,
             family == NKUI_FONT_FAMILY_MONOSPACE ? nkui::FontFamily::Monospace : family == NKUI_FONT_FAMILY_EMOJI ? nkui::FontFamily::Emoji : nkui::FontFamily::Default,
             std::move(data)});
        const auto &entry = slot->fonts.back();
        if (!slot->font_collection->add_font_from_shared_data(entry.path.c_str(), entry.data,
                                                              entry.family)) {
            slot->fonts.pop_back();
            return NKUI_ERROR_INVALID_ARGUMENT;
        }
    }
    return NKUI_OK;
}

extern "C" nkui_result nkui_font_collection_add_default_fonts(nkui_resource fonts) {
#if defined(__EMSCRIPTEN__)
#if defined(NKUI_EMBED_DEFAULT_FONT)
    return nkui_font_collection_add(fonts, "/ui/fonts/IBMPlexSans-Regular.ttf", NKUI_FONT_FAMILY_DEFAULT);
#elif defined(NKUI_WEB_CANVAS_TEXT)
    std::lock_guard<std::mutex> lock(resources_mutex);
    auto *slot = resolve(fonts, nkui::ResourceKind::FontCollection);
    if (!slot || !slot->font_collection)
        return NKUI_ERROR_INVALID_HANDLE;
    slot->system_fallbacks = true;
    return NKUI_OK;
#else
    (void)fonts;
    return NKUI_OK;
#endif
#else
    std::lock_guard<std::mutex> lock(resources_mutex);
    auto *slot = resolve(fonts, nkui::ResourceKind::FontCollection);
    if (!slot || !slot->font_collection)
        return NKUI_ERROR_INVALID_HANDLE;
    const auto mutable_result = ensure_mutable_font_collection(*slot);
    if (mutable_result != NKUI_OK)
        return mutable_result;
    if (!slot->font_collection->add_system_fallbacks())
        return NKUI_ERROR_INVALID_ARGUMENT;
    slot->system_fallbacks = true;
    return NKUI_OK;
#endif
}

extern "C" nkui_result nkui_resource_destroy(nkui_resource resource) {
    std::lock_guard<std::mutex> lock(resources_mutex);
    const uint16_t slot_index = static_cast<uint16_t>(resource.id);
    const uint16_t generation = static_cast<uint16_t>((resource.id >> 16) & 0x0FFF);
    if (!slot_index || slot_index > resources.size())
        return NKUI_ERROR_INVALID_HANDLE;
    auto &slot = resources[slot_index - 1];
    if (slot.kind == nkui::ResourceKind{} || slot.generation != generation ||
        !slot.externally_alive)
        return NKUI_ERROR_INVALID_HANDLE;
    slot.externally_alive = false;
    if (!slot.display_refs)
        release_resource_slot(slot);
    return NKUI_OK;
}

extern "C" nkui_result nkui_path_create(const nkui_path_element *elements, uint32_t count,
                                        nkui_resource *out_path) {
    if (!elements || !count || !out_path)
        return NKUI_ERROR_INVALID_ARGUMENT;
    bool has_geometry = false;
    for (uint32_t index = 0; index < count; ++index) {
        const auto &element = elements[index];
        uint32_t value_count = 0;
        switch (element.verb) {
        case NKUI_PATH_MOVE_TO:
        case NKUI_PATH_LINE_TO:
            value_count = 2;
            has_geometry = true;
            break;
        case NKUI_PATH_BEZIER_TO:
            value_count = 6;
            has_geometry = true;
            break;
        case NKUI_PATH_QUADRATIC_TO:
            value_count = 4;
            has_geometry = true;
            break;
        case NKUI_PATH_ARC_TO:
            value_count = 5;
            has_geometry = true;
            break;
        case NKUI_PATH_CLOSE:
            break;
        default:
            return NKUI_ERROR_INVALID_ARGUMENT;
        }
        for (uint32_t value = 0; value < value_count; ++value)
            if (!std::isfinite(element.values[value]))
                return NKUI_ERROR_INVALID_ARGUMENT;
    }
    if (!has_geometry)
        return NKUI_ERROR_INVALID_ARGUMENT;
    std::lock_guard<std::mutex> lock(resources_mutex);
    ResourceSlot *slot = nullptr;
    const auto result = allocate_resource(nkui::ResourceKind::Path, out_path, &slot);
    if (result != NKUI_OK)
        return result;
    {
        auto path = std::make_unique<nkui::NanoVGPath>();
        if (!path->valid() ||
            !append_path(*path, std::vector<nkui_path_element>(elements, elements + count))) {
            release_resource_slot(*slot);
            out_path->id = 0;
            return NKUI_ERROR_OUT_OF_MEMORY;
        }
        slot->path = std::move(path);
    }
    return NKUI_OK;
}

extern "C" nkui_result nkui_paint_create_solid(nkui_color color, nkui_resource *out_paint) {
    if (!out_paint || !std::isfinite(color.red) || !std::isfinite(color.green) ||
        !std::isfinite(color.blue) || !std::isfinite(color.alpha))
        return NKUI_ERROR_INVALID_ARGUMENT;
    std::lock_guard<std::mutex> lock(resources_mutex);
    ResourceSlot *slot = nullptr;
    const auto result = allocate_resource(nkui::ResourceKind::Paint, out_paint, &slot);
    if (result == NKUI_OK)
        slot->color = color;
    return result;
}

extern "C" nkui_result nkui_paint_create_linear_gradient(float start_x, float start_y, float end_x,
                                                         float end_y,
                                                         const nkui_gradient_stop *stops,
                                                         uint32_t stop_count,
                                                         nkui_resource *out_paint) {
    if (!out_paint || !stops || stop_count < 2 || stop_count > NKUI_GRADIENT_MAX_STOPS ||
        !std::isfinite(start_x) || !std::isfinite(start_y) || !std::isfinite(end_x) ||
        !std::isfinite(end_y))
        return NKUI_ERROR_INVALID_ARGUMENT;
    const float delta_x = end_x - start_x;
    const float delta_y = end_y - start_y;
    if (!std::isfinite(delta_x) || !std::isfinite(delta_y) || (delta_x == 0.0f && delta_y == 0.0f))
        return NKUI_ERROR_INVALID_ARGUMENT;
    float previous_offset = -1.0f;
    for (uint32_t index = 0; index < stop_count; ++index) {
        const auto &stop = stops[index];
        if (!std::isfinite(stop.offset) || stop.offset < 0.0f || stop.offset > 1.0f ||
            stop.offset <= previous_offset || !std::isfinite(stop.color.red) ||
            !std::isfinite(stop.color.green) || !std::isfinite(stop.color.blue) ||
            !std::isfinite(stop.color.alpha) || stop.color.red < 0.0f || stop.color.red > 1.0f ||
            stop.color.green < 0.0f || stop.color.green > 1.0f || stop.color.blue < 0.0f ||
            stop.color.blue > 1.0f || stop.color.alpha < 0.0f || stop.color.alpha > 1.0f)
            return NKUI_ERROR_INVALID_ARGUMENT;
        previous_offset = stop.offset;
    }

    std::lock_guard<std::mutex> lock(resources_mutex);
    ResourceSlot *slot = nullptr;
    const auto result = allocate_resource(nkui::ResourceKind::Paint, out_paint, &slot);
    if (result != NKUI_OK)
        return result;
    {
        slot->paint_kind = nkui::PreparedPaintKind::LinearGradient;
        slot->gradient_start = {start_x, start_y};
        slot->gradient_end = {end_x, end_y};
        slot->gradient_stops.assign(stops, stops + stop_count);
    }
    return NKUI_OK;
}

extern "C" nkui_result nkui_image_create(uint32_t width, uint32_t height, nkui_image_format format,
                                         const uint8_t *pixels, uint32_t pixel_bytes,
                                         nkui_resource *out_image) {
    return nkui_image_create_filtered(width, height, format, pixels, pixel_bytes,
                                      NKUI_IMAGE_FILTER_LINEAR, out_image);
}

extern "C" nkui_result nkui_image_create_filtered(uint32_t width, uint32_t height,
                                                  nkui_image_format format, const uint8_t *pixels,
                                                  uint32_t pixel_bytes, nkui_image_filter filter,
                                                  nkui_resource *out_image) {
    const uint32_t bytes_per_pixel = format == NKUI_IMAGE_R8      ? 1
                                     : format == NKUI_IMAGE_RGBA8 ? 4
                                                                  : 0;
    const uint64_t required = static_cast<uint64_t>(width) * height * bytes_per_pixel;
    if (!out_image || !pixels || !width || !height || !bytes_per_pixel || required != pixel_bytes ||
        required > UINT32_MAX ||
        (filter != NKUI_IMAGE_FILTER_LINEAR && filter != NKUI_IMAGE_FILTER_NEAREST))
        return NKUI_ERROR_INVALID_ARGUMENT;
    std::lock_guard<std::mutex> lock(resources_mutex);
    ResourceSlot *slot = nullptr;
    const auto result = allocate_resource(nkui::ResourceKind::Image, out_image, &slot);
    if (result != NKUI_OK)
        return result;
    slot->pixels.assign(pixels, pixels + pixel_bytes);
    slot->image_width = width;
    slot->image_height = height;
    slot->image_format = format;
    slot->image_filter = filter;
    return NKUI_OK;
}

extern "C" nkui_result nkui_image_load_file(const char *path, nkui_image_filter filter,
                                            uint32_t *out_width, uint32_t *out_height,
                                            nkui_resource *out_image) {
    if (!path || !*path || !out_width || !out_height || !out_image ||
        (filter != NKUI_IMAGE_FILTER_LINEAR && filter != NKUI_IMAGE_FILTER_NEAREST))
        return NKUI_ERROR_INVALID_ARGUMENT;
    *out_width = 0;
    *out_height = 0;
    out_image->id = 0;
    nkui::DecodedImage decoded;
    if (!nkui::default_image_decoder().decode_file(path, decoded))
        return NKUI_ERROR_INVALID_ARGUMENT;
    if (decoded.rgba8.size() > UINT32_MAX)
        return NKUI_ERROR_OUT_OF_MEMORY;
    const nkui_result result = nkui_image_create_filtered(
        decoded.width, decoded.height, NKUI_IMAGE_RGBA8, decoded.rgba8.data(),
        static_cast<uint32_t>(decoded.rgba8.size()), filter, out_image);
    if (result == NKUI_OK) {
        *out_width = decoded.width;
        *out_height = decoded.height;
    }
    return result;
}

extern "C" nkui_result nkui_graphics_surface_create(nk_graphics_image image,
                                                    nkui_resource *out_surface) {
    if (!out_surface || !image.id)
        return NKUI_ERROR_INVALID_ARGUMENT;
    out_surface->id = 0;
    nk_graphics_image_info info{};
    info.struct_size = sizeof(info);
    if (nk_graphics_image_get_info(image, &info) != NK_OK || !info.device.id || info.width <= 0 ||
        info.height <= 0)
        return NKUI_ERROR_INVALID_HANDLE;
    if (nk_graphics_image_retain(image) != NK_OK)
        return NKUI_ERROR_INVALID_HANDLE;
    std::lock_guard<std::mutex> lock(resources_mutex);
    ResourceSlot *slot = nullptr;
    const auto result = allocate_resource(nkui::ResourceKind::RenderTarget, out_surface, &slot);
    if (result != NKUI_OK) {
        nk_graphics_image_release(image);
        return result;
    }
    slot->graphics_image = image;
    return NKUI_OK;
}

extern "C" nkui_result nkui_mesh_surface_create(const float *positions, uint32_t position_count,
                                                const uint32_t *colors, uint32_t color_count,
                                                const uint32_t *indices, uint32_t index_count,
                                                nkui_resource *out_surface) {
    if (!out_surface)
        return NKUI_ERROR_INVALID_ARGUMENT;
    out_surface->id = 0;
    if (!positions || !colors || !indices || position_count == 0 || position_count % 3 != 0 ||
        color_count != position_count / 3 || index_count == 0 || index_count % 3 != 0)
        return NKUI_ERROR_INVALID_ARGUMENT;
    auto data = std::make_shared<nkui::MeshSurfaceData>();
    data->vertices.reserve(color_count);
    for (uint32_t vertex = 0; vertex < color_count; ++vertex) {
        const float *position = positions + vertex * 3;
        if (!std::isfinite(position[0]) || !std::isfinite(position[1]) ||
            !std::isfinite(position[2]))
            return NKUI_ERROR_INVALID_ARGUMENT;
        const uint32_t color = colors[vertex];
        data->vertices.push_back({position[0], position[1], position[2],
                                  static_cast<uint8_t>(color >> 24),
                                  static_cast<uint8_t>(color >> 16),
                                  static_cast<uint8_t>(color >> 8), static_cast<uint8_t>(color)});
    }
    data->indices.assign(indices, indices + index_count);
    for (const uint32_t index : data->indices)
        if (index >= color_count)
            return NKUI_ERROR_INVALID_ARGUMENT;
    std::lock_guard<std::mutex> lock(resources_mutex);
    ResourceSlot *slot = nullptr;
    const nkui_result allocated =
        allocate_resource(nkui::ResourceKind::RenderTarget, out_surface, &slot);
    if (allocated != NKUI_OK)
        return allocated;
    slot->surface = std::make_shared<nkui::MeshSurfaceProducer>(std::move(data));
    return NKUI_OK;
}

extern "C" nkui_result nkui_mesh_surface_set_view(nkui_resource surface, const float *model_view,
                                                  uint32_t model_view_count,
                                                  float vertical_field_of_view, float near_plane,
                                                  float far_plane) {
    if (!model_view || model_view_count != 16 || !(vertical_field_of_view > 0.0f) ||
        !(vertical_field_of_view < 3.14159265f) || !(near_plane > 0.0f) ||
        !(far_plane > near_plane) || !std::isfinite(far_plane))
        return NKUI_ERROR_INVALID_ARGUMENT;
    nkui::MeshSurfaceView view;
    for (uint32_t index = 0; index < 16; ++index) {
        if (!std::isfinite(model_view[index]))
            return NKUI_ERROR_INVALID_ARGUMENT;
        view.model_view[index] = model_view[index];
    }
    view.vertical_field_of_view = vertical_field_of_view;
    view.near_plane = near_plane;
    view.far_plane = far_plane;
    std::lock_guard<std::mutex> lock(resources_mutex);
    auto *slot = resolve(surface, nkui::ResourceKind::RenderTarget);
    auto *mesh = (slot && slot->surface && slot->surface->is_mesh_surface())
                     ? static_cast<nkui::MeshSurfaceProducer *>(slot->surface.get())
                     : nullptr;
    if (!mesh)
        return NKUI_ERROR_INVALID_HANDLE;
    mesh->set_view(view);
    return NKUI_OK;
}
