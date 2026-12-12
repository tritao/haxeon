// Draw/pass CPU cost of one representative UI frame through the render-plan executor.
//
// The plan mirrors an editor frame: about 150 commands across a cached raster row, an isolated
// layer target and the window pass, mixing path boxes and retained glyph batches with streamed
// borders, shadows and composites under changing scissors. Each frame changes one hovered row so
// both the retained-geometry hits and the streaming path are exercised. The benchmark reports
// executor CPU time per frame, the user-space instructions it retires (Linux, where perf events are
// readable), submitted GPU state changes and a framebuffer checksum that must stay identical when the
// renderer is optimized.
//
// Labels sit inside their rows. With --hanging-labels each label's text box starts 21 pixels into
// its 32-pixel row instead, so its glyphs reach into the next row and every row depends on the
// label above it: the draw order the renderer may not change.
//
// With --churn one label takes a new content generation every two frames, so kept geometry is inserted (and its page
// uploaded) every frame, as when scrolling brings new content in; the pixels stay the same.
#include "compositor/render_plan.h"
#include "prepare/nanovg_path.h"
#include "prepare/text_engine.h"
#include "render/frame_resources.h"
#include "render/render_plan_executor.h"
#include "render/ui_renderer.h"
#include "../tests/surface_frame.h"
#include "nativekit_gpu.h"
#if defined(__APPLE__)
#define GL_SILENCE_DEPRECATION
#include <OpenGL/gl3.h>
#elif defined(_WIN32)
#include <windows.h>
#include <GL/gl.h>
#else
#include <GL/gl.h>
#endif
#if defined(__linux__)
#include <linux/perf_event.h>
#include <sys/ioctl.h>
#include <sys/syscall.h>
#include <unistd.h>
#endif

#include <algorithm>
#include <chrono>
#include <ctime>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <memory>
#include <string>
#include <vector>

using namespace nkui;

namespace {

constexpr int kWidth = 1024;
constexpr int kHeight = 768;
constexpr int kPanels = 10;
constexpr int kRows = 5;

struct Scene {
    std::shared_ptr<FontCollection> fonts = std::make_shared<FontCollection>();
    std::unique_ptr<TextEngine> text;
    std::vector<PreparedPath> paths;
    std::vector<PreparedGlyphs> labels;
    FrameResources resources;
    RenderPlan plan;
};

PreparedPath rounded_rect(float width, float height, float radius, PreparedColor color) {
    NanoVGPath path;
    path.move_to(radius, 0);
    path.arc_to(width, 0, width, height, radius);
    path.arc_to(width, height, 0, height, radius);
    path.arc_to(0, height, 0, 0, radius);
    path.arc_to(0, 0, width, 0, radius);
    path.close();
    PathPreparationParams params;
    PreparedGeometry geometry;
    PreparedPaint paint{};
    paint.transform[0] = paint.transform[3] = 1.0f;
    paint.feather = 1.0f;
    paint.inner_color = paint.outer_color = color;
    PreparedPath prepared;
    if (!prepare_fill(path, params, geometry) || !prepared.set(PreparedPathKind::Fill, geometry, paint))
        std::abort();
    return prepared;
}

RenderCommand command(RenderCommandKind kind, float x, float y, float width, float height) {
    RenderCommand result{};
    result.kind = kind;
    result.x = x;
    result.y = y;
    result.width = width;
    result.height = height;
    return result;
}

void clip(RenderCommand &command, float x, float y, float width, float height) {
    command.has_scissor = true;
    command.scissor_x = x;
    command.scissor_y = y;
    command.scissor_width = width;
    command.scissor_height = height;
}

bool build_scene(Scene &scene, ResourceId window, bool hanging_labels) {
    if (!scene.fonts->add_font(NKUI_TEST_FONT_PATH)) return false;
    scene.text = std::make_unique<TextEngine>(scene.fonts);
    // Path 0: panel, 1: row, 2: hovered row, 3: raster row background.
    scene.paths.push_back(rounded_rect(300, 220, 6, {0.16f, 0.17f, 0.2f, 1}));
    scene.paths.push_back(rounded_rect(280, 32, 4, {0.22f, 0.23f, 0.27f, 1}));
    scene.paths.push_back(rounded_rect(280, 32, 4, {0.3f, 0.4f, 0.65f, 1}));
    scene.paths.push_back(rounded_rect(240, 40, 3, {0.9f, 0.9f, 0.92f, 1}));
    const char *words[] = {"Inspector", "Transform", "Material", "Console output", "Selection",
                           "Hierarchy", "Assets", "Timeline", "Properties", "Telemetry"};
    for (int index = 0; index < kPanels * kRows + 1; ++index) {
        const std::string text = std::string(words[index % 10]) + " " + std::to_string(index);
        PreparedGlyphs glyphs;
        if (!scene.text->layout_utf8(text.c_str(), 260, 14) ||
            !scene.text->prepare_glyphs(0, 0, 1, GlyphMode::Alpha, glyphs) || glyphs.batches.empty())
            return false;
        scene.labels.push_back(std::move(glyphs));
    }
    for (std::size_t index = 0; index < scene.paths.size(); ++index)
        if (!scene.resources.bind_path(make_resource_id(ResourceKind::Path, 1, uint16_t(1 + index)),
                                       scene.paths[index], 0, 100 + index))
            return false;
    for (std::size_t index = 0; index < scene.labels.size(); ++index)
        if (!scene.resources.bind_text(make_resource_id(ResourceKind::TextLayout, 1, uint16_t(1 + index)),
                                       scene.labels[index], 1000 + index))
            return false;

    const auto path_id = [](int index) { return make_resource_id(ResourceKind::Path, 1, uint16_t(1 + index)); };
    const auto text_id = [](int index) { return make_resource_id(ResourceKind::TextLayout, 1, uint16_t(1 + index)); };
    const ResourceId raster = make_resource_id(ResourceKind::RenderTarget, 1, 2);
    const ResourceId layer = make_resource_id(ResourceKind::RenderTarget, 1, kFirstTransientRenderTargetSlot);
    uint32_t node = 1;
    const auto retained = [&](RenderCommand value, uint64_t generation) {
        value.retained_node_id = node++;
        value.content_generation = generation;
        return value;
    };

    // A cached raster row: hashed every frame to find its cache entry, then skipped.
    RenderPass row{};
    row.kind = RenderPassKind::Raster;
    row.target = raster;
    row.target_descriptor.width = 256;
    row.target_descriptor.height = 48;
    row.cache_key = 0x5eed;
    {
        auto background = retained(command(RenderCommandKind::Path, 0, 0, 240, 40), 100 + 3);
        background.resource = path_id(3);
        background.transform = {1, 0, 0, 1, 8, 4};
        row.commands.push_back(background);
        auto label = retained(command(RenderCommandKind::GlyphBatch, 16, 28, 0, 0), 1000 + kPanels * kRows);
        label.resource = text_id(kPanels * kRows);
        row.commands.push_back(label);
    }
    // An isolated opacity layer: drawn every frame and composited into the window.
    RenderPass group{};
    group.target = layer;
    group.target_descriptor.width = 320;
    group.target_descriptor.height = 240;
    for (int index = 0; index < 4; ++index) {
        auto shadow = command(RenderCommandKind::BoxShadow, 20, 20 + index * 50, 280, 36);
        shadow.box_shadow.blur_sigma = 3;
        shadow.box_shadow.offset_y = 2;
        shadow.box_shadow.color = {0, 0, 0, 0.35f};
        group.commands.push_back(shadow);
        auto background = retained(command(RenderCommandKind::Path, 0, 0, 280, 32), 101);
        background.resource = path_id(1);
        background.transform = {1, 0, 0, 1, 20, 20.0f + index * 50};
        group.commands.push_back(background);
    }
    // The window pass: panels with shadows, backgrounds, borders and clipped rows.
    RenderPass main{};
    main.target = window;
    for (int panel = 0; panel < kPanels; ++panel) {
        const float panel_x = 12.0f + (panel % 3) * 330.0f;
        const float panel_y = 12.0f + (panel / 3) * 185.0f;
        auto shadow = command(RenderCommandKind::BoxShadow, panel_x, panel_y, 300, 170);
        shadow.box_shadow.blur_sigma = 6;
        shadow.box_shadow.offset_y = 3;
        shadow.box_shadow.radii = {6, 6, 6, 6};
        shadow.box_shadow.color = {0, 0, 0, 0.4f};
        main.commands.push_back(shadow);
        auto background = retained(command(RenderCommandKind::Path, 0, 0, 300, 220), 100);
        background.resource = path_id(0);
        background.transform = {1, 0, 0, 1, panel_x, panel_y};
        clip(background, panel_x, panel_y, 300, 170);
        main.commands.push_back(background);
        for (int row_index = 0; row_index < kRows; ++row_index) {
            const float row_y = panel_y + 8 + row_index * 32.0f;
            auto row_background = retained(command(RenderCommandKind::Path, 0, 0, 280, 32), 101);
            row_background.resource = path_id(1);
            row_background.transform = {1, 0, 0, 1, panel_x + 10, row_y};
            clip(row_background, panel_x + 4, panel_y + 4, 292, 162);
            main.commands.push_back(row_background);
            const float label_y = row_y + (hanging_labels ? 21.0f : 8.0f);
            auto label = retained(command(RenderCommandKind::GlyphBatch, panel_x + 18, label_y, 0, 0),
                                  1000 + panel * kRows + row_index);
            label.resource = text_id(panel * kRows + row_index);
            clip(label, panel_x + 4, panel_y + 4, 292, 162);
            main.commands.push_back(label);
            if (row_index) continue;
            auto separator = command(RenderCommandKind::RectBorder, panel_x + 10, row_y, 280, 31);
            separator.rect_border.width = 1;
            separator.rect_border.color = {0.35f, 0.36f, 0.4f, 1};
            clip(separator, panel_x + 4, panel_y + 4, 292, 162);
            main.commands.push_back(separator);
        }
        auto border = command(RenderCommandKind::RectBorder, panel_x, panel_y, 300, 170);
        border.rect_border.width = 1;
        border.rect_border.color = {0.45f, 0.46f, 0.5f, 1};
        main.commands.push_back(border);
    }
    auto row_composite = command(RenderCommandKind::CompositeTarget, 700, 600, 256, 48);
    row_composite.resource = raster;
    main.commands.push_back(row_composite);
    auto layer_composite = command(RenderCommandKind::CompositeTarget, 340, 500, 320, 240);
    layer_composite.resource = layer;
    layer_composite.opacity = 0.8f;
    main.commands.push_back(layer_composite);
    scene.plan.passes = {row, group, main};
    scene.plan.dependencies = {{raster, window}, {layer, window}};
    return true;
}

// Hover moves across rows; the hovered row changes its retained content generation.
void hover(Scene &scene, int frame) {
    auto &main = scene.plan.passes.back();
    int row = 0;
    for (auto &command : main.commands) {
        if (command.kind != RenderCommandKind::Path || command.resource.value ==
                make_resource_id(ResourceKind::Path, 1, 1).value)
            continue;
        const bool hovered = row++ == frame % (kPanels * kRows);
        command.resource = make_resource_id(ResourceKind::Path, 1, hovered ? 3 : 2);
        command.content_generation = hovered ? 102 : 101;
    }
}

// A label's generation changes every two frames: the first frame sees a new key, the second keeps its geometry.
void churn(Scene &scene, int frame) {
    auto &main = scene.plan.passes.back();
    int label = 0;
    const int changed = (frame / 2) % (kPanels * kRows);
    for (auto &command : main.commands) {
        if (command.kind != RenderCommandKind::GlyphBatch) continue;
        if (label++ == changed) command.content_generation = 100000 + frame / 2;
    }
}

// Thread CPU time excludes waits for the GPU or display; wall time is reported alongside it.
double thread_cpu_us() {
#if defined(CLOCK_THREAD_CPUTIME_ID)
    timespec now{};
    clock_gettime(CLOCK_THREAD_CPUTIME_ID, &now);
    return now.tv_sec * 1e6 + now.tv_nsec / 1e3;
#else
    return std::chrono::duration<double, std::micro>(
        std::chrono::steady_clock::now().time_since_epoch()).count();
#endif
}

// User-space instructions retired by the calling thread, or nothing where perf events are not readable.
class InstructionCounter {
  public:
    InstructionCounter() {
#if defined(__linux__)
        perf_event_attr attr{};
        attr.size = sizeof(attr);
        attr.type = PERF_TYPE_HARDWARE;
        attr.config = PERF_COUNT_HW_INSTRUCTIONS;
        attr.exclude_kernel = 1;
        attr.exclude_hv = 1;
        fd_ = static_cast<int>(syscall(SYS_perf_event_open, &attr, 0, -1, -1, 0));
#endif
    }
    ~InstructionCounter() {
#if defined(__linux__)
        if (fd_ >= 0) close(fd_);
#endif
    }
    bool available() const { return fd_ >= 0; }
    double read() const {
        uint64_t value = 0;
#if defined(__linux__)
        if (fd_ < 0 || ::read(fd_, &value, sizeof(value)) != sizeof(value)) return 0;
#endif
        return static_cast<double>(value);
    }

  private:
    int fd_ = -1;
};

struct Summary {
    double median, p10, p90, mean;
};

Summary summarize(std::vector<double> values) {
    std::sort(values.begin(), values.end());
    const auto percentile = [&](double fraction) {
        return values[std::min(values.size() - 1, static_cast<std::size_t>(fraction * values.size()))];
    };
    double total = 0;
    for (const double value : values) total += value;
    return {percentile(0.5), percentile(0.1), percentile(0.9), total / values.size()};
}

// Optionally writes the checksummed frame as raw RGBA rows, for per-pixel comparison between builds.
uint64_t framebuffer_checksum(int width, int height, const char *dump_path) {
    std::vector<uint8_t> pixels(static_cast<std::size_t>(width) * height * 4);
    glReadPixels(0, 0, width, height, GL_RGBA, GL_UNSIGNED_BYTE, pixels.data());
    if (dump_path) {
        if (FILE *file = std::fopen(dump_path, "wb")) {
            std::fwrite(pixels.data(), 1, pixels.size(), file);
            std::fclose(file);
        }
    }
    uint64_t hash = UINT64_C(1469598103934665603);
    for (const uint8_t value : pixels) hash = (hash ^ value) * UINT64_C(1099511628211);
    return hash;
}

struct Options {
    int frames = 300;
    const char *dump_path = nullptr;
    bool hanging_labels = false;
    bool churn = false;
};

int run(nk_surface surface, int width, int height, const Options &options) {
    const int frames = options.frames;
    nk_surface_frame_target target{};
    target.struct_size = sizeof(target);
    if (nk_surface_get_frame_target(surface, &target) != NK_OK) return 2;
    auto renderer = create_ui_renderer(surface, &target);
    if (!renderer || !renderer->initialize()) {
        std::fprintf(stderr, "renderer: %s\n", renderer ? renderer->lastError() : "none");
        return 3;
    }
    const ResourceId window = make_resource_id(ResourceKind::RenderTarget, 1, 1);
    Scene scene;
    if (!build_scene(scene, window, options.hanging_labels)) return 4;
    if (!renderer->uploadAtlases(*scene.text, true)) return 5;
    const WindowTarget window_target{window, target};
    constexpr int warmup = 30;
    std::vector<double> cpu_times, wall_times, instructions;
    cpu_times.reserve(frames);
    wall_times.reserve(frames);
    instructions.reserve(frames);
    const InstructionCounter counter;
    UiRendererStats first{}, last{};
    uint64_t checksum = 0;
    for (int frame = 0; frame < warmup + frames; ++frame) {
        hover(scene, frame);
        if (options.churn) churn(scene, frame);
        if (frame == warmup) first = renderer->stats();
        RenderExecutionError error{};
        const auto started = std::chrono::steady_clock::now();
        const double cpu_started = thread_cpu_us();
        const double instructions_started = counter.read();
        const bool executed = execute_render_plan(*renderer, scene.plan, scene.resources, window_target, &error);
        const double instructions_retired = counter.read() - instructions_started;
        const double cpu_elapsed = thread_cpu_us() - cpu_started;
        const auto elapsed = std::chrono::steady_clock::now() - started;
        if (!executed) {
            std::fprintf(stderr, "frame %d failed: pass=%u command=%u %s\n", frame, error.pass_index,
                         error.command_index, error.message ? error.message : "");
            return 6;
        }
        if (frame >= warmup) {
            cpu_times.push_back(cpu_elapsed);
            instructions.push_back(instructions_retired);
            wall_times.push_back(std::chrono::duration<double, std::micro>(elapsed).count());
        }
        // The hovered row cycles; this frame's pixels are fixed for checksum comparisons.
        if (frame == warmup + 7) checksum = framebuffer_checksum(width, height, options.dump_path);
    }
    last = renderer->stats();
    const Summary cpu = summarize(cpu_times), wall = summarize(wall_times);
    const double count = static_cast<double>(frames);
    std::size_t commands = 0;
    for (const auto &pass : scene.plan.passes) commands += pass.commands.size();
    std::printf("render-draw-benchmark frames=%d commands=%zu passes=%zu framebuffer=%dx%d labels=%s%s\n",
                frames, commands, scene.plan.passes.size(), width, height,
                options.hanging_labels ? "hanging" : "in-row", options.churn ? " churn" : "");
    std::printf("  thread_cpu_us/frame: median=%.1f p10=%.1f p90=%.1f mean=%.1f\n", cpu.median,
                cpu.p10, cpu.p90, cpu.mean);
    std::printf("  wall_us/frame: median=%.1f p10=%.1f p90=%.1f mean=%.1f\n", wall.median, wall.p10,
                wall.p90, wall.mean);
    if (counter.available()) {
        const Summary retired = summarize(instructions);
        std::printf("  instructions/frame: median=%.0f p10=%.0f p90=%.0f\n", retired.median, retired.p10,
                    retired.p90);
    }
    std::printf("  per frame: draws=%.1f pipeline_changes=%.1f binding_changes=%.1f "
                "uniform_changes=%.1f submitted_bytes=%.0f passes=%.1f\n",
                (last.draws - first.draws) / count,
                (last.pipeline_changes - first.pipeline_changes) / count,
                (last.binding_changes - first.binding_changes) / count,
                (last.uniform_changes - first.uniform_changes) / count,
                (last.submitted_command_bytes - first.submitted_command_bytes) / count,
                (last.passes - first.passes) / count);
    std::printf("  per frame: gpu_upload_bytes=%.0f\n",
                static_cast<double>(last.gpu.upload_bytes - first.gpu.upload_bytes) / count);
    // Kept geometry pages (kept meshes, kept batch indices and copies), whole 64 KB pages.
    std::printf("  kept_geometry_bytes=%llu\n",
                static_cast<unsigned long long>(renderer->geometryCacheStats()[2]));
    std::printf("  framebuffer_checksum=%016llx\n", static_cast<unsigned long long>(checksum));
    return last.draws > first.draws ? 0 : 7;
}

} // namespace

int main(int argc, char **argv) {
    Options run_options;
    for (int index = 1; index < argc; ++index) {
        if (!std::strcmp(argv[index], "--hanging-labels")) run_options.hanging_labels = true;
        if (!std::strcmp(argv[index], "--churn")) run_options.churn = true;
        if (index + 1 >= argc) continue;
        if (!std::strcmp(argv[index], "--frames")) run_options.frames = std::max(1, std::atoi(argv[index + 1]));
        if (!std::strcmp(argv[index], "--dump")) run_options.dump_path = argv[index + 1];
    }
    nk_init_options init{};
    init.struct_size = sizeof(init);
    init.api_version = NK_API_VERSION;
    // The benchmark draws and reads pixels back inside the frame callback, on GTK's UI thread.
    init.render_thread = NK_RENDER_THREAD_UI;
    if (nk_init(&init) != NK_OK) return 1;
    nk_window_options options{};
    options.struct_size = sizeof(options);
    options.width = kWidth;
    options.height = kHeight;
    options.title = "UIKit render draw benchmark";
    nk_window window = 0;
    nk_surface surface = 0;
    int result = 1;
    if (nk_window_create(&options, &window) == NK_OK &&
        nkgpu_surface_create(window, kWidth, kHeight, &surface) == NKGPU_OK)
        result = with_surface_frame(window, surface, kWidth, kHeight,
            [&](int width, int height) { return run(surface, width, height, run_options); });
    if (surface) nk_surface_destroy(surface);
    if (window) nk_window_destroy(window);
    nk_shutdown();
    if (result) std::fprintf(stderr, "render draw benchmark failed: %d\n", result);
    return result;
}
