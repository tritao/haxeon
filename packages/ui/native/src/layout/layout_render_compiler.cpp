#include "layout/layout_render_compiler.h"

#include "compositor/compositor.h"
#include "prepare/nanovg_path.h"
#include "prepare/text_engine.h"
#include "prepare/text_raster.h"
#include "render/render_plan_bytes.h"

#include <cstdio>
#include <optional>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <cstring>
#include <limits>
#include <iterator>
#include <unordered_set>

namespace nkui {
namespace {

constexpr uint16_t kTransientGeneration = 0x0FFE;
constexpr uint32_t kMaxTransientSlot = std::numeric_limits<uint16_t>::max();

bool fail(LayoutRenderCompileError *error, std::size_t primitive_index, const char *message) {
    if (error)
        *error = {primitive_index, message};
    return false;
}

bool finite_rect(const LayoutRect &rect) {
    return std::isfinite(rect.x) && std::isfinite(rect.y) && std::isfinite(rect.width) &&
           std::isfinite(rect.height) && rect.width >= 0.0f && rect.height >= 0.0f;
}

bool valid_color(const LayoutColor &color) {
    const auto valid = [](float value) {
        return std::isfinite(value) && value >= 0.0f && value <= 1.0f;
    };
    return valid(color.red) && valid(color.green) && valid(color.blue) && valid(color.alpha);
}

bool valid_radii(const LayoutPrimitive &primitive) {
    return std::isfinite(primitive.radius_top_left) && std::isfinite(primitive.radius_top_right) &&
           std::isfinite(primitive.radius_bottom_left) &&
           std::isfinite(primitive.radius_bottom_right) && primitive.radius_top_left >= 0.0f &&
           primitive.radius_top_right >= 0.0f && primitive.radius_bottom_left >= 0.0f &&
           primitive.radius_bottom_right >= 0.0f;
}

LayoutRect intersect(LayoutRect left, const LayoutRect &right) {
    const float x = std::max(left.x, right.x);
    const float y = std::max(left.y, right.y);
    const float right_edge = std::min(left.x + left.width, right.x + right.width);
    const float bottom_edge = std::min(left.y + left.height, right.y + right.height);
    left.x = x;
    left.y = y;
    left.width = std::max(0.0f, right_edge - x);
    left.height = std::max(0.0f, bottom_edge - y);
    return left;
}

void append_rounded_rect(NanoVGPath &path, const LayoutRect &rect,
                         const LayoutPrimitive &primitive) {
    const float half_width = rect.width * 0.5f;
    const float half_height = rect.height * 0.5f;
    const float top_left = std::min({primitive.radius_top_left, half_width, half_height});
    const float top_right = std::min({primitive.radius_top_right, half_width, half_height});
    const float bottom_right = std::min({primitive.radius_bottom_right, half_width, half_height});
    const float bottom_left = std::min({primitive.radius_bottom_left, half_width, half_height});
    const float left = rect.x;
    const float top = rect.y;
    const float right = rect.x + rect.width;
    const float bottom = rect.y + rect.height;

    path.move_to(left + top_left, top);
    path.line_to(right - top_right, top);
    if (top_right > 0.0f)
        path.arc_to(right, top, right, top + top_right, top_right);
    path.line_to(right, bottom - bottom_right);
    if (bottom_right > 0.0f)
        path.arc_to(right, bottom, right - bottom_right, bottom, bottom_right);
    path.line_to(left + bottom_left, bottom);
    if (bottom_left > 0.0f)
        path.arc_to(left, bottom, left, bottom - bottom_left, bottom_left);
    path.line_to(left, top + top_left);
    if (top_left > 0.0f)
        path.arc_to(left, top, left + top_left, top, top_left);
    path.close();
}

PreparedPaint solid_paint(const LayoutColor &color) {
    PreparedPaint paint{};
    paint.transform[0] = paint.transform[3] = 1.0f;
    paint.feather = 1.0f;
    paint.inner_color = {color.red, color.green, color.blue, color.alpha};
    paint.outer_color = paint.inner_color;
    return paint;
}

uint8_t color_byte(float value) {
    return static_cast<uint8_t>(std::lround(value * 255.0f));
}

void set_scissor(RenderCommand &command, const LayoutRect &clip, float pixel_scale) {
    command.has_scissor = true;
    command.scissor_x = clip.x * pixel_scale;
    command.scissor_y = clip.y * pixel_scale;
    command.scissor_width = clip.width * pixel_scale;
    command.scissor_height = clip.height * pixel_scale;
}

constexpr uint64_t kContentHashOffset = UINT64_C(1469598103934665603);
constexpr uint64_t kContentHashPrime = UINT64_C(1099511628211);

void hash_u32(uint64_t &hash, uint32_t value) {
    for (uint32_t shift = 0; shift < 32; shift += 8) {
        hash ^= static_cast<uint8_t>(value >> shift);
        hash *= kContentHashPrime;
    }
}

void hash_u64(uint64_t &hash, uint64_t value) {
    hash_u32(hash, static_cast<uint32_t>(value));
    hash_u32(hash, static_cast<uint32_t>(value >> 32));
}

void hash_float(uint64_t &hash, float value) {
    uint32_t bits = 0;
    std::memcpy(&bits, &value, sizeof(bits));
    hash_u32(hash, bits);
}

void hash_string(uint64_t &hash, const std::string &value) {
    hash_u64(hash, value.size());
    for (const uint8_t byte : value) {
        hash ^= byte;
        hash *= kContentHashPrime;
    }
}

/*
 * What a primitive's prepared geometry is made from. Its translation is left out: geometry is prepared without it and
 * the command's transform places it, so a primitive a scroll moves keeps its geometry.
 */
uint64_t primitive_content_generation(const LayoutPrimitive &primitive,
                                      const TextEngine *text = nullptr,
                                      uint64_t glyph_generation = 0, float pixel_scale = 1.0f) {
    uint64_t hash = kContentHashOffset;
    hash_u32(hash, static_cast<uint32_t>(primitive.kind));
    hash_u32(hash, primitive.node_id);
    hash_float(hash, pixel_scale);
    if (!(primitive.kind == LayoutPrimitiveKind::Text && primitive.text_layout_id &&
          glyph_generation))
        hash_u32(hash, primitive.content_revision);
    for (const float value :
         {primitive.bounds.x, primitive.bounds.y, primitive.bounds.width, primitive.bounds.height,
          primitive.transform.a, primitive.transform.b, primitive.transform.c, primitive.transform.d,
          primitive.color.red, primitive.color.green, primitive.color.blue, primitive.color.alpha,
          primitive.radius_top_left, primitive.radius_top_right, primitive.radius_bottom_left,
          primitive.radius_bottom_right})
        hash_float(hash, value);
    hash_u32(hash, primitive.visible ? 1u : 0u);
    hash_string(hash, primitive.text);
    hash_u32(hash, static_cast<uint32_t>(primitive.text_style.family));
    hash_float(hash, primitive.text_style.font_size);
    hash_float(hash, primitive.text_style.letter_spacing);
    hash_u32(hash, static_cast<uint32_t>(primitive.paragraph_style.wrap));
    hash_u32(hash, static_cast<uint32_t>(primitive.paragraph_style.alignment));
    hash_float(hash, primitive.paragraph_style.line_height);
    hash_u32(hash, primitive.paragraph_style.tab_width);
    hash_u32(hash, static_cast<uint32_t>(primitive.paragraph_style.direction));
    hash_u64(hash, primitive.text_layout_id);
    hash_u32(hash, primitive.text_line_index);
    if (text) {
        hash_u64(hash, text->font_collection_generation());
        if (!glyph_generation)
            hash_u64(hash, text->layout_generation());
    }
    hash_u64(hash, glyph_generation);
    return hash ? hash : 1;
}

std::array<float, 6> device_transform(const LayoutTransform &transform, float pixel_scale) {
    return {transform.a * pixel_scale, transform.b * pixel_scale,  transform.c * pixel_scale,
            transform.d * pixel_scale, transform.tx * pixel_scale, transform.ty * pixel_scale};
}

std::array<float, 6> compose_transform(const std::array<float, 6> &outer,
                                       const std::array<float, 6> &inner) {
    return {outer[0] * inner[0] + outer[2] * inner[1],
            outer[1] * inner[0] + outer[3] * inner[1],
            outer[0] * inner[2] + outer[2] * inner[3],
            outer[1] * inner[2] + outer[3] * inner[3],
            outer[0] * inner[4] + outer[2] * inner[5] + outer[4],
            outer[1] * inner[4] + outer[3] * inner[5] + outer[5]};
}

std::array<float, 6> transform_array(const LayoutTransform &transform) {
    return {transform.a, transform.b, transform.c, transform.d, transform.tx, transform.ty};
}

// Custom Canvas callbacks draw from the node's local origin. Layout bounds
// carry the node's position in the pre-transform layout space, while the
// primitive transform carries the cumulative visual transform.
std::array<float, 6> custom_local_to_world(const LayoutPrimitive &primitive) {
    return compose_transform(
        transform_array(primitive.transform),
        {1.0f, 0.0f, 0.0f, 1.0f, primitive.bounds.x, primitive.bounds.y});
}

LayoutTransform transform_layout(const std::array<float, 6> &transform) {
    return {transform[0], transform[1], transform[2], transform[3], transform[4], transform[5]};
}

bool inverse_transform(const LayoutTransform &transform, std::array<float, 6> &out) {
    const float determinant = transform.a * transform.d - transform.b * transform.c;
    if (!std::isfinite(determinant) || std::abs(determinant) < 0.000001f)
        return false;
    const float inverse = 1.0f / determinant;
    out = {transform.d * inverse,
           -transform.b * inverse,
           -transform.c * inverse,
           transform.a * inverse,
           (transform.c * transform.ty - transform.d * transform.tx) * inverse,
           (transform.b * transform.tx - transform.a * transform.ty) * inverse};
    return true;
}

LayoutRect transform_bounds(LayoutRect rect, const LayoutTransform &transform) {
    const auto x = [&](float px, float py) {
        return transform.a * px + transform.c * py + transform.tx;
    };
    const auto y = [&](float px, float py) {
        return transform.b * px + transform.d * py + transform.ty;
    };
    const float x0 = x(rect.x, rect.y);
    const float x1 = x(rect.x + rect.width, rect.y);
    const float x2 = x(rect.x, rect.y + rect.height);
    const float x3 = x(rect.x + rect.width, rect.y + rect.height);
    const float y0 = y(rect.x, rect.y);
    const float y1 = y(rect.x + rect.width, rect.y);
    const float y2 = y(rect.x, rect.y + rect.height);
    const float y3 = y(rect.x + rect.width, rect.y + rect.height);
    const float left = std::min({x0, x1, x2, x3});
    const float top = std::min({y0, y1, y2, y3});
    return {left, top, std::max({x0, x1, x2, x3}) - left, std::max({y0, y1, y2, y3}) - top};
}

LayoutRect union_bounds(LayoutRect left, const LayoutRect &right) {
    if (left.width <= 0.0f || left.height <= 0.0f)
        return right;
    if (right.width <= 0.0f || right.height <= 0.0f)
        return left;
    const float x = std::min(left.x, right.x);
    const float y = std::min(left.y, right.y);
    const float right_edge = std::max(left.x + left.width, right.x + right.width);
    const float bottom_edge = std::max(left.y + left.height, right.y + right.height);
    return {x, y, right_edge - x, bottom_edge - y};
}

bool insert_content_target(const DisplayList &metadata, ResourceId content_target,
                           DisplayList &out) {
    if (metadata.command_count() != 2 || metadata.size() < sizeof(CommandHeader) * 2)
        return false;
    CommandHeader begin_header{};
    std::memcpy(&begin_header, metadata.data(), sizeof(begin_header));
    if (begin_header.opcode != CommandOpcode::BeginLayer || begin_header.size < sizeof(CommandHeader) ||
        begin_header.size > metadata.size())
        return false;
    CommandHeader end_header{};
    const std::size_t end_offset = begin_header.size;
    std::memcpy(&end_header, metadata.data() + end_offset, sizeof(end_header));
    if (end_header.opcode != CommandOpcode::EndLayer ||
        end_header.size != metadata.size() - end_offset)
        return false;

    DrawRectResourceCommand draw{};
    draw.header.opcode = CommandOpcode::DrawRenderTarget;
    draw.header.version = 1;
    draw.header.size = sizeof(draw);
    draw.resource = content_target;

    std::vector<uint8_t> bytes;
    bytes.reserve(metadata.size() + sizeof(draw));
    bytes.insert(bytes.end(), metadata.data(), metadata.data() + end_offset);
    const auto *draw_bytes = reinterpret_cast<const uint8_t *>(&draw);
    bytes.insert(bytes.end(), draw_bytes, draw_bytes + sizeof(draw));
    bytes.insert(bytes.end(), metadata.data() + end_offset, metadata.data() + metadata.size());
    return out.assign_validated(bytes.data(), bytes.size());
}


/*
 * Whether a cached segment's glyphs are current, given that the caller found them prepared against the atlas as it is
 * now. A node no submit since the last compile changed has the same layout, which an engine of immutable layouts (the
 * scene builder's) keeps unchanged while the node is shown, so its glyphs are; they are checked anyway under
 * verification, where an unchanged node's stale glyphs are an error (nullopt).
 */
std::optional<bool> glyphs_current(const TextEngine &text, const PreparedGlyphs &glyphs, bool node_unchanged,
                                   bool verify) {
    if (node_unchanged && !verify && text.layout_mutability() == TextLayoutMutability::Immutable)
        return true;
    const bool current = text.prepared_glyphs_current(glyphs);
    if (node_unchanged && !current)
        return std::nullopt;
    return current;
}

} // namespace

void LayoutRenderFrame::reset() {
    resources_.reset();
    owned_resources_.reset();
    sealable_ = true;
    reused_segments_ = compiled_segments_ = 0;
    command_buffers_.clear();
    for (auto pass = plan_.passes.rbegin(); pass != plan_.passes.rend(); ++pass) {
        pass->commands.clear();
        command_buffers_.push_back(std::move(pass->commands));
    }
    plan_.passes.clear();
    plan_.dependencies.clear();
    plan_.isolated_layers = plan_.bounded_layers = 0;
    paths_.clear();
    text_layout_ids_.clear();
    text_raster_scales_.clear();
    text_engine_source_ = nullptr;
}

void LayoutRenderFrame::append_pass(RenderPass pass) {
    if (!command_buffers_.empty()) {
        auto &commands = command_buffers_.back();
        commands.insert(commands.end(), std::make_move_iterator(pass.commands.begin()),
                        std::make_move_iterator(pass.commands.end()));
        pass.commands.swap(commands);
        command_buffers_.pop_back();
    }
    plan_.passes.push_back(std::move(pass));
}

LayoutRenderCompiler::LayoutRenderCompiler() : fonts_(std::make_shared<FontCollection>()) {}

void LayoutRenderCompiler::set_font_collection(std::shared_ptr<FontCollection> fonts) {
    fonts_ = std::move(fonts);
}

bool LayoutRenderCompiler::add_font(const char *path, FontFamily family) {
    return fonts_ && fonts_->add_font(path, family);
}

bool LayoutRenderCompiler::add_font_from_data(const char *name, const void *data, std::size_t bytes,
                                              FontFamily family) {
    if (!fonts_ || !name || !*name || !data || !bytes)
        return false;
    auto owned = std::make_shared<std::vector<uint8_t>>(static_cast<const uint8_t *>(data),
                                                        static_cast<const uint8_t *>(data) + bytes);
    return fonts_->add_font_from_shared_data(name, owned, family);
}

bool LayoutRenderCompiler::add_system_fallbacks() {
    return fonts_ && fonts_->add_system_fallbacks();
}

bool LayoutRenderCompiler::compile(const LayoutSnapshot &snapshot, ResourceId main_target,
                                   float pixel_scale, LayoutRenderFrame &out,
                                   LayoutRenderCompileError *error, bool load_existing,
                                   TextEngine *text_engine_source,
                                   const CustomPaintPlans *custom_paints,
                                   const RasterPaintNodes *raster_paint_nodes,
                                   const CustomPaintComposites *custom_composites,
                                   bool incremental, bool verify,
                                   const std::unordered_set<uint32_t> *changed_nodes) const {
    if (error)
        *error = {};
    if (!is_resource_id(main_target, ResourceKind::RenderTarget) || !std::isfinite(pixel_scale) ||
        pixel_scale <= 0.0f)
        return fail(error, 0, "invalid layout render input");

    out.reset();
    if (!incremental) out.clear_segments();
    out.text_engine_source_ = text_engine_source;
    out.snapshot_items_.reset(snapshot.items.size());
    for (std::size_t index = 0; index < snapshot.items.size(); ++index)
        out.snapshot_items_.insert(snapshot.items[index].id, index);
    const auto snapshot_item = [&](uint32_t id) -> const LayoutItem * {
        const auto index = out.snapshot_items_.find(id);
        return index == LayoutIdIndex::missing ? nullptr : &snapshot.items[index];
    };
    {
        std::size_t pass_capacity = 1;
        if (custom_paints)
            for (const auto &[node_id, custom_plan] : *custom_paints) {
                (void)node_id;
                if (custom_plan)
                    pass_capacity += custom_plan->passes.size();
            }
        out.plan_.passes.reserve(pass_capacity);
        out.append_pass({main_target, {}, load_existing, {}});
        std::vector<LayoutRect> clips;
        uint32_t transient_slot = 1;
        uint32_t transient_target_slot =
            (static_cast<uint16_t>(main_target.value) == kFirstCompositorRenderTargetSlot)
                ? kFirstCompositorRenderTargetSlot + 1
                : kFirstCompositorRenderTargetSlot;
        // Composite wrappers are compiled by Compositor, whose first private
        // target is 0x8000. Keep the retained-content target in the adjacent
        // reserved range so the wrapper cannot sample its own layer target.
        uint32_t composite_content_slot = kLastRasterContentRenderTargetSlot;
        std::size_t current_main_pass = 0;

        struct RasterRoot {
            uint32_t node_id = 0;
            std::size_t first = 0;
            std::size_t last = 0;
            LayoutRect bounds{};
            std::array<float, 6> world_to_cache{};
            std::array<float, 6> cache_to_world{};
            LayoutRect outer_clip{};
        };
        const auto belongs_to = [&snapshot, &snapshot_item](uint32_t node_id, uint32_t root_id) {
            for (std::size_t depth = 0; node_id && depth <= snapshot.items.size(); ++depth) {
                if (node_id == root_id)
                    return true;
                const auto *item = snapshot_item(node_id);
                if (!item || item->parent_id == node_id)
                    return false;
                node_id = item->parent_id;
            }
            return false;
        };
        std::vector<RasterRoot> raster_roots;
        if (raster_paint_nodes) {
            for (const uint32_t node_id : *raster_paint_nodes) {
                const auto *item = snapshot_item(node_id);
                if (!item || item->visual_kind == LayoutVisualKind::Custom)
                    continue;
                bool has_cached_parent = false;
                uint32_t parent = item->parent_id;
                for (std::size_t depth = 0; parent && depth <= snapshot.items.size(); ++depth) {
                    if (raster_paint_nodes->contains(parent)) {
                        has_cached_parent = true;
                        break;
                    }
                    const auto *parent_item = snapshot_item(parent);
                    if (!parent_item || parent_item->parent_id == parent)
                        break;
                    parent = parent_item->parent_id;
                }
                if (has_cached_parent)
                    continue;

                std::array<float, 6> inverse_root{};
                if (!inverse_transform(item->transform, inverse_root))
                    return fail(error, 0, "raster subtree transform is not invertible");
                const std::array<float, 6> base = compose_transform(
                    {1.0f, 0.0f, 0.0f, 1.0f, -item->bounds.x, -item->bounds.y}, inverse_root);
                const std::array<float, 6> root_local =
                    compose_transform(base, transform_array(item->transform));
                LayoutRect local_bounds =
                    transform_bounds(item->bounds, transform_layout(root_local));
                std::size_t first = snapshot.primitives.size();
                std::size_t last = 0;
                for (std::size_t index = 0; index < snapshot.primitives.size(); ++index) {
                    const auto &primitive = snapshot.primitives[index];
                    if (!belongs_to(primitive.node_id, node_id))
                        continue;
                    first = std::min(first, index);
                    last = std::max(last, index);
                    if (primitive.kind != LayoutPrimitiveKind::ClipBegin &&
                        primitive.kind != LayoutPrimitiveKind::ClipEnd &&
                        finite_rect(primitive.bounds))
                        local_bounds = union_bounds(
                            local_bounds,
                            transform_bounds(primitive.bounds,
                                             transform_layout(compose_transform(
                                                 base, transform_array(primitive.transform)))));
                }
                if (first == snapshot.primitives.size() || local_bounds.width <= 0.0f ||
                    local_bounds.height <= 0.0f)
                    continue;
                RasterRoot root;
                root.node_id = node_id;
                root.first = first;
                root.last = last;
                root.bounds = local_bounds;
                root.world_to_cache = compose_transform(
                    {1.0f, 0.0f, 0.0f, 1.0f, -local_bounds.x, -local_bounds.y}, base);
                root.cache_to_world =
                    compose_transform(transform_array(item->transform),
                                      {1.0f, 0.0f, 0.0f, 1.0f, item->bounds.x + local_bounds.x,
                                       item->bounds.y + local_bounds.y});
                raster_roots.push_back(root);
            }
            std::sort(raster_roots.begin(), raster_roots.end(),
                      [](const RasterRoot &left, const RasterRoot &right) {
                          return left.first < right.first;
                      });
        }
        constexpr std::size_t no_raster_root = std::numeric_limits<std::size_t>::max();
        std::size_t active_raster_root = no_raster_root;
        ResourceId active_raster_target{};
        std::unordered_set<uint32_t> appended_custom_nodes;
        std::vector<DisplayList> composite_display_lists;
        std::vector<RenderPlan> composite_plan_storage;
        std::unordered_map<uint32_t, const RenderPlan *> composite_plans;
        if (custom_composites) {
            composite_display_lists.reserve(custom_composites->size());
            composite_plan_storage.reserve(custom_composites->size());
            composite_plans.reserve(custom_composites->size());
        }
        const auto composite_plan_for = [&](uint32_t node_id, ResourceId content_target,
                                            std::size_t primitive_index) -> const RenderPlan * {
            if (!custom_composites)
                return nullptr;
            const auto found = custom_composites->find(node_id);
            if (found == custom_composites->end() || !found->second)
                return nullptr;
            const auto existing = composite_plans.find(node_id);
            if (existing != composite_plans.end())
                return existing->second;

            composite_display_lists.emplace_back();
            auto &wrapped_list = composite_display_lists.back();
            if (!insert_content_target(*found->second, content_target, wrapped_list)) {
                fail(error, primitive_index, "invalid custom-paint composite metadata");
                composite_display_lists.pop_back();
                return nullptr;
            }
            composite_plan_storage.emplace_back();
            auto &wrapped_plan = composite_plan_storage.back();
            Compositor compositor;
            CompositorError compositor_error{};
            if (!compositor.compile(wrapped_list, main_target, wrapped_plan, &compositor_error)) {
                fail(error, primitive_index,
                     compositor_error.message ? compositor_error.message
                                               : "invalid custom-paint composite metadata");
                composite_plan_storage.pop_back();
                composite_display_lists.pop_back();
                return nullptr;
            }
            const auto *result = &wrapped_plan;
            composite_plans.emplace(node_id, result);
            return result;
        };
        const auto append_custom_plan =
            [&](const RenderPlan &custom_plan, std::size_t primitive_index,
                ResourceId destination_target, std::size_t destination_pass,
            const std::array<float, 6> *command_transform = nullptr,
            const LayoutRect *clip_override = nullptr,
            uint32_t cache_revision = 0,
            bool preserve_bounded_target_local_commands = false) -> bool {
            const auto &primitive = snapshot.primitives[primitive_index];
            std::unordered_map<uint32_t, ResourceId> remapped_targets;
            for (const auto &pass : custom_plan.passes) {
                if (pass.target.value == main_target.value ||
                    remapped_targets.contains(pass.target.value))
                    continue;
                if (transient_target_slot > std::numeric_limits<uint16_t>::max())
                    return fail(error, primitive_index, "custom render-target limit exceeded");
                remapped_targets.emplace(
                    pass.target.value,
                    make_resource_id(ResourceKind::RenderTarget, 1,
                                     static_cast<uint16_t>(transient_target_slot++)));
            }
            const std::array<float, 6> placement =
                command_transform ? *command_transform : custom_local_to_world(primitive);
            std::array<float, 4> clip{};
            const bool has_clip = clip_override || !clips.empty();
            if (clip_override) {
                clip = {clip_override->x, clip_override->y, clip_override->width,
                        clip_override->height};
            } else if (has_clip) {
                clip = {clips.back().x, clips.back().y, clips.back().width, clips.back().height};
            }
            RenderPlanEmbedOptions options;
            options.source_main_target = main_target;
            options.destination_main_target = destination_target;
            options.placement = placement;
            options.pixel_scale = pixel_scale;
            options.target_remap = &remapped_targets;
            options.destination_main_pass = destination_pass;
            options.has_clip = has_clip;
            options.clip = clip;
            options.has_command_transform = command_transform != nullptr;
            if (command_transform)
                options.command_transform = *command_transform;
            options.preserve_bounded_target_local_commands =
                preserve_bounded_target_local_commands;
            options.cache_revision = cache_revision;
            if (primitive.content_revision && primitive.geometry_revision && primitive.composite_revision)
                options.retained_node_id = primitive.node_id;
            RenderPlanEmbedError embed_error;
            if (!append_embedded_render_plan(custom_plan, options, out.plan_, &embed_error))
                return fail(error, primitive_index,
                            embed_error.message ? embed_error.message
                                                : "custom render-plan embedding failed");
            return true;
        };
        const auto append_custom_with_composite =
            [&](const RenderPlan &content_plan, uint32_t node_id, std::size_t primitive_index,
                ResourceId destination_target, std::size_t destination_pass, bool raster,
                const std::array<float, 6> *command_transform = nullptr,
                const LayoutRect *clip_override = nullptr) -> bool {
            if (composite_content_slot < kFirstTransientRenderTargetSlot)
                return fail(error, primitive_index, "custom render-target limit exceeded");
            const auto &primitive = snapshot.primitives[primitive_index];
            const auto *scene_item = snapshot_item(primitive.node_id);
            const uint32_t content_revision =
                scene_item ? scene_item->content_revision : primitive.content_revision;
            const uint32_t composite_revision =
                scene_item ? scene_item->composite_revision : primitive.composite_revision;
            const LayoutRect content_clip{0.0f, 0.0f, primitive.bounds.width,
                                          primitive.bounds.height};
            const ResourceId content_target = make_resource_id(
                ResourceKind::RenderTarget, 1, static_cast<uint16_t>(composite_content_slot--));
            RenderPass content_pass;
            content_pass.target = content_target;
            content_pass.kind = raster ? RenderPassKind::Raster : RenderPassKind::Draw;
            const std::array<float, 6> content_transform{
                1.0f, 0.0f, 0.0f, 1.0f, 0.0f, 0.0f};
            if (finite_rect(primitive.bounds)) {
                content_pass.target_descriptor.logical_width = primitive.bounds.width;
                content_pass.target_descriptor.logical_height = primitive.bounds.height;
                // Content commands are already in device coordinates. Allocate
                // the same device extent before the outer effect samples them.
                const double width = std::ceil(static_cast<double>(primitive.bounds.width) * pixel_scale);
                const double height = std::ceil(static_cast<double>(primitive.bounds.height) * pixel_scale);
                if (!std::isfinite(width) || !std::isfinite(height) ||
                    width > std::numeric_limits<int>::max() || height > std::numeric_limits<int>::max())
                    return fail(error, primitive_index, "custom composite dimensions exceed target limit");
                content_pass.target_descriptor.width = std::max(1, static_cast<int>(width));
                content_pass.target_descriptor.height = std::max(1, static_cast<int>(height));
            }
            out.append_pass(std::move(content_pass));
            const std::size_t content_pass_index = out.plan_.passes.size() - 1;
            if (!append_custom_plan(content_plan, primitive_index, content_target,
                                    content_pass_index, &content_transform, &content_clip,
                                    content_revision))
                return false;

            const RenderPlan *composite_plan =
                composite_plan_for(node_id, content_target, primitive_index);
            if (!composite_plan)
                return false;
            if (raster) {
                RenderPass continuation;
                continuation.target = main_target;
                continuation.load_existing = true;
                out.append_pass(std::move(continuation));
                current_main_pass = out.plan_.passes.size() - 1;
                destination_target = main_target;
                destination_pass = current_main_pass;
            }
            if (!append_custom_plan(*composite_plan, primitive_index, destination_target,
                                    destination_pass, command_transform, clip_override,
                                    composite_revision, true))
                return false;
            if (raster) {
                bool found_consumer = false;
                for (const auto &pass : out.plan_.passes) {
                    const bool consumes_content = std::any_of(
                        pass.commands.begin(), pass.commands.end(), [&](const RenderCommand &command) {
                            return command.kind == RenderCommandKind::CompositeTarget &&
                                   command.resource.value == content_target.value;
                        });
                    if (!consumes_content)
                        continue;
                    out.plan_.dependencies.push_back({content_target, pass.target});
                    found_consumer = true;
                }
                if (!found_consumer)
                    return fail(error, primitive_index,
                                "rasterized custom composite has no content consumer");
            }
            return true;
        };
        const auto append_custom_for_primitive = [&](std::size_t primitive_index) -> bool {
            if (!custom_paints)
                return true;
            const auto &primitive = snapshot.primitives[primitive_index];
            if (!appended_custom_nodes.insert(primitive.node_id).second)
                return true;
            const auto found = custom_paints->find(primitive.node_id);
            if (found == custom_paints->end() || !found->second)
                return true;
            const auto *scene_item = snapshot_item(primitive.node_id);
            const uint32_t content_revision =
                scene_item ? scene_item->content_revision : primitive.content_revision;
            const bool has_composite =
                custom_composites && custom_composites->contains(primitive.node_id);
            // Floating custom layers may be emitted outside ancestor scissor
            // commands, whose inherited scissors may use pre-scroll coordinates.
            // Resolved geometry already carries the complete viewport-space clip.
            const bool has_node_clip = scene_item || !clips.empty();
            LayoutRect node_clip = scene_item ? scene_item->clip_bounds : LayoutRect{};
            if (!clips.empty() && (!scene_item || active_raster_root != no_raster_root))
                node_clip = scene_item ? intersect(node_clip, clips.back()) : clips.back();
            if (active_raster_root != no_raster_root) {
                const auto &root = raster_roots[active_raster_root];
                const auto node_local_to_world = custom_local_to_world(primitive);
                const auto destination_transform =
                    compose_transform(root.world_to_cache, node_local_to_world);
                const LayoutRect local_clip =
                    !has_node_clip
                        ? LayoutRect{}
                        : transform_bounds(node_clip, transform_layout(root.world_to_cache));
                if (has_composite)
                    return append_custom_with_composite(
                        *found->second, primitive.node_id, primitive_index, active_raster_target,
                        current_main_pass, false, &destination_transform,
                        has_node_clip ? &local_clip : nullptr);
                return append_custom_plan(*found->second, primitive_index, active_raster_target,
                                          current_main_pass, &destination_transform,
                                          has_node_clip ? &local_clip : nullptr,
                                          content_revision);
            }
            const auto node_local_to_world = custom_local_to_world(primitive);
            const bool raster =
                raster_paint_nodes && raster_paint_nodes->contains(primitive.node_id);
            if (has_composite)
                return append_custom_with_composite(*found->second, primitive.node_id,
                                                    primitive_index, main_target, current_main_pass,
                                                    raster, &node_local_to_world,
                                                    has_node_clip ? &node_clip : nullptr);
            if (!raster)
                return append_custom_plan(*found->second, primitive_index, main_target,
                                          current_main_pass, &node_local_to_world,
                                          has_node_clip ? &node_clip : nullptr,
                                          content_revision);
            if (has_node_clip && (node_clip.width <= 0.0f || node_clip.height <= 0.0f))
                return true;
            const double raster_width = std::ceil(static_cast<double>(primitive.bounds.width) * pixel_scale);
            const double raster_height = std::ceil(static_cast<double>(primitive.bounds.height) * pixel_scale);
            if (raster_width <= 0 || raster_height <= 0)
                return true;
            if (!std::isfinite(raster_width) || !std::isfinite(raster_height) ||
                raster_width > std::numeric_limits<int>::max() ||
                raster_height > std::numeric_limits<int>::max())
                return fail(error, primitive_index, "raster cache dimensions exceed target limit");
            if (transient_target_slot > std::numeric_limits<uint16_t>::max())
                return fail(error, primitive_index, "raster cache target limit exceeded");
            const ResourceId raster_target = make_resource_id(
                ResourceKind::RenderTarget, 1, static_cast<uint16_t>(transient_target_slot++));
            RenderPass raster_pass;
            raster_pass.target = raster_target;
            raster_pass.kind = RenderPassKind::Raster;
            // Cache in the painter's local plane, independent of viewport placement.
            const LayoutRect local_bounds{0.0f, 0.0f, primitive.bounds.width,
                                          primitive.bounds.height};
            raster_pass.target_descriptor.logical_width = local_bounds.width;
            raster_pass.target_descriptor.logical_height = local_bounds.height;
            raster_pass.target_descriptor.width = static_cast<int>(raster_width);
            raster_pass.target_descriptor.height = static_cast<int>(raster_height);
            out.append_pass(std::move(raster_pass));
            const std::size_t raster_pass_index = out.plan_.passes.size() - 1;
            const std::array<float, 6> local_transform{1, 0, 0, 1, 0, 0};
            if (!append_custom_plan(*found->second, primitive_index, raster_target,
                                    raster_pass_index, &local_transform,
                                    &local_bounds, content_revision))
                return false;
            out.plan_.dependencies.push_back({raster_target, main_target});
            RenderPass continuation;
            continuation.target = main_target;
            continuation.load_existing = true;
            RenderCommand composite{RenderCommandKind::CompositeTarget, raster_target,
                                    0.0f, 0.0f, local_bounds.width, local_bounds.height};
            composite.transform = device_transform(transform_layout(node_local_to_world), pixel_scale);
            // Apply the inherited viewport clip only at composition, so moving
            // or partially revealing the painter can reuse its local pixels.
            if (has_node_clip) set_scissor(composite, node_clip, pixel_scale);
            continuation.commands.push_back(std::move(composite));
            out.append_pass(std::move(continuation));
            current_main_pass = out.plan_.passes.size() - 1;
            return true;
        };
        const auto begin_raster_root = [&](std::size_t root_index) -> bool {
            auto &root = raster_roots[root_index];
            if (transient_target_slot > std::numeric_limits<uint16_t>::max())
                return fail(error, root.first, "raster cache target limit exceeded");
            active_raster_target = make_resource_id(ResourceKind::RenderTarget, 1,
                                                    static_cast<uint16_t>(transient_target_slot++));
            RenderPass pass;
            pass.target = active_raster_target;
            pass.kind = RenderPassKind::Raster;
            pass.target_descriptor.logical_width = root.bounds.width;
            pass.target_descriptor.logical_height = root.bounds.height;
            out.append_pass(std::move(pass));
            root.outer_clip = clips.empty() ? LayoutRect{} : clips.back();
            active_raster_root = root_index;
            current_main_pass = out.plan_.passes.size() - 1;
            return true;
        };
        const auto end_raster_root = [&]() {
            const auto &root = raster_roots[active_raster_root];
            out.plan_.dependencies.push_back({active_raster_target, main_target});
            RenderPass continuation;
            continuation.target = main_target;
            continuation.load_existing = true;
            RenderCommand composite{RenderCommandKind::CompositeTarget,
                                    active_raster_target,
                                    0.0f,
                                    0.0f,
                                    root.bounds.width,
                                    root.bounds.height};
            composite.transform = root.cache_to_world;
            if (root.outer_clip.width > 0.0f && root.outer_clip.height > 0.0f)
                set_scissor(composite, root.outer_clip, pixel_scale);
            continuation.commands.push_back(std::move(composite));
            out.append_pass(std::move(continuation));
            current_main_pass = out.plan_.passes.size() - 1;
            active_raster_root = no_raster_root;
            active_raster_target = {};
        };
        const auto close_raster_if_last = [&](std::size_t index) {
            if (active_raster_root != no_raster_root &&
                index == raster_roots[active_raster_root].last)
                end_raster_root();
        };
        const auto draw_transform_for = [&](const LayoutPrimitive &primitive, std::size_t root_index) {
            if (root_index == no_raster_root)
                return primitive.transform;
            return transform_layout(
                compose_transform(raster_roots[root_index].world_to_cache,
                                  transform_array(primitive.transform)));
        };

        bool has_text = false;
        for (const auto &primitive : snapshot.primitives)
            has_text = has_text || primitive.kind == LayoutPrimitiveKind::Text;

        if (has_text) {
            if (!text_engine_source && !out.text_engine_)
                out.text_engine_ = std::make_unique<TextEngine>(fonts_);
            TextEngine *text = out.text_engine();
            if (!text || !text->valid())
                return fail(error, 0, "text renderer is unavailable");

            // Phase 1: shape and rasterize every visible label before any UVs
            // are published. The retained ID table avoids shaping inline text
            // again and reuses its storage on subsequent frames.
            out.text_layout_ids_.resize(snapshot.primitives.size(), 0);
            out.text_raster_scales_.resize(snapshot.primitives.size(), 0.0f);
            out.snapshot_text_layouts_.reset(snapshot.text_layouts.size());
            for (std::size_t index = 0; index < snapshot.text_layouts.size(); ++index)
                out.snapshot_text_layouts_.insert(snapshot.text_layouts[index].id, index);
            const uint64_t preparation_atlas = text->atlas_generation_key();
            bool reused_atlas = false;
            std::size_t root_cursor = 0;
            for (std::size_t index = 0; index < snapshot.primitives.size(); ++index) {
                const auto &primitive = snapshot.primitives[index];
                if (!primitive.visible || primitive.kind != LayoutPrimitiveKind::Text || primitive.text.empty())
                    continue;
                if (primitive.text_style.font_size <= 0.0f)
                    return fail(error, index, "layout text preparation input is invalid");
                const LayoutTextLayout *text_layout = nullptr;
                if (primitive.text_layout_id) {
                    const auto found = out.snapshot_text_layouts_.find(primitive.text_layout_id);
                    if (found == LayoutIdIndex::missing ||
                        primitive.text_line_index >= snapshot.text_layouts[found].lines.size())
                        return fail(error, index, "layout text layout ID is invalid");
                    text_layout = &snapshot.text_layouts[found];
                    if (!text->has_layout(text_layout->id))
                        return fail(error, index, "layout text resource is unavailable");
                } else {
                    const float width = std::max(primitive.bounds.width, 1.0f);
                    TextLayoutOptions options;
                    options.font_size = primitive.text_style.font_size;
                    options.letter_spacing = primitive.text_style.letter_spacing;
                    options.line_height = primitive.paragraph_style.line_height;
                    options.tab_width = primitive.paragraph_style.tab_width;
                    options.family = primitive.text_style.family;
                    options.wrap = TextWrapMode::None;
                    options.alignment = primitive.paragraph_style.alignment;
                    options.direction = primitive.paragraph_style.direction;
                    if (!text->layout_utf8(primitive.text.c_str(), width, options))
                        return fail(error, index, "layout text shaping failed");
                }

                const auto layout_id = text_layout ? text_layout->id : text->active_layout_id();
                out.text_layout_ids_[index] = layout_id;
                while (root_cursor < raster_roots.size() && raster_roots[root_cursor].last < index)
                    ++root_cursor;
                const auto root_index = root_cursor < raster_roots.size() &&
                    raster_roots[root_cursor].first <= index ? root_cursor : no_raster_root;
                const auto transform = device_transform(draw_transform_for(primitive, root_index), pixel_scale);
                const auto raster_scale = text_raster_scale_for_transform(transform.data());
                if (!raster_scale.key)
                    return fail(error, index, "layout text raster scale is invalid");
                out.text_raster_scales_[index] = raster_scale.value;
                bool prepared = false;
                if (incremental) {
                    const auto cached = out.segments_.find(primitive.node_id);
                    const bool node_unchanged = changed_nodes && !changed_nodes->count(primitive.node_id);
                    if (cached != out.segments_.end())
                        for (const auto &segment : cached->second)
                            if (segment.kind == LayoutPrimitiveKind::Text && segment.line == primitive.text_line_index &&
                                segment.glyphs && segment.glyphs->layout_id == layout_id &&
                                segment.glyphs->pixel_scale == raster_scale.value &&
                                segment.font_generation == text->font_collection_generation() &&
                                segment.atlas_generation == preparation_atlas) {
                                const auto current = glyphs_current(*text, *segment.glyphs, node_unchanged, verify);
                                if (!current)
                                    return fail(error, index, "an unchanged node's glyphs are no longer current");
                                if (!*current)
                                    continue;
                                prepared = reused_atlas = true;
                                break;
                            }
                }
                if (prepared) continue;
                if (!text->prepare_glyph_atlas(layout_id, text_layout ?
                        static_cast<int32_t>(primitive.text_line_index) : -1, raster_scale.value, GlyphMode::Alpha))
                    return fail(error, index, "layout glyph atlas preparation failed");
            }
            if (reused_atlas && text->atlas_generation_key() != preparation_atlas) {
                // A new label can repack or evict atlas entries after a reused label was visited.
                // Settle all current lines before any cached or fresh UVs are published.
                for (std::size_t index = 0; index < snapshot.primitives.size(); ++index) {
                    if (!out.text_layout_ids_[index]) continue;
                    const auto &primitive = snapshot.primitives[index];
                    if (!text->prepare_glyph_atlas(out.text_layout_ids_[index], primitive.text_layout_id ?
                            static_cast<int32_t>(primitive.text_line_index) : -1, out.text_raster_scales_[index], GlyphMode::Alpha))
                        return fail(error, index, "layout glyph atlas settlement failed");
                }
            }
        }

        // Phase 2: emit the plan against the settled atlas. Fail before handing
        // out a frame if publication unexpectedly changes atlas coordinates.
        const auto *frame_text = out.text_engine();
        const uint64_t atlas_generation = frame_text ? frame_text->atlas_generation_key() : 0;
        const auto clip_for = [&](const LayoutRect &clip) {
            if (active_raster_root == no_raster_root)
                return clip;
            return transform_bounds(
                clip, transform_layout(raster_roots[active_raster_root].world_to_cache));
        };
        for (std::size_t index = 0; index < snapshot.primitives.size(); ++index) {
            const auto &primitive = snapshot.primitives[index];
            if (active_raster_root == no_raster_root) {
                for (std::size_t root_index = 0; root_index < raster_roots.size(); ++root_index) {
                    if (raster_roots[root_index].first == index && !begin_raster_root(root_index))
                        return false;
                }
            }
            if (primitive.kind == LayoutPrimitiveKind::ClipBegin) {
                if (!finite_rect(primitive.bounds))
                    return fail(error, index, "layout clip rectangle is invalid");
                LayoutRect clip = transform_bounds(primitive.bounds, primitive.transform);
                if (!clips.empty())
                    clip = intersect(clips.back(), clip);
                clips.push_back(clip);
                close_raster_if_last(index);
                continue;
            }
            if (primitive.kind == LayoutPrimitiveKind::ClipEnd) {
                if (clips.empty())
                    return fail(error, index, "layout clip stack underflow");
                clips.pop_back();
                close_raster_if_last(index);
                continue;
            }
            if (primitive.kind == LayoutPrimitiveKind::Border)
                return fail(error, index, "layout borders are not supported yet");
            if (!primitive.visible) {
                close_raster_if_last(index);
                continue;
            }
            if (!finite_rect(primitive.bounds) || !valid_color(primitive.color) ||
                (primitive.kind == LayoutPrimitiveKind::Rectangle && !valid_radii(primitive)))
                return fail(error, index, "layout primitive is invalid");
            if (primitive.kind == LayoutPrimitiveKind::Custom) {
                if (!append_custom_for_primitive(index))
                    return false;
                close_raster_if_last(index);
                continue;
            }

            // Floating shapes and text can be emitted outside ancestor scissor
            // commands, just like custom painters. Use the resolved scene clip
            // so nested scrollbars cannot paint beyond their scrolled viewport.
            // Cached subtrees retain local scissors; their outer clip belongs
            // to the composite, so scrolling does not change cached pixels.
            const auto *scene_item = active_raster_root == no_raster_root ? snapshot_item(primitive.node_id) : nullptr;
            const bool has_primitive_clip = scene_item || !clips.empty();
            LayoutRect primitive_clip = scene_item ? scene_item->clip_bounds : LayoutRect{};
            if (!clips.empty() && (!scene_item || active_raster_root != no_raster_root))
                primitive_clip = scene_item ? intersect(primitive_clip, clips.back()) : clips.back();
            const LayoutTransform segment_transform = draw_transform_for(primitive, active_raster_root);
            const LayoutRect segment_clip = has_primitive_clip ? clip_for(primitive_clip) : LayoutRect{};
            LayoutRenderFrame::Segment *segment = nullptr;
            if (incremental && primitive.content_revision && primitive.geometry_revision &&
                primitive.composite_revision) {
                auto &segments = out.segments_[primitive.node_id];
                if (!segments.empty() && (segments.front().content_revision != primitive.content_revision ||
                    segments.front().geometry_revision != primitive.geometry_revision ||
                    segments.front().composite_revision != primitive.composite_revision))
                    segments.clear();
                for (auto &entry : segments)
                    if (entry.kind == primitive.kind && entry.line == primitive.text_line_index) {
                        segment = &entry;
                        break;
                    }
                if (!segment) {
                    segments.emplace_back();
                    segment = &segments.back();
                    segment->kind = primitive.kind;
                    segment->line = primitive.text_line_index;
                }
            } else if (incremental) {
                out.invalidate_node(primitive.node_id);
            }
            // Prepared geometry depends on the transform's linear part, not its translation or the clip, and on what
            // its content generation hashes (bounds, radii, colour, text): a reused segment is placed and scissored for
            // this frame.
            const auto matches_segment = [&](uint64_t publication) {
                if (!segment) return false;
                return segment->content_revision == primitive.content_revision &&
                    segment->geometry_revision == primitive.geometry_revision &&
                    segment->composite_revision == primitive.composite_revision &&
                    segment->pixel_scale == pixel_scale && segment->transform.a == segment_transform.a &&
                    segment->transform.b == segment_transform.b && segment->transform.c == segment_transform.c &&
                    segment->transform.d == segment_transform.d && segment->publication == publication;
            };
            // A node no submit since the last compile changed keeps what its segment was prepared from, so its content
            // generation is the segment's; it is computed again only to verify that.
            const bool node_unchanged = changed_nodes && !changed_nodes->count(primitive.node_id);
            const auto checked_generation = [&](bool reusable, uint64_t kept, auto compute) -> std::optional<uint64_t> {
                if (reusable && node_unchanged && !verify) return kept;
                const uint64_t generation = compute();
                if (reusable && node_unchanged && generation != kept) return std::nullopt;
                return generation;
            };
            // A kept mesh under a scroll container is drawn with the container's whole-pixel translation, so the meshes a
            // scroll moves together draw with the same uniforms and can share a draw (ADR 0010, section 6).
            const auto place_anchor = [&](RenderCommand &command) {
                command.anchored = false;
                command.placement_shift = {0.0f, 0.0f};
                if (!scene_item || scene_item->anchor_index == kInvalidLayoutIndex ||
                    scene_item->anchor_index >= snapshot.items.size())
                    return;
                const auto anchor = device_transform(snapshot.items[scene_item->anchor_index].transform, pixel_scale);
                command.anchored = true;
                command.placement_shift = {std::floor(anchor[4]), std::floor(anchor[5])};
            };
            // Where this frame puts a command: its scissor, from this frame's clip.
            const auto place_scissor = [&](RenderCommand &command) {
                command.has_scissor = false;
                command.scissor_x = command.scissor_y = command.scissor_width = command.scissor_height = 0.0f;
                if (has_primitive_clip) set_scissor(command, segment_clip, pixel_scale);
            };
            const auto remember_segment = [&](const RenderCommand &command, uint64_t publication) {
                ++out.compiled_segments_;
                if (!segment) return;
                segment->content_revision = primitive.content_revision;
                segment->geometry_revision = primitive.geometry_revision;
                segment->composite_revision = primitive.composite_revision;
                segment->pixel_scale = pixel_scale;
                segment->transform = segment_transform;
                segment->publication = publication;
                segment->command = command;
                segment->command.resource = {};
            };
            if (primitive.kind == LayoutPrimitiveKind::Rectangle) {
                if (primitive.bounds.width <= 0.0f || primitive.bounds.height <= 0.0f) {
                    close_raster_if_last(index);
                    continue;
                }
                if (transient_slot > kMaxTransientSlot)
                    return fail(error, index, "layout render resource limit exceeded");
                const ResourceId id = make_resource_id(ResourceKind::Path, kTransientGeneration,
                                                       static_cast<uint16_t>(transient_slot++));
                RenderCommand command;
                std::shared_ptr<const PreparedPath> prepared;
                // Tessellated with the transform's linear part; the command's transform carries the translation.
                const auto device = device_transform(segment_transform, pixel_scale);
                const bool reusable = matches_segment(0) && segment->path;
                const auto checked = checked_generation(reusable, reusable ? segment->command.content_generation : 0, [&] {
                    auto generation_primitive = primitive;
                    generation_primitive.transform = segment_transform;
                    return primitive_content_generation(generation_primitive, nullptr, 0, pixel_scale);
                });
                if (!checked) return fail(error, index, "an unchanged node's rectangle content changed");
                const uint64_t generation = *checked;
                if (reusable && segment->command.content_generation == generation) {
                    prepared = segment->path;
                    command = segment->command;
                    ++out.reused_segments_;
                } else {
                    auto path_resource = std::make_shared<PreparedPath>();
                    NanoVGPath path;
                    append_rounded_rect(path, primitive.bounds, primitive);
                    PathPreparationParams params;
                    params.device_pixel_ratio = pixel_scale;
                    params.transform = {device[0], device[1], device[2], device[3], 0.0f, 0.0f};
                    PreparedGeometry geometry;
                    if (!path.valid() || !prepare_fill(path, params, geometry) ||
                        !path_resource->set(PreparedPathKind::Fill, geometry, solid_paint(primitive.color)))
                        return fail(error, index, "layout rectangle preparation failed");
                    prepared = std::move(path_resource);
                    command.kind = RenderCommandKind::Path;
                    command.content_generation = generation;
                    if (primitive.content_revision && primitive.geometry_revision && primitive.composite_revision)
                        command.retained_node_id = primitive.node_id;
                    remember_segment(command, 0);
                    if (segment) segment->path = prepared;
                }
                command.transform = {1.0f, 0.0f, 0.0f, 1.0f, device[4], device[5]};
                place_scissor(command);
                place_anchor(command);
                command.resource = id;
                if (!out.resources_.bind_path(id, *prepared, 0, command.content_generation))
                    return fail(error, index, "layout path resource binding failed");
                if (!out.owned_resources_.bind_path(id, prepared, 0, command.content_generation))
                    out.sealable_ = false;
                out.paths_.push_back(std::move(prepared));
                out.plan_.passes[current_main_pass].commands.push_back(std::move(command));
                if (!append_custom_for_primitive(index))
                    return false;
                close_raster_if_last(index);
                continue;
            }
            if (primitive.kind == LayoutPrimitiveKind::Text) {
                if (primitive.text.empty()) {
                    close_raster_if_last(index);
                    continue;
                }
                TextEngine *text = out.text_engine();
                if (!text || primitive.text_style.font_size <= 0.0f ||
                    transient_slot > kMaxTransientSlot)
                    return fail(error, index, "layout text preparation input is invalid");
                const auto layout_id = out.text_layout_ids_[index];
                const float raster_scale = out.text_raster_scales_[index];
                const GlyphTint tint{
                    color_byte(primitive.color.red), color_byte(primitive.color.green),
                    color_byte(primitive.color.blue), color_byte(primitive.color.alpha)};
                // Only the part of a very long line inside the clip is published.
                const LayoutTransform draw_transform = draw_transform_for(primitive, active_raster_root);
                GlyphWindow window;
                if (!clips.empty() && draw_transform.b == 0.0f && draw_transform.c == 0.0f &&
                    draw_transform.a != 0.0f) {
                    const LayoutRect clip = clip_for(clips.back());
                    const float left = (clip.x - draw_transform.tx) / draw_transform.a - primitive.bounds.x;
                    const float right = (clip.x + clip.width - draw_transform.tx) / draw_transform.a -
                                        primitive.bounds.x;
                    window = {std::min(left, right), std::max(left, right)};
                }
                std::shared_ptr<const PreparedGlyphs> snapshot;
                if (segment && segment->glyphs && matches_segment(segment->publication) &&
                    segment->glyphs->layout_id == layout_id && segment->glyphs->pixel_scale == raster_scale &&
                    segment->font_generation == text->font_collection_generation() &&
                    segment->atlas_generation == atlas_generation &&
                    segment->window.min_x == window.min_x && segment->window.max_x == window.max_x) {
                    const auto current = glyphs_current(*text, *segment->glyphs, node_unchanged, verify);
                    if (!current)
                        return fail(error, index, "an unchanged node's glyphs are no longer current");
                    if (*current)
                        snapshot = segment->glyphs;
                }
                if (!snapshot) snapshot = primitive.text_layout_id
                                    ? text->published_glyphs_for_line(
                                          layout_id, primitive.text_line_index, 0.0f, 0.0f,
                                          raster_scale, GlyphMode::Alpha, tint, {}, GlyphPreparation::PreparedAtlas,
                                          window)
                                    : text->published_glyphs(layout_id, 0.0f, 0.0f,
                                                             raster_scale, GlyphMode::Alpha, tint, {}, GlyphPreparation::PreparedAtlas);
                if (!snapshot)
                    return fail(error, index, "layout glyph preparation failed");
                const ResourceId id =
                    make_resource_id(ResourceKind::TextLayout, kTransientGeneration,
                                     static_cast<uint16_t>(transient_slot++));
                RenderCommand command;
                const bool reusable = matches_segment(snapshot->publication_key) && segment->glyphs == snapshot;
                const auto checked = checked_generation(reusable, reusable ? segment->command.content_generation : 0, [&] {
                    auto generation_primitive = primitive;
                    generation_primitive.transform = draw_transform;
                    return primitive_content_generation(generation_primitive, text, snapshot->publication_key,
                                                        pixel_scale);
                });
                if (!checked) return fail(error, index, "an unchanged node's text content changed");
                const uint64_t generation = *checked;
                if (reusable && segment->command.content_generation == generation) {
                    command = segment->command;
                    command.transform = device_transform(draw_transform, pixel_scale);
                    place_scissor(command);
                    ++out.reused_segments_;
                } else {
                    command = {RenderCommandKind::GlyphBatch, {}, primitive.bounds.x, primitive.bounds.y,
                               primitive.bounds.width, primitive.bounds.height};
                    command.content_generation = generation;
                    command.transform = device_transform(draw_transform, pixel_scale);
                    place_scissor(command);
                    if (primitive.content_revision && primitive.geometry_revision && primitive.composite_revision)
                        command.retained_node_id = primitive.node_id;
                    remember_segment(command, snapshot->publication_key);
                    if (segment) {
                        segment->glyphs = snapshot;
                        segment->window = window;
                        segment->font_generation = text->font_collection_generation();
                        segment->atlas_generation = text->atlas_generation_key();
                    }
                }
                if (segment) {
                    segment->font_generation = text->font_collection_generation();
                    segment->atlas_generation = text->atlas_generation_key();
                }
                place_anchor(command);
                command.resource = id;
                if (!out.resources_.bind_text(id, *snapshot, command.content_generation))
                    return fail(error, index, "layout text resource binding failed");
                if (!out.owned_resources_.bind_text(id, std::move(snapshot), command.content_generation))
                    out.sealable_ = false;
                out.plan_.passes[current_main_pass].commands.push_back(std::move(command));
                if (!append_custom_for_primitive(index))
                    return false;
                close_raster_if_last(index);
            }
        }
        if (active_raster_root != no_raster_root)
            end_raster_root();
        if (!clips.empty())
            return fail(error, snapshot.primitives.size(), "layout clip stack is unbalanced");
        if (frame_text && frame_text->atlas_generation_key() != atlas_generation)
            return fail(error, 0, "glyph publication changed the prepared atlas");
    }
    if (incremental && verify) {
        LayoutRenderFrame reference;
        if (!compile(snapshot, main_target, pixel_scale, reference, error, load_existing,
                     out.text_engine(), custom_paints, raster_paint_nodes, custom_composites))
            return false;
        RenderPlanBytes actual, expected;
        actual.frame(out.plan(), out.resources());
        expected.frame(reference.plan(), reference.resources());
        if (actual.bytes != expected.bytes) {
            const auto limit = std::min(actual.bytes.size(), expected.bytes.size());
            std::size_t offset = 0;
            while (offset < limit && actual.bytes[offset] == expected.bytes[offset]) ++offset;
            std::fprintf(stderr, "UI incremental render differs from full compile: byte=%zu size=%zu/%zu\n",
                         offset, actual.bytes.size(), expected.bytes.size());
            return fail(error, 0, "incremental render differs from full compile");
        }
    }
    return true;
}

} // namespace nkui
