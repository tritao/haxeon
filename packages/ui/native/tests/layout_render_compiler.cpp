#include "layout/paint_scene.h"
#include "scene_record.h"
#include "layout/layout_render_compiler.h"
#include "render/render_plan_executor.h"
#include "render/sealed_render_plan.h"
#include "render/render_plan_bytes.h"
#include "render/canvas_renderer.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <iostream>
#include <memory>
#include <optional>
#include <string>
#include <unordered_map>
#include <unordered_set>
#include <vector>

using namespace nkcanvas;

namespace {

LayoutNode box(uint32_t id, int32_t parent) {
    LayoutNode node;
    node.id = id;
    node.parent = parent;
    return node;
}

class RecordingRenderer final : public CanvasRenderer {
  public:
    bool initialize() override { return true; }
    bool valid() const override { return true; }
    bool lost() const override { return false; }
    nkgpu_renderer gpuRenderer() const override { return {}; }
    bool beginFrame(bool record, const nk_surface_frame_target *target) override {
        ++frame_count;
        recorded_frame = record;
        provided_frame_target = target != nullptr;
        return true;
    }
    bool beginWindowPass(int, int, bool) override {
        ++pass_count;
        return true;
    }
    bool beginTargetPass(ResourceId, int, int, bool) override {
        ++pass_count;
        return true;
    }
    bool beginEffectPass(ResourceId, uint64_t cache_key, int width, int height,
                         bool &cache_hit) override {
        cache_hit = cached_pass(effect_cache_keys, effect_cache_dimensions, cache_key, width,
                                height);
        if (cache_hit)
            ++effect_cache_hits;
        ++pass_count;
        return true;
    }
    bool beginRasterPass(ResourceId, uint64_t cache_key, int width, int height,
                         bool &cache_hit) override {
        cache_hit = cached_pass(raster_cache_keys, raster_cache_dimensions, cache_key, width,
                                height);
        if (cache_hit)
            ++raster_cache_hits;
        ++pass_count;
        return true;
    }
    bool beginSurfacePass(ResourceId, const SurfaceDescriptor &, bool) override {
        ++pass_count;
        return true;
    }
    bool drawSurfaceMesh(const SurfaceMeshView &) override {
        ++surface_mesh_count;
        return true;
    }
    bool surfaceHasContent(ResourceId) const override { return false; }
    bool surfaceIsCurrent(ResourceId, uint32_t, const SurfaceDescriptor &) const override {
        return false;
    }
    void markSurfaceCurrent(ResourceId, uint32_t, const SurfaceDescriptor &, std::weak_ptr<const void>) override {}

    bool setScissor(bool enabled, float x, float y, float width, float height) override {
        last_scissor_enabled = enabled;
        last_scissor = {x, y, width, height};
        return true;
    }
    bool drawPath(const PreparedPathData &, uint32_t, float) override {
        ++path_count;
        return true;
    }
    bool drawPath(const PreparedPathData &path, uint32_t operation_index, const float[6],
                  float) override {
        if (operation_index >= path.operations().size())
            return false;
        ++path_count;
        return true;
    }
    bool drawImage(const PreparedTexture &, float, float, float, float, const float[6],
                   float) override {
        ++image_count;
        return true;
    }
    bool drawBoxShadow(float, float, float, float, const float[6], float,
                       const BoxShadowDescriptor &) override {
        ++box_shadow_count;
        return true;
    }
    bool drawRectBorder(float, float, float, float, const float[6], float,
                        const RectBorderDescriptor &) override { return true; }
    bool uploadAtlases(TextEngine &, bool) override { return true; }
    bool drawGlyphs(const PreparedGlyphs &, float) override {
        ++text_count;
        return true;
    }
    bool drawGlyphs(const PreparedGlyphs &glyphs, const float[6], float, float, float) override {
        if (glyphs.vertices.empty())
            return false;
        ++text_count;
        return true;
    }
    bool compositeImage(ResourceId, float, float, float, float, const float[6], float,
                        const std::array<float, 2> &) override {
        return true;
    }
    bool compositeImage(nk_graphics_image, float, float, float, float, const float[6],
                        float, const std::array<float, 2> &) override {
        return true;
    }
    bool applyEffect(ResourceId, const EffectDescriptor &) override {
        ++effect_count;
        return true;
    }
    bool applyMask(ResourceId, const MaskDescriptor &, const PreparedTexture *) override {
        ++mask_count;
        return true;
    }
    bool endPass() override { return true; }
    bool endFrame() override {
        ++commit_count;
        return true;
    }
    CanvasRendererStats stats() const override { return {}; }
    const char *lastError() const override { return error.c_str(); }

  private:
    static bool cached_pass(std::unordered_set<uint64_t> &keys,
                            std::unordered_map<uint64_t, std::array<int, 2>> &dimensions,
                            uint64_t cache_key, int width, int height) {
        if (!cache_key)
            return false;
        const auto found = dimensions.find(cache_key);
        const bool hit = found != dimensions.end() && found->second == std::array<int, 2>{width, height};
        keys.insert(cache_key);
        dimensions[cache_key] = {width, height};
        return hit;
    }

  public:
    uint32_t frame_count = 0;
    bool recorded_frame = false;
    bool provided_frame_target = false;
    uint32_t pass_count = 0;
    uint32_t path_count = 0;
    uint32_t text_count = 0;
    uint32_t effect_count = 0;
    uint32_t mask_count = 0;
    uint32_t surface_mesh_count = 0;
    uint32_t box_shadow_count = 0;
    uint32_t image_count = 0;
    uint32_t commit_count = 0;
    uint32_t effect_cache_hits = 0;
    uint32_t raster_cache_hits = 0;
    std::unordered_set<uint64_t> effect_cache_keys;
    std::unordered_set<uint64_t> raster_cache_keys;
    std::unordered_map<uint64_t, std::array<int, 2>> effect_cache_dimensions;
    std::unordered_map<uint64_t, std::array<int, 2>> raster_cache_dimensions;
    bool last_scissor_enabled = false;
    std::array<float, 4> last_scissor{};
    std::string error;
};

class MutableSurfaceProducer final : public SurfaceProducer {
  public:
    bool ready() const override { return true; }
    bool describe(int requested_width, int requested_height,
                  SurfaceDescriptor &description) const override {
        description = {requested_width, requested_height, SurfacePixelFormat::Rgba8,
                       SurfaceAlphaMode::Premultiplied};
        return true;
    }
    uint32_t generation() const override { return generation_value; }
    SurfaceRenderResult render(CanvasRenderer &, ResourceId, const SurfaceDescriptor &) const override {
        return SurfaceRenderResult::Rendered;
    }

    std::shared_ptr<const SurfaceProducer> snapshot_for_frame() const override {
        return std::make_shared<const MutableSurfaceProducer>(*this);
    }

    uint32_t generation_value = 1;
};

/*
 * A tree as the framework publishes it: each node's paint fields by the fixture's rules (ADR 0010, section 7), submitted
 * to a paint scene whole or as a patch of the records that changed since the last submit.
 */
class Tree {
  public:
    explicit Tree(std::shared_ptr<FontCollection> fonts, std::vector<LayoutNode> values = {}, float width = 320.0f,
                  float height = 200.0f)
        : scene(std::move(fonts)), nodes(std::move(values)), width(width), height(height) {}
    Tree(const Tree &) = delete;
    Tree &operator=(const Tree &) = delete;

    PaintScene scene;
    std::vector<LayoutNode> nodes;
    float width;
    float height;

    LayoutNode &node(uint32_t id) {
        for (auto &value : nodes)
            if (value.id == id) return value;
        std::abort();
    }
    const PaintNode &painted(uint32_t id) const { return *scene.find(id); }
    /** The record the scene holds for node `id`, as the last submit left it, to change behind the scene's back. */
    LayoutNode &submitted(uint32_t id) { return *stored_.at(id); }

    /**
     * Publishes every node and submits them all, or with `patch` only the records that changed since the last submit.
     * The scene keeps the records it is given, so as a session does, each node's record stays where it is while the
     * node does, whatever `nodes` does meanwhile: a patch only sets the records it changes.
     */
    bool submit(bool patch = false) {
        publish();
        records_.clear();
        std::vector<const LayoutNode *> set;
        for (const auto &value : nodes) {
            auto &stored = stored_[value.id];
            const bool changed = !patch || !stored || !(*stored == value);
            if (!stored) stored = std::make_unique<LayoutNode>(value);
            else if (changed) *stored = value;
            records_.push_back(stored.get());
            if (changed) set.push_back(stored.get());
        }
        LayoutError error;
        const bool done = scene.update(LayoutNodeView(records_), set, {}, {}, !patch, width, height, &error);
        if (!done) std::cerr << "submit failed: " << (error.message ? error.message : "unknown") << "\n";
        return done;
    }

  private:
    void publish() {
        std::vector<fixture::PaintSource> sources(nodes.size());
        for (std::size_t index = 0; index < nodes.size(); ++index) {
            const auto &value = nodes[index];
            auto &source = sources[index];
            source.id = value.id;
            source.parent = value.parent;
            source.x = value.placement.bounds.x;
            source.y = value.placement.bounds.y;
            source.width = value.placement.bounds.width;
            source.height = value.placement.bounds.height;
            const auto &t = value.style.transform;
            source.transform = {t.a, t.b, t.c, t.d, t.tx, t.ty};
            source.origin_x = value.style.transform_origin_x;
            source.origin_y = value.style.transform_origin_y;
            source.scroll_x = value.placement.scroll_x;
            source.scroll_y = value.placement.scroll_y;
            source.visible = value.style.visible;
            source.hidden = value.placement.hidden;
            source.floating = value.style.positioning == LayoutPositioning::Absolute;
            source.overlay = value.style.overlay;
            source.clip_to_parent = value.style.clip_to_parent;
            source.scrolls = value.placement.scrolls;
            source.clips = value.style.clip_horizontal || value.style.clip_vertical;
            source.z_index = value.style.z_index;
        }
        const auto results = fixture::paint(sources);
        for (std::size_t index = 0; index < nodes.size(); ++index) {
            auto &paint = nodes[index].paint;
            const auto &result = results[index];
            paint.rank = result.rank;
            paint.key = result.key;
            paint.anchor = result.anchor;
            paint.placed = {result.placed[0], result.placed[1], result.placed[2],
                            result.placed[3], result.placed[4], result.placed[5]};
            paint.clip_source = result.clip_source;
            paint.clipped_to_source = result.clipped_to_source;
            paint.drawn = result.drawn;
        }
    }

    std::vector<const LayoutNode *> records_;
    std::unordered_map<uint32_t, std::unique_ptr<LayoutNode>> stored_;
};

/* A pass's commands as drawn: a run's placed where its anchor is this frame. */
std::vector<RenderCommand> drawn(const RenderPass &pass) {
    std::vector<RenderCommand> commands;
    visit_commands(pass, [&](const RenderCommand &command, const std::array<float, 2> &offset) {
        auto placed = command;
        placed.transform = placed_transform(command, offset);
        commands.push_back(placed);
        return true;
    });
    return commands;
}

template <class Predicate> bool any_drawn(const RenderPass &pass, Predicate &&predicate) {
    const auto commands = drawn(pass);
    return std::any_of(commands.begin(), commands.end(), predicate);
}

/* What a command draws: a run's points at it, another's is bound to the frame. */
const PreparedPathData *path_of(const LayoutRenderFrame &frame, const RenderCommand &command) {
    if (command.prepared) return &static_cast<const PreparedPath *>(command.prepared)->data();
    const auto *bound = frame.resources().path(command.resource);
    return bound ? bound->path : nullptr;
}

const PreparedGlyphs *glyphs_of(const LayoutRenderFrame &frame, const RenderCommand &command) {
    return command.prepared ? static_cast<const PreparedGlyphs *>(command.prepared) : frame.resources().text(command.resource);
}

std::optional<RenderCommand> find_command(const RenderPlan &plan, RenderCommandKind kind) {
    for (const auto &pass : plan.passes)
        for (const auto &command : drawn(pass))
            if (command.kind == kind) return command;
    return std::nullopt;
}

} // namespace

int main() {
#ifndef NKUI_TEST_FONT_PATH
    std::cerr << "NKUI_TEST_FONT_PATH is required\n";
    return 2;
#else
    auto shared_fonts = std::make_shared<FontCollection>();
    if (!shared_fonts->valid() || !shared_fonts->add_font(NKUI_TEST_FONT_PATH) ||
        shared_fonts->font_load_count() != 1)
        return 3;
    TextEngine direct_layout(shared_fonts);
    if (!direct_layout.layout_utf8("shared direct layout", 240.0f, 16.0f) ||
        shared_fonts->font_load_count() != 1)
        return 3;

    std::vector<LayoutNode> nodes;
    LayoutNode root = box(1, -1);
    root.placement.bounds = {0.0f, 0.0f, 320.0f, 200.0f};
    root.style.background = {0.9f, 0.92f, 0.98f, 1.0f};
    root.style.radius_top_left = root.style.radius_top_right = 12.0f;
    root.style.radius_bottom_left = root.style.radius_bottom_right = 12.0f;
    nodes.push_back(root);

    LayoutNode button = box(2, 0);
    button.placement.bounds = {16.0f, 12.0f, 160.0f, 39.0f};
    button.style.transform.tx = 10.0f;
    button.style.transform.ty = 6.0f;
    button.style.clip_horizontal = true;
    button.style.clip_vertical = true;
    button.style.background = {0.2f, 0.5f, 0.9f, 1.0f};
    button.style.radius_top_left = button.style.radius_top_right = 8.0f;
    button.style.radius_bottom_left = button.style.radius_bottom_right = 8.0f;
    nodes.push_back(button);

    LayoutNode label = box(3, 1);
    label.visual_kind = LayoutVisualKind::Text;
    label.text = "Compile me";
    label.text_style.font_size = 18.0f;
    label.text_color = {0.1f, 0.15f, 0.25f, 1.0f};
    label.placement.bounds = {28.0f, 20.0f, 136.0f, 23.0f};
    label.placement.text_width = 136.0f;
    nodes.push_back(label);

    Tree base(shared_fonts, nodes);
    if (!base.scene.valid() || !base.submit())
        return 4;
    const LayoutRect button_bounds = base.node(2).placement.bounds;
    const LayoutTransform button_world = base.scene.world(base.painted(2));

    LayoutRenderCompiler compiler;
    const ResourceId main_target = make_resource_id(ResourceKind::RenderTarget, 1, 1);
    LayoutRenderFrame frame;
    LayoutRenderCompileError compile_error;
    const uint32_t layout_builds = base.scene.text_engine()->layout_build_count();
    if (!compiler.compile(base.scene, main_target, 1.5f, frame, &compile_error, false)) {
        std::cerr << (compile_error.message ? compile_error.message : "compile failed") << "\n";
        return 6;
    }
    if (base.scene.text_engine()->layout_build_count() != layout_builds ||
        frame.text_engine() != base.scene.text_engine() || shared_fonts->font_load_count() != 1)
        return 6;
    if (frame.plan().passes.size() != 1 || drawn(frame.plan().passes.front()).size() < 3 ||
        !frame.text_engine())
        return 7;

    {
        // A node's run is drawn again while its record, and the linear part of where it is drawn, are as they were.
        auto retained_nodes = nodes;
        for (auto &node : retained_nodes)
            node.content_revision = node.geometry_revision = node.composite_revision = 1;
        Tree retained(shared_fonts, retained_nodes);
        if (!retained.submit()) return 100;
        LayoutRenderFrame incremental;
        const auto compile_retained = [&] {
            return compiler.compile(retained.scene, main_target, 1.5f, incremental, &compile_error, false, nullptr,
                                    nullptr, nullptr, true, true);
        };
        if (!compile_retained() || !incremental.compiled_segments() || incremental.reused_segments())
            return 101;
        if (!compile_retained() || incremental.compiled_segments() || !incremental.reused_segments())
            return 102;
        // A record the submit carried is compiled again; the others are drawn from their runs.
        retained.node(2).style.background.red *= 0.5f;
        ++retained.node(2).content_revision;
        if (!retained.submit(true)) return 103;
        if (!compile_retained() || incremental.compiled_segments() != 1 || !incremental.reused_segments())
            return 104;
        // A clip box resized: its rectangle again, and its text where the clip moved the published glyph window.
        retained.node(2).placement.bounds.width += 5;
        ++retained.node(2).geometry_revision;
        if (!retained.submit(true)) return 105;
        if (!compile_retained() || !incremental.compiled_segments() || !incremental.reused_segments())
            return 105;
        // A record changed without a submit is caught: the kept runs differ from a full compile.
        retained.submitted(2).style.background.green *= 0.5f;
        if (compile_retained()) return 106;
        retained.submitted(2).style.background.green *= 2.0f;
        if (!retained.submit(true) || !compile_retained()) return 106;
        // Moving an anchor sends its record alone: its own rectangle is compiled, its text is drawn from its run and
        // placed where the anchor now is.
        const auto before = find_command(incremental.plan(), RenderCommandKind::GlyphBatch);
        const float label_x = before ? before->transform[4] : 0.0f;
        retained.node(2).style.transform.tx += 7.0f;
        ++retained.node(2).geometry_revision;
        if (!retained.submit(true) || !compile_retained() || incremental.compiled_segments() != 1 ||
            !incremental.reused_segments())
            return 112;
        const auto after = find_command(incremental.plan(), RenderCommandKind::GlyphBatch);
        if (!before || !after || std::abs(after->transform[4] - label_x - 7.0f * 1.5f) > 0.001f)
            return 112;
        incremental.clear_runs();
        if (!compile_retained() || incremental.reused_segments()) return 108;
        RenderPlan positive, negative;
        positive.passes.push_back({main_target, {}, false, {RenderCommand{RenderCommandKind::Path}}});
        negative = positive;
        negative.passes.front().commands.front().x = -0.0f;
        RenderPlanBytes positive_bytes, negative_bytes;
        positive_bytes.write(positive);
        negative_bytes.write(negative);
        if (positive_bytes.bytes == negative_bytes.bytes) return 109;
    }

    {
        // What a run reads can move without its record changing: through an anchor or a clip source. Each case is
        // compiled incrementally and compared with a full compile.
        const auto chain = [&](float text_width) {
            LayoutNode chain_root = box(1, -1);
            chain_root.placement.bounds = {0.0f, 0.0f, 320.0f, 200.0f};
            LayoutNode content = box(2, 0);
            content.placement.bounds = {0.0f, 0.0f, 320.0f, 200.0f};
            content.style.transform.ty = -4.0f;
            LayoutNode clip_box = box(3, 1);
            clip_box.placement.bounds = {10.0f, 10.0f, 200.0f, 40.0f};
            clip_box.style.clip_horizontal = clip_box.style.clip_vertical = true;
            clip_box.style.background = {0.3f, 0.3f, 0.3f, 1.0f};
            LayoutNode line = box(4, 2);
            line.visual_kind = LayoutVisualKind::Text;
            line.text = "A line long enough to run past the window on the right, and further still beyond it, "
                        "on and on across several windows of the frame, so that the part of it inside one is a part";
            line.text_style.font_size = 18.0f;
            line.paragraph_style.wrap = TextWrapMode::None;
            line.text_color = {0.1f, 0.1f, 0.1f, 1.0f};
            line.placement.bounds = {12.0f, 12.0f, text_width, 23.0f};
            line.placement.text_width = text_width;
            // A line outside the clip box, long enough to publish only the part inside the window: only the window
            // clips it, which stays where it is as the line moves.
            LayoutNode open_line = line;
            open_line.id = 5;
            open_line.parent = 1;
            open_line.text.clear();
            while (open_line.text.size() < 1600) open_line.text += "part of a very long line, ";
            open_line.placement.bounds = {12.0f, 80.0f, 40000.0f, 23.0f};
            open_line.placement.text_width = 40000.0f;
            std::vector<LayoutNode> values{chain_root, content, clip_box, line, open_line};
            for (auto &value : values) value.content_revision = value.geometry_revision = value.composite_revision = 1;
            return values;
        };
        Tree moving(shared_fonts, chain(2400.0f));
        LayoutRenderFrame moving_frame;
        const auto compile_moving = [&] {
            return compiler.compile(moving.scene, main_target, 1.0f, moving_frame, &compile_error, false, nullptr,
                                    nullptr, nullptr, true, true);
        };
        if (!moving.submit() || !compile_moving()) return 170;
        // The anchor moves: the clip box inside it moves, and with it the clip of the line it clips.
        moving.node(2).style.transform.ty -= 9.0f;
        if (!moving.submit(true) || !compile_moving()) return 171;
        // The anchor moves across: the part of the long line inside the window moves.
        moving.node(2).style.transform.tx -= 6000.0f;
        if (!moving.submit(true) || !compile_moving()) return 172;
        // The anchor scales: everything below it is drawn at another scale.
        moving.node(2).style.transform.a = 1.5f;
        if (!moving.submit(true) || !compile_moving()) return 173;
    }

    uint32_t path_commands = 0;
    uint32_t text_commands = 0;
    for (const auto &command : drawn(frame.plan().passes.front())) {
        if (command.kind == RenderCommandKind::Path) {
            const auto *path = path_of(frame, command);
            if (!path || path->operations().empty())
                return 8;
            ++path_commands;
        } else if (command.kind == RenderCommandKind::GlyphBatch) {
            const auto *text = glyphs_of(frame, command);
            if (!text || text->vertices.empty() || command.transform[0] != 1.5f)
                return 9;
            const float clip_x = (button_bounds.x + 10.0f) * 1.5f;
            const float clip_y = (button_bounds.y + 6.0f) * 1.5f;
            if (!command.has_scissor || command.scissor_x != clip_x ||
                command.scissor_y != clip_y ||
                command.scissor_width != button_bounds.width * 1.5f ||
                command.scissor_height != button_bounds.height * 1.5f)
                return 9;
            if (text->vertices.front().red != 26 || text->vertices.front().green != 38 ||
                text->vertices.front().blue != 64)
                return 10;
            ++text_commands;
        }
    }
    uint32_t expected_text_commands = 0;
    for (const auto &line : base.painted(3).text->lines)
        expected_text_commands += line.text_length ? 1 : 0;
    if (path_commands < 2 || text_commands != expected_text_commands)
        return 11;

    // Only an axis-aligned box with circular, equal corners (including radius 0) can use one
    // distance-field quad. Clamp the radius to half the short edge before converting to device pixels.
    {
        const auto check_radius = [&](LayoutNode node, float expected, bool expect_analytical) {
            Tree tree(shared_fonts, {node});
            LayoutRenderFrame result;
            if (!tree.submit() || !compiler.compile(tree.scene, main_target, 1.5f, result, &compile_error, false))
                return false;
            const auto command = find_command(result.plan(), RenderCommandKind::Path);
            if (!command) return false;
            const auto *path = path_of(result, *command);
            if (!path || path->operations().size() != 1) return false;
            const auto &op = path->operations().front();
            if (op.rounded_rect_radius != expected || op.analytical_rect != expect_analytical) return false;
            if (!expect_analytical) return !path->paths().empty() && !path->vertices().empty();
            return path->paths().empty() && path->vertices().empty() &&
                   op.path_count == 0 && op.vertex_count == 0 && op.fringe == 1.0f / 1.5f &&
                   op.bounds[0] == 0 && op.bounds[1] == 0 && op.bounds[2] == 480 && op.bounds[3] == 300;
        };
        auto rounded = root;
        if (!check_radius(rounded, 18.0f, true)) return 320;
        rounded.style.radius_top_left = 4;
        if (!check_radius(rounded, 0.0f, false)) return 321;
        rounded = root;
        rounded.style.transform.a = 2;
        if (!check_radius(rounded, 0.0f, false)) return 322;
        rounded = root;
        rounded.style.radius_top_left = rounded.style.radius_top_right = 200;
        rounded.style.radius_bottom_left = rounded.style.radius_bottom_right = 200;
        if (!check_radius(rounded, 150.0f, true)) return 323;
        rounded = root;
        rounded.style.radius_top_left = rounded.style.radius_top_right = 0;
        rounded.style.radius_bottom_left = rounded.style.radius_bottom_right = 0;
        if (!check_radius(rounded, 0.0f, true)) return 324;
    }

    // Ordinary labels use the full device transform for atlas preparation,
    // including rotation and nonuniform scaling. Publication must use the
    // very same scale so it cannot move atlas UVs after the preparation phase.
    for (const LayoutTransform transform : {LayoutTransform{2, 0, 0, 2, 0, 0},
                                            LayoutTransform{0, 2, -2, 0, 0, 0},
                                            LayoutTransform{2, 0, 0, 1, 0, 0}}) {
        auto transformed_nodes = nodes;
        transformed_nodes[2].style.transform = transform;
        Tree transformed(shared_fonts, transformed_nodes);
        if (!transformed.submit()) return 310;
        LayoutRenderFrame transformed_frame;
        if (!compiler.compile(transformed.scene, main_target, 1.25f, transformed_frame, &compile_error, false))
            return 310;
        uint32_t labels = 0;
        for (const auto &pass : transformed_frame.plan().passes)
            for (const auto &command : drawn(pass))
                if (command.kind == RenderCommandKind::GlyphBatch) {
                    const auto *glyphs = glyphs_of(transformed_frame, command);
                    if (!glyphs || glyphs->vertices.empty() || glyphs->pixel_scale != 2.5f)
                        return 311;
                    ++labels;
                }
        if (labels != expected_text_commands) return 312;
    }

    // RTL lines keep a non-zero horizontal line origin in Skribidi. Verify
    // that the compiled glyphs retain it, so they remain aligned with the
    // selection rectangles painted in the text item's coordinate space.
    const char *rtl_values[] = {"مرحبا بالعالم", "שלום עולם"};
    const int32_t rtl_lengths[] = {13, 9};
    for (std::size_t rtl_index = 0; rtl_index < std::size(rtl_values); ++rtl_index) {
        const char *value = rtl_values[rtl_index];
        LayoutNode rtl_root = box(10, -1);
        rtl_root.placement.bounds = {0.0f, 0.0f, 320.0f, 80.0f};
        LayoutNode rtl_text = box(11, 0);
        rtl_text.visual_kind = LayoutVisualKind::Text;
        rtl_text.text = value;
        rtl_text.text_style.font_size = 18.0f;
        rtl_text.paragraph_style.wrap = TextWrapMode::None;
        rtl_text.placement.bounds = {12.0f, 10.0f, 296.0f, 23.0f};
        rtl_text.placement.text_width = 296.0f;
        Tree rtl(shared_fonts, {rtl_root, rtl_text}, 320.0f, 80.0f);
        if (!rtl.submit())
            return 14;
        const auto &rtl_layout = rtl.painted(11).text;
        if (!rtl_layout || rtl_layout->lines.size() != 1 ||
            std::abs(rtl_layout->width - rtl_text.placement.bounds.width) > 0.01f ||
            rtl_layout->lines.front().bounds.x <= 1.0f)
            return 14;
        const auto selection =
            rtl.scene.text_engine()->selection_rects({0, 0}, {rtl_lengths[rtl_index], 0});
        if (selection.empty() ||
            std::abs(selection.front().x - rtl_layout->lines.front().bounds.x) > 0.01f)
            return 14;

        LayoutRenderFrame rtl_frame;
        if (!compiler.compile(rtl.scene, main_target, 1.0f, rtl_frame, &compile_error, false))
            return 14;
        const auto rtl_command = find_command(rtl_frame.plan(), RenderCommandKind::GlyphBatch);
        if (!rtl_command)
            return 14;
        const PreparedGlyphs *rtl_glyphs = glyphs_of(rtl_frame, *rtl_command);
        if (!rtl_glyphs || rtl_glyphs->vertices.empty())
            return 14;

        float min_x = rtl_glyphs->vertices.front().x;
        float max_x = min_x;
        for (const auto &vertex : rtl_glyphs->vertices) {
            min_x = std::min(min_x, vertex.x);
            max_x = std::max(max_x, vertex.x);
        }
        const LayoutRect &line_bounds = rtl_layout->lines.front().bounds;
        const float world_min_x = min_x + rtl_command->x;
        const float world_max_x = max_x + rtl_command->x;
        const float expected_min_x = rtl_text.placement.bounds.x + line_bounds.x;
        const float expected_max_x = expected_min_x + line_bounds.width;
        if (world_min_x < expected_min_x - 2.0f || world_max_x > expected_max_x + 2.0f)
            return 14;
    }
    const uint32_t layout_builds_after_rtl = base.scene.text_engine()->layout_build_count();

    // A node's custom display-list commands join the paint order after its own background, before its descendants.
    RenderPlan custom_plan;
    custom_plan.passes.push_back({main_target, {}, false, {}});
    const ResourceId custom_path = make_resource_id(ResourceKind::Path, 1, 444);
    RenderCommand custom_command{RenderCommandKind::Path, custom_path};
    custom_command.transform = {2.0f, 0.0f, 0.0f, 2.0f, 10.0f, 20.0f};
    custom_command.has_scissor = true;
    // Custom display-list commands and scissors are node-local; embedding
    // applies the resolved node placement.
    custom_command.scissor_x = 26.0f;
    custom_command.scissor_y = 18.0f;
    custom_command.scissor_width = 3.0f;
    custom_command.scissor_height = 4.0f;
    custom_plan.passes.front().commands.push_back(custom_command);
    LayoutRenderCompiler::CustomPaintPlans custom_paints{{2, &custom_plan}};
    LayoutRenderFrame ordered_frame;
    if (!compiler.compile(base.scene, main_target, 1.5f, ordered_frame, &compile_error, false, &custom_paints))
        return 21;
    const auto ordered_commands = drawn(ordered_frame.plan().passes.front());
    const auto custom_position =
        std::find_if(ordered_commands.begin(), ordered_commands.end(),
                     [](const RenderCommand &command) { return command.custom_payload; });
    if (custom_position == ordered_commands.end() || custom_position == ordered_commands.begin() ||
        custom_position + 1 == ordered_commands.end() ||
        (custom_position - 1)->kind != RenderCommandKind::Path ||
        custom_position->resource.value != custom_path.value ||
        (custom_position + 1)->kind != RenderCommandKind::GlyphBatch ||
        custom_position->transform != std::array<float, 6>{3.0f, 0.0f, 0.0f, 3.0f, 54.0f, 57.0f} ||
        custom_position->scissor_x != 78.0f || custom_position->scissor_y != 54.0f ||
        custom_position->scissor_width != 4.5f || custom_position->scissor_height != 6.0f)
        return 22;

    // Every command carries its node's clip, resolved through its clip source: here the button floats in a
    // one-by-two clip box it is clipped to, and its text inherits that clip.
    const auto clipped_tree = [&](float clip_width, float clip_height, bool custom) {
        auto values = nodes;
        values[0].style.background.alpha = 0.0f;
        LayoutNode clipper = box(4, 0);
        clipper.placement.bounds = {52.0f, 36.0f, clip_width, clip_height};
        clipper.style.clip_horizontal = clipper.style.clip_vertical = true;
        values.insert(values.begin() + 1, clipper);
        values[2].parent = 1;
        values[2].style.positioning = LayoutPositioning::Absolute;
        values[2].style.clip_to_parent = true;
        if (custom) values[2].visual_kind = LayoutVisualKind::Custom;
        values[3].parent = 2;
        auto tree = std::make_unique<Tree>(shared_fonts, values);
        return tree->submit() ? std::move(tree) : nullptr;
    };
    const auto floating = clipped_tree(1.0f, 2.0f, false);
    if (!floating) return 290;
    LayoutRenderFrame floating_frame;
    if (!compiler.compile(floating->scene, main_target, 1.5f, floating_frame, &compile_error, false, &custom_paints))
        return 290;
    const auto *floating_paint = [&]() -> const RenderCommand * {
        for (const auto &command : drawn(floating_frame.plan().passes.front()))
            if (command.custom_payload) return &command;
        return nullptr;
    }();
    if (!floating_paint || !floating_paint->has_scissor ||
        floating_paint->scissor_x != 78.0f || floating_paint->scissor_y != 54.0f ||
        floating_paint->scissor_width != 1.5f || floating_paint->scissor_height != 3.0f)
        return 291;
    for (float clip_width : {1.0f, 0.0f}) {
        const auto shapes = clipped_tree(clip_width, 2.0f, false);
        if (!shapes) return 350;
        LayoutRenderFrame shapes_frame;
        if (!compiler.compile(shapes->scene, main_target, 1.5f, shapes_frame, &compile_error, false)) return 350;
        int clipped_commands = 0;
        for (const auto &pass : shapes_frame.plan().passes)
            for (const auto &command : drawn(pass)) {
                if (command.kind != RenderCommandKind::Path && command.kind != RenderCommandKind::GlyphBatch) continue;
                if (!command.has_scissor || command.scissor_x != 78.0f || command.scissor_y != 54.0f ||
                    command.scissor_width != clip_width * 1.5f || command.scissor_height != 3.0f) return 351;
                ++clipped_commands;
            }
        if (clipped_commands < 2) return 352;
    }
    LayoutRenderCompiler::RasterPaintNodes floating_raster_nodes{2};
    LayoutRenderFrame floating_raster_frame;
    if (!compiler.compile(floating->scene, main_target, 1.5f, floating_raster_frame, &compile_error, false,
                          &custom_paints, &floating_raster_nodes))
        return 292;
    // The cached subtree keeps only what clips it inside, in cache-local coordinates: here the painter's own scissor.
    // The clip box it floats in clips where the cache is drawn, so moving the subtree keeps its cached commands.
    bool local_raster_paint = false, clipped_raster_composite = false;
    for (const auto &pass : floating_raster_frame.plan().passes)
        for (const auto &command : drawn(pass)) {
            if (pass.kind == RenderPassKind::Raster && command.custom_payload && command.has_scissor &&
                command.scissor_x == 39.0f && command.scissor_y == 27.0f &&
                command.scissor_width == 4.5f && command.scissor_height == 6.0f)
                local_raster_paint = true;
            if (pass.kind != RenderPassKind::Raster && command.kind == RenderCommandKind::CompositeTarget &&
                command.has_scissor && command.scissor_x == 78.0f && command.scissor_y == 54.0f &&
                command.scissor_width == 1.5f && command.scissor_height == 3.0f)
                clipped_raster_composite = true;
        }
    if (!local_raster_paint || !clipped_raster_composite)
        return 293;

    // Cached terminal rows are floating custom painters. Their final
    // composite retains the viewport clip; empty clips allocate no cache target.
    for (const bool empty_clip : {false, true}) {
        const auto cached_custom = clipped_tree(1.0f, empty_clip ? 0.0f : 2.0f, true);
        if (!cached_custom) return 294;
        LayoutRenderFrame cached_custom_frame;
        if (!compiler.compile(cached_custom->scene, main_target, 1.5f, cached_custom_frame, &compile_error, false,
                              &custom_paints, &floating_raster_nodes))
            return 294;
        bool clipped_composite = false;
        for (const auto &pass : cached_custom_frame.plan().passes)
            for (const auto &command : drawn(pass))
                if (command.kind == RenderCommandKind::CompositeTarget && command.has_scissor &&
                    command.scissor_x == 78.0f && command.scissor_y == 54.0f &&
                    command.scissor_width == 1.5f &&
                    command.scissor_height == (empty_clip ? 0.0f : 3.0f))
                    clipped_composite = true;
        if (clipped_composite == empty_clip) return 295;
        int raster_passes = 0;
        for (const auto &pass : cached_custom_frame.plan().passes) {
            if (pass.kind != RenderPassKind::Raster) continue;
            ++raster_passes;
            if (pass.target_descriptor.width != std::ceil(button_bounds.width * 1.5f) ||
                pass.target_descriptor.height != std::ceil(button_bounds.height * 1.5f)) return 296;
        }
        if (raster_passes != (empty_clip ? 0 : 1)) return 297;
    }

    // Local row pixels and their scissor do not depend on screen placement.
    // Fractional DPI allocates enough physical pixels without stretching the row.
    for (const float scale : {1.0f, 1.1f, 1.5f, 2.0f}) {
        auto row_nodes = nodes;
        row_nodes[1].visual_kind = LayoutVisualKind::Custom;
        Tree row(shared_fonts, row_nodes);
        LayoutRenderFrame row_frame, moved_row_frame;
        if (!row.submit() ||
            !compiler.compile(row.scene, main_target, scale, row_frame, &compile_error, false, &custom_paints,
                              &floating_raster_nodes))
            return 298;
        row.node(2).style.transform.tx += 17;
        row.node(2).style.transform.ty += 9;
        if (!row.submit(true) ||
            !compiler.compile(row.scene, main_target, scale, moved_row_frame, &compile_error, false, &custom_paints,
                              &floating_raster_nodes))
            return 299;
        const RenderPass *cached = nullptr, *moved_cached = nullptr;
        for (const auto &pass : row_frame.plan().passes)
            if (pass.kind == RenderPassKind::Raster) cached = &pass;
        for (const auto &pass : moved_row_frame.plan().passes)
            if (pass.kind == RenderPassKind::Raster) moved_cached = &pass;
        if (!cached || !moved_cached || cached->commands.empty() ||
            cached->commands.size() != moved_cached->commands.size()) return 300;
        const auto bounds = row.node(2).placement.bounds;
        if (cached->target_descriptor.width != std::ceil(static_cast<double>(bounds.width) * scale) ||
            cached->target_descriptor.height != std::ceil(static_cast<double>(bounds.height) * scale))
            return 301;
        for (std::size_t i = 0; i < cached->commands.size(); ++i) {
            const auto &a = cached->commands[i], &b = moved_cached->commands[i];
            if (a.transform != b.transform || a.scissor_x != b.scissor_x ||
                a.scissor_y != b.scissor_y || a.scissor_width != b.scissor_width ||
                a.scissor_height != b.scissor_height ||
                a.content_generation != b.content_generation) return 302;
        }
        std::optional<RenderCommand> a, b;
        for (const auto &command : drawn(row_frame.plan().passes.back()))
            if (command.kind == RenderCommandKind::CompositeTarget) a = command;
        for (const auto &command : drawn(moved_row_frame.plan().passes.back()))
            if (command.kind == RenderCommandKind::CompositeTarget) b = command;
        if (!a || !b || a->width != bounds.width || a->height != bounds.height ||
            std::abs(b->transform[4] - a->transform[4] - 17 * scale) > 0.001f ||
            std::abs(b->transform[5] - a->transform[5] - 9 * scale) > 0.001f) return 303;
    }

    // Framework-owned layer metadata wraps retained custom pixels in a
    // separate target. The draw plan remains free of the outer layer, so a
    // composite-only revision can reuse its content target.
    DisplayList composite_metadata;
    EffectDescriptor composite_blur;
    composite_blur.kind = EffectKind::Blur;
    composite_blur.color_matrix[0] = 2.0f;
    MaskDescriptor composite_mask;
    composite_mask.kind = MaskKind::RoundedRect;
    composite_mask.values[0] = 3.0f;
    const LayerBounds composite_bounds{0.0f, 0.0f, button_bounds.width,
                                      button_bounds.height};
    if (!composite_metadata.begin_layer(0.5f, composite_bounds, composite_blur, composite_mask) ||
        !composite_metadata.end_layer())
        return 220;
    RenderPlan local_clip_custom_plan = custom_plan;
    local_clip_custom_plan.passes.front().commands.front().scissor_x = 1.0f;
    local_clip_custom_plan.passes.front().commands.front().scissor_y = 2.0f;
    LayoutRenderCompiler::CustomPaintPlans local_clip_custom_paints{{2,
                                                                      &local_clip_custom_plan}};
    LayoutRenderCompiler::CustomPaintComposites composite_paints{{2, &composite_metadata}};
    LayoutRenderFrame split_frame;
    if (!compiler.compile(base.scene, main_target, 1.5f, split_frame, &compile_error, false, &local_clip_custom_paints, nullptr,
                          &composite_paints)) {
        std::cerr << "split compile failed: "
                  << (compile_error.message ? compile_error.message : "unknown") << "\n";
        return 221;
    }
    const auto content_pass = std::find_if(
        split_frame.plan().passes.begin(), split_frame.plan().passes.end(),
        [custom_path, main_target](const RenderPass &pass) {
            return pass.target.value != main_target.value &&
                   any_drawn(pass,
                               [custom_path](const RenderCommand &command) {
                                   return command.kind == RenderCommandKind::Path &&
                                          command.resource.value == custom_path.value &&
                                          command.custom_payload;
                               });
        });
    if (content_pass == split_frame.plan().passes.end() ||
        content_pass->target_descriptor.width != std::ceil(button_bounds.width * 1.5f) ||
        content_pass->target_descriptor.height != std::ceil(button_bounds.height * 1.5f) ||
        content_pass->commands.front().scissor_x != 1.5f ||
        content_pass->commands.front().scissor_y != 3.0f ||
        content_pass->commands.front().scissor_width != 4.5f ||
        content_pass->commands.front().scissor_height != 6.0f ||
        split_frame.plan().isolated_layers == 0 || split_frame.plan().dependencies.size() < 2 ||
        std::none_of(split_frame.plan().passes.begin(), split_frame.plan().passes.end(),
                     [](const RenderPass &pass) { return pass.kind == RenderPassKind::Effect; }) ||
        std::none_of(split_frame.plan().passes.begin(), split_frame.plan().passes.end(),
                     [](const RenderPass &pass) { return pass.kind == RenderPassKind::Mask; }))
        return 222;
    for (const auto &pass : split_frame.plan().passes)
        for (const auto &command : drawn(pass))
            if (command.kind == RenderCommandKind::CompositeTarget &&
                command.resource.value == content_pass->target.value && command.width == 0 && command.height == 0 &&
                (command.transform[0] != 1 || command.transform[3] != 1))
                return 304;
    const auto wrapped_content = std::find_if(
        split_frame.plan().passes.begin(), split_frame.plan().passes.end(),
        [content_target = content_pass->target](const RenderPass &pass) {
            return any_drawn(pass,
                               [content_target](const RenderCommand &command) {
                                   return command.kind == RenderCommandKind::CompositeTarget &&
                                          command.resource.value == content_target.value &&
                                          command.custom_payload;
                               });
        });
    const auto split_main = drawn(split_frame.plan().passes.front());
    const auto final_composite = std::find_if(
        split_main.begin(),
        split_main.end(), [](const RenderCommand &command) {
            return command.kind == RenderCommandKind::CompositeTarget && command.custom_payload;
        });
    if (wrapped_content == split_frame.plan().passes.end() ||
        final_composite == split_main.end())
        return 223;
    LayoutRenderCompiler::RasterPaintNodes split_raster_paints{2};
    LayoutRenderFrame split_raster_frame;
    if (!compiler.compile(base.scene, main_target, 1.5f, split_raster_frame, &compile_error,
                          false, &local_clip_custom_paints,
                          &split_raster_paints,
                          &composite_paints))
        return 224;
    if (std::none_of(split_raster_frame.plan().passes.begin(),
                     split_raster_frame.plan().passes.end(), [](const RenderPass &pass) {
                         return pass.kind == RenderPassKind::Raster &&
                                any_drawn(pass,
                                            [](const RenderCommand &command) {
                                                return command.custom_payload;
                                            });
                     }))
        return 225;
    const auto split_raster_content = std::find_if(
        split_raster_frame.plan().passes.begin(), split_raster_frame.plan().passes.end(),
        [](const RenderPass &pass) {
            return pass.kind == RenderPassKind::Raster &&
                   any_drawn(pass,
                               [](const RenderCommand &command) {
                                   return command.custom_payload;
                               });
        });
    if (split_raster_content == split_raster_frame.plan().passes.end())
        return 226;
    const auto raster_content_consumer = std::find_if(
        split_raster_frame.plan().passes.begin(), split_raster_frame.plan().passes.end(),
        [target = split_raster_content->target](const RenderPass &pass) {
            return any_drawn(pass,
                               [target](const RenderCommand &command) {
                                   return command.kind == RenderCommandKind::CompositeTarget &&
                                          command.resource.value == target.value;
                               });
        });
    const auto raster_content_dependency = std::find_if(
        split_raster_frame.plan().dependencies.begin(),
        split_raster_frame.plan().dependencies.end(), [target = split_raster_content->target](
                                                           const RenderDependency &dependency) {
            return dependency.producer.value == target.value;
        });
    std::vector<uint32_t> split_raster_order;
    RenderPlanScheduleError split_raster_schedule_error{};
    if (raster_content_consumer == split_raster_frame.plan().passes.end() ||
        raster_content_dependency == split_raster_frame.plan().dependencies.end() ||
        raster_content_dependency->consumer.value != raster_content_consumer->target.value ||
        !schedule_render_plan(split_raster_frame.plan(), split_raster_order,
                              &split_raster_schedule_error))
        return 227;

    // A style decoration may target an ordinary box without changing its
    // native layout visual kind. Its retained paint joins immediately after
    // that box's own primitive instead of being silently dropped.
    LayoutRenderCompiler::CustomPaintPlans decorated_paints{{2, &custom_plan}};
    LayoutRenderFrame decorated_frame;
    if (!compiler.compile(base.scene, main_target, 1.5f, decorated_frame, &compile_error, false, &decorated_paints))
        return 23;
    const auto decorated_commands = drawn(decorated_frame.plan().passes.front());
    const auto decorated_position =
        std::find_if(decorated_commands.begin(), decorated_commands.end(),
                     [](const RenderCommand &command) { return command.custom_payload; });
    if (decorated_position == decorated_commands.end() ||
        decorated_position == decorated_commands.begin() ||
        (decorated_position - 1)->kind != RenderCommandKind::Path ||
        decorated_position->resource.value != custom_path.value)
        return 24;

    LayoutRenderCompiler::RasterPaintNodes raster_paints{2};
    LayoutRenderFrame raster_frame;
    if (!compiler.compile(base.scene, main_target, 1.5f, raster_frame, &compile_error, false, &custom_paints, &raster_paints) ||
        raster_frame.plan().passes.size() != 3 ||
        raster_frame.plan().passes[1].kind != RenderPassKind::Raster ||
        drawn(raster_frame.plan().passes[1]).size() < 2 ||
        !any_drawn(raster_frame.plan().passes[1],
                     [](const RenderCommand &command) { return command.custom_payload; }) ||
        drawn(raster_frame.plan().passes[2]).empty() ||
        drawn(raster_frame.plan().passes[2]).front().kind != RenderCommandKind::CompositeTarget ||
        raster_frame.plan().dependencies.size() != 1)
        return 25;

    // A cache policy on an ordinary layout node captures its native rectangle
    // and text descendants in local coordinates, so translating the subtree
    // changes only the main-pass composite transform.
    LayoutRenderCompiler::RasterPaintNodes subtree_paints{1};
    LayoutRenderFrame subtree_frame;
    if (!compiler.compile(base.scene, main_target, 1.5f, subtree_frame, &compile_error, false, nullptr, &subtree_paints) ||
        subtree_frame.plan().passes.size() != 3 ||
        subtree_frame.plan().passes[1].kind != RenderPassKind::Raster ||
        drawn(subtree_frame.plan().passes[1]).size() < 2 ||
        subtree_frame.plan().passes[1].target_descriptor.logical_width <= 0.0f ||
        drawn(subtree_frame.plan().passes[2]).size() != 1 ||
        drawn(subtree_frame.plan().passes[2]).front().kind != RenderCommandKind::CompositeTarget)
        return 26;

    {
        // In a raster-cached subtree a node draws in the cache's space, whose origin follows the subtree's extent: a node
        // whose own record is unchanged is placed again when a sibling grows the subtree past it.
        auto values = nodes;
        for (auto &value : values) value.content_revision = value.geometry_revision = value.composite_revision = 1;
        Tree cached(shared_fonts, values);
        LayoutRenderFrame cached_frame;
        const auto compile_cached = [&] {
            return compiler.compile(cached.scene, main_target, 1.5f, cached_frame, &compile_error, false, nullptr,
                                    &subtree_paints, nullptr, true, true);
        };
        if (!cached.submit() || !compile_cached()) return 160;
        cached.node(3).placement.bounds.x = -40.0f;
        ++cached.node(3).geometry_revision;
        if (!cached.submit(true) || !compile_cached()) return 161;
    }

    // Nested raster policies collapse to the outermost cache boundary. The
    // child must not create a second cache target or invalidate independently.
    LayoutRenderCompiler::RasterPaintNodes nested_raster_paints{1, 2};
    LayoutRenderFrame nested_policy_frame;
    if (!compiler.compile(base.scene, main_target, 1.5f, nested_policy_frame, &compile_error, false, nullptr, &nested_raster_paints) ||
        std::count_if(nested_policy_frame.plan().passes.begin(),
                      nested_policy_frame.plan().passes.end(), [](const RenderPass &pass) {
                          return pass.kind == RenderPassKind::Raster;
                      }) != 1)
        return 126;

    // A full scene larger than the small-edit threshold arrives in tree order. Then
    // reverse two cached siblings in paint order without changing their submission order.
    {
        Tree siblings(shared_fonts, {root});
        for (uint32_t id = 2; id <= 40; ++id) {
            auto child = box(id, 0);
            child.placement.bounds = {0.0f, 0.0f, static_cast<float>(id), 12.0f};
            child.style.background = button.style.background;
            siblings.nodes.push_back(child);
        }
        LayoutRenderCompiler::RasterPaintNodes caches{3, 37};
        LayoutRenderFrame cached;
        const auto widths = [&] {
            std::vector<float> result;
            for (const auto &pass : cached.plan().passes)
                if (pass.kind == RenderPassKind::Raster) result.push_back(pass.target_descriptor.logical_width);
            return result;
        };
        if (!siblings.submit() ||
            !compiler.compile(siblings.scene, main_target, 1.0f, cached, &compile_error, false, nullptr, &caches) ||
            widths() != std::vector<float>{3.0f, 37.0f}) return 401;
        siblings.node(37).style.positioning = LayoutPositioning::Absolute;
        siblings.node(37).style.z_index = -1;
        if (!siblings.submit() ||
            !compiler.compile(siblings.scene, main_target, 1.0f, cached, &compile_error, false, nullptr, &caches) ||
            widths() != std::vector<float>{37.0f, 3.0f}) return 402;
    }

    std::vector<LayoutNode> moved_nodes = nodes;
    moved_nodes[0].style.transform.tx = 48.0f;
    moved_nodes[0].style.transform.ty = 24.0f;
    Tree moved(shared_fonts, moved_nodes);
    if (!moved.submit())
        return 27;
    LayoutRenderFrame moved_subtree_frame;
    if (!compiler.compile(moved.scene, main_target, 1.5f, moved_subtree_frame, &compile_error,
                          false, nullptr, &subtree_paints))
        return 27;

    // Custom paint descendants are embedded into the parent's raster target.
    // Their local display list remains unchanged while native placement moves
    // it with the node.
    RenderPlan moved_custom_plan = custom_plan;
    LayoutRenderCompiler::CustomPaintPlans moved_custom_paints{{2, &moved_custom_plan}};
    LayoutRenderFrame mixed_frame;
    LayoutRenderFrame moved_mixed_frame;
    if (!compiler.compile(base.scene, main_target, 1.5f, mixed_frame, &compile_error, false, &custom_paints, &raster_paints) ||
        !compiler.compile(moved.scene, main_target, 1.5f, moved_mixed_frame,
                          &compile_error, false, &moved_custom_paints,
                          &raster_paints) ||
        mixed_frame.plan().passes.size() != 3 || moved_mixed_frame.plan().passes.size() != 3)
        return 28;
    const auto mixed_raster = drawn(mixed_frame.plan().passes[1]);
    const auto moved_mixed_raster = drawn(moved_mixed_frame.plan().passes[1]);
    const auto mixed_custom = std::find_if(mixed_raster.begin(), mixed_raster.end(),
        [](const RenderCommand &command) { return command.custom_payload; });
    const auto moved_mixed_custom = std::find_if(moved_mixed_raster.begin(), moved_mixed_raster.end(),
        [](const RenderCommand &command) { return command.custom_payload; });
    if (mixed_custom == mixed_raster.end() || moved_mixed_custom == moved_mixed_raster.end())
        return 28;
    for (std::size_t component = 0; component < mixed_custom->transform.size(); ++component)
        if (std::abs(mixed_custom->transform[component] -
                     moved_mixed_custom->transform[component]) > 0.001f)
            return 29;
    if (std::abs(mixed_custom->scissor_x - moved_mixed_custom->scissor_x) > 0.001f ||
        std::abs(mixed_custom->scissor_y - moved_mixed_custom->scissor_y) > 0.001f ||
        std::abs(mixed_custom->scissor_width - moved_mixed_custom->scissor_width) > 0.001f ||
        std::abs(mixed_custom->scissor_height - moved_mixed_custom->scissor_height) > 0.001f)
        return 29;

    NanoVGPath mixed_path;
    mixed_path.move_to(0.0f, 0.0f);
    mixed_path.line_to(12.0f, 0.0f);
    mixed_path.line_to(12.0f, 8.0f);
    mixed_path.line_to(0.0f, 8.0f);
    mixed_path.close();
    PreparedGeometry mixed_geometry;
    PathPreparationParams mixed_path_params;
    PreparedPaint mixed_paint{};
    mixed_paint.transform[0] = mixed_paint.transform[3] = 1.0f;
    mixed_paint.feather = 1.0f;
    mixed_paint.inner_color = {1.0f, 0.0f, 0.0f, 1.0f};
    mixed_paint.outer_color = mixed_paint.inner_color;
    PreparedPath mixed_prepared;
    if (!mixed_path.valid() || !prepare_fill(mixed_path, mixed_path_params, mixed_geometry) ||
        !mixed_prepared.set(PreparedPathKind::Fill, mixed_geometry, mixed_paint))
        return 30;

    RecordingRenderer subtree_backend;
    if (!mixed_frame.resources().bind_path(custom_path, mixed_prepared, 0, 1) ||
        !moved_mixed_frame.resources().bind_path(custom_path, mixed_prepared, 0, 1))
        return 30;
    nk_surface_frame_target subtree_frame_target{};
    subtree_frame_target.struct_size = sizeof(subtree_frame_target);
    subtree_frame_target.width = 480;
    subtree_frame_target.height = 300;
    RenderExecutionError subtree_execution_error;
    if (!execute_render_plan(subtree_backend, subtree_frame.plan(), subtree_frame.resources(),
                             {main_target, subtree_frame_target}, &subtree_execution_error) ||
        !execute_render_plan(subtree_backend, moved_subtree_frame.plan(),
                             moved_subtree_frame.resources(),
                             {main_target, subtree_frame_target}, &subtree_execution_error) ||
        subtree_backend.raster_cache_hits != 1)
        return 127;

    // Explicit content revisions participate in raster identity, while a
    // composite-only revision leaves the cached subtree pixels reusable.
    std::vector<LayoutNode> content_changed_nodes = nodes;
    content_changed_nodes[0].content_revision = 7;
    Tree content_changed(shared_fonts, content_changed_nodes);
    if (!content_changed.submit())
        return 128;
    LayoutRenderFrame content_changed_subtree_frame;
    if (!compiler.compile(content_changed.scene, main_target, 1.5f,
                          content_changed_subtree_frame, &compile_error, false, nullptr, &subtree_paints))
        return 128;
    RecordingRenderer revision_backend;
    if (!execute_render_plan(revision_backend, subtree_frame.plan(), subtree_frame.resources(),
                             {main_target, subtree_frame_target}, &subtree_execution_error) ||
        !execute_render_plan(revision_backend, moved_subtree_frame.plan(),
                             moved_subtree_frame.resources(),
                             {main_target, subtree_frame_target}, &subtree_execution_error) ||
        !execute_render_plan(revision_backend, content_changed_subtree_frame.plan(),
                             content_changed_subtree_frame.resources(),
                             {main_target, subtree_frame_target}, &subtree_execution_error) ||
        revision_backend.raster_cache_hits != 1)
        return 128;

    // Custom display-list plans use the owning layout item's retained content
    // revision even when the display-list command stream itself is unchanged.
    auto custom_content_nodes = nodes;
    custom_content_nodes[1].content_revision = 2;
    Tree custom_content(shared_fonts, custom_content_nodes);
    if (!custom_content.submit())
        return 130;
    LayoutRenderFrame custom_content_frame;
    if (!compiler.compile(custom_content.scene, main_target, 1.5f, custom_content_frame,
                          &compile_error, false, &custom_paints,
                          &raster_paints) ||
        !custom_content_frame.resources().bind_path(custom_path, mixed_prepared, 0, 1))
        return 130;
    RecordingRenderer custom_revision_backend;
    if (!mixed_frame.resources().bind_path(custom_path, mixed_prepared, 0, 1) ||
        !execute_render_plan(custom_revision_backend, mixed_frame.plan(), mixed_frame.resources(),
                             {main_target, subtree_frame_target}, &subtree_execution_error) ||
        !execute_render_plan(custom_revision_backend, custom_content_frame.plan(),
                             custom_content_frame.resources(),
                             {main_target, subtree_frame_target}, &subtree_execution_error) ||
        custom_revision_backend.raster_cache_hits != 0)
        return 130;

    std::vector<LayoutNode> composite_changed_nodes = nodes;
    composite_changed_nodes[0].composite_revision = 9;
    Tree composite_changed(shared_fonts, composite_changed_nodes);
    if (!composite_changed.submit())
        return 129;
    LayoutRenderFrame composite_changed_subtree_frame;
    if (!compiler.compile(composite_changed.scene, main_target, 1.5f,
                          composite_changed_subtree_frame, &compile_error, false, nullptr, &subtree_paints) ||
        !execute_render_plan(revision_backend, composite_changed_subtree_frame.plan(),
                             composite_changed_subtree_frame.resources(),
                             {main_target, subtree_frame_target}, &subtree_execution_error) ||
        revision_backend.raster_cache_hits != 2)
        return 129;

    // Raster entries are keyed by content, but the renderer must also reject
    // a cached surface when its physical dimensions change (resize/DPR).
    auto &subtree_raster_pass = subtree_frame.plan().passes[1];
    subtree_raster_pass.target_descriptor.width =
        std::max(1, static_cast<int>(std::ceil(subtree_raster_pass.target_descriptor.logical_width *
                                               2.0f)));
    subtree_raster_pass.target_descriptor.height =
        std::max(1, static_cast<int>(std::ceil(subtree_raster_pass.target_descriptor.logical_height *
                                               2.0f)));
    if (!execute_render_plan(subtree_backend, subtree_frame.plan(), subtree_frame.resources(),
                             {main_target, subtree_frame_target}, &subtree_execution_error) ||
        subtree_backend.raster_cache_hits != 1 ||
        !execute_render_plan(subtree_backend, subtree_frame.plan(), subtree_frame.resources(),
                             {main_target, subtree_frame_target}, &subtree_execution_error) ||
        subtree_backend.raster_cache_hits != 2)
        return 127;
    RecordingRenderer mixed_backend;
    if (!execute_render_plan(mixed_backend, mixed_frame.plan(), mixed_frame.resources(),
                             {main_target, subtree_frame_target}, &subtree_execution_error) ||
        !execute_render_plan(mixed_backend, moved_mixed_frame.plan(), moved_mixed_frame.resources(),
                             {main_target, subtree_frame_target}, &subtree_execution_error) ||
        mixed_backend.raster_cache_hits != 1)
        return 30;
    RenderPlan changed_custom_plan = moved_custom_plan;
    changed_custom_plan.passes.front().commands.front().content_generation = 2;
    LayoutRenderCompiler::CustomPaintPlans changed_custom_paints{{2, &changed_custom_plan}};
    LayoutRenderFrame changed_mixed_frame;
    if (!compiler.compile(moved.scene, main_target, 1.5f, changed_mixed_frame,
                          &compile_error, false, &changed_custom_paints,
                          &raster_paints) ||
        !changed_mixed_frame.resources().bind_path(custom_path, mixed_prepared, 0, 1) ||
        !execute_render_plan(mixed_backend, changed_mixed_frame.plan(),
                             changed_mixed_frame.resources(),
                             {main_target, subtree_frame_target}, &subtree_execution_error) ||
        mixed_backend.raster_cache_hits != 1)
        return 31;

    RenderPlan bounded_custom_plan;
    bounded_custom_plan.passes.push_back({main_target, {}, false, {}});
    const ResourceId bounded_target = make_resource_id(ResourceKind::RenderTarget, 1, 445);
    RenderTargetDescriptor bounded_descriptor;
    bounded_descriptor.logical_width = 20.0f;
    bounded_descriptor.logical_height = 10.0f;
    bounded_descriptor.origin_x = 2.0f;
    bounded_descriptor.origin_y = 3.0f;
    bounded_custom_plan.passes.push_back({bounded_target, bounded_descriptor, false, {}});
    bounded_custom_plan.passes.front().commands.push_back(
        {RenderCommandKind::CompositeTarget, bounded_target, 2.0f, 3.0f, 20.0f, 10.0f});
    RenderCommand bounded_command{RenderCommandKind::Path, custom_path};
    bounded_command.transform = {1.0f, 0.0f, 0.0f, 1.0f, 20.0f, 30.0f};
    bounded_command.has_scissor = true;
    bounded_command.scissor_x = 4.0f;
    bounded_command.scissor_y = 5.0f;
    bounded_command.scissor_width = 6.0f;
    bounded_command.scissor_height = 7.0f;
    bounded_custom_plan.passes.back().commands.push_back(bounded_command);
    bounded_custom_plan.dependencies.push_back({bounded_target, main_target});
    LayoutRenderCompiler::CustomPaintPlans bounded_paints{{2, &bounded_custom_plan}};
    nk_surface_frame_target nested_frame_target{};
    nested_frame_target.struct_size = sizeof(nested_frame_target);
    nested_frame_target.width = 480;
    nested_frame_target.height = 300;
    RenderExecutionError nested_execution_error;
    LayoutRenderFrame nested_mixed_frame;
    if (!compiler.compile(base.scene, main_target, 1.5f, nested_mixed_frame, &compile_error,
                          false, &bounded_paints, &raster_paints) ||
        nested_mixed_frame.plan().passes.size() != 4 ||
        nested_mixed_frame.plan().passes[1].kind != RenderPassKind::Raster ||
        nested_mixed_frame.plan().passes[2].kind != RenderPassKind::Draw ||
        nested_mixed_frame.plan().dependencies.size() != 2)
        return 32;
    RenderPlan moved_bounded_custom_plan = bounded_custom_plan;
    LayoutRenderCompiler::CustomPaintPlans moved_bounded_paints{{2,
                                                                 &moved_bounded_custom_plan}};
    LayoutRenderFrame moved_nested_mixed_frame;
    if (!compiler.compile(moved.scene, main_target, 1.5f, moved_nested_mixed_frame,
                          &compile_error, false, &moved_bounded_paints,
                          &raster_paints) ||
        moved_nested_mixed_frame.plan().passes.size() != 4)
        return 32;
    if (!nested_mixed_frame.resources().bind_path(custom_path, mixed_prepared, 0, 1) ||
        !moved_nested_mixed_frame.resources().bind_path(custom_path, mixed_prepared, 0, 1))
        return 32;
    RecordingRenderer nested_mixed_backend;
    if (!execute_render_plan(nested_mixed_backend, nested_mixed_frame.plan(),
                             nested_mixed_frame.resources(),
                             {main_target, nested_frame_target}, &nested_execution_error) ||
        !execute_render_plan(nested_mixed_backend, moved_nested_mixed_frame.plan(),
                             moved_nested_mixed_frame.resources(),
                             {main_target, nested_frame_target}, &nested_execution_error) ||
        nested_mixed_backend.raster_cache_hits != 1)
        return 32;

    // An embedded cached subtree may itself contain an effect and a mask.
    // Their intermediate targets stay local to the cache, and changes to
    // either descriptor must invalidate the enclosing raster entry.
    const ResourceId embedded_effect_input = make_resource_id(ResourceKind::RenderTarget, 1, 480);
    const ResourceId embedded_effect_output = make_resource_id(ResourceKind::RenderTarget, 1, 481);
    const ResourceId embedded_mask_output = make_resource_id(ResourceKind::RenderTarget, 1, 482);
    RenderPlan effect_mask_plan;
    effect_mask_plan.passes.push_back({main_target, {}, false, {}});
    RenderCommand effect_mask_composite{RenderCommandKind::CompositeTarget,
                                        embedded_mask_output, 0.0f, 0.0f, 20.0f, 10.0f};
    effect_mask_plan.passes.front().commands.push_back(effect_mask_composite);
    RenderPass embedded_input_pass;
    embedded_input_pass.target = embedded_effect_input;
    embedded_input_pass.target_descriptor.logical_width = 20.0f;
    embedded_input_pass.target_descriptor.logical_height = 10.0f;
    embedded_input_pass.commands.push_back({RenderCommandKind::Path, custom_path});
    effect_mask_plan.passes.push_back(std::move(embedded_input_pass));
    RenderPass embedded_effect_pass;
    embedded_effect_pass.target = embedded_effect_output;
    embedded_effect_pass.target_descriptor.logical_width = 20.0f;
    embedded_effect_pass.target_descriptor.logical_height = 10.0f;
    embedded_effect_pass.kind = RenderPassKind::Effect;
    embedded_effect_pass.input_target = embedded_effect_input;
    embedded_effect_pass.effect.kind = EffectKind::ColorMatrix;
    embedded_effect_pass.effect.color_matrix[0] = 1.0f;
    embedded_effect_pass.effect.color_matrix[6] = 1.0f;
    embedded_effect_pass.effect.color_matrix[12] = 1.0f;
    embedded_effect_pass.effect.color_matrix[18] = 1.0f;
    effect_mask_plan.passes.push_back(std::move(embedded_effect_pass));
    RenderPass embedded_mask_pass;
    embedded_mask_pass.target = embedded_mask_output;
    embedded_mask_pass.target_descriptor.logical_width = 20.0f;
    embedded_mask_pass.target_descriptor.logical_height = 10.0f;
    embedded_mask_pass.kind = RenderPassKind::Mask;
    embedded_mask_pass.input_target = embedded_effect_output;
    embedded_mask_pass.mask.kind = MaskKind::RoundedRect;
    embedded_mask_pass.mask.values[0] = 3.0f;
    effect_mask_plan.passes.push_back(std::move(embedded_mask_pass));
    effect_mask_plan.dependencies.push_back({embedded_mask_output, main_target});
    LayoutRenderCompiler::CustomPaintPlans effect_mask_paints{{2, &effect_mask_plan}};
    LayoutRenderFrame effect_mask_frame;
    if (!compiler.compile(base.scene, main_target, 1.5f, effect_mask_frame, &compile_error,
                          false, &effect_mask_paints, &raster_paints) ||
        effect_mask_frame.plan().passes.size() != 6 ||
        effect_mask_frame.plan().passes[2].kind != RenderPassKind::Draw ||
        effect_mask_frame.plan().passes[3].kind != RenderPassKind::Effect ||
        effect_mask_frame.plan().passes[4].kind != RenderPassKind::Mask)
        return 132;
    if (!effect_mask_frame.resources().bind_path(custom_path, mixed_prepared, 0, 1))
        return 133;
    RecordingRenderer effect_mask_backend;
    const bool effect_mask_first = execute_render_plan(
        effect_mask_backend, effect_mask_frame.plan(), effect_mask_frame.resources(),
        {main_target, nested_frame_target}, &nested_execution_error);
    const bool effect_mask_second = effect_mask_first && execute_render_plan(
                                                       effect_mask_backend,
                                                       effect_mask_frame.plan(),
                                                       effect_mask_frame.resources(),
                                                       {main_target, nested_frame_target},
                                                       &nested_execution_error);
    if (!effect_mask_first || !effect_mask_second || effect_mask_backend.effect_count != 1 ||
        effect_mask_backend.mask_count != 2 || effect_mask_backend.raster_cache_hits != 1)
        return 134;
    RenderPlan changed_effect_mask_plan = effect_mask_plan;
    changed_effect_mask_plan.passes[2].effect.color_matrix[0] = 0.75f;
    LayoutRenderCompiler::CustomPaintPlans changed_effect_mask_paints{{2,
                                                                         &changed_effect_mask_plan}};
    LayoutRenderFrame changed_effect_mask_frame;
    if (!compiler.compile(base.scene, main_target, 1.5f, changed_effect_mask_frame,
                          &compile_error, false,
                          &changed_effect_mask_paints, &raster_paints) ||
        !changed_effect_mask_frame.resources().bind_path(custom_path, mixed_prepared, 0, 1) ||
        !execute_render_plan(effect_mask_backend, changed_effect_mask_frame.plan(),
                             changed_effect_mask_frame.resources(),
                             {main_target, nested_frame_target}, &nested_execution_error) ||
        effect_mask_backend.effect_count != 2 || effect_mask_backend.mask_count != 3 ||
        effect_mask_backend.raster_cache_hits != 1)
        return 135;

    LayoutRenderFrame bounded_frame;
    if (!compiler.compile(base.scene, main_target, 1.5f, bounded_frame, &compile_error, false, &bounded_paints) ||
        bounded_frame.plan().passes.size() != 2)
        return 23;
    const auto &bounded_pass = bounded_frame.plan().passes[1];
    const auto bounded_main = drawn(bounded_frame.plan().passes.front());
    const auto bounded_composite = std::find_if(
        bounded_main.begin(),
        bounded_main.end(), [](const RenderCommand &command) {
            return command.kind == RenderCommandKind::CompositeTarget && command.custom_payload;
        });
    if (bounded_pass.target_descriptor.logical_width != 20.0f ||
        bounded_pass.target_descriptor.logical_height != 10.0f ||
        bounded_pass.target_descriptor.width != 30 || bounded_pass.target_descriptor.height != 15 ||
        bounded_pass.target_descriptor.origin_x != 28.0f ||
        bounded_pass.target_descriptor.origin_y != 21.0f ||
        bounded_pass.commands.front().transform !=
            std::array<float, 6>{1.5f, 0.0f, 0.0f, 1.5f, -9.0f, 18.0f} ||
        bounded_pass.commands.front().scissor_x != -33.0f ||
        bounded_pass.commands.front().scissor_y != -19.5f ||
        bounded_pass.commands.front().scissor_width != 9.0f ||
        bounded_pass.commands.front().scissor_height != 10.5f ||
        bounded_composite == bounded_main.end() ||
        bounded_composite->transform != std::array<float, 6>{1.5f, 0.0f, 0.0f, 1.5f, 39.0f, 27.0f})
        return 24;

    const ResourceId scaled_effect_input = make_resource_id(ResourceKind::RenderTarget, 1, 448);
    const ResourceId scaled_effect_output = make_resource_id(ResourceKind::RenderTarget, 1, 449);
    RenderPlan scaled_effect_plan;
    scaled_effect_plan.passes.push_back({main_target, {}, false, {}});
    RenderPass scaled_effect_input_pass;
    scaled_effect_input_pass.target = scaled_effect_input;
    scaled_effect_input_pass.target_descriptor.logical_width = 20.0f;
    scaled_effect_input_pass.target_descriptor.logical_height = 10.0f;
    scaled_effect_input_pass.commands.push_back({RenderCommandKind::Path, custom_path});
    scaled_effect_plan.passes.push_back(std::move(scaled_effect_input_pass));
    RenderPass scaled_effect_pass;
    scaled_effect_pass.target = scaled_effect_output;
    scaled_effect_pass.target_descriptor.logical_width = 20.0f;
    scaled_effect_pass.target_descriptor.logical_height = 10.0f;
    scaled_effect_pass.kind = RenderPassKind::Effect;
    scaled_effect_pass.input_target = scaled_effect_input;
    scaled_effect_pass.effect.kind = EffectKind::DropShadow;
    scaled_effect_pass.effect.color_matrix[0] = 4.0f;
    scaled_effect_pass.effect.color_matrix[2] = 2.0f;
    scaled_effect_pass.effect.color_matrix[3] = -3.0f;
    scaled_effect_plan.passes.push_back(std::move(scaled_effect_pass));
    scaled_effect_plan.dependencies.push_back({scaled_effect_output, main_target});
    LayoutRenderCompiler::CustomPaintPlans scaled_effect_paints{{2, &scaled_effect_plan}};
    LayoutRenderFrame scaled_effect_frame;
    if (!compiler.compile(base.scene, main_target, 1.5f, scaled_effect_frame, &compile_error,
                          false, &scaled_effect_paints) ||
        scaled_effect_frame.plan().passes.size() != 3)
        return 26;
    const auto &scaled_effect = scaled_effect_frame.plan().passes[2];
    if (scaled_effect.target_descriptor.width != 30 ||
        scaled_effect.target_descriptor.height != 15 ||
        scaled_effect.effect.color_matrix[0] != 6.0f ||
        scaled_effect.effect.color_matrix[2] != 3.0f ||
        scaled_effect.effect.color_matrix[3] != -4.5f)
        return 27;

    RecordingRenderer backend;
    nk_surface_frame_target frame_target{};
    frame_target.struct_size = sizeof(frame_target);
    frame_target.api = NK_GRAPHICS_OPENGL;
    frame_target.width = 480;
    frame_target.height = 300;
    RenderExecutionError execution_error;
    if (!execute_render_plan(backend, frame.plan(), frame.resources(), {main_target, frame_target},
                             &execution_error) ||
        backend.pass_count != 1 || backend.path_count != path_commands ||
        backend.text_count != text_commands || backend.commit_count != 1)
        return 12;
    /* Execution already owns the acquired frame target and does not record a second batch. */
    if (backend.recorded_frame || !backend.provided_frame_target)
        return 65;

    /*
     * Plans that composite a live surface producer render through callbacks,
     * which a sealed batch cannot carry, so those frames stay inline.
     */
    {
        struct TestProducer final : SurfaceProducer {
            bool ready() const override { return true; }
            bool describe(int, int, SurfaceDescriptor &description) const override {
                description.width = 4;
                description.height = 4;
                description.format = SurfacePixelFormat::Rgba8;
                description.alpha = SurfaceAlphaMode::Premultiplied;
                description.filter = SurfaceFilter::Nearest;
                description.color_space = SurfaceColorSpace::Linear;
                return true;
            }
            uint32_t generation() const override { return 1; }
            SurfaceRenderResult render(CanvasRenderer &, ResourceId,
                                       const SurfaceDescriptor &) const override {
                return SurfaceRenderResult::Rendered;
            }
        } producer;
        FrameResources producer_resources;
        RenderPlan producer_plan;
        producer_plan.passes.push_back({main_target, {}, false, {}});
        const ResourceId producer_target = make_resource_id(ResourceKind::RenderTarget, 1, 448);
        producer_plan.dependencies.push_back({producer_target, main_target});
        if (!producer_resources.bind_surface(producer_target, producer, 0, {}))
            return 66;
        RecordingRenderer producer_backend;
        if (!execute_render_plan(producer_backend, producer_plan, producer_resources,
                                 {main_target, frame_target}, &execution_error) ||
            producer_backend.recorded_frame)
            return 67;
    }

    const ResourceId effect_input = make_resource_id(ResourceKind::RenderTarget, 1, 446);
    const ResourceId effect_output = make_resource_id(ResourceKind::RenderTarget, 1, 447);
    RenderPlan effect_plan;
    effect_plan.passes.push_back({main_target, {}, false, {}});
    effect_plan.passes.push_back({effect_input, {}, false, {}});
    RenderPass effect_pass;
    effect_pass.target = effect_output;
    effect_pass.kind = RenderPassKind::Effect;
    effect_pass.input_target = effect_input;
    effect_pass.effect.kind = EffectKind::ColorMatrix;
    effect_pass.effect.color_matrix[0] = 1.0f;
    effect_pass.effect.color_matrix[6] = 1.0f;
    effect_pass.effect.color_matrix[12] = 1.0f;
    effect_pass.effect.color_matrix[18] = 1.0f;
    effect_plan.passes.push_back(effect_pass);
    if (!execute_render_plan(backend, effect_plan, frame.resources(), {main_target, frame_target},
                             &execution_error) ||
        backend.effect_count != 1 || backend.commit_count != 2)
        return 25;

    const ResourceId mask_input = make_resource_id(ResourceKind::RenderTarget, 1, 450);
    const ResourceId mask_output = make_resource_id(ResourceKind::RenderTarget, 1, 451);
    RenderPlan mask_plan;
    mask_plan.passes.push_back({main_target, {}, false, {}});
    mask_plan.passes.push_back({mask_input, {}, false, {}});
    RenderPass mask_pass;
    mask_pass.target = mask_output;
    mask_pass.kind = RenderPassKind::Mask;
    mask_pass.input_target = mask_input;
    mask_pass.mask.kind = MaskKind::LinearGradient;
    mask_pass.mask.values[0] = 0.0f;
    mask_pass.mask.values[2] = 1.0f;
    mask_pass.mask.values[4] = 0.0f;
    mask_pass.mask.values[5] = 1.0f;
    mask_plan.passes.push_back(mask_pass);
    if (!execute_render_plan(backend, mask_plan, frame.resources(), {main_target, frame_target},
                             &execution_error) ||
        backend.mask_count != 1 || backend.commit_count != 3)
        return 28;

    RenderPlan box_shadow_plan;
    box_shadow_plan.passes.push_back({main_target, {}, false, {}});
    RenderCommand box_shadow_command;
    box_shadow_command.kind = RenderCommandKind::BoxShadow;
    box_shadow_command.x = 12.0f;
    box_shadow_command.y = 14.0f;
    box_shadow_command.width = 80.0f;
    box_shadow_command.height = 40.0f;
    box_shadow_command.box_shadow.blur_sigma = 8.0f;
    box_shadow_command.box_shadow.color = {0.1f, 0.2f, 0.3f, 0.5f};
    box_shadow_plan.passes.front().commands.push_back(box_shadow_command);
    if (!execute_render_plan(backend, box_shadow_plan, frame.resources(),
                             {main_target, frame_target}, &execution_error) ||
        backend.box_shadow_count != 1 || backend.commit_count != 4)
        return 29;

    // Effect cache identity follows only the targets that feed an effect. An
    // unrelated external surface in the final composition must not evict the
    // static blur, while source and mask generations must invalidate the
    // dependent effect chain.
    const ResourceId cache_main = make_resource_id(ResourceKind::RenderTarget, 1, 460);
    const ResourceId cache_source = make_resource_id(ResourceKind::RenderTarget, 1, 461);
    const ResourceId cache_blur = make_resource_id(ResourceKind::RenderTarget, 1, 462);
    const ResourceId cache_mask = make_resource_id(ResourceKind::RenderTarget, 1, 463);
    const ResourceId cache_output = make_resource_id(ResourceKind::RenderTarget, 1, 464);
    const ResourceId cache_surface = make_resource_id(ResourceKind::RenderTarget, 1, 465);
    const ResourceId cache_source_image = make_resource_id(ResourceKind::Image, 1, 466);
    const ResourceId cache_mask_image = make_resource_id(ResourceKind::Image, 1, 467);
    PreparedTexture cache_source_texture;
    cache_source_texture.width = cache_source_texture.height = 1;
    cache_source_texture.pixels = {255, 255, 255, 255};
    PreparedTexture cache_mask_texture = cache_source_texture;
    MutableSurfaceProducer cache_surface_producer;
    FrameResources cache_resources;
    if (!cache_resources.bind_image(cache_source_image, cache_source_texture, 10) ||
        !cache_resources.bind_image(cache_mask_image, cache_mask_texture, 20) ||
        !cache_resources.bind_surface(cache_surface, cache_surface_producer, 0, {}))
        return 29;

    RenderPlan cache_plan;
    RenderPass cache_source_pass;
    cache_source_pass.target = cache_source;
    RenderCommand cache_image_command;
    cache_image_command.kind = RenderCommandKind::Image;
    cache_image_command.resource = cache_source_image;
    cache_image_command.width = cache_image_command.height = 10.0f;
    cache_source_pass.commands.push_back(cache_image_command);
    cache_plan.passes.push_back(std::move(cache_source_pass));

    RenderPass cache_blur_pass;
    cache_blur_pass.target = cache_blur;
    cache_blur_pass.kind = RenderPassKind::Effect;
    cache_blur_pass.input_target = cache_source;
    cache_blur_pass.effect.kind = EffectKind::ColorMatrix;
    cache_blur_pass.effect.color_matrix[0] = 1.0f;
    cache_blur_pass.effect.color_matrix[6] = 1.0f;
    cache_blur_pass.effect.color_matrix[12] = 1.0f;
    cache_blur_pass.effect.color_matrix[18] = 1.0f;
    cache_blur_pass.cache_key = 0x1001;
    cache_plan.passes.push_back(std::move(cache_blur_pass));

    RenderPass cache_mask_pass;
    cache_mask_pass.target = cache_mask;
    cache_mask_pass.kind = RenderPassKind::Mask;
    cache_mask_pass.input_target = cache_blur;
    cache_mask_pass.mask.kind = MaskKind::Image;
    cache_mask_pass.mask.image = cache_mask_image;
    cache_mask_pass.cache_key = 0x1002;
    cache_plan.passes.push_back(std::move(cache_mask_pass));

    RenderPass cache_output_pass;
    cache_output_pass.target = cache_output;
    cache_output_pass.kind = RenderPassKind::Effect;
    cache_output_pass.input_target = cache_mask;
    cache_output_pass.effect.kind = EffectKind::ColorMatrix;
    cache_output_pass.effect.color_matrix[0] = 1.0f;
    cache_output_pass.effect.color_matrix[6] = 1.0f;
    cache_output_pass.effect.color_matrix[12] = 1.0f;
    cache_output_pass.effect.color_matrix[18] = 1.0f;
    cache_output_pass.cache_key = 0x1003;
    cache_plan.passes.push_back(std::move(cache_output_pass));

    RenderPass cache_main_pass;
    cache_main_pass.target = cache_main;
    RenderCommand cache_surface_command;
    cache_surface_command.kind = RenderCommandKind::CompositeTarget;
    cache_surface_command.resource = cache_surface;
    cache_surface_command.width = cache_surface_command.height = 10.0f;
    cache_main_pass.commands.push_back(cache_surface_command);
    RenderCommand cache_output_command;
    cache_output_command.kind = RenderCommandKind::CompositeTarget;
    cache_output_command.resource = cache_output;
    cache_output_command.width = cache_output_command.height = 10.0f;
    cache_main_pass.commands.push_back(cache_output_command);
    cache_plan.passes.push_back(std::move(cache_main_pass));
    cache_plan.dependencies.push_back({cache_output, cache_main});
    cache_plan.dependencies.push_back({cache_surface, cache_main});

    RecordingRenderer cache_backend;
    auto execute_cache_plan = [&] {
        return execute_render_plan(cache_backend, cache_plan, cache_resources,
                                   {cache_main, frame_target}, &execution_error);
    };
    if (!execute_cache_plan() || cache_backend.effect_cache_keys.size() != 2 ||
        cache_backend.effect_cache_hits != 0 || cache_backend.effect_count != 2)
        return 30;
    cache_surface_producer.generation_value = 2;
    if (!execute_cache_plan() || cache_backend.effect_cache_keys.size() != 2 ||
        cache_backend.effect_cache_hits != 2 || cache_backend.effect_count != 2)
        return 31;
    if (!cache_resources.bind_image(cache_source_image, cache_source_texture, 11) ||
        !execute_cache_plan() || cache_backend.effect_cache_keys.size() != 4 ||
        cache_backend.effect_cache_hits != 2 || cache_backend.effect_count != 4)
        return 32;
    if (!cache_resources.bind_image(cache_mask_image, cache_mask_texture, 21) ||
        !execute_cache_plan() || cache_backend.effect_cache_keys.size() != 5 ||
        cache_backend.effect_cache_hits != 3 || cache_backend.effect_count != 5)
        return 33;

    RenderPlan raster_cache_plan;
    const ResourceId raster_cache_target = make_resource_id(ResourceKind::RenderTarget, 1, 470);
    RenderPass raster_cache_pass;
    raster_cache_pass.target = raster_cache_target;
    raster_cache_pass.kind = RenderPassKind::Raster;
    RenderCommand raster_image_command;
    raster_image_command.kind = RenderCommandKind::Image;
    raster_image_command.resource = cache_source_image;
    raster_image_command.width = raster_image_command.height = 10.0f;
    raster_cache_pass.commands.push_back(raster_image_command);
    raster_cache_plan.passes.push_back(std::move(raster_cache_pass));
    RenderPass raster_cache_main;
    raster_cache_main.target = cache_main;
    raster_cache_main.commands.push_back(
        {RenderCommandKind::CompositeTarget, raster_cache_target, 0.0f, 0.0f, 10.0f, 10.0f});
    raster_cache_plan.passes.push_back(std::move(raster_cache_main));
    raster_cache_plan.dependencies.push_back({raster_cache_target, cache_main});
    RecordingRenderer raster_cache_backend;
    auto execute_raster_cache_plan = [&] {
        return execute_render_plan(raster_cache_backend, raster_cache_plan, cache_resources,
                                   {cache_main, frame_target}, &execution_error);
    };
    if (!execute_raster_cache_plan() || !execute_raster_cache_plan() ||
        raster_cache_backend.raster_cache_hits != 1 || raster_cache_backend.image_count != 1)
        return 34;
    if (!cache_resources.bind_image(cache_source_image, cache_source_texture, 12) ||
        !execute_raster_cache_plan() || raster_cache_backend.raster_cache_hits != 1 ||
        raster_cache_backend.image_count != 2)
        return 35;
    // Row textures remove their viewport scissor before rendering locally.
    // Its unused coordinates must not invalidate an otherwise identical row.
    auto &raster_command = raster_cache_plan.passes[0].commands[0];
    raster_command.scissor_x = 4.0f;
    raster_command.scissor_y = 20.0f;
    raster_command.scissor_width = raster_command.scissor_height = 8.0f;
    if (!execute_raster_cache_plan() || raster_cache_backend.raster_cache_hits != 2 ||
        raster_cache_backend.image_count != 2) return 382;
    raster_command.has_scissor = true;
    if (!execute_raster_cache_plan() || raster_cache_backend.raster_cache_hits != 2 ||
        raster_cache_backend.image_count != 3) return 383;
    raster_command.scissor_y = 30.0f;
    if (!execute_raster_cache_plan() || raster_cache_backend.raster_cache_hits != 2 ||
        raster_cache_backend.image_count != 4) return 384;
    raster_command.has_scissor = false;
    if (!execute_raster_cache_plan() || raster_cache_backend.raster_cache_hits != 3 ||
        raster_cache_backend.image_count != 4) return 385;

    // Only cached passes and the targets they read are hashed. A layer reached through another
    // layer's composite must still invalidate the effect that samples the outer layer.
    RenderPlan chain_plan;
    const ResourceId chain_inner = make_resource_id(ResourceKind::RenderTarget, 1, 471);
    const ResourceId chain_outer = make_resource_id(ResourceKind::RenderTarget, 1, 472);
    const ResourceId chain_effect = make_resource_id(ResourceKind::RenderTarget, 1, 473);
    RenderPass chain_inner_pass;
    chain_inner_pass.target = chain_inner;
    chain_inner_pass.commands.push_back(raster_image_command);
    chain_plan.passes.push_back(std::move(chain_inner_pass));
    RenderPass chain_outer_pass;
    chain_outer_pass.target = chain_outer;
    chain_outer_pass.commands.push_back(
        {RenderCommandKind::CompositeTarget, chain_inner, 0.0f, 0.0f, 10.0f, 10.0f});
    chain_plan.passes.push_back(std::move(chain_outer_pass));
    RenderPass chain_effect_pass;
    chain_effect_pass.target = chain_effect;
    chain_effect_pass.kind = RenderPassKind::Effect;
    chain_effect_pass.input_target = chain_outer;
    chain_effect_pass.effect.kind = EffectKind::ColorMatrix;
    for (const std::size_t diagonal : {0u, 6u, 12u, 18u})
        chain_effect_pass.effect.color_matrix[diagonal] = 1.0f;
    chain_effect_pass.cache_key = 0x2001;
    chain_plan.passes.push_back(std::move(chain_effect_pass));
    RenderPass chain_main;
    chain_main.target = cache_main;
    chain_main.commands.push_back(
        {RenderCommandKind::CompositeTarget, chain_effect, 0.0f, 0.0f, 10.0f, 10.0f});
    chain_plan.passes.push_back(std::move(chain_main));
    chain_plan.dependencies.push_back({chain_effect, cache_main});
    RecordingRenderer chain_backend;
    auto execute_chain_plan = [&] {
        return execute_render_plan(chain_backend, chain_plan, cache_resources,
                                   {cache_main, frame_target}, &execution_error);
    };
    if (!execute_chain_plan() || !execute_chain_plan() || chain_backend.effect_cache_hits != 1 ||
        chain_backend.effect_count != 1)
        return 386;
    if (!cache_resources.bind_image(cache_source_image, cache_source_texture, 13) ||
        !execute_chain_plan() || chain_backend.effect_cache_hits != 1 ||
        chain_backend.effect_count != 2)
        return 387;
    chain_plan.passes[0].commands[0].x = 1.0f;
    if (!execute_chain_plan() || chain_backend.effect_cache_hits != 1 ||
        chain_backend.effect_count != 3)
        return 388;
    if (!execute_chain_plan() || chain_backend.effect_cache_hits != 2 ||
        chain_backend.effect_count != 3)
        return 389;


    // A text colour changed keeps the node's shaped layout.
    base.node(3).text_color = {0.9f, 0.2f, 0.1f, 1.0f};
    if (!base.submit(true) || !compiler.compile(base.scene, main_target, 2.0f, frame, &compile_error, false) ||
        base.scene.text_engine()->layout_build_count() != layout_builds_after_rtl)
        return 13;

    const auto *text_engine = frame.text_engine();
    if (button_world.tx != 10.0f || button_world.ty != 6.0f)
        return 13;
    if (!compiler.compile(base.scene, main_target, 1.5f, frame, &compile_error, false) ||
        frame.text_engine() != text_engine)
        return 15;
    if (!compiler.compile(base.scene, main_target, 1.5f, frame, &compile_error, true) ||
        frame.plan().passes.size() != 1 || !frame.plan().passes.front().load_existing)
        return 16;

    // A rectangle inside a translated clip box: its scissor is the box's bounds where the box is.
    LayoutNode clip_root = box(1, -1);
    clip_root.placement.bounds = {0.0f, 0.0f, 320.0f, 200.0f};
    LayoutNode clip_box = box(2, 0);
    clip_box.placement.bounds = {10.0f, 20.0f, 100.0f, 80.0f};
    clip_box.style.transform.tx = 5.0f;
    clip_box.style.transform.ty = 6.0f;
    clip_box.style.clip_horizontal = clip_box.style.clip_vertical = true;
    LayoutNode clipped_rectangle = box(3, 1);
    clipped_rectangle.placement.bounds = {0.0f, 0.0f, 200.0f, 200.0f};
    clipped_rectangle.style.transform.tx = 15.0f;
    clipped_rectangle.style.transform.ty = 24.0f;
    clipped_rectangle.style.background = {1.0f, 0.0f, 0.0f, 1.0f};
    Tree clipped(shared_fonts, {clip_root, clip_box, clipped_rectangle});
    if (!clipped.submit() || !compiler.compile(clipped.scene, main_target, 1.5f, frame, &compile_error) ||
        drawn(frame.plan().passes.front()).size() != 1)
        return 16;
    const auto clipped_command = drawn(frame.plan().passes.front()).front();
    if (!clipped_command.has_scissor || clipped_command.scissor_x != 22.5f ||
        clipped_command.scissor_y != 39.0f || clipped_command.scissor_width != 150.0f ||
        clipped_command.scissor_height != 120.0f)
        return 17;
    // The path is tessellated without its translation, which the command's transform carries.
    const auto *transformed_path = path_of(frame, clipped_command);
    if (!transformed_path ||
        transformed_path->operations()[0].bounds[0] != 0.0f ||
        transformed_path->operations()[0].bounds[1] != 0.0f ||
        clipped_command.transform[4] != 30.0f || clipped_command.transform[5] != 45.0f)
        return 18;

    // A node that is not drawn compiles to nothing.
    clipped.node(3).style.visible = false;
    if (!clipped.submit(true) || !compiler.compile(clipped.scene, main_target, 1.5f, frame, &compile_error) ||
        !drawn(frame.plan().passes.front()).empty())
        return 19;
    clipped.node(3).style.visible = true;
    if (!clipped.submit(true))
        return 19;

    /*
     * Sealing owns the plan and every resource it references, so a sealed plan
     * keeps rendering after its builder is gone.
     */
    const ResourceId sealed_image = make_resource_id(ResourceKind::Image, 1, 900);
    auto sealed_texture = std::make_shared<PreparedTexture>();
    sealed_texture->width = 2;
    sealed_texture->height = 2;
    sealed_texture->pixels.assign(16, 0x7f);
    OwnedFrameResources sealed_resources;
    if (!sealed_resources.bind_image(sealed_image, sealed_texture))
        return 20;
    RenderPlan sealed_source;
    RenderPass sealed_pass;
    sealed_pass.target = main_target;
    RenderCommand sealed_command;
    sealed_command.kind = RenderCommandKind::Image;
    sealed_command.resource = sealed_image;
    sealed_command.width = 2.0f;
    sealed_command.height = 2.0f;
    sealed_pass.commands.push_back(sealed_command);
    sealed_source.passes.push_back(sealed_pass);

    RenderPlanSealError seal_error;
    std::shared_ptr<const SealedRenderPlan> sealed =
        SealedRenderPlan::seal(std::move(sealed_source), std::move(sealed_resources), &seal_error);
    if (!sealed || seal_error.message)
        return 21;
    /* Drop both builder-side references: the sealed plan owns them now. */
    sealed_texture.reset();
    sealed_source = RenderPlan{};
    RecordingRenderer sealed_backend;
    RenderExecutionError sealed_execution_error;
    if (!execute_render_plan(sealed_backend, *sealed, {main_target, frame_target},
                             &sealed_execution_error) ||
        sealed_backend.pass_count != 1 || sealed_backend.commit_count != 1)
        return 22;
    const auto *sealed_ref = sealed->resources().image(sealed_image);
    if (!sealed_ref || !sealed_ref->image || sealed_ref->image->pixels.size() != 16)
        return 23;
    /* Reference counting keeps the plan alive past the original handle. */
    std::shared_ptr<const SealedRenderPlan> kept = sealed;
    sealed.reset();
    if (!kept || kept->pass_count() != 1 || kept->resources().image(sealed_image) == nullptr)
        return 24;
    kept.reset();

    /* Sealing must reject an unowned external render-target dependency rather
       than allowing a live surface producer to cross the RENDER boundary. */
    RenderPlan unowned_source;
    RenderPass unowned_pass;
    unowned_pass.target = main_target;
    unowned_source.passes.push_back(unowned_pass);
    const ResourceId unowned_target = make_resource_id(ResourceKind::RenderTarget, 1, 901);
    unowned_source.dependencies.push_back({unowned_target, main_target});
    RenderPlanSealError unowned_error;
    if (SealedRenderPlan::seal(std::move(unowned_source), OwnedFrameResources{}, &unowned_error) ||
        !unowned_error.message)
        return 65;

    RenderPlan snapshot_source;
    snapshot_source.passes.push_back(unowned_pass);
    snapshot_source.dependencies.push_back({unowned_target, main_target});
    OwnedFrameResources snapshot_resources;
    MutableSurfaceProducer producer;
    producer.generation_value = 42;
    if (!snapshot_resources.bind_surface_snapshot(unowned_target, producer, {}))
        return 90;
    auto sealed_snapshot = SealedRenderPlan::seal(std::move(snapshot_source), std::move(snapshot_resources));
    producer.generation_value = 43;
    if (!sealed_snapshot || !sealed_snapshot->resources().surface(unowned_target) ||
        sealed_snapshot->resources().surface(unowned_target)->generation() != 42)
        return 91;

    /*
     * An owned set shares prepared data instead of copying it, so a second
     * sealed plan over the same texture does not duplicate pixels and both
     * stay valid after the caller drops its handle.
     */
    auto shared_texture = std::make_shared<PreparedTexture>();
    shared_texture->width = shared_texture->height = 1;
    shared_texture->pixels = {9, 8, 7, 6};
    OwnedFrameResources shared_one;
    OwnedFrameResources shared_two;
    if (!shared_one.bind_image(sealed_image, shared_texture) ||
        !shared_two.bind_image(sealed_image, shared_texture))
        return 25;
    shared_texture.reset();
    RenderPlanSealError shared_error;
    auto first_sealed = SealedRenderPlan::seal(RenderPlan{}, std::move(shared_one), &shared_error);
    auto second_sealed = SealedRenderPlan::seal(RenderPlan{}, std::move(shared_two), &shared_error);
    if (!first_sealed || !second_sealed || shared_error.message)
        return 26;
    const auto *shared_ref = first_sealed->resources().image(sealed_image);
    if (!shared_ref || !shared_ref->image || shared_ref->image->pixels[2] != 7)
        return 27;

    /*
     * The layout-session render path seals exactly this: the compiler's owned
     * bindings. Prove they survive the builder frame and its text adapter.
     */
    std::shared_ptr<const SealedRenderPlan> session_sealed;
    {
        LayoutRenderFrame builder_frame;
        if (!compiler.compile(clipped.scene, main_target, 1.5f, builder_frame, &compile_error))
            return 61;
        if (!builder_frame.sealable())
            return 64;
        RenderPlanSealError session_seal_error;
        session_sealed = SealedRenderPlan::seal(
            RenderPlan(builder_frame.plan()), OwnedFrameResources(builder_frame.owned_resources()),
            &session_seal_error);
        if (!session_sealed || session_seal_error.message)
            return 62;
    }
    RecordingRenderer session_backend;
    RenderExecutionError session_execution_error;
    if (!execute_render_plan(session_backend, *session_sealed, {main_target, frame_target},
                             &session_execution_error) ||
        session_backend.pass_count == 0 || session_backend.path_count == 0)
        return 63;

    // Later labels force the compact atlas to grow. Every earlier binding,
    // including the immutable set used by threaded rendering, must refer to
    // the final atlas dimensions and generation rather than its initial UVs.
    for (bool retained : {false, true}) {
        LayoutNode growing_root = box(1, -1);
        growing_root.placement.bounds = {0.0f, 0.0f, 2000.0f, 720.0f};
        std::vector<LayoutNode> labels{growing_root};
        for (unsigned index = 0; index < 16; ++index) {
            LayoutNode text = box(200 + index, 0);
            text.visual_kind = LayoutVisualKind::Text;
            if (retained) text.content_revision = text.geometry_revision = text.composite_revision = 1;
            text.placement.bounds = {0, static_cast<float>(index * 40), 2000, 80};
            text.placement.text_width = 2000.0f;
            text.text = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789";
            text.text_style.font_size = 16.0f + index * 2;
            text.paragraph_style.wrap = TextWrapMode::None;
            text.text_color = {0, 0, 0, 1};
            labels.push_back(text);
        }
        // A font collection owns its glyph atlas, so a case that needs the atlas to grow starts from its own.
        const auto compact_fonts = [] {
            auto fonts = std::make_shared<FontCollection>();
            return fonts->add_font(NKUI_TEST_FONT_PATH) ? fonts : nullptr;
        };
        if (retained) {
            // In-place atlas page growth inside the same size band preserves texel UVs, so retained
            // runs stay current and atlas_generation_key() remains unchanged while still referencing
            // the grown page. Adding a label in a new size band allocates a new AtlasTextureId and
            // changes atlas_generation_key().
            const auto repacked_fonts = compact_fonts();
            if (!repacked_fonts) return 173;
            Tree repacked(repacked_fonts, {labels[0], labels[1]}, 2000.0f, 720.0f);
            LayoutRenderFrame repacked_frame;
            const auto compile_repacked = [&] {
                return compiler.compile(repacked.scene, main_target, 1.0f, repacked_frame, &compile_error, false,
                                        nullptr, nullptr, nullptr, true, true);
            };
            if (!repacked.submit() || !compile_repacked()) return 174;
            const auto atlas_before = repacked.scene.text_engine()->atlas_generation_key();
            repacked.nodes.assign(labels.begin(), labels.begin() + 12); // font sizes 16..36 (same band)
            if (!repacked.submit(true) || !compile_repacked()) return 175;
            if (repacked.scene.text_engine()->atlas_generation_key() != atlas_before) return 176;
            bool repacked_grew = false;
            for (const auto &upload : repacked.scene.text_engine()->atlas_uploads(true))
                repacked_grew = repacked_grew || upload.texture_width > 256 || upload.texture_height > 256;
            if (!repacked_grew) return 177;
            repacked.nodes = labels; // includes font sizes 40..46 (new size band / AtlasTextureId)
            if (!repacked.submit(true) || !compile_repacked()) return 178;
            if (repacked.scene.text_engine()->atlas_generation_key() == atlas_before) return 179;
        }
        const auto growing_fonts = compact_fonts();
        if (!growing_fonts) return 109;
        Tree growing(growing_fonts, {labels[0], labels[1]}, 2000.0f, 720.0f);
        LayoutRenderFrame growing_frame;
        if (!growing.submit() || !compiler.compile(growing.scene, main_target, 1.0f, growing_frame, &compile_error,
                                                   false, nullptr, nullptr, nullptr, true))
            return 110;
        const auto batches_before_growth = growing_frame.text_engine()->stats().prepared_batch_count;
        growing.nodes = labels;
        if (!growing.submit() || !compiler.compile(growing.scene, main_target, 1.0f, growing_frame, &compile_error,
                                                   false, nullptr, nullptr, nullptr, true))
            return 65;
        const auto uploads = growing_frame.text_engine()->atlas_uploads(true);
        bool grew = false;
        unsigned bindings = 0;
        uint64_t emitted_batches = 0;
        for (const auto &upload : uploads)
            grew = grew || upload.texture_width > 256 || upload.texture_height > 256;
        for (const auto &pass : growing_frame.plan().passes) {
            for (const auto &command : drawn(pass)) {
                if (command.kind != RenderCommandKind::GlyphBatch)
                    continue;
                ++bindings;
                // A run owns what its commands draw, so a sealed plan holding the run keeps it.
                const auto *glyphs = glyphs_of(growing_frame, command);
                if (!glyphs || !command.prepared)
                    return 66;
                emitted_batches += glyphs->batches.size();
                for (const auto &batch : glyphs->batches) {
                    if (std::none_of(uploads.begin(), uploads.end(), [&](const AtlasUpload &upload) {
                            return upload.texture.value == batch.atlas.value &&
                                   upload.generation == batch.atlas_generation;
                        }))
                        return 67;
                }
            }
        }
        if (!grew || bindings != labels.size() - 1)
            return 68;
        // Atlas preparation must not allocate geometry for discarded early drafts.
        // With in-place atlas page growth preserving texel UVs, the first label prepared in
        // frame 1 stays current and is reused without re-preparation, so only the newly added
        // labels (emitted_batches - 1) are prepared once after atlas growth.
        if (growing_frame.text_engine()->stats().prepared_batch_count - batches_before_growth !=
            emitted_batches - 1)
            return 70;
        // Kept runs are drawn again only for retained nodes, whose records carry revisions.
        if (!compiler.compile(growing.scene, main_target, 1.0f, growing_frame, &compile_error, false, nullptr,
                              nullptr, nullptr, true, true) ||
            (growing_frame.reused_segments() != 0) != retained) return 111;

    }

    std::cout << "PASS: painted nodes compile through NativeKit render plan\n";
    return 0;
#endif
}
