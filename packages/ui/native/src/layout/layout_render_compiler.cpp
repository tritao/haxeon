#include "layout/layout_render_compiler.h"

#include "compositor/compositor.h"
#include "prepare/nanovg_path.h"
#include "prepare/text_engine.h"
#include "prepare/text_raster.h"
#include "render/render_cost.h"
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

namespace nkcanvas {
namespace {


bool fail(LayoutRenderCompileError *error, uint32_t node_id, const char *message) {
    if (error)
        *error = {node_id, message};
    return false;
}

enum class PrimitiveKind : uint8_t {
    Rectangle = 1,
    Border = 2,
    Text = 3,
    BoxShadow = 4,
    Custom = 6,
};

/* One thing a node draws: its background, border, a line of its text, or its custom content, where this frame draws it. */
struct Primitive {
    PrimitiveKind kind = PrimitiveKind::Rectangle;
    uint32_t node_id = 0;
    LayoutRect bounds{};
    LayoutTransform transform{};
    LayoutColor color{};
    float border_width = 0.0f;
    float radius_top_left = 0.0f;
    float radius_top_right = 0.0f;
    float radius_bottom_left = 0.0f;
    float radius_bottom_right = 0.0f;
    std::string text;
    TextStyle text_style{};
    ParagraphStyle paragraph_style{};
    TextLayoutId text_layout_id = 0;
    uint32_t text_line_index = 0;
    uint32_t content_revision = 0;
    uint32_t geometry_revision = 0;
    uint32_t composite_revision = 0;
};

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

bool valid_radii(const Primitive &primitive) {
    return std::isfinite(primitive.radius_top_left) && std::isfinite(primitive.radius_top_right) &&
           std::isfinite(primitive.radius_bottom_left) &&
           std::isfinite(primitive.radius_bottom_right) && primitive.radius_top_left >= 0.0f &&
           primitive.radius_top_right >= 0.0f && primitive.radius_bottom_left >= 0.0f &&
           primitive.radius_bottom_right >= 0.0f;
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
uint64_t primitive_content_generation(const Primitive &primitive,
                                      const TextEngine *text = nullptr,
                                      uint64_t glyph_generation = 0, float pixel_scale = 1.0f) {
    uint64_t hash = kContentHashOffset;
    hash_u32(hash, static_cast<uint32_t>(primitive.kind));
    hash_u32(hash, primitive.node_id);
    hash_float(hash, pixel_scale);
    if (!(primitive.kind == PrimitiveKind::Text && primitive.text_layout_id &&
          glyph_generation))
        hash_u32(hash, primitive.content_revision);
    for (const float value :
         {primitive.bounds.x, primitive.bounds.y, primitive.bounds.width, primitive.bounds.height,
          primitive.transform.a, primitive.transform.b, primitive.transform.c, primitive.transform.d,
          primitive.color.red, primitive.color.green, primitive.color.blue, primitive.color.alpha,
          primitive.border_width, primitive.radius_top_left, primitive.radius_top_right,
          primitive.radius_bottom_left, primitive.radius_bottom_right})
        hash_float(hash, value);
    hash_u32(hash, 1u);
    hash_string(hash, primitive.text);
    hash_u32(hash, static_cast<uint32_t>(primitive.text_style.family));
    hash_float(hash, primitive.text_style.font_size);
    hash_float(hash, primitive.text_style.letter_spacing);
    hash_u32(hash, primitive.text_style.font_weight);
    hash_u32(hash, static_cast<uint32_t>(primitive.text_style.font_style));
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

/*
 * Fast content generation for published text lines whose publication_key already encodes
 * line text/style/font/tint/window/raster_scale within the TextEngine.
 */
uint64_t published_text_content_generation(uint32_t node_id, const LayoutRect &bounds,
                                           const LayoutTransform &transform, float pixel_scale,
                                           TextLayoutId layout_id, uint32_t line_index,
                                           uint64_t publication_key) {
    uint64_t hash = kContentHashOffset;
    hash_u32(hash, static_cast<uint32_t>(PrimitiveKind::Text));
    hash_u32(hash, node_id);
    hash_float(hash, pixel_scale);
    hash_float(hash, bounds.x);
    hash_float(hash, bounds.y);
    hash_float(hash, bounds.width);
    hash_float(hash, bounds.height);
    hash_float(hash, transform.a);
    hash_float(hash, transform.b);
    hash_float(hash, transform.c);
    hash_float(hash, transform.d);
    hash_u64(hash, layout_id);
    hash_u32(hash, line_index);
    hash_u64(hash, publication_key);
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
std::array<float, 6> custom_local_to_world(const Primitive &primitive) {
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
 * paint scene's) keeps unchanged while the node is shown, so its glyphs are; they are checked anyway under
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

void LayoutRenderFrame::reset(bool keep_passes) {
    resources_.reset();
    owned_resources_.reset();
    sealable_ = true;
    reused_segments_ = compiled_segments_ = 0;
    text_engine_ = nullptr;
    if (keep_passes) return;
    keepable_ = false;
    command_buffers_.clear();
    for (auto pass = plan_.passes.rbegin(); pass != plan_.passes.rend(); ++pass) {
        pass->commands.clear();
        command_buffers_.push_back(std::move(pass->commands));
    }
    // Runs stay with the nodes they were compiled for; the passes only referred to them.
    plan_.passes.clear();
    plan_.dependencies.clear();
    plan_.isolated_layers = plan_.bounded_layers = 0;
}

void LayoutRenderFrame::own_commands_to_item(RenderPass &pass) {
    if (pass.commands.empty()) return;
    pass.items.push_back({nullptr, std::move(pass.commands)});
    pass.commands = {};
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

namespace {

constexpr uint8_t kRectanglePart = 1;
constexpr uint8_t kTextPart = 2;
constexpr uint8_t kBorderPart = 3;

/* Where a line of a node's text is, in layout space. */
LayoutRect line_bounds(const LayoutNode &record, const LayoutTextLine &line) {
    const auto &bounds = record.placement.bounds;
    return {bounds.x + record.placement.text_x + line.bounds.x, bounds.y + record.placement.text_y + line.bounds.y,
            line.bounds.width, line.bounds.height};
}

Primitive node_primitive(PrimitiveKind kind, const LayoutNode &record, const LayoutTransform &transform) {
    Primitive primitive;
    primitive.kind = kind;
    primitive.node_id = record.id;
    primitive.bounds = record.placement.bounds;
    primitive.transform = transform;
    primitive.content_revision = record.content_revision;
    primitive.geometry_revision = record.geometry_revision;
    primitive.composite_revision = record.composite_revision;
    return primitive;
}

bool same_linear(const LayoutTransform &left, const LayoutTransform &right) {
    return left.a == right.a && left.b == right.b && left.c == right.c && left.d == right.d;
}

} // namespace

bool LayoutRenderCompiler::compile(PaintScene &scene, ResourceId main_target, float pixel_scale,
                                   LayoutRenderFrame &out, LayoutRenderCompileError *error, bool load_existing,
                                   const CustomPaintPlans *custom_paints,
                                   const RasterPaintNodes *raster_paint_nodes,
                                   const CustomPaintComposites *custom_composites, bool incremental,
                                   bool request_verification) const {
    const bool verify = render_verification_available && request_verification;
    if (error)
        *error = {};
    if (!is_resource_id(main_target, ResourceKind::RenderTarget) || !std::isfinite(pixel_scale) ||
        pixel_scale <= 0.0f)
        return fail(error, 0, "invalid layout render input");
    TextEngine *text = scene.text_engine();
    if (!text || !text->valid())
        return fail(error, 0, "text renderer is unavailable");

    if (!incremental)
        out.clear_runs();
    const auto released = scene.take_released_slots();
    if (out.runs_.size() < scene.slot_limit())
        out.runs_.resize(scene.slot_limit());
    const auto &order = scene.order();
    const uint64_t fonts = text->font_collection_generation();
    // Starts the plan afresh: one main pass, the runs made into items in paint order.
    const auto start_full = [&] {
        out.reset();
        out.text_engine_ = text;
        for (auto &run : out.runs_) run.listed = run.custom_listed = false;
        out.listed_keys_.clear();
        out.custom_slots_.clear();
        out.listed_commands_ = 0;
        std::size_t pass_capacity = 1;
        if (custom_paints)
            for (const auto &[node_id, custom_plan] : *custom_paints) {
                (void)node_id;
                if (custom_plan)
                    pass_capacity += custom_plan->passes.size();
            }
        out.plan_.passes.reserve(pass_capacity);
        out.append_pass({main_target, {}, load_existing, {}});
    };
    uint32_t transient_target_slot = (static_cast<uint16_t>(main_target.value) == kFirstCompositorRenderTargetSlot)
                                         ? kFirstCompositorRenderTargetSlot + 1
                                         : kFirstCompositorRenderTargetSlot;
    // Composite wrappers are compiled by Compositor, whose first private target is 0x8000. Keep the retained-content
    // target in the adjacent reserved range so the wrapper cannot sample its own layer target.
    uint32_t composite_content_slot = kLastRasterContentRenderTargetSlot;
    std::size_t current_main_pass = 0;

    // Raster roots: a cached node's subtree, a contiguous range of the paint order drawn into its own target.
    struct RasterRoot {
        uint32_t node_id = 0;
        const PaintNode *node = nullptr;
        /* The cache's area in the window: what an axis no clip inside the subtree narrows spans. */
        LayoutRect extent{};
        std::size_t first = 0;
        std::size_t last = 0;
        LayoutRect bounds{};
        std::array<float, 6> world_to_cache{};
        std::array<float, 6> cache_to_world{};
        LayoutRect outer_clip{};
    };
    constexpr std::size_t no_raster_root = std::numeric_limits<std::size_t>::max();
    std::vector<RasterRoot> raster_roots;
    if (raster_paint_nodes && !raster_paint_nodes->empty()) {
        // Discover roots at their first painted member, which can precede the root itself.
        // The outermost cache owns nested caches. Slots avoid a hash lookup at every ancestor.
        constexpr std::size_t pending = no_raster_root - 1;
        std::vector<std::size_t> cache(scene.slot_limit(), no_raster_root);
        for (const uint32_t id : *raster_paint_nodes)
            if (const auto *node = scene.find(id)) cache[node->slot] = pending;

        for (std::size_t position = 0; position < order.size(); ++position) {
            const PaintNode &member = *order[position].node;
            const PaintNode *owner = nullptr;
            for (const PaintNode *at = &member; at; at = at->parent)
                if (cache[at->slot] != no_raster_root) owner = at;
            if (!owner || owner->record->visual_kind == LayoutVisualKind::Custom) continue;

            auto &index = cache[owner->slot];
            if (index == pending) {
                const LayoutTransform world = scene.world(*owner);
                const LayoutRect bounds = owner->record->placement.bounds;
                std::array<float, 6> inverse{};
                if (!inverse_transform(world, inverse))
                    return fail(error, owner->record->id, "raster subtree transform is not invertible");
                index = raster_roots.size();
                auto &root = raster_roots.emplace_back();
                root.node = owner;
                root.node_id = owner->record->id;
                root.first = position;
                root.world_to_cache = compose_transform({1.0f, 0.0f, 0.0f, 1.0f, -bounds.x, -bounds.y}, inverse);
                root.cache_to_world = transform_array(world);
                root.bounds = transform_bounds(bounds, transform_layout(
                    compose_transform(root.world_to_cache, root.cache_to_world)));
            }
            auto &root = raster_roots[index];
            root.last = position;
            const LayoutNode &record = *member.record;
            if (!record.paint.drawn) continue;
            const LayoutTransform to_cache =
                transform_layout(compose_transform(root.world_to_cache, transform_array(scene.world(member))));
            if ((record.style.background.alpha > 0.0f ||
                 (record.style.border_width > 0.0f && record.style.border_color.alpha > 0.0f) ||
                 record.style.shadow_color.alpha > 0.0f ||
                 record.visual_kind == LayoutVisualKind::Custom) &&
                finite_rect(record.placement.bounds)) {
                auto paint_bounds = record.placement.bounds;
                if (record.style.shadow_color.alpha > 0.0f) {
                    const float outset = std::max(0.0f, record.style.shadow_spread) +
                                         3.0f * record.style.shadow_blur_sigma;
                    const LayoutRect shadow_bounds{
                        paint_bounds.x + record.style.shadow_offset_x - outset,
                        paint_bounds.y + record.style.shadow_offset_y - outset,
                        std::max(0.0f, paint_bounds.width + 2.0f * outset),
                        std::max(0.0f, paint_bounds.height + 2.0f * outset)};
                    paint_bounds = union_bounds(paint_bounds, shadow_bounds);
                }
                root.bounds = union_bounds(root.bounds, transform_bounds(paint_bounds, to_cache));
            }
            if (member.text)
                for (const auto &line : member.text->lines)
                    if (line.text_length && finite_rect(line_bounds(record, line)))
                        root.bounds = union_bounds(root.bounds, transform_bounds(line_bounds(record, line), to_cache));
        }
        // Only compact after discovery, while the slot indices still refer to the original vector.
        std::erase_if(raster_roots, [](const RasterRoot &root) {
            return root.bounds.width <= 0.0f || root.bounds.height <= 0.0f;
        });
        for (auto &root : raster_roots) {
            const auto &bounds = root.node->record->placement.bounds;
            const auto &local = root.bounds;
            root.world_to_cache = compose_transform({1.0f, 0.0f, 0.0f, 1.0f, -local.x, -local.y}, root.world_to_cache);
            root.cache_to_world = compose_transform(root.cache_to_world,
                {1.0f, 0.0f, 0.0f, 1.0f, bounds.x + local.x, bounds.y + local.y});
            root.extent = transform_bounds({0.0f, 0.0f, local.width, local.height}, transform_layout(root.cache_to_world));
        }
    }

    // The nodes this compile looks at (ADR 0010, section 7): those whose records were set, and those whose run reads
    // something that moved without their record changing: a clip through a source that changed or moved with its
    // anchor, a linear transform through an anchor that changed it, and a glyph window when an anchor moved across.
    // Every node when what all runs were made with changed, or a raster-cached subtree is drawn.
    const auto set = scene.take_set();
    const uint64_t round = ++out.compile_round_;
    if (out.look_round_.size() < scene.slot_limit()) out.look_round_.resize(scene.slot_limit(), 0);
    bool every = !incremental || !raster_roots.empty() || pixel_scale != out.compiled_scale_ ||
        fonts != out.compiled_fonts_ || text->atlas_generation_key() != out.compiled_atlas_ ||
        scene.width() != out.compiled_width_ || scene.height() != out.compiled_height_;
    // Recorded again only when this compile succeeds: one that fails leaves the next to look at every node.
    out.compiled_scale_ = 0.0f;
    out.looked_.clear();
    const auto look_at = [&](const PaintNode &node) {
        if (out.look_round_[node.slot] == round) return;
        out.look_round_[node.slot] = round;
        out.looked_.push_back(&node);
    };
    auto &sources = out.sources_;
    sources.clear();
    const auto look_through = [&](const PaintNode &source) {
        sources.push_back(&source);
        while (!sources.empty()) {
            const PaintNode *at = sources.back();
            sources.pop_back();
            for (const PaintNode *clipped : at->clipped) {
                look_at(*clipped);
                sources.push_back(clipped);
            }
        }
    };
    for (const PaintNode *node : set) {
        look_at(*node);
        look_through(*node);
    }
    auto &anchor_table = out.anchor_table_;
    anchor_table.clear();
    {
        if (out.anchor_devices_.size() < out.look_round_.size()) {
            out.anchor_devices_.resize(out.look_round_.size());
            out.anchor_round_.resize(out.look_round_.size(), 0);
        }
        const uint64_t previous_round = round - 1;
        for (const PaintNode *anchor : scene.anchors()) {
            const auto device = device_transform(scene.world(*anchor), pixel_scale);
            const auto id = anchor->record->id;
            const std::size_t slot = anchor->slot;
            anchor_table.push_back({id, device[4], device[5]});
            const bool had = out.anchor_round_[slot] == previous_round;
            const auto &prev = out.anchor_devices_[slot];
            const bool linear = !had || prev[0] != device[0] ||
                prev[1] != device[1] || prev[2] != device[2] || prev[3] != device[3];
            const bool moved_x = linear || prev[4] != device[4];
            const bool moved_y = linear || prev[5] != device[5];
            out.anchor_devices_[slot] = device;
            out.anchor_round_[slot] = round;
            if (!moved_x && !moved_y) continue;
            for (const PaintNode *anchored : anchor->anchored) {
                if (linear || (moved_x && anchored->text)) look_at(*anchored);
                if (anchored->clipped.empty()) continue;
                const auto &style = anchored->record->style;
                if ((moved_x && style.clip_horizontal) || (moved_y && style.clip_vertical)) {
                    look_through(*anchored);
                } else {
                    for (const PaintNode *clipped : anchored->clipped) {
                        if (!clipped->record->paint.clipped_to_source) continue;
                        look_at(*clipped);
                        look_through(*clipped);
                    }
                }
            }
        }
    }
    const auto with_anchors = [&](RenderPass &pass) {
        if (pass.anchors.empty() && !anchor_table.empty()) pass.anchors = anchor_table;
    };

    // The pass kept from the last compile, its items edited for the nodes this compile looks at, when nothing asks
    // for more than the one pass (no raster-cached subtree; custom paint of one pass, without a composite or a cache
    // of its own) and every record carries revisions (ADR 0010, section 7). A plan sealed away, or one a compile
    // failed in, is made afresh.
    const auto customs_fit = [&] {
        if (!custom_paints) return true;
        for (const auto &[node_id, custom_plan] : *custom_paints)
            if (custom_plan && (custom_plan->passes.size() != 1 ||
                                custom_plan->passes[0].target.value != main_target.value ||
                                (custom_composites && custom_composites->contains(node_id)) ||
                                (raster_paint_nodes && raster_paint_nodes->contains(node_id))))
                return false;
        return true;
    };
    bool keep = !every && out.keepable_ && !scene.unretained() && customs_fit() &&
        out.plan_.passes.size() == 1 && out.plan_.passes[0].revision &&
        out.plan_.passes[0].target.value == main_target.value && out.plan_.passes[0].load_existing == load_existing;
    out.keepable_ = false;
    uint64_t continued = 0;
    std::vector<RenderItemEdit> edits;
    // The item of a node's run in the kept pass: found by its paint position, removed, and put at its new one.
    const auto item_at = [&](int32_t rank, uint32_t key, uint8_t part = 0) {
        return static_cast<std::size_t>(
            std::lower_bound(out.listed_keys_.begin(), out.listed_keys_.end(),
                             LayoutRenderFrame::ListedKey{rank, key, part}) -
            out.listed_keys_.begin());
    };
    // Items leave and arrive by paint position; the pass's items change in one merge once all are known, so each item
    // kept is moved once, and the merge's edits come in increasing position.
    std::vector<std::size_t> leaving;
    std::vector<std::pair<LayoutRenderFrame::ListedKey, RenderPassItem>> arriving;
    const auto unlist = [&](LayoutRenderFrame::Run &run) {
        if (!run.listed) return;
        const std::size_t at = item_at(run.listed_rank, run.listed_key);
        out.listed_commands_ -= out.plan_.passes[0].items[at].run->commands.size();
        leaving.push_back(at);
        run.listed = false;
    };
    const auto relist = [&](LayoutRenderFrame::Run &run, const PaintNode &node) {
        const bool listed = node.record->paint.drawn && run.published && !run.published->commands.empty();
        if (run.listed && listed && run.listed_rank == node.rank && run.listed_key == node.key &&
            out.plan_.passes[0].items[item_at(node.rank, node.key)].run == run.published)
            return;
        unlist(run);
        if (!listed) return;
        arriving.push_back({{node.rank, node.key, 0}, {run.published, {}}});
        out.listed_commands_ += run.published->commands.size();
        run.listed = true;
        run.listed_rank = node.rank;
        run.listed_key = node.key;
    };
    // A node's custom paint, made every frame: the item after its run's.
    const auto unlist_custom = [&](LayoutRenderFrame::Run &run) {
        if (!run.custom_listed) return;
        const std::size_t at = item_at(run.custom_rank, run.custom_key, 1);
        out.listed_commands_ -= out.plan_.passes[0].items[at].commands.size();
        leaving.push_back(at);
        run.custom_listed = false;
    };
    const auto list_custom = [&](LayoutRenderFrame::Run &run, const PaintNode &node) {
        auto &pass = out.plan_.passes[0];
        if (pass.commands.empty()) return;
        out.listed_commands_ += pass.commands.size();
        arriving.push_back({{node.rank, node.key, 1}, {nullptr, std::move(pass.commands)}});
        pass.commands = {};
        run.custom_listed = true;
        run.custom_rank = node.rank;
        run.custom_key = node.key;
        out.custom_slots_.push_back(node.slot);
    };
    const auto merge = [&] {
        auto &items = out.plan_.passes[0].items;
        auto &keys = out.listed_keys_;
        auto compact_sort = [](auto &values, auto less) {
            const std::size_t n = values.size();
            if (n < 2) return;
            auto sift = [&](std::size_t root, std::size_t end) {
                while (root * 2 + 1 < end) {
                    std::size_t child = root * 2 + 1;
                    if (child + 1 < end && less(values[child], values[child + 1])) ++child;
                    if (!less(values[root], values[child])) return;
                    std::swap(values[root], values[child]);
                    root = child;
                }
            };
            for (std::size_t i = n / 2; i > 0; --i) sift(i - 1, n);
            for (std::size_t end = n - 1; end > 0; --end) {
                std::swap(values[0], values[end]);
                sift(0, end);
            }
        };
        compact_sort(leaving, [](std::size_t a, std::size_t b) { return a < b; });
        compact_sort(arriving, [](const auto &left, const auto &right) { return left.first < right.first; });
        // Items that arrive in the places others leave (a node's run made again) replace them in place: the others
        // stay where they are, and the edits are those the merge below would make. An arrival takes a place when it
        // sorts between the items beside it.
        const bool in_place = leaving.size() == arriving.size() &&
            std::equal(leaving.begin(), leaving.end(), arriving.begin(), [&](std::size_t at, const auto &arrival) {
                return (at == 0 || keys[at - 1] < arrival.first) &&
                    (at + 1 == keys.size() || arrival.first < keys[at + 1]);
            });
        if (in_place) {
            for (std::size_t index = 0; index < leaving.size(); ++index) {
                const std::size_t at = leaving[index];
                keys[at] = arriving[index].first;
                items[at] = std::move(arriving[index].second);
                if (index && leaving[index - 1] + 1 == at) {
                    ++edits.back().erased;
                    ++edits.back().inserted;
                } else
                    edits.push_back({static_cast<uint32_t>(at), 1, 1});
            }
            leaving.clear();
            arriving.clear();
            return;
        }
        auto &next_items = out.merged_items_;
        auto &next_keys = out.merged_keys_;
        next_items.clear();
        next_keys.clear();
        next_items.reserve(items.size() + arriving.size());
        next_keys.reserve(items.size() + arriving.size());
        std::size_t from = 0, left = 0, come = 0;
        bool open = false;
        while (from < items.size() || come < arriving.size()) {
            const bool arrives = come < arriving.size() && (from == items.size() || arriving[come].first < keys[from]);
            const bool leaves = !arrives && left < leaving.size() && leaving[left] == from;
            if (!arrives && !leaves) {
                next_items.push_back(std::move(items[from]));
                next_keys.push_back(keys[from]);
                ++from;
                open = false;
                continue;
            }
            if (!open) {
                edits.push_back({static_cast<uint32_t>(next_items.size()), 0, 0});
                open = true;
            }
            if (arrives) {
                next_keys.push_back(arriving[come].first);
                next_items.push_back(std::move(arriving[come].second));
                ++come;
                ++edits.back().inserted;
            } else {
                ++from;
                ++left;
                ++edits.back().erased;
            }
        }
        items.swap(next_items);
        keys.swap(next_keys);
        next_items.clear();
        leaving.clear();
        arriving.clear();
    };
    if (keep) {
        out.reset(true);
        out.text_engine_ = text;
        // Only its items are kept: what was done to the pass or the plan after the last compile is not.
        out.plan_.dependencies.clear();
        out.plan_.isolated_layers = out.plan_.bounded_layers = 0;
        auto &kept = out.plan_.passes[0];
        continued = kept.revision;
        RenderPass fresh{main_target, {}, load_existing, {}};
        fresh.items = std::move(kept.items);
        kept = std::move(fresh);
    }
    // What was kept for nodes that left goes with them; a slot a new node took is compiled for it anyway.
    for (const uint32_t slot : released)
        if (slot < out.runs_.size()) {
            auto &run = out.runs_[slot];
            if (keep) {
                unlist_custom(run);
                unlist(run);
            }
            auto parts = std::move(run.parts);
            parts.clear();
            run = {};
            run.parts = std::move(parts);
        }
    if (!keep) start_full();

    // Where each node is drawn this frame: in the window, or in its raster root's target.
    auto &placements = out.placements_;
    placements.resize(scene.slot_limit());
    const auto place = [&](const PaintNode &node, std::size_t raster_root) {
            auto &placement = placements[node.slot];
            placement.look = true;
            placement.raster_root = raster_root;
            const LayoutNode &record = *node.record;
            const LayoutTransform world = scene.world(node);
            placement.draw = placement.raster_root == no_raster_root
                                 ? world
                                 : transform_layout(compose_transform(
                                       raster_roots[placement.raster_root].world_to_cache, transform_array(world)));
            const auto &run = out.runs_[node.slot];
            const bool retained = record.content_revision && record.geometry_revision && record.composite_revision;
            placement.current = incremental && retained && run.node_id == record.id && run.revision == node.revision &&
                                run.pixel_scale == pixel_scale && run.font_generation == fonts &&
                                same_linear(run.linear, placement.draw);
            placement.raster_scale = placement.current ? run.raster_scale : 0.0f;
    };
    // Whether the node is drawn from its run as it is, with nothing it draws from moved.
    const auto unreached = [&](const PaintNode &node) {
        const auto &run = out.runs_[node.slot];
        const auto &record = *node.record;
        return !every && out.look_round_[node.slot] != round && run.published && run.node_id == record.id &&
            run.revision == node.revision && record.content_revision && record.geometry_revision &&
            record.composite_revision;
    };
    const auto place_all = [&] {
        std::size_t root_cursor = 0;
        for (std::size_t position = 0; position < order.size(); ++position) {
            while (root_cursor < raster_roots.size() && raster_roots[root_cursor].last < position)
                ++root_cursor;
            const PaintNode &node = *order[position].node;
            if (unreached(node)) {
                placements[node.slot].look = false;
                continue;
            }
            place(node, root_cursor < raster_roots.size() && raster_roots[root_cursor].first <= position
                            ? root_cursor
                            : no_raster_root);
        }
    };

    std::size_t active_raster_root = no_raster_root;
    ResourceId active_raster_target{};
    std::vector<DisplayList> composite_display_lists;
    std::vector<RenderPlan> composite_plan_storage;
    std::unordered_map<uint32_t, const RenderPlan *> composite_plans;
    if (custom_composites) {
        composite_display_lists.reserve(custom_composites->size());
        composite_plan_storage.reserve(custom_composites->size());
        composite_plans.reserve(custom_composites->size());
    }
    const auto composite_plan_for = [&](uint32_t node_id, ResourceId content_target) -> const RenderPlan * {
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
            fail(error, node_id, "invalid custom-paint composite metadata");
            composite_display_lists.pop_back();
            return nullptr;
        }
        composite_plan_storage.emplace_back();
        auto &wrapped_plan = composite_plan_storage.back();
        CompositorError compositor_error{};
#ifdef __EMSCRIPTEN__
        const bool compiled =
            compile_display_list_hook &&
            compile_display_list_hook(wrapped_list, main_target, wrapped_plan, &compositor_error);
#else
        Compositor compositor;
        const bool compiled = compositor.compile(wrapped_list, main_target, wrapped_plan, &compositor_error);
#endif
        if (!compiled) {
            fail(error, node_id,
                 compositor_error.message ? compositor_error.message : "invalid custom-paint composite metadata");
            composite_plan_storage.pop_back();
            composite_display_lists.pop_back();
            return nullptr;
        }
        const auto *result = &wrapped_plan;
        composite_plans.emplace(node_id, result);
        return result;
    };
    const auto append_custom_plan = [&](const RenderPlan &custom_plan, const Primitive &primitive,
                                        ResourceId destination_target, std::size_t destination_pass,
                                        const std::array<float, 6> *command_transform,
                                        const LayoutRect *clip_override, uint32_t cache_revision = 0,
                                        bool preserve_bounded_target_local_commands = false) -> bool {
        std::unordered_map<uint32_t, ResourceId> remapped_targets;
        for (const auto &pass : custom_plan.passes) {
            if (pass.target.value == main_target.value || remapped_targets.contains(pass.target.value))
                continue;
            if (transient_target_slot > std::numeric_limits<uint16_t>::max())
                return fail(error, primitive.node_id, "custom render-target limit exceeded");
            remapped_targets.emplace(pass.target.value,
                                     make_resource_id(ResourceKind::RenderTarget, 1,
                                                      static_cast<uint16_t>(transient_target_slot++)));
        }
        RenderPlanEmbedOptions options;
        options.source_main_target = main_target;
        options.destination_main_target = destination_target;
        options.placement = command_transform ? *command_transform : custom_local_to_world(primitive);
        options.pixel_scale = pixel_scale;
        options.target_remap = &remapped_targets;
        options.destination_main_pass = destination_pass;
        options.has_clip = clip_override != nullptr;
        if (clip_override)
            options.clip = {clip_override->x, clip_override->y, clip_override->width, clip_override->height};
        options.has_command_transform = command_transform != nullptr;
        if (command_transform)
            options.command_transform = *command_transform;
        options.preserve_bounded_target_local_commands = preserve_bounded_target_local_commands;
        options.cache_revision = cache_revision;
        if (primitive.content_revision && primitive.geometry_revision && primitive.composite_revision)
            options.retained_node_id = primitive.node_id;
        RenderPlanEmbedError embed_error;
        if (!append_embedded_render_plan(custom_plan, options, out.plan_, &embed_error))
            return fail(error, primitive.node_id,
                        embed_error.message ? embed_error.message : "custom render-plan embedding failed");
        return true;
    };
    const auto append_custom_with_composite = [&](const RenderPlan &content_plan, const Primitive &primitive,
                                                  ResourceId destination_target, std::size_t destination_pass,
                                                  bool raster, const std::array<float, 6> *command_transform,
                                                  const LayoutRect *clip_override) -> bool {
        if (composite_content_slot < kFirstTransientRenderTargetSlot)
            return fail(error, primitive.node_id, "custom render-target limit exceeded");
        const LayoutRect content_clip{0.0f, 0.0f, primitive.bounds.width, primitive.bounds.height};
        const ResourceId content_target =
            make_resource_id(ResourceKind::RenderTarget, 1, static_cast<uint16_t>(composite_content_slot--));
        RenderPass content_pass;
        content_pass.target = content_target;
        content_pass.kind = raster ? RenderPassKind::Raster : RenderPassKind::Draw;
        const std::array<float, 6> content_transform{1.0f, 0.0f, 0.0f, 1.0f, 0.0f, 0.0f};
        if (finite_rect(primitive.bounds)) {
            content_pass.target_descriptor.logical_width = primitive.bounds.width;
            content_pass.target_descriptor.logical_height = primitive.bounds.height;
            // Content commands are already in device coordinates. Allocate the same device extent before the outer
            // effect samples them.
            const double width = std::ceil(static_cast<double>(primitive.bounds.width) * pixel_scale);
            const double height = std::ceil(static_cast<double>(primitive.bounds.height) * pixel_scale);
            if (!std::isfinite(width) || !std::isfinite(height) || width > std::numeric_limits<int>::max() ||
                height > std::numeric_limits<int>::max())
                return fail(error, primitive.node_id, "custom composite dimensions exceed target limit");
            content_pass.target_descriptor.width = std::max(1, static_cast<int>(width));
            content_pass.target_descriptor.height = std::max(1, static_cast<int>(height));
        }
        out.append_pass(std::move(content_pass));
        const std::size_t content_pass_index = out.plan_.passes.size() - 1;
        if (!append_custom_plan(content_plan, primitive, content_target, content_pass_index, &content_transform,
                                &content_clip, primitive.content_revision))
            return false;
        const RenderPlan *composite_plan = composite_plan_for(primitive.node_id, content_target);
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
        if (!append_custom_plan(*composite_plan, primitive, destination_target, destination_pass, command_transform,
                                clip_override, primitive.composite_revision, true))
            return false;
        if (raster) {
            bool found_consumer = false;
            for (const auto &pass : out.plan_.passes) {
                bool consumes_content = false;
                visit_commands(pass, [&](const RenderCommand &command, const std::array<float, 2> &) {
                    consumes_content = consumes_content || (command.kind == RenderCommandKind::CompositeTarget &&
                                                            command.resource.value == content_target.value);
                    return true;
                });
                if (!consumes_content)
                    continue;
                out.plan_.dependencies.push_back({content_target, pass.target});
                found_consumer = true;
            }
            if (!found_consumer)
                return fail(error, primitive.node_id, "rasterized custom composite has no content consumer");
        }
        return true;
    };
    // A custom node's plan, drawn where the node is: in its raster root's target, in a raster cache of its own, or in
    // the window, clipped as the node is.
    const auto append_custom = [&](const Primitive &primitive, const LayoutRect &node_clip,
                                   const std::optional<LayoutRect> &inner_clip) -> bool {
        if (!custom_paints)
            return true;
        const auto found = custom_paints->find(primitive.node_id);
        if (found == custom_paints->end() || !found->second)
            return true;
        const bool has_composite = custom_composites && custom_composites->contains(primitive.node_id);
        const auto node_local_to_world = custom_local_to_world(primitive);
        if (active_raster_root != no_raster_root) {
            const auto &root = raster_roots[active_raster_root];
            const auto destination_transform = compose_transform(root.world_to_cache, node_local_to_world);
            std::optional<LayoutRect> local_clip;
            if (inner_clip)
                local_clip = transform_bounds(*inner_clip, transform_layout(root.world_to_cache));
            const LayoutRect *clip = local_clip ? &*local_clip : nullptr;
            if (has_composite)
                return append_custom_with_composite(*found->second, primitive, active_raster_target,
                                                    current_main_pass, false, &destination_transform, clip);
            return append_custom_plan(*found->second, primitive, active_raster_target, current_main_pass,
                                      &destination_transform, clip, primitive.content_revision);
        }
        const bool raster = raster_paint_nodes && raster_paint_nodes->contains(primitive.node_id);
        if (has_composite)
            return append_custom_with_composite(*found->second, primitive, main_target, current_main_pass, raster,
                                                &node_local_to_world, &node_clip);
        if (!raster)
            return append_custom_plan(*found->second, primitive, main_target, current_main_pass,
                                      &node_local_to_world, &node_clip, primitive.content_revision);
        if (node_clip.width <= 0.0f || node_clip.height <= 0.0f)
            return true;
        const double raster_width = std::ceil(static_cast<double>(primitive.bounds.width) * pixel_scale);
        const double raster_height = std::ceil(static_cast<double>(primitive.bounds.height) * pixel_scale);
        if (raster_width <= 0 || raster_height <= 0)
            return true;
        if (!std::isfinite(raster_width) || !std::isfinite(raster_height) ||
            raster_width > std::numeric_limits<int>::max() || raster_height > std::numeric_limits<int>::max())
            return fail(error, primitive.node_id, "raster cache dimensions exceed target limit");
        if (transient_target_slot > std::numeric_limits<uint16_t>::max())
            return fail(error, primitive.node_id, "raster cache target limit exceeded");
        const ResourceId raster_target =
            make_resource_id(ResourceKind::RenderTarget, 1, static_cast<uint16_t>(transient_target_slot++));
        RenderPass raster_pass;
        raster_pass.target = raster_target;
        raster_pass.kind = RenderPassKind::Raster;
        // Cache in the painter's local plane, independent of viewport placement.
        const LayoutRect local_bounds{0.0f, 0.0f, primitive.bounds.width, primitive.bounds.height};
        raster_pass.target_descriptor.logical_width = local_bounds.width;
        raster_pass.target_descriptor.logical_height = local_bounds.height;
        raster_pass.target_descriptor.width = static_cast<int>(raster_width);
        raster_pass.target_descriptor.height = static_cast<int>(raster_height);
        out.append_pass(std::move(raster_pass));
        const std::size_t raster_pass_index = out.plan_.passes.size() - 1;
        const std::array<float, 6> local_transform{1, 0, 0, 1, 0, 0};
        if (!append_custom_plan(*found->second, primitive, raster_target, raster_pass_index, &local_transform,
                                &local_bounds, primitive.content_revision))
            return false;
        out.plan_.dependencies.push_back({raster_target, main_target});
        RenderPass continuation;
        continuation.target = main_target;
        continuation.load_existing = true;
        RenderCommand composite{RenderCommandKind::CompositeTarget, raster_target, 0.0f, 0.0f, local_bounds.width,
                                local_bounds.height};
        composite.transform = device_transform(transform_layout(node_local_to_world), pixel_scale);
        // Apply the clip only at composition, so moving or partially revealing the painter can reuse its local pixels.
        set_scissor(composite, node_clip, pixel_scale);
        continuation.commands.push_back(std::move(composite));
        out.append_pass(std::move(continuation));
        current_main_pass = out.plan_.passes.size() - 1;
        return true;
    };
    const auto begin_raster_root = [&](std::size_t root_index, const LayoutRect &outer_clip) -> bool {
        auto &root = raster_roots[root_index];
        if (transient_target_slot > std::numeric_limits<uint16_t>::max())
            return fail(error, root.node_id, "raster cache target limit exceeded");
        active_raster_target =
            make_resource_id(ResourceKind::RenderTarget, 1, static_cast<uint16_t>(transient_target_slot++));
        RenderPass pass;
        pass.target = active_raster_target;
        pass.kind = RenderPassKind::Raster;
        pass.target_descriptor.logical_width = root.bounds.width;
        pass.target_descriptor.logical_height = root.bounds.height;
        out.append_pass(std::move(pass));
        root.outer_clip = outer_clip;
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
        RenderCommand composite{RenderCommandKind::CompositeTarget, active_raster_target, 0.0f, 0.0f,
                                root.bounds.width, root.bounds.height};
        composite.transform = device_transform(transform_layout(root.cache_to_world), pixel_scale);
        set_scissor(composite, root.outer_clip, pixel_scale);
        continuation.commands.push_back(std::move(composite));
        out.append_pass(std::move(continuation));
        current_main_pass = out.plan_.passes.size() - 1;
        active_raster_root = no_raster_root;
        active_raster_target = {};
    };
    const auto close_raster_if_last = [&](std::size_t position) {
        if (active_raster_root != no_raster_root && position == raster_roots[active_raster_root].last)
            end_raster_root();
    };

    // Phase 1: every line drawn this frame has its glyphs in the atlas before any are published. A line its node's run
    // published against the atlas as it is keeps them. A node this compile does not look at was prepared against the
    // atlas as it is.
    uint64_t preparation_atlas = text->atlas_generation_key();
    bool reused_atlas = !every;
    const auto prepare_text = [&](const PaintNode &node) -> bool {
        const LayoutNode &record = *node.record;
        auto &placement = placements[node.slot];
        const auto &run = out.runs_[node.slot];
        // A current run whose glyphs were published against the atlas as it is has nothing to prepare.
        if (placement.current && !verify &&
            std::all_of(run.parts.begin(), run.parts.end(), [&](const LayoutRenderFrame::Part &part) {
                return part.kind != kTextPart || part.atlas_generation == preparation_atlas;
            })) {
            reused_atlas = reused_atlas || !run.parts.empty();
            return true;
        }
        if (record.text_style.font_size <= 0.0f)
            return fail(error, record.id, "layout text preparation input is invalid");
        if (!text->has_layout(node.text->id))
            return fail(error, record.id, "layout text resource is unavailable");
        const auto raster_scale =
            text_raster_scale_for_transform(device_transform(placement.draw, pixel_scale).data());
        if (!raster_scale.key)
            return fail(error, record.id, "layout text raster scale is invalid");
        placement.raster_scale = raster_scale.value;
        const bool kept = incremental && run.node_id == record.id && run.font_generation == fonts &&
                          record.content_revision && record.geometry_revision && record.composite_revision;
        const bool node_unchanged = kept && run.revision == node.revision;
        for (uint32_t line = 0; line < node.text->lines.size(); ++line) {
            if (!node.text->lines[line].text_length)
                continue;
            bool prepared = false;
            if (kept)
                for (const auto &part : run.parts) {
                    if (part.kind != kTextPart || part.line != line || !part.glyphs ||
                        part.glyphs->layout_id != node.text->id || part.glyphs->pixel_scale != raster_scale.value ||
                        part.atlas_generation != preparation_atlas)
                        continue;
                    const auto current = glyphs_current(*text, *part.glyphs, node_unchanged, verify);
                    if (!current)
                        return fail(error, record.id, "an unchanged node's glyphs are no longer current");
                    if (!*current)
                        continue;
                    prepared = reused_atlas = true;
                    break;
                }
            if (!prepared && !text->prepare_glyph_atlas(node.text->id, static_cast<int32_t>(line), raster_scale.value,
                                                        GlyphMode::Alpha))
                return fail(error, record.id, "layout glyph atlas preparation failed");
        }
        return true;
    };
    if (keep) {
        for (const PaintNode *node : out.looked_)
            if (node->record->paint.drawn) place(*node, no_raster_root);
        for (const PaintNode *node : out.looked_)
            if (node->record->paint.drawn && node->text && !prepare_text(*node)) return false;
        // A new line repacked the atlas: every run's glyph coordinates are stale, so every node is looked at in a plan
        // made afresh.
        if (reused_atlas && text->atlas_generation_key() != preparation_atlas) {
            keep = false;
            every = true;
            start_full();
            preparation_atlas = text->atlas_generation_key();
            reused_atlas = false;
            edits.clear();
        }
    }
    if (!keep) {
        place_all();
        for (std::size_t position = 0; position < order.size(); ++position) {
            const PaintNode &node = *order[position].node;
            if (!placements[node.slot].look || !node.record->paint.drawn || !node.text)
                continue;
            if (!prepare_text(node)) return false;
        }
        if (reused_atlas && text->atlas_generation_key() != preparation_atlas) {
            // A new line can repack or evict atlas entries after a kept line was visited. Settle every line drawn
            // before any cached or fresh coordinates are published, and look at every node: their runs' coordinates
            // are stale.
            for (std::size_t position = 0; position < order.size(); ++position)
                if (!placements[order[position].node->slot].look) place(*order[position].node, no_raster_root);
            for (std::size_t position = 0; position < order.size(); ++position) {
                const PaintNode &node = *order[position].node;
                if (!node.record->paint.drawn || !node.text)
                    continue;
                for (uint32_t line = 0; line < node.text->lines.size(); ++line)
                    if (node.text->lines[line].text_length &&
                        !text->prepare_glyph_atlas(node.text->id, static_cast<int32_t>(line),
                                                   placements[node.slot].raster_scale, GlyphMode::Alpha))
                        return fail(error, node.record->id, "layout glyph atlas settlement failed");
            }
        }
    }

    // Phase 2: each node in paint order, drawn from its run where the run is current, compiled where it is not, and
    // placed and clipped for this frame.
    const uint64_t atlas_generation = text->atlas_generation_key();
    // Makes the node's run for this frame, or keeps it when it is drawn as it was; its clip in the window, and inside a
    // raster-cached subtree what clips it there, come back for its custom paint.
    const auto compile_node = [&](const PaintNode &node, LayoutRect &window_clip,
                                  std::optional<LayoutRect> &inner_clip) -> bool {
        const LayoutNode &record = *node.record;
        const auto &placement = placements[node.slot];
            const LayoutTransform draw = placement.draw;
            // Its clip, in the window; inside a raster-cached subtree only what clips it there, in the cache, so moving
            // the subtree leaves its cached commands as they were.
            window_clip = scene.clip(node);
            inner_clip.reset();
            std::optional<LayoutRect> clip;
            if (placement.raster_root == no_raster_root)
                clip = window_clip;
            else {
                const auto &root = raster_roots[placement.raster_root];
                inner_clip = scene.clip_within(node, *root.node, root.extent);
                if (inner_clip)
                    clip = transform_bounds(*inner_clip, transform_layout(root.world_to_cache));
            }
            const bool retained = record.content_revision && record.geometry_revision && record.composite_revision;
            auto &run = out.runs_[node.slot];
            const bool current = placement.current;
            if (!current) {
                run.node_id = record.id;
                run.revision = node.revision;
                run.pixel_scale = pixel_scale;
                run.linear = draw;
                run.font_generation = fonts;
                run.raster_scale = placement.raster_scale;
                run.parts.clear();
            }
            const auto part_for = [&](uint8_t kind, uint32_t line) -> LayoutRenderFrame::Part & {
                for (auto &part : run.parts)
                    if (part.kind == kind && part.line == line)
                        return part;
                run.parts.emplace_back();
                run.parts.back().kind = kind;
                run.parts.back().line = line;
                return run.parts.back();
            };
            // Its commands are placed relative to its anchor (ADR 0010, section 7): the anchor's translation this frame is
            // in the pass's table, so a scroll leaves the run as it is.
            const bool anchored = placement.raster_root == no_raster_root && node.anchor;
            std::array<float, 2> anchor_at{};
            if (anchored) {
                const auto anchor = device_transform(scene.world(*node.anchor), pixel_scale);
                anchor_at = {anchor[4], anchor[5]};
            }
            const auto device = device_transform(draw, pixel_scale);
            const std::array<float, 2> relative{device[4] - anchor_at[0], device[5] - anchor_at[1]};
            const uint32_t anchor_id = anchored ? node.anchor->record->id : 0;
            // The part of a long line inside the clip is what its text publishes; it moves when the clip moves across it.
            std::array<float, 2> window_base{-std::numeric_limits<float>::infinity(), std::numeric_limits<float>::infinity()};
            if (clip && draw.b == 0.0f && draw.c == 0.0f && draw.a != 0.0f)
                window_base = {(clip->x - draw.tx) / draw.a, (clip->x + clip->width - draw.tx) / draw.a};
            const bool published = current && run.published && run.anchor == anchor_id && run.relative == relative &&
                run.has_clip == clip.has_value() && (!clip || run.clip == *clip) && run.window_base == window_base &&
                std::all_of(run.parts.begin(), run.parts.end(), [&](const LayoutRenderFrame::Part &part) {
                    return part.kind != kTextPart || part.atlas_generation == atlas_generation;
                });
            if (published) {
                // Drawn as it was: its run, by reference.
                out.reused_segments_ += run.published->commands.size();
                return true;
            }
            auto compiled = std::make_shared<RenderRun>();
            compiled->anchor = anchor_id;
            const auto place = [&](RenderCommand &command) {
                command.has_scissor = false;
                command.scissor_x = command.scissor_y = command.scissor_width = command.scissor_height = 0.0f;
                if (clip)
                    set_scissor(command, *clip, pixel_scale);
                command.anchored = anchored;
                command.transform[4] -= anchor_at[0];
                command.transform[5] -= anchor_at[1];
            };

            if (record.style.shadow_color.alpha > 0.0f) {
                Primitive primitive = node_primitive(PrimitiveKind::BoxShadow, record, draw);
                primitive.color = record.style.shadow_color;
                primitive.radius_top_left = record.style.radius_top_left;
                primitive.radius_top_right = record.style.radius_top_right;
                primitive.radius_bottom_left = record.style.radius_bottom_left;
                primitive.radius_bottom_right = record.style.radius_bottom_right;
                if (!finite_rect(primitive.bounds) || !valid_color(primitive.color) || !valid_radii(primitive))
                    return fail(error, record.id, "layout shadow primitive is invalid");
                const auto &box = primitive.bounds;
                if (box.width > 0.0f && box.height > 0.0f) {
                    RenderCommand command;
                    command.kind = RenderCommandKind::BoxShadow;
                    command.x = box.x;
                    command.y = box.y;
                    command.width = box.width;
                    command.height = box.height;
                    command.box_shadow.offset_x = record.style.shadow_offset_x;
                    command.box_shadow.offset_y = record.style.shadow_offset_y;
                    command.box_shadow.blur_sigma = record.style.shadow_blur_sigma;
                    command.box_shadow.spread = record.style.shadow_spread;
                    command.box_shadow.radii = {
                        record.style.radius_top_left, record.style.radius_top_right,
                        record.style.radius_bottom_right, record.style.radius_bottom_left};
                    command.box_shadow.color = {
                        primitive.color.red, primitive.color.green,
                        primitive.color.blue, primitive.color.alpha};
                    command.content_generation =
                        primitive_content_generation(primitive, nullptr, 0, pixel_scale);
                    if (retained)
                        command.retained_node_id = record.id;
                    command.transform = device;
                    place(command);
                    compiled->commands.push_back(std::move(command));
                }
            }

            if (record.style.background.alpha > 0.0f) {
                Primitive primitive = node_primitive(PrimitiveKind::Rectangle, record, draw);
                primitive.color = record.style.background;
                primitive.radius_top_left = record.style.radius_top_left;
                primitive.radius_top_right = record.style.radius_top_right;
                primitive.radius_bottom_left = record.style.radius_bottom_left;
                primitive.radius_bottom_right = record.style.radius_bottom_right;
                if (!finite_rect(primitive.bounds) || !valid_color(primitive.color) || !valid_radii(primitive))
                    return fail(error, record.id, "layout primitive is invalid");
                if (primitive.bounds.width > 0.0f && primitive.bounds.height > 0.0f) {
                    auto &part = part_for(kRectanglePart, 0);
                    RenderCommand command;
                    std::shared_ptr<const PreparedPath> prepared;
                    const bool reusable = current && part.path;
                    uint64_t generation = reusable ? part.command.content_generation : 0;
                    if (!reusable || verify) {
                        generation = primitive_content_generation(primitive, nullptr, 0, pixel_scale);
                        if (reusable && generation != part.command.content_generation)
                            return fail(error, record.id, "an unchanged node's rectangle content changed");
                    }
                    if (reusable) {
                        prepared = part.path;
                        command = part.command;
                        ++out.reused_segments_;
                    } else {
                        // Bake only the linear transform. Retained commands carry the translation.
                        auto path_resource = std::make_shared<PreparedPath>();
                        const auto &box = primitive.bounds;
                        const float limit = 0.5f * std::min(box.width, box.height);
                        const float radius = std::min(primitive.radius_top_left, limit);
                        const auto paint = solid_paint(primitive.color);
                        if (radius >= 0.0f && device[1] == 0 && device[2] == 0 && device[0] == device[3] &&
                            device[0] > 0 && primitive.radius_top_left == primitive.radius_top_right &&
                            primitive.radius_top_left == primitive.radius_bottom_left &&
                            primitive.radius_top_left == primitive.radius_bottom_right) {
                            const float scale = device[0];
                            path_resource->set_rounded_rect(
                                {box.x * scale, box.y * scale, (box.x + box.width) * scale,
                                 (box.y + box.height) * scale},
                                radius * scale, 1.0f / pixel_scale, paint);
                        } else {
                            NanoVGPath path;
                            path.rounded_rect(box.x, box.y, box.x + box.width, box.y + box.height, radius,
                                              std::min(primitive.radius_top_right, limit),
                                              std::min(primitive.radius_bottom_right, limit),
                                              std::min(primitive.radius_bottom_left, limit));
                            PathPreparationParams params;
                            params.device_pixel_ratio = pixel_scale;
                            params.transform = {device[0], device[1], device[2], device[3], 0.0f, 0.0f};
                            PreparedGeometry geometry;
                            if (!path.valid() || !prepare_fill(path, params, geometry) ||
                                !path_resource->set(PreparedPathKind::Fill, geometry, paint))
                                return fail(error, record.id, "layout rectangle preparation failed");
                        }
                        prepared = std::move(path_resource);
                        command.kind = RenderCommandKind::Path;
                        command.content_generation = generation;
                        if (retained)
                            command.retained_node_id = record.id;
                        ++out.compiled_segments_;
                        part.command = command;
                        part.path = prepared;
                    }
                    command.transform = {1.0f, 0.0f, 0.0f, 1.0f, device[4], device[5]};
                    place(command);
                    command.resource = {};
                    command.prepared = prepared.get();
                    compiled->owners.push_back(std::move(prepared));
                    compiled->commands.push_back(std::move(command));
                }
            }

            if (record.style.border_width > 0.0f && record.style.border_color.alpha > 0.0f) {
                Primitive primitive = node_primitive(PrimitiveKind::Border, record, draw);
                primitive.color = record.style.border_color;
                primitive.border_width = record.style.border_width;
                primitive.radius_top_left = record.style.radius_top_left;
                primitive.radius_top_right = record.style.radius_top_right;
                primitive.radius_bottom_left = record.style.radius_bottom_left;
                primitive.radius_bottom_right = record.style.radius_bottom_right;
                if (!finite_rect(primitive.bounds) || !valid_color(primitive.color) || !valid_radii(primitive) ||
                    !std::isfinite(primitive.border_width))
                    return fail(error, record.id, "layout border primitive is invalid");
                const auto &box = primitive.bounds;
                if (box.width > 0.0f && box.height > 0.0f) {
                    if (primitive.radius_top_left <= 0.0f && primitive.radius_top_right <= 0.0f &&
                        primitive.radius_bottom_left <= 0.0f && primitive.radius_bottom_right <= 0.0f) {
                        RenderCommand command;
                        command.kind = RenderCommandKind::RectBorder;
                        command.x = box.x;
                        command.y = box.y;
                        command.width = box.width;
                        command.height = box.height;
                        command.rect_border.width = primitive.border_width;
                        command.rect_border.color = {primitive.color.red, primitive.color.green,
                                                     primitive.color.blue, primitive.color.alpha};
                        command.content_generation =
                            primitive_content_generation(primitive, nullptr, 0, pixel_scale);
                        if (retained)
                            command.retained_node_id = record.id;
                        command.transform = device;
                        place(command);
                        compiled->commands.push_back(std::move(command));
                    } else {
                        auto &part = part_for(kBorderPart, 0);
                        RenderCommand command;
                        std::shared_ptr<const PreparedPath> prepared;
                        const bool reusable = current && part.path;
                        uint64_t generation = reusable ? part.command.content_generation : 0;
                        if (!reusable || verify) {
                            generation = primitive_content_generation(primitive, nullptr, 0, pixel_scale);
                            if (reusable && generation != part.command.content_generation)
                                return fail(error, record.id, "an unchanged node's border content changed");
                        }
                        if (reusable) {
                            prepared = part.path;
                            command = part.command;
                            ++out.reused_segments_;
                        } else {
                            const float inset = primitive.border_width * 0.5f;
                            const float left = box.x + std::min(inset, box.width * 0.5f);
                            const float top = box.y + std::min(inset, box.height * 0.5f);
                            const float right = std::max(left, box.x + box.width - inset);
                            const float bottom = std::max(top, box.y + box.height - inset);
                            const float limit = std::max(0.0f, 0.5f * std::min(right - left, bottom - top));
                            const auto corner = [&](float radius) {
                                return std::min(limit, std::max(0.0f, radius - inset));
                            };
                            NanoVGPath path;
                            path.rounded_rect(left, top, right, bottom, corner(primitive.radius_top_left),
                                              corner(primitive.radius_top_right),
                                              corner(primitive.radius_bottom_right),
                                              corner(primitive.radius_bottom_left));
                            PathPreparationParams params;
                            params.device_pixel_ratio = pixel_scale;
                            params.transform = {device[0], device[1], device[2], device[3], 0.0f, 0.0f};
                            params.stroke_width = primitive.border_width;
                            params.line_cap = PathLineCap::Butt;
                            params.line_join = PathLineJoin::Miter;
                            PreparedGeometry geometry;
                            auto path_resource = std::make_shared<PreparedPath>();
                            const auto paint = solid_paint(primitive.color);
                            if (!path.valid() || !prepare_stroke(path, params, geometry) ||
                                !path_resource->set(PreparedPathKind::Stroke, geometry, paint))
                                return fail(error, record.id, "layout border preparation failed");
                            prepared = std::move(path_resource);
                            command.kind = RenderCommandKind::Path;
                            command.content_generation = generation;
                            if (retained)
                                command.retained_node_id = record.id;
                            ++out.compiled_segments_;
                            part.command = command;
                            part.path = prepared;
                        }
                        command.transform = {1.0f, 0.0f, 0.0f, 1.0f, device[4], device[5]};
                        place(command);
                        command.resource = {};
                        command.prepared = prepared.get();
                        compiled->owners.push_back(std::move(prepared));
                        compiled->commands.push_back(std::move(command));
                    }
                }
            }

            if (record.visual_kind == LayoutVisualKind::Custom && !finite_rect(record.placement.bounds))
                return fail(error, record.id, "layout primitive is invalid");

            if (node.text) {
                const LayoutTextLayout &layout = *node.text;
                if (!valid_color(record.text_color))
                    return fail(error, record.id, "layout primitive is invalid");
                const GlyphTint tint{color_byte(record.text_color.red), color_byte(record.text_color.green),
                                     color_byte(record.text_color.blue), color_byte(record.text_color.alpha)};
                const float raster_scale = placement.raster_scale;
                for (uint32_t line = 0; line < layout.lines.size(); ++line) {
                    const LayoutTextLine &shaped = layout.lines[line];
                    if (!shaped.text_length)
                        continue;
                    const LayoutRect bounds = line_bounds(record, shaped);
                    if (!finite_rect(bounds))
                        return fail(error, record.id, "layout primitive is invalid");
                    // Only the part of a very long line inside the clip is published.
                    GlyphWindow window;
                    if (clip && draw.b == 0.0f && draw.c == 0.0f && draw.a != 0.0f) {
                        const float left = (clip->x - draw.tx) / draw.a - bounds.x;
                        const float right = (clip->x + clip->width - draw.tx) / draw.a - bounds.x;
                        window = {std::min(left, right), std::max(left, right)};
                    }
                    auto &part = part_for(kTextPart, line);
                    std::shared_ptr<const PreparedGlyphs> glyphs;
                    if (current && part.glyphs && part.glyphs->layout_id == layout.id &&
                        part.glyphs->pixel_scale == raster_scale && part.atlas_generation == atlas_generation &&
                        part.window.min_x == window.min_x && part.window.max_x == window.max_x) {
                        const auto kept = glyphs_current(*text, *part.glyphs, true, verify);
                        if (!kept)
                            return fail(error, record.id, "an unchanged node's glyphs are no longer current");
                        if (*kept)
                            glyphs = part.glyphs;
                    }
                    const bool reusable = glyphs != nullptr;
                    if (!glyphs)
                        glyphs = text->published_glyphs_for_line(layout.id, line, 0.0f, 0.0f, raster_scale,
                                                                 GlyphMode::Alpha, tint, record.paint_runs,
                                                                 GlyphPreparation::PreparedAtlas, window);
                    if (!glyphs)
                        return fail(error, record.id, "layout glyph preparation failed");
                    uint64_t generation = reusable ? part.command.content_generation : 0;
                    if (!reusable || verify) {
                        if (glyphs->publication_key) {
                            generation = published_text_content_generation(
                                record.id, bounds, draw, pixel_scale, layout.id, line, glyphs->publication_key);
                        } else {
                            Primitive primitive = node_primitive(PrimitiveKind::Text, record, draw);
                            primitive.bounds = bounds;
                            primitive.color = record.text_color;
                            primitive.text.assign(record.text, shaped.text_offset, shaped.text_length);
                            primitive.text_style = record.text_style;
                            primitive.paragraph_style = record.paragraph_style;
                            primitive.text_layout_id = layout.id;
                            primitive.text_line_index = line;
                            generation = primitive_content_generation(primitive, text, glyphs->publication_key, pixel_scale);
                            for (const TextPaintRun &run : record.paint_runs) {
                                hash_u32(generation, static_cast<uint32_t>(run.start));
                                hash_u32(generation, static_cast<uint32_t>(run.end));
                                hash_u32(generation, run.flags);
                                for (const GlyphTint &color : {run.color, run.decoration_color, run.mark_color})
                                    hash_u32(generation, (uint32_t{color.red} << 24) | (uint32_t{color.green} << 16) |
                                                             (uint32_t{color.blue} << 8) | color.alpha);
                            }
                            if (!generation) generation = 1;
                        }
                        if (reusable && generation != part.command.content_generation)
                            return fail(error, record.id, "an unchanged node's text content changed");
                    }
                    RenderCommand command;
                    if (reusable) {
                        command = part.command;
                        ++out.reused_segments_;
                    } else {
                        command = {RenderCommandKind::GlyphBatch, {}, bounds.x, bounds.y,
                                   bounds.width, bounds.height};
                        command.content_generation = generation;
                        if (retained)
                            command.retained_node_id = record.id;
                        ++out.compiled_segments_;
                        part.command = command;
                        part.glyphs = glyphs;
                        part.window = window;
                    }
                    part.atlas_generation = atlas_generation;
                    command.transform = device;
                    place(command);
                    command.resource = {};
                    command.prepared = glyphs.get();
                    compiled->owners.push_back(std::move(glyphs));
                    compiled->commands.push_back(std::move(command));
                }
            }
            run.anchor = anchor_id;
            run.relative = relative;
            run.has_clip = clip.has_value();
            run.clip = clip.value_or(LayoutRect{});
            run.window_base = window_base;
            run.published = std::move(compiled);
        return true;
    };
    if (keep) {
        // Custom paint, made every frame, leaves and comes back; the runs of the nodes looked at come at their
        // positions now. The items change once all are known.
        for (const uint32_t slot : std::exchange(out.custom_slots_, {}))
            unlist_custom(out.runs_[slot]);
        for (const PaintNode *node : out.looked_) {
            auto &run = out.runs_[node->slot];
            if (node->record->paint.drawn) {
                LayoutRect window_clip{};
                std::optional<LayoutRect> inner_clip;
                if (!compile_node(*node, window_clip, inner_clip)) return false;
            }
            relist(run, *node);
        }
        if (custom_paints)
            for (const auto &[node_id, custom_plan] : *custom_paints) {
                const PaintNode *node = custom_plan ? scene.find(node_id) : nullptr;
                if (!node || !node->record->paint.drawn) continue;
                if (!append_custom(node_primitive(PrimitiveKind::Custom, *node->record, scene.world(*node)),
                                   scene.clip(*node), std::nullopt))
                    return false;
                list_custom(out.runs_[node->slot], *node);
            }
        merge();
        auto &main = out.plan_.passes[0];
        if (!main.items.empty()) main.anchors = anchor_table;
        // The kept items' commands not compiled now were drawn from kept runs.
        out.reused_segments_ = out.listed_commands_ - std::min(out.listed_commands_, out.compiled_segments_);
    } else for (std::size_t position = 0; position < order.size(); ++position) {
        const PaintNode &node = *order[position].node;
        const LayoutNode &record = *node.record;
        const auto &placement = placements[node.slot];
        if (!raster_roots.empty() && active_raster_root == no_raster_root && placement.raster_root != no_raster_root) {
            const auto &root = raster_roots[placement.raster_root];
            if (root.first == position && !begin_raster_root(placement.raster_root, scene.clip(*root.node)))
                return false;
        }
        if (!record.paint.drawn) {
            close_raster_if_last(position);
            continue;
        }
        LayoutRect window_clip{};
        std::optional<LayoutRect> inner_clip;
        if (placement.look) {
            if (!compile_node(node, window_clip, inner_clip)) return false;
        } else {
            // Nothing it draws from moved: its run, by reference.
            window_clip = scene.clip(node);
            out.reused_segments_ += out.runs_[node.slot].published->commands.size();
        }
        auto &run = out.runs_[node.slot];
        auto &target = out.plan_.passes[current_main_pass];
        out.own_commands_to_item(target);
        if (!run.published->commands.empty()) {
            with_anchors(target);
            // The main pass's items, while it is the first pass, are in paint order and can be kept.
            if (current_main_pass == 0) {
                run.listed = true;
                run.listed_rank = node.rank;
                run.listed_key = node.key;
                out.listed_keys_.push_back({node.rank, node.key, 0});
                out.listed_commands_ += run.published->commands.size();
            }
            target.items.push_back({run.published, {}});
        }
        if (custom_paints && custom_paints->contains(record.id)) {
            if (!append_custom(node_primitive(PrimitiveKind::Custom, record, scene.world(node)), window_clip, inner_clip))
                return false;
            // Its custom paint is an item of its own after its run's, kept by the node while the main pass is first.
            auto &custom_target = out.plan_.passes[current_main_pass];
            if (current_main_pass == 0 && !custom_target.commands.empty()) {
                run.custom_listed = true;
                run.custom_rank = node.rank;
                run.custom_key = node.key;
                out.listed_keys_.push_back({node.rank, node.key, 1});
                out.listed_commands_ += custom_target.commands.size();
                out.custom_slots_.push_back(node.slot);
            }
            out.own_commands_to_item(custom_target);
        }
        close_raster_if_last(position);
    }
    if (active_raster_root != no_raster_root)
        end_raster_root();
    // A pass of runs holds its own commands as items, in their place among the runs.
    for (auto &pass : out.plan_.passes)
        if (!pass.items.empty()) out.own_commands_to_item(pass);
    if (text->atlas_generation_key() != atlas_generation)
        return fail(error, 0, "glyph publication changed the prepared atlas");
    {
        auto &main = out.plan_.passes[0];
        main.revision = ++out.revisions_;
        main.continues = keep ? continued : 0;
        main.edits = std::move(edits);
        // Kept while it is the one pass and each of its items is a node's run or custom paint.
        out.keepable_ = raster_roots.empty() && out.plan_.passes.size() == 1 &&
            out.listed_keys_.size() == main.items.size();
    }
    out.compiled_scale_ = pixel_scale;
    out.compiled_fonts_ = fonts;
    out.compiled_atlas_ = atlas_generation;
    out.compiled_width_ = scene.width();
    out.compiled_height_ = scene.height();

    if (incremental && verify) {
        LayoutRenderFrame reference;
        if (!compile(scene, main_target, pixel_scale, reference, error, load_existing, custom_paints,
                     raster_paint_nodes, custom_composites))
            return false;
        RenderPlanBytes actual, expected;
        actual.frame(out.plan(), out.resources());
        expected.frame(reference.plan(), reference.resources());
        if (actual.bytes != expected.bytes) {
            const auto limit = std::min(actual.bytes.size(), expected.bytes.size());
            std::size_t offset = 0;
            while (offset < limit && actual.bytes[offset] == expected.bytes[offset])
                ++offset;
            std::fprintf(stderr, "UI incremental render differs from full compile: byte=%zu size=%zu/%zu\n", offset,
                         actual.bytes.size(), expected.bytes.size());
            return fail(error, 0, "incremental render differs from full compile");
        }
    }
    return true;
}

} // namespace nkcanvas
