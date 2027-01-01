#include "nativekit.h"
#include "nativekit_graphics.h"
#include "nativekit_gpu.h"
#include "nativekit_canvas.h"
#include "nativekit_ui_layout.h"
#include "scene_record.h"
#include "nativekit_window.h"
#include "surface_frame.h"

#if defined(__EMSCRIPTEN__) || defined(__ANDROID__)
#include <GLES3/gl3.h>
#elif defined(__APPLE__)
#define GL_SILENCE_DEPRECATION
#include <OpenGL/gl3.h>
#elif defined(_WIN32)
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>
#include <GL/gl.h>
#else
#include <GL/gl.h>
#endif

#include <array>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>
#include <thread>
#include <vector>

#ifndef NKUI_TEST_FONT_PATH
#error NKUI_TEST_FONT_PATH is required
#endif

namespace {

using fixture::Scene;

void color(nkcanvas_color &out, float red, float green, float blue, float alpha) { out = {red, green, blue, alpha}; }

template <class T> void append_bytes(std::vector<uint8_t> &bytes, const T &value) {
    const std::size_t offset = bytes.size();
    bytes.resize(offset + sizeof(value));
    std::memcpy(bytes.data() + offset, &value, sizeof(value));
}

/* A visible record with revisions and an identity transform. */
nkui_layout_scene_node retained_record(uint32_t id, int32_t parent, nkui_layout_visual_kind kind) {
    nkui_layout_scene_node record{};
    record.id = id;
    record.parent = parent;
    record.visual_kind = kind;
    record.flags = NKUI_LAYOUT_NODE_VISIBLE;
    record.content_revision = record.geometry_revision = record.composite_revision = 1;
    record.transform.a = 1.0f;
    record.transform.d = 1.0f;
    record.font_size = 16.0f;
    record.font_weight = 400;
    return record;
}

Scene transaction(float width, float height) {
    Scene scene;
    // Root box painted with a solid background; a button child with an offset box and background; a text child.
    scene.nodes = {retained_record(1, -1, NKUI_LAYOUT_VISUAL_BOX), retained_record(2, 0, NKUI_LAYOUT_VISUAL_BOX),
                   retained_record(3, 1, NKUI_LAYOUT_VISUAL_TEXT)};
    auto &root = scene.nodes[0], &button = scene.nodes[1], &label = scene.nodes[2];
    fixture::place(root, 0.0f, 0.0f, width, height);
    color(root.background, 0.1f, 0.1f, 0.1f, 1.0f);
    fixture::place(button, 0.0f, 0.0f, 160.0f, 64.0f);
    button.transform.tx = 12.0f;
    button.transform.ty = 20.0f;
    color(button.background, 0.2f, 0.5f, 0.9f, 1.0f);
    fixture::place(label, 0.0f, 0.0f, 54.0f, 23.0f, 54.0f, 18.0f);
    color(label.text_color, 1.0f, 1.0f, 1.0f, 1.0f);
    label.font_size = 18.0f;
    label.font_weight = 400;
    fixture::set_text(scene, 2, "Press");
    return scene;
}


/* A node of a test tree: a box, or a text node when `text` is not empty. */
struct TestNode {
    uint32_t id = 0;
    int32_t parent = -1;
    float x = 0.0f, y = 0.0f, width = 0.0f, height = 0.0f;
    float tx = 0.0f, ty = 0.0f;
    int32_t z_index = 0;
    std::string text;
    bool background = false;
    bool floating = false;
    uint32_t clip_flags = 0;
};

/* `node`'s record, its text at `text_offset`. */
nkui_layout_scene_node node_record(const TestNode &node, uint32_t text_offset) {
    auto record = retained_record(node.id, node.parent, node.text.empty() ? NKUI_LAYOUT_VISUAL_BOX
                                                                          : NKUI_LAYOUT_VISUAL_TEXT);
    record.transform.tx = node.tx;
    record.transform.ty = node.ty;
    record.clip_flags = node.clip_flags;
    record.flags = NKUI_LAYOUT_NODE_VISIBLE | (node.floating ? NKUI_LAYOUT_NODE_FLOATING : 0u);
    record.z_index = node.z_index;
    record.font_size = 18.0f;
    record.font_weight = 400;
    record.text_offset = text_offset;
    if (node.text.empty()) {
        fixture::place(record, node.x, node.y, node.width, node.height);
        if (node.background) color(record.background, 0.1f, 0.1f, 0.1f, 1.0f);
    } else {
        fixture::place(record, node.x, node.y, node.width, node.height, node.width, 18.0f);
        record.text_length = static_cast<uint32_t>(node.text.size());
        color(record.text_color, 1.0f, 1.0f, 1.0f, 1.0f);
    }
    return record;
}

/* A full scene of `nodes`, in tree order, with where each paints published. */
Scene full_transaction(const std::vector<TestNode> &nodes) {
    Scene scene;
    for (const auto &node : nodes) {
        scene.nodes.push_back(node_record(node, static_cast<uint32_t>(scene.text.size())));
        scene.text += node.text;
    }
    fixture::publish_paint(scene);
    return scene;
}

/*
 * A patch setting the records of `nodes` at `changed`, as published in the full scene of `nodes`, and the child lists
 * of the parents in `lists`.
 */
Scene patch(const std::vector<TestNode> &nodes, const std::vector<std::size_t> &changed,
            const std::vector<uint32_t> &lists = {}) {
    const auto full = full_transaction(nodes);
    Scene scene;
    scene.kind = NKUI_LAYOUT_SCENE_PATCH;
    for (const uint32_t parent : lists) {
        std::vector<uint32_t> children;
        int32_t parent_index = -1;
        for (std::size_t index = 0; index < nodes.size(); ++index)
            if (nodes[index].id == parent) parent_index = static_cast<int32_t>(index);
        for (const auto &node : nodes)
            if (node.parent == parent_index) children.push_back(node.id);
        scene.children.push_back(parent);
        scene.children.push_back(static_cast<uint32_t>(children.size()));
        scene.children.insert(scene.children.end(), children.begin(), children.end());
    }
    scene.final_count = static_cast<uint32_t>(nodes.size());
    for (const std::size_t index : changed) {
        scene.nodes.push_back(full.nodes[index]);
        scene.nodes.back().text_offset = static_cast<uint32_t>(scene.text.size());
        scene.text += nodes[index].text;
    }
    return scene;
}

/*
 * What the renderer keeps of runs and batches between frames (ADR 0010, section 7), rendered under verification, which
 * checks each kept run and kept batch against one made afresh and each batch's meshes against their own draws.
 */
int run_kept_draw_tests(nk_surface surface, int framebuffer_width, int framebuffer_height) {
    const auto width = static_cast<float>(framebuffer_width), height = static_cast<float>(framebuffer_height);
    const nkcanvas_frame_info frame_info{sizeof(frame_info), width, height, framebuffer_width, framebuffer_height, 1.0f};
    nkui_layout_frame_input frame{sizeof(frame), width, height, 1.0f / 60.0f};
    const nkui_layout_frame_input &frame_input = frame;
    nkcanvas_resource fonts{};
    if (nkcanvas_font_collection_create(&fonts) != NKCANVAS_OK ||
        nkcanvas_font_collection_add(fonts, NKUI_TEST_FONT_PATH, NKCANVAS_FONT_FAMILY_DEFAULT) != NKCANVAS_OK)
        return 80;
    const auto run = [&](const auto &steps) {
        nkcanvas_renderer renderer{};
        nkui_layout_session session{};
        if (nkcanvas_renderer_create(&renderer) != NKCANVAS_OK || nkui_layout_session_create(&session) != NKCANVAS_OK ||
            nkui_layout_session_set_font_collection(session, fonts) != NKCANVAS_OK)
            return 81;
        int result = 0;
        for (const auto &scene : steps) {
            if (fixture::commit(session, scene, &frame) != NKCANVAS_OK) {
                result = 82;
                break;
            }
            if (nkui_layout_session_render_frame(renderer, session, surface, &frame_info, 0) != NKCANVAS_OK) {
                std::fprintf(stderr, "kept draw frame failed: %s\n", nk_last_error());
                result = 83;
                break;
            }
        }
        nkui_layout_session_destroy(session);
        nkcanvas_renderer_destroy(renderer);
        return result;
    };

    // Two anchors with the same text side by side in paint order, at different whole pixels: their texts draw apart.
    // The first moves down within a pixel, then by a whole pixel: its text's run, the same throughout, keeps what it
    // draws for the second move and not the first.
    std::vector<TestNode> anchors{
        {1, -1, 0, 0, width, height, 0, 0, 0, "", true},
        {2, 0, 0, 0, 120, 40, 10.0f, 20.0f},
        {3, 1, 0, 0, 54, 23, 0, 0, 0, "Kept"},
        {4, 0, 0, 0, 120, 40, 10.0f, 80.0f},
        {5, 3, 0, 0, 54, 23, 0, 0, 0, "Kept"},
    };
    std::vector<Scene> steps{full_transaction(anchors), patch(anchors, {})};
    for (const float ty : {20.25f, 21.25f, 21.25f}) {
        anchors[1].ty = ty;
        steps.push_back(patch(anchors, {1}));
    }
    if (const int result = run(steps)) return result;

    // Scroll through both edges of a shared vertical clip. The middle label also
    // needs a narrower horizontal clip, including when it crosses a vertical edge.
    std::vector<TestNode> rows{
        {1, -1, 0, 0, width, height, 0, 0, 0, "", true},
        {2, 0, 10, 12, 120, 45, 0, 0, 0, "", false, false, NKUI_LAYOUT_CLIP_VERTICAL},
        {3, 1, 0, 0, 120, 90, 0, -1},
        {4, 2, 0, 0, 100, 23, 0, 0, 0, "Top"},
        {5, 2, 0, 24, 20, 23, 0, 0, 0, "", false, false, NKUI_LAYOUT_CLIP_HORIZONTAL},
        {6, 4, 0, 0, 100, 23, 0, 0, 0, "Middle"},
        {7, 2, 0, 48, 100, 23, 0, 0, 0, "Bottom"},
    };
    steps = {full_transaction(rows), patch(rows, {})};
    for (const float ty : {-9.0f, -23.0f, -36.0f, -22.0f, -1.0f, 0.0f}) {
        rows[2].ty = ty;
        steps.push_back(patch(rows, {2}));
    }
    if (const int result = run(steps)) return result;

    // A kept run whose mesh was evicted while others were made: many new lines painted below it in the frame fill the
    // mesh cache before it is reached. It floats above them, so they come after it in tree order and leave it as it is.
    std::vector<TestNode> evicting{
        {1, -1, 0, 0, width, height, 0, 0, 0, "", true},
        {2, 0, 10, 10, 54, 23, 0, 0, 1, "Kept", false, true},
    };
    steps = {full_transaction(evicting), patch(evicting, {})};
    std::vector<std::size_t> added;
    for (uint32_t line = 0; line < 4100; ++line) {
        added.push_back(evicting.size());
        evicting.push_back({1000 + line, 0, static_cast<float>(line % 200), static_cast<float>(line / 200), 12, 23,
                            0, 0, 0, "a"});
    }
    steps.push_back(patch(evicting, added, {1}));
    if (const int result = run(steps)) return result + 10;

    // Frames sealed as steps, as a host with a render thread draws them: the plan is sealed as a copy, so a patch
    // keeps the main pass as an inline frame does.
    {
        nkcanvas_renderer renderer{};
        nkui_layout_session session{};
        if (nkcanvas_renderer_create(&renderer) != NKCANVAS_OK || nkui_layout_session_create(&session) != NKCANVAS_OK ||
            nkui_layout_session_set_font_collection(session, fonts) != NKCANVAS_OK)
            return 90;
        std::vector<TestNode> stepped{
            {1, -1, 0, 0, width, height, 0, 0, 0, "", true},
            {2, 0, 0, 0, 120, 40, 10.0f, 20.0f},
            {3, 1, 0, 0, 54, 23, 0, 0, 0, "Kept"},
        };
        std::vector<Scene> frames{full_transaction(stepped), patch(stepped, {})};
        for (const float ty : {21.0f, 22.0f}) {
            stepped[1].ty = ty;
            frames.push_back(patch(stepped, {1}));
        }
        int result = 0;
        for (const auto &scene : frames) {
            nk_surface_frame frame = NK_INVALID_HANDLE;
            nk_surface_frame_target target{};
            target.struct_size = sizeof(target);
            nk_surface_frame_step step{};
            if (fixture::commit(session, scene, &frame_input) != NKCANVAS_OK ||
                nk_surface_acquire_frame(surface, &frame, &target) != NK_OK ||
                nkui_frame_step_layout(renderer, session, frame, &frame_info, 0, &step) != NKCANVAS_OK ||
                nk_surface_frame_submit(frame, &step, 1) != NK_OK) {
                std::fprintf(stderr, "stepped kept frame failed: %s\n", nk_last_error());
                result = 91;
                break;
            }
        }
        nkui_layout_session_stats stats{};
        stats.struct_size = sizeof(stats);
        if (!result && (nkui_layout_session_get_stats(session, &stats) != NKCANVAS_OK || stats.layout_passes_kept < 2)) {
            std::fprintf(stderr, "stepped frames kept %llu passes\n",
                         static_cast<unsigned long long>(stats.layout_passes_kept));
            result = 92;
        }
        nkui_layout_session_destroy(session);
        nkcanvas_renderer_destroy(renderer);
        if (result) return result;
    }
    nkcanvas_resource_destroy(fonts);
    std::printf("PASS: kept runs and batches match those made afresh\n");
    return 0;
}
/*
 * A text record's runs (ADR 0048) as the scene draws them: a paint run's mark and underline in their own colours with
 * the glyphs' left as they were, and a larger shaping run making the text's ink taller.
 */
int run_text_run_tests(nk_surface surface, int framebuffer_width, int framebuffer_height) {
    const auto width = static_cast<float>(framebuffer_width), height = static_cast<float>(framebuffer_height);
    const nkcanvas_frame_info frame_info{sizeof(frame_info), width, height, framebuffer_width, framebuffer_height, 1.0f};
    const nkui_layout_frame_input frame{sizeof(frame), width, height, 1.0f / 60.0f};
    nkcanvas_resource fonts{};
    nkcanvas_renderer renderer{};
    nkui_layout_session session{};
    if (nkcanvas_font_collection_create(&fonts) != NKCANVAS_OK ||
        nkcanvas_font_collection_add(fonts, NKUI_TEST_FONT_PATH, NKCANVAS_FONT_FAMILY_DEFAULT) != NKCANVAS_OK ||
        nkcanvas_renderer_create(&renderer) != NKCANVAS_OK || nkui_layout_session_create(&session) != NKCANVAS_OK ||
        nkui_layout_session_set_font_collection(session, fonts) != NKCANVAS_OK)
        return 120;
    struct Ink {
        int glyphs = 0, glyph_rows = 0, marked = 0, underlined = 0;
    };
    std::vector<uint8_t> pixels(static_cast<std::size_t>(framebuffer_width) * framebuffer_height * 4);
    const auto draw = [&](const Scene &scene, Ink &ink) {
        if (fixture::commit(session, scene, &frame) != NKCANVAS_OK ||
            nkui_layout_session_render_frame(renderer, session, surface, &frame_info, 0) != NKCANVAS_OK)
            return false;
        glReadPixels(0, 0, framebuffer_width, framebuffer_height, GL_RGBA, GL_UNSIGNED_BYTE, pixels.data());
        for (int y = 0; y < framebuffer_height; ++y) {
            bool row = false;
            for (int x = 0; x < framebuffer_width; ++x) {
                const uint8_t *rgba = pixels.data() + (static_cast<std::size_t>(y) * framebuffer_width + x) * 4;
                if (rgba[0] > 150 && rgba[1] > 150 && rgba[2] > 150) {
                    ++ink.glyphs;
                    row = true;
                }
                if (rgba[1] > 150 && rgba[0] < 80 && rgba[2] < 80) ++ink.marked;
                if (rgba[0] > 150 && rgba[1] < 80 && rgba[2] < 80) ++ink.underlined;
            }
            ink.glyph_rows += row;
        }
        return true;
    };
    const std::vector<TestNode> nodes{
        {1, -1, 0, 0, width, height, 0, 0, 0, "", true},
        {2, 0, 10, 10, 200, 60, 0, 0, 0, "Marked"},
    };
    const auto plain = full_transaction(nodes);
    auto painted = plain;
    const nkui_layout_text_shaping_style regular{NKCANVAS_FONT_FAMILY_DEFAULT, 18.0f, 0.0f, 400,
                                                 NKCANVAS_FONT_STYLE_NORMAL};
    const nkui_layout_text_shaping_style large{NKCANVAS_FONT_FAMILY_DEFAULT, 36.0f, 0.0f, 400,
                                               NKCANVAS_FONT_STYLE_NORMAL};
    fixture::set_runs(painted, 1, {}, {},
                      {{0, 6, NKCANVAS_TEXT_PAINT_MARK | NKCANVAS_TEXT_PAINT_UNDERLINE | NKCANVAS_TEXT_PAINT_DECORATION_COLOR,
                        0, 0xd00000ffu, 0x00c000ffu}});
    auto shaped = plain;
    fixture::set_runs(shaped, 1, {regular, large},
                      {{0, 2, NKUI_LAYOUT_TEXT_RUN_TEXT, 0}, {2, 6, NKUI_LAYOUT_TEXT_RUN_TEXT, 1}});
    Ink before, marked, larger, after;
    int result = 0;
    if (!draw(plain, before) || !draw(painted, marked) || !draw(shaped, larger) || !draw(plain, after))
        result = 121;
    else if (before.marked || before.underlined || !before.glyphs || !marked.marked || !marked.underlined)
        result = 122;
    else if (marked.glyph_rows > before.glyph_rows || !(larger.glyph_rows > before.glyph_rows))
        result = 123;
    else if (after.glyphs != before.glyphs || after.marked || after.underlined)
        result = 124;
    if (result)
        std::fprintf(stderr,
                     "text runs: glyphs %d/%d/%d/%d rows %d/%d/%d marked %d underlined %d\n", before.glyphs,
                     marked.glyphs, larger.glyphs, after.glyphs, before.glyph_rows, marked.glyph_rows,
                     larger.glyph_rows, marked.marked, marked.underlined);
    nkui_layout_session_destroy(session);
    nkcanvas_renderer_destroy(renderer);
    nkcanvas_resource_destroy(fonts);
    if (!result) std::printf("PASS: a text record's runs mark, underline and shape it\n");
    return result;
}
} // namespace

static int run_session_tests(nk_surface surface, int framebuffer_width, int framebuffer_height) {
    constexpr int width = 256, height = 192;
    nkcanvas_resource fonts{};
    nkcanvas_renderer renderer{};
    nkcanvas_display_list list{};
    nkui_layout_session session{};
    if (nkcanvas_font_collection_create(&fonts) != NKCANVAS_OK ||
        nkcanvas_font_collection_add(fonts, NKUI_TEST_FONT_PATH, NKCANVAS_FONT_FAMILY_DEFAULT) != NKCANVAS_OK ||
        nkcanvas_renderer_create(&renderer) != NKCANVAS_OK || nkcanvas_display_list_create(&list) != NKCANVAS_OK ||
        nkui_layout_session_create(&session) != NKCANVAS_OK ||
        nkui_layout_session_set_font_collection(session, fonts) != NKCANVAS_OK) {
        std::fprintf(stderr, "resource setup failed\n");
        return 4;
    }

    const float pixel_scale = 1.0f;
    const nkcanvas_frame_info frame_info{sizeof(frame_info),
                                     framebuffer_width / pixel_scale,
                                     framebuffer_height / pixel_scale,
                                     framebuffer_width,
                                     framebuffer_height,
                                     pixel_scale};

    int result = 0;

    /*
     * A session that has never been successfully submitted has no layout to
     * render; the render entry point must reject it as an invalid handle
     * rather than rendering an empty frame. This is the failure mode that a
     * malformed transaction produces: submit fails, the session stays
     * unsubmitted, and the render call then reports NKCANVAS_ERROR_INVALID_HANDLE.
     */
    const nkcanvas_result unsubmitted_render =
        nkui_layout_session_render_frame(renderer, session, surface, &frame_info, 0);
    if (unsubmitted_render != NKCANVAS_ERROR_INVALID_HANDLE) {
        std::fprintf(stderr, "unsubmitted session render returned %d, expected %d\n",
                     static_cast<int>(unsubmitted_render),
                     static_cast<int>(NKCANVAS_ERROR_INVALID_HANDLE));
        result = 13;
    }

    const nkcanvas_result display_list_result =
        nkcanvas_renderer_render_frame(renderer, list, surface, &frame_info);
    if (display_list_result != NKCANVAS_OK)
        result = 10;

    const auto bytes =
        transaction(framebuffer_width / pixel_scale, framebuffer_height / pixel_scale);
    nkui_layout_frame_input frame{sizeof(frame), framebuffer_width / pixel_scale,
                                  framebuffer_height / pixel_scale, 1.0f / 60.0f};
    const nkcanvas_result submit_result = fixture::submit_published(session, bytes, &frame);
    if (submit_result != NKCANVAS_OK) {
        std::fprintf(stderr, "session submit returned %d\n", static_cast<int>(submit_result));
        result = 11;
    }

    if (!result &&
        nkui_layout_session_set_cache_policy(session, 1, NKUI_LAYOUT_CACHE_RASTER) != NKCANVAS_OK)
        result = 12;

    nkcanvas_renderer_stats root_cache_first{};
    nkcanvas_renderer_stats root_cache_repeated{};
    nkcanvas_renderer_stats root_cache_moved{};
    if (!result) {
        const nkcanvas_result session_result =
            nkui_layout_session_render_frame(renderer, session, surface, &frame_info, 0);
        if (session_result != NKCANVAS_OK) {
            std::fprintf(stderr, "session render returned %d\n", static_cast<int>(session_result));
            result = 13;
        } else if (nkcanvas_renderer_get_stats(renderer, &root_cache_first) != NKCANVAS_OK ||
                   root_cache_first.compositor.raster_cache.misses == 0 ||
                   root_cache_first.compositor.raster_cache.entries == 0 ||
                   root_cache_first.compositor.raster_cache.bytes == 0) {
            std::fprintf(stderr, "initial raster cache render did not populate a cache entry\n");
            result = 14;
        }
    }

    if (!result) {
        const auto started = std::chrono::steady_clock::now();
        constexpr int repeated_frames = 32;
        for (int repeat = 0; repeat < repeated_frames && !result; ++repeat) {
            if (nkui_layout_session_render_frame(renderer, session, surface, &frame_info, 0) !=
                NKCANVAS_OK)
                result = 15;
        }
        const auto elapsed = std::chrono::steady_clock::now() - started;
        if (!result && nkcanvas_renderer_get_stats(renderer, &root_cache_repeated) != NKCANVAS_OK)
            result = 16;
        if (!result && root_cache_repeated.compositor.raster_cache.hits <
                           root_cache_first.compositor.raster_cache.hits + repeated_frames) {
            std::fprintf(stderr, "repeated raster frames did not hit the cache: %llu -> %llu\n",
                         static_cast<unsigned long long>(root_cache_first.compositor.raster_cache.hits),
                         static_cast<unsigned long long>(root_cache_repeated.compositor.raster_cache.hits));
            result = 17;
        }
        if (!result) {
            const auto elapsed_ns =
                std::chrono::duration_cast<std::chrono::nanoseconds>(elapsed).count();
            std::printf("raster cache repeat: %d frames, %llu hits, %lld ns/frame\n",
                         repeated_frames,
                         static_cast<unsigned long long>(root_cache_repeated.compositor.raster_cache.hits -
                                                         root_cache_first.compositor.raster_cache.hits),
                         static_cast<long long>(elapsed_ns / repeated_frames));
        }
    }

    /* A visual translation changes only the composite placement of a cached
     * subtree. It must not force the subtree to be rasterized again. */
    if (!result) {
        auto moved = bytes;
        moved.nodes[0].transform.tx = 32.0f;
        moved.nodes[0].transform.ty = 16.0f;
        if (fixture::submit_published(session, moved, &frame) != NKCANVAS_OK ||
            nkui_layout_session_render_frame(renderer, session, surface, &frame_info, 0) !=
                NKCANVAS_OK ||
            nkcanvas_renderer_get_stats(renderer, &root_cache_moved) != NKCANVAS_OK ||
            root_cache_moved.compositor.raster_cache.misses != root_cache_repeated.compositor.raster_cache.misses ||
            root_cache_moved.compositor.raster_cache.hits <= root_cache_repeated.compositor.raster_cache.hits) {
            std::fprintf(stderr, "translated raster subtree missed its retained cache\n");
            result = 18;
        }
    }

    if (!result &&
        fixture::submit_published(session, bytes, &frame) != NKCANVAS_OK)
        result = 19;

    if (!result &&
        nkui_layout_session_set_cache_policy(session, 1, NKUI_LAYOUT_CACHE_NONE) != NKCANVAS_OK)
        result = 20;

    /*
     * The same session renders across pixel scales. Each frame clears first,
     * so reading a corner pixel outside the button proves the layout actually
     * reached the framebuffer instead of the call merely returning OK.
     */
    if (!result) {
        constexpr float scales[] = {1.0f, 1.25f, 2.0f};
        for (float scale : scales) {
            const nkcanvas_frame_info scaled_info{sizeof(scaled_info),        framebuffer_width / scale,
                                              framebuffer_height / scale, framebuffer_width,
                                              framebuffer_height,         scale};
            const nkcanvas_result scaled_result =
                nkui_layout_session_render_frame(renderer, session, surface, &scaled_info, 0);
            if (scaled_result != NKCANVAS_OK) {
                std::fprintf(stderr, "session render at scale %g returned %d\n",
                             static_cast<double>(scale), static_cast<int>(scaled_result));
                result = 14;
                break;
            }
            uint8_t corner[4]{};
            glReadPixels(4, 4, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, corner);
            if (corner[0] != corner[1] || corner[1] != corner[2] || corner[3] != 255 ||
                corner[0] < 10 || corner[0] > 60) {
                std::fprintf(stderr,
                             "session render at scale %g left corner pixel "
                             "(%u,%u,%u,%u)\n",
                             static_cast<double>(scale), corner[0], corner[1], corner[2],
                             corner[3]);
                result = 21;
                break;
            }
        }
    }

    /* Compositing over the existing frame keeps the path out of the clear-first
     * branch and must still succeed. */
    if (!result &&
        nkui_layout_session_render_frame(renderer, session, surface, &frame_info, 1) != NKCANVAS_OK)
        result = 22;

    /*
     * Custom-visual nodes render through the compiler's embedded-plan path
     * instead of plain primitives, so drive one custom paint and confirm its
     * content reaches the node's bounds.
     */
    if (!result) {
        auto custom_tree =
            transaction(framebuffer_width / pixel_scale, framebuffer_height / pixel_scale);
        custom_tree.nodes[1].visual_kind = NKUI_LAYOUT_VISUAL_CUSTOM;

        const nkcanvas_path_element rectangle[] = {
            {NKCANVAS_PATH_MOVE_TO, {0.0f, 0.0f}},
            {NKCANVAS_PATH_LINE_TO, {160.0f, 0.0f}},
            {NKCANVAS_PATH_LINE_TO, {160.0f, 64.0f}},
            {NKCANVAS_PATH_LINE_TO, {0.0f, 64.0f}},
            {NKCANVAS_PATH_CLOSE, {}},
        };
        nkcanvas_resource custom_paint{};
        nkcanvas_resource custom_path{};
        nkcanvas_display_list custom_list{};
        const auto make_custom_commands = [&](float x, float y) {
            std::vector<uint8_t> commands;
            append_bytes(commands,
                         nkcanvas_resource_command{{NKCANVAS_COMMAND_SET_PAINT, NKCANVAS_COMMAND_VERSION,
                                                sizeof(nkcanvas_resource_command)},
                                               custom_paint});
            append_bytes(commands,
                         nkcanvas_transform_command{{NKCANVAS_COMMAND_SET_TRANSFORM, NKCANVAS_COMMAND_VERSION,
                                                 sizeof(nkcanvas_transform_command)},
                                                {1.0f, 0.0f, 0.0f, 1.0f, x, y}});
            append_bytes(commands,
                         nkcanvas_resource_command{{NKCANVAS_COMMAND_DRAW_PATH, NKCANVAS_COMMAND_VERSION,
                                                sizeof(nkcanvas_resource_command)},
                                               custom_path});
            return commands;
        };
        if (nkcanvas_paint_create_solid({1.0f, 0.0f, 0.0f, 1.0f}, &custom_paint) != NKCANVAS_OK ||
            nkcanvas_path_create(rectangle, 5, &custom_path) != NKCANVAS_OK ||
            nkcanvas_display_list_create(&custom_list) != NKCANVAS_OK)
            result = 22;
        if (!result) {
            /* Custom paint commands are node-local; the layout session applies
             * the node's position when embedding the retained list. */
            const auto custom_commands = make_custom_commands(0.0f, 0.0f);
            if (nkcanvas_display_list_submit(custom_list, custom_commands.data(),
                                         static_cast<uint32_t>(custom_commands.size())) !=
                    NKCANVAS_OK ||
                fixture::submit_published(session, custom_tree, &frame) != NKCANVAS_OK ||
                nkui_layout_session_set_custom_paint(session, 2, custom_list) != NKCANVAS_OK ||
                nkui_layout_session_set_cache_policy(session, 2, NKUI_LAYOUT_CACHE_RASTER) !=
                    NKCANVAS_OK)
                result = 23;
        }
        nkcanvas_renderer_stats custom_cache_first{};
        nkcanvas_renderer_stats custom_cache_repeated{};
        nkcanvas_renderer_stats custom_cache_scaled{};
        nkcanvas_renderer_stats custom_cache_pressure{};
        nkui_layout_session_stats custom_session_first{};
        nkui_layout_session_stats custom_session_repeated{};
        nkui_layout_session_stats custom_session_scaled{};
        nkui_layout_session_stats custom_session_pressure{};
        if (!result &&
            nkui_layout_session_render_frame(renderer, session, surface, &frame_info, 0) !=
                NKCANVAS_OK)
            result = 24;
        if (!result &&
            (nkcanvas_renderer_get_stats(renderer, &custom_cache_first) != NKCANVAS_OK ||
             nkui_layout_session_get_stats(session, &custom_session_first) != NKCANVAS_OK ||
             custom_cache_first.compositor.raster_cache.misses <= root_cache_moved.compositor.raster_cache.misses ||
             custom_cache_first.compositor.raster_cache.entries == 0 ||
             custom_cache_first.compositor.raster_cache.bytes == 0 ||
             custom_session_first.custom_paint_nodes == 0)) {
            std::fprintf(stderr, "custom paint did not compile and populate the raster cache\n");
            result = 25;
        }
        if (!result) {
            /*
             * Node 2 sits at (12, 20) with a 160x64 box, so its custom paint
             * covers framebuffer x 12..172, y (bottom-up) 108..172.
             */
            std::array<uint8_t, 20 * 20 * 4> block{};
            glReadPixels(40, 120, 20, 20, GL_RGBA, GL_UNSIGNED_BYTE, block.data());
            int red = 0;
            for (std::size_t pixel = 0; pixel < 20 * 20; ++pixel) {
                const uint8_t *rgba = block.data() + pixel * 4;
                if (rgba[0] > 200 && rgba[1] < 60 && rgba[2] < 60 && rgba[3] == 255)
                    ++red;
            }
            if (red < 20 * 20) {
                std::fprintf(stderr, "custom paint covered %d of %d sampled pixels\n", red,
                             20 * 20);
                result = 26;
            }
        }

        if (!result) {
            constexpr int repeated_frames = 24;
            const auto started = std::chrono::steady_clock::now();
            for (int repeat = 0; repeat < repeated_frames && !result; ++repeat) {
                if (nkui_layout_session_render_frame(renderer, session, surface, &frame_info, 0) !=
                    NKCANVAS_OK)
                    result = 27;
            }
            const auto elapsed = std::chrono::steady_clock::now() - started;
            if (!result && (nkcanvas_renderer_get_stats(renderer, &custom_cache_repeated) != NKCANVAS_OK ||
                            nkui_layout_session_get_stats(session, &custom_session_repeated) != NKCANVAS_OK))
                result = 28;
            if (!result && custom_cache_repeated.compositor.raster_cache.hits <
                               custom_cache_first.compositor.raster_cache.hits + repeated_frames) {
                std::fprintf(stderr, "custom raster frames did not hit the cache: %llu -> %llu\n",
                             static_cast<unsigned long long>(custom_cache_first.compositor.raster_cache.hits),
                             static_cast<unsigned long long>(
                                 custom_cache_repeated.compositor.raster_cache.hits));
                result = 29;
            }
            if (!result && custom_session_repeated.custom_paint_nodes !=
                               custom_session_first.custom_paint_nodes) {
                std::fprintf(stderr,
                             "unchanged custom paint was recompiled: %llu -> %llu\n",
                             static_cast<unsigned long long>(custom_session_first.custom_paint_nodes),
                             static_cast<unsigned long long>(
                                 custom_session_repeated.custom_paint_nodes));
                result = 36;
            }
            if (!result) {
                const auto elapsed_ns =
                    std::chrono::duration_cast<std::chrono::nanoseconds>(elapsed).count();
                std::printf("custom raster repeat: %d frames, %llu hits, %llu compiled plans, "
                            "%lld ns/frame\n",
                             repeated_frames,
                             static_cast<unsigned long long>(
                                 custom_cache_repeated.compositor.raster_cache.hits -
                                 custom_cache_first.compositor.raster_cache.hits),
                             static_cast<unsigned long long>(
                                 custom_session_repeated.custom_paint_nodes -
                                 custom_session_first.custom_paint_nodes),
                             static_cast<long long>(elapsed_ns / repeated_frames));
            }
        }

        /* A device-scale change produces a different physical raster, while
         * returning to the original scale can reuse its retained entry. */
        if (!result) {
            constexpr float churn_scales[] = {1.25f, 2.0f, 1.0f};
            for (float scale : churn_scales) {
                const nkcanvas_frame_info scaled_info{
                    sizeof(scaled_info), framebuffer_width / scale, framebuffer_height / scale,
                    framebuffer_width, framebuffer_height, scale};
                if (nkui_layout_session_render_frame(renderer, session, surface, &scaled_info, 0) !=
                    NKCANVAS_OK) {
                    result = 30;
                    break;
                }
            }
            if (!result && (nkcanvas_renderer_get_stats(renderer, &custom_cache_scaled) != NKCANVAS_OK ||
                            nkui_layout_session_get_stats(session, &custom_session_scaled) != NKCANVAS_OK))
                result = 31;
            if (!result && custom_cache_scaled.compositor.raster_cache.misses <
                               custom_cache_repeated.compositor.raster_cache.misses + 2) {
                std::fprintf(stderr, "device-scale churn did not invalidate raster dimensions\n");
                result = 32;
            }
        }

        /* Feed more unique content versions than the bounded cache can retain
         * and verify that capacity pressure evicts entries without allowing
         * unbounded GPU memory growth. */
        if (!result) {
            constexpr int pressure_frames = 160;
            for (int pressure = 0; pressure < pressure_frames && !result; ++pressure) {
                const auto pressure_commands =
                    make_custom_commands(20.0f + static_cast<float>(pressure), 20.0f);
                if (nkcanvas_display_list_submit(custom_list, pressure_commands.data(),
                                             static_cast<uint32_t>(pressure_commands.size())) !=
                    NKCANVAS_OK ||
                    nkui_layout_session_render_frame(renderer, session, surface, &frame_info, 0) !=
                        NKCANVAS_OK)
                    result = 33;
            }
            if (!result && (nkcanvas_renderer_get_stats(renderer, &custom_cache_pressure) != NKCANVAS_OK ||
                            nkui_layout_session_get_stats(session, &custom_session_pressure) != NKCANVAS_OK))
                result = 34;
            if (!result &&
                (custom_cache_pressure.compositor.raster_cache.misses <
                     custom_cache_scaled.compositor.raster_cache.misses + pressure_frames ||
                 custom_session_pressure.custom_paint_nodes <
                     custom_session_scaled.custom_paint_nodes + pressure_frames ||
                 custom_cache_pressure.compositor.raster_cache.entries > 128 ||
                 custom_cache_pressure.compositor.raster_cache.bytes > 64u * 1024u * 1024u)) {
                std::fprintf(stderr,
                             "raster cache pressure exceeded its bounds: misses=%llu entries=%llu "
                             "bytes=%llu\n",
                             static_cast<unsigned long long>(
                                 custom_cache_pressure.compositor.raster_cache.misses),
                             static_cast<unsigned long long>(
                                 custom_cache_pressure.compositor.raster_cache.entries),
                             static_cast<unsigned long long>(
                                 custom_cache_pressure.compositor.raster_cache.bytes));
                result = 35;
            }
        }
        /*
         * A custom-paint node that draws a retained TextLayout (the path
         * TextField/TextArea use for their editable content) must paint the
         * layout's foreground override and base color, including retained snapshots.
         * Regression coverage for the layout-session owned/sealed glyph
         * snapshot silently defaulting to opaque white.
         */
        nkcanvas_resource text_layout{};
        nkcanvas_display_list text_list{};
        const nkcanvas_text_paint_run first_letter{0, 1, NKCANVAS_TEXT_PAINT_COLOR, {0.0f, 0.85f, 0.0f, 1.0f}, {}, {}};
        if (!result) {
            if (nkcanvas_text_layout_create(fonts, "Hg", 140.0f, 40.0f, &text_layout) != NKCANVAS_OK ||
                nkcanvas_text_layout_set_paint_runs(text_layout, &first_letter, 1) != NKCANVAS_OK ||
                nkcanvas_text_layout_set_color(text_layout, {0.0f, 0.0f, 0.85f, 1.0f}) != NKCANVAS_OK ||
                nkcanvas_display_list_create(&text_list) != NKCANVAS_OK)
                result = 37;
        }
        if (!result) {
            // custom_tree's node index 2 is the "Press" label rendered white
            // (transaction()'s own text_color). It is
            // still a normal child of the reused custom node and would
            // overlap the sampled region, so hide it for this sub-test.
            auto text_tree = custom_tree;
            text_tree.nodes[2].flags = 0;
            std::vector<uint8_t> text_commands;
            append_bytes(text_commands,
                        nkcanvas_transform_command{{NKCANVAS_COMMAND_SET_TRANSFORM, NKCANVAS_COMMAND_VERSION,
                                                sizeof(nkcanvas_transform_command)},
                                               {1.0f, 0.0f, 0.0f, 1.0f, 8.0f, 45.0f}});
            append_bytes(text_commands,
                        nkcanvas_draw_rect_command{{NKCANVAS_COMMAND_DRAW_TEXT_LAYOUT, NKCANVAS_COMMAND_VERSION,
                                                sizeof(nkcanvas_draw_rect_command)},
                                               text_layout, 0.0f, 0.0f, 0.0f, 0.0f});
            if (nkcanvas_display_list_submit(text_list, text_commands.data(),
                                         static_cast<uint32_t>(text_commands.size())) != NKCANVAS_OK ||
                fixture::submit_published(session, text_tree, &frame) != NKCANVAS_OK ||
                nkui_layout_session_set_custom_paint(session, 2, text_list) != NKCANVAS_OK ||
                nkui_layout_session_set_cache_policy(session, 2, NKUI_LAYOUT_CACHE_RASTER) !=
                    NKCANVAS_OK)
                result = 38;
        }
        if (!result &&
            nkui_layout_session_render_frame(renderer, session, surface, &frame_info, 0) != NKCANVAS_OK)
            result = 39;
        if (!result) {
            /* Node 2 again covers framebuffer x 12..172, y (bottom-up) 108..172. */
            std::array<uint8_t, 160 * 64 * 4> block{};
            glReadPixels(12, 108, 160, 64, GL_RGBA, GL_UNSIGNED_BYTE, block.data());
            int best_green = -1;
            int blue_pixels = 0;
            uint8_t best_rgba[4] = {0, 0, 0, 0};
            for (std::size_t pixel = 0; pixel < 160 * 64; ++pixel) {
                const uint8_t *rgba = block.data() + pixel * 4;
                if (rgba[2] > 150 && rgba[0] < 80 && rgba[1] < 80)
                    ++blue_pixels;
                if (rgba[1] > best_green) {
                    best_green = rgba[1];
                    std::memcpy(best_rgba, rgba, 4);
                }
            }
            // Opaque white glyphs (the untinted-snapshot bug) leave red and blue as high
            // as green; a correctly tinted green layout keeps them low.
            if (best_green < 150 || best_rgba[0] > 80 || best_rgba[2] > 80 || blue_pixels == 0) {
                std::fprintf(stderr,
                             "custom-paint text layout did not render its set color: "
                             "peak rgba = %d,%d,%d,%d\n",
                             best_rgba[0], best_rgba[1], best_rgba[2], best_rgba[3]);
                result = 40;
            }
        }
        // Re-render to ensure the retained raster cache keeps the tinted color
        // on frames that reuse the sealed plan instead of recompiling it.
        if (!result &&
            nkui_layout_session_render_frame(renderer, session, surface, &frame_info, 0) != NKCANVAS_OK)
            result = 41;
        if (!result) {
            std::array<uint8_t, 160 * 64 * 4> block{};
            glReadPixels(12, 108, 160, 64, GL_RGBA, GL_UNSIGNED_BYTE, block.data());
            int best_green = -1;
            int blue_pixels = 0;
            uint8_t best_rgba[4] = {0, 0, 0, 0};
            for (std::size_t pixel = 0; pixel < 160 * 64; ++pixel) {
                const uint8_t *rgba = block.data() + pixel * 4;
                if (rgba[2] > 150 && rgba[0] < 80 && rgba[1] < 80)
                    ++blue_pixels;
                if (rgba[1] > best_green) {
                    best_green = rgba[1];
                    std::memcpy(best_rgba, rgba, 4);
                }
            }
            if (best_green < 150 || best_rgba[0] > 80 || best_rgba[2] > 80 || blue_pixels == 0) {
                std::fprintf(stderr,
                             "custom-paint text layout lost its set color on a cached repaint: "
                             "peak rgba = %d,%d,%d,%d\n",
                             best_rgba[0], best_rgba[1], best_rgba[2], best_rgba[3]);
                result = 42;
            }
        }
        // Recolor a retained layout after the node has a live raster cache.
        const nkcanvas_text_paint_run recolored_letter{0, 1, NKCANVAS_TEXT_PAINT_COLOR, {0.85f, 0.0f, 0.0f, 1.0f}, {}, {}};
        if (!result && (nkcanvas_text_layout_set_paint_runs(text_layout, &recolored_letter, 1) != NKCANVAS_OK ||
            nkui_layout_session_render_frame(renderer, session, surface, &frame_info, 0) != NKCANVAS_OK))
            result = 43;
        if (!result) {
            std::array<uint8_t, 160 * 64 * 4> block{};
            glReadPixels(12, 108, 160, 64, GL_RGBA, GL_UNSIGNED_BYTE, block.data());
            int red_pixels = 0;
            int green_pixels = 0;
            for (std::size_t pixel = 0; pixel < 160 * 64; ++pixel) {
                const uint8_t *rgba = block.data() + pixel * 4;
                if (rgba[0] > 150 && rgba[1] < 80 && rgba[2] < 80)
                    ++red_pixels;
                if (rgba[1] > 150 && rgba[0] < 80 && rgba[2] < 80)
                    ++green_pixels;
            }
            if (!red_pixels || green_pixels) {
                std::fprintf(stderr, "cached text recolor: red=%d green=%d\n", red_pixels, green_pixels);
                result = 44;
            }
        }
        if (!result && (nkcanvas_text_layout_set_text(text_layout, "Hg") != NKCANVAS_OK ||
            nkui_layout_session_render_frame(renderer, session, surface, &frame_info, 0) != NKCANVAS_OK))
            result = 45;
        if (!result) {
            std::array<uint8_t, 160 * 64 * 4> block{};
            glReadPixels(12, 108, 160, 64, GL_RGBA, GL_UNSIGNED_BYTE, block.data());
            int blue_pixels = 0;
            int stale_pixels = 0;
            for (std::size_t pixel = 0; pixel < 160 * 64; ++pixel) {
                const uint8_t *rgba = block.data() + pixel * 4;
                if (rgba[2] > 150 && rgba[0] < 80 && rgba[1] < 80)
                    ++blue_pixels;
                if (rgba[0] > 150 || rgba[1] > 150)
                    ++stale_pixels;
            }
            if (!blue_pixels || stale_pixels)
                result = 46;
        }
        // A wrapped custom-paint layout must cache each visible text row. An
        // edit in its first row should miss that row while other rows hit.
        nkcanvas_resource wrapped_rows{};
        if (!result) {
            const std::string word(512, 'a');
            nkcanvas_text_style row_style{sizeof(row_style), NKCANVAS_FONT_FAMILY_DEFAULT, 18.0f, 0.0f, 400, NKCANVAS_FONT_STYLE_NORMAL};
            nkcanvas_paragraph_style row_paragraph{sizeof(row_paragraph), 24.0f,
                NKCANVAS_TEXT_WRAP_WORD_CHARACTER, NKCANVAS_TEXT_ALIGN_START, NKCANVAS_TEXT_DIRECTION_AUTO};
            if (nkcanvas_text_layout_create_styled(fonts, word.c_str(), 140.0f, &row_style,
                                               &row_paragraph, &wrapped_rows) != NKCANVAS_OK)
                result = 47;
        }
        if (!result && (nkcanvas_text_layout_set_text(wrapped_rows, "Hg\nHg\nHg\nHg") != NKCANVAS_OK ||
            nkcanvas_text_layout_set_color(wrapped_rows, {0.0f, 0.0f, 0.85f, 1.0f}) != NKCANVAS_OK)) result = 61;
        if (!result) {
            std::vector<uint8_t> initial_commands;
            append_bytes(initial_commands, nkcanvas_draw_rect_command{
                {NKCANVAS_COMMAND_DRAW_TEXT_LAYOUT, NKCANVAS_COMMAND_VERSION, sizeof(nkcanvas_draw_rect_command)},
                wrapped_rows, 0, 0, 0, 0});
            if (nkcanvas_display_list_submit(text_list, initial_commands.data(), initial_commands.size()) != NKCANVAS_OK)
                result = 61;
        }
        // Fractionally moving text must avoid one-use row textures. Once it
        // stops, cached pixels must match the direct frame and then be reused.
        if (!result && nkui_layout_session_set_cache_policy(session, 2, NKUI_LAYOUT_CACHE_NONE) != NKCANVAS_OK)
            result = 61;
        for (float zoom : {1.0f, 1.1f, 1.2f, 1.5f, 2.0f}) {
            if (result) break;
            const nkcanvas_frame_info moving_info{sizeof(moving_info), framebuffer_width / zoom,
                framebuffer_height / zoom, framebuffer_width, framebuffer_height, zoom};
            nkcanvas_renderer_stats moving{}, stationary{}, cached{};
            std::vector<uint8_t> direct_pixels(framebuffer_width * framebuffer_height * 4);
            for (float y : {0.25f, 1.5f, 2.75f}) {
                if (result) break;
                std::vector<uint8_t> moving_commands;
                append_bytes(moving_commands, nkcanvas_transform_command{
                    {NKCANVAS_COMMAND_SET_TRANSFORM, NKCANVAS_COMMAND_VERSION, sizeof(nkcanvas_transform_command)},
                    {1.0f, 0.0f, 0.0f, 1.0f, 8.0f, y}});
                append_bytes(moving_commands, nkcanvas_draw_rect_command{
                    {NKCANVAS_COMMAND_DRAW_TEXT_LAYOUT, NKCANVAS_COMMAND_VERSION, sizeof(nkcanvas_draw_rect_command)},
                    wrapped_rows, 0, 0, 0, 0});
                nkcanvas_renderer_stats before{};
                if (nkcanvas_renderer_get_stats(renderer, &before) != NKCANVAS_OK ||
                    nkcanvas_display_list_submit(text_list, moving_commands.data(), moving_commands.size()) != NKCANVAS_OK ||
                    nkui_layout_session_render_frame(renderer, session, surface, &moving_info, 0) != NKCANVAS_OK ||
                    nkcanvas_renderer_get_stats(renderer, &moving) != NKCANVAS_OK ||
                    moving.compositor.raster_cache.misses != before.compositor.raster_cache.misses) result = 61;
            }
            if (!result) {
                glReadPixels(0, 0, framebuffer_width, framebuffer_height, GL_RGBA, GL_UNSIGNED_BYTE, direct_pixels.data());
                if (nkui_layout_session_render_frame(renderer, session, surface, &moving_info, 0) != NKCANVAS_OK ||
                    nkcanvas_renderer_get_stats(renderer, &stationary) != NKCANVAS_OK ||
                    stationary.compositor.raster_cache.misses <= moving.compositor.raster_cache.misses) result = 62;
                std::vector<uint8_t> cached_pixels(direct_pixels.size());
                glReadPixels(0, 0, framebuffer_width, framebuffer_height, GL_RGBA, GL_UNSIGNED_BYTE, cached_pixels.data());
                if (cached_pixels != direct_pixels) {
                    int maximum_difference = 0; size_t changed = 0;
                    for (size_t index = 0; index < cached_pixels.size(); ++index) {
                        const int difference = std::abs(int(cached_pixels[index]) - int(direct_pixels[index]));
                        maximum_difference = std::max(maximum_difference, difference);
                        changed += difference != 0;
                    }
                    std::fprintf(stderr, "row cache pixel difference zoom=%g max=%d changed=%zu\n", zoom, maximum_difference, changed);
                    result = 63;
                }
                if (!result && (nkui_layout_session_render_frame(renderer, session, surface, &moving_info, 0) != NKCANVAS_OK ||
                    nkcanvas_renderer_get_stats(renderer, &cached) != NKCANVAS_OK ||
                    cached.compositor.raster_cache.misses != stationary.compositor.raster_cache.misses ||
                    cached.compositor.raster_cache.hits <= stationary.compositor.raster_cache.hits)) result = 64;
                // Binary-exact transforms preserve the subpixel phase under
                // whole-pixel movement. Decimal zoom can change it by an ulp;
                // a conservative cache miss there is valid.
                const bool exact_translation = zoom == 1.0f || zoom == 1.5f || zoom == 2.0f;
                std::vector<uint8_t> translated_commands;
                append_bytes(translated_commands, nkcanvas_transform_command{
                    {NKCANVAS_COMMAND_SET_TRANSFORM, NKCANVAS_COMMAND_VERSION, sizeof(nkcanvas_transform_command)},
                    {1.0f, 0.0f, 0.0f, 1.0f, 8.0f, 12.75f}});
                append_bytes(translated_commands, nkcanvas_draw_rect_command{
                    {NKCANVAS_COMMAND_DRAW_TEXT_LAYOUT, NKCANVAS_COMMAND_VERSION, sizeof(nkcanvas_draw_rect_command)},
                    wrapped_rows, 0, 0, 0, 0});
                nkcanvas_renderer_stats translated{};
                if (!result && (nkcanvas_display_list_submit(text_list, translated_commands.data(),
                        static_cast<uint32_t>(translated_commands.size())) != NKCANVAS_OK ||
                    nkui_layout_session_render_frame(renderer, session, surface, &moving_info, 0) != NKCANVAS_OK ||
                    nkcanvas_renderer_get_stats(renderer, &translated) != NKCANVAS_OK ||
                    (exact_translation && (translated.compositor.raster_cache.misses != cached.compositor.raster_cache.misses ||
                    translated.compositor.raster_cache.hits <= cached.compositor.raster_cache.hits)))) result = 65;
                if (!result) std::printf("PASS: moving/stationary row rendering at zoom=%g\n", zoom);
            }
        }
        if (std::getenv("NKUI_MOVING_ROWS_TEST_ONLY")) return result;
        const std::string restored_word(512, 'a');
        if (!result && (nkcanvas_text_layout_set_text(wrapped_rows, restored_word.c_str()) != NKCANVAS_OK ||
            nkcanvas_text_layout_set_color(wrapped_rows, {1, 1, 1, 1}) != NKCANVAS_OK ||
            nkui_layout_session_set_cache_policy(session, 2, NKUI_LAYOUT_CACHE_RASTER) != NKCANVAS_OK)) result = 61;
        if (!result) {
            std::vector<uint8_t> row_commands;
            append_bytes(row_commands,
                nkcanvas_transform_command{{NKCANVAS_COMMAND_SET_TRANSFORM, NKCANVAS_COMMAND_VERSION,
                                        sizeof(nkcanvas_transform_command)},
                                       {1.0f, 0.0f, 0.0f, 1.0f, 8.0f, 4.0f}});
            append_bytes(row_commands,
                nkcanvas_draw_rect_command{{NKCANVAS_COMMAND_DRAW_TEXT_LAYOUT, NKCANVAS_COMMAND_VERSION,
                                        sizeof(nkcanvas_draw_rect_command)},
                                       wrapped_rows, 0.0f, 0.0f, 0.0f, 0.0f});
            nkcanvas_renderer_stats before_rows{}, first_rows{}, repeated_rows{}, edited_rows{};
            if (nkcanvas_display_list_submit(text_list, row_commands.data(),
                                         static_cast<uint32_t>(row_commands.size())) != NKCANVAS_OK ||
                // First placement draws directly; the repeat can populate row textures.
                nkui_layout_session_render_frame(renderer, session, surface, &frame_info, 0) != NKCANVAS_OK ||
                nkcanvas_renderer_get_stats(renderer, &before_rows) != NKCANVAS_OK ||
                nkui_layout_session_render_frame(renderer, session, surface, &frame_info, 0) != NKCANVAS_OK ||
                nkcanvas_renderer_get_stats(renderer, &first_rows) != NKCANVAS_OK ||
                nkui_layout_session_render_frame(renderer, session, surface, &frame_info, 0) != NKCANVAS_OK ||
                nkcanvas_renderer_get_stats(renderer, &repeated_rows) != NKCANVAS_OK ||
                nkcanvas_text_layout_edit(wrapped_rows, 4, 5, "e") != NKCANVAS_OK ||
                nkui_layout_session_render_frame(renderer, session, surface, &frame_info, 0) != NKCANVAS_OK ||
                nkcanvas_renderer_get_stats(renderer, &edited_rows) != NKCANVAS_OK) {
                result = 48;
            } else {
                std::printf("wrapped row raster cache: first misses=%llu, repeat hits=%llu, edited hits=%llu misses=%llu\n",
                    static_cast<unsigned long long>(first_rows.compositor.raster_cache.misses - before_rows.compositor.raster_cache.misses),
                    static_cast<unsigned long long>(repeated_rows.compositor.raster_cache.hits - first_rows.compositor.raster_cache.hits),
                    static_cast<unsigned long long>(edited_rows.compositor.raster_cache.hits - repeated_rows.compositor.raster_cache.hits),
                    static_cast<unsigned long long>(edited_rows.compositor.raster_cache.misses - repeated_rows.compositor.raster_cache.misses));
                std::printf("wrapped row draws: first=%llu repeat=%llu edited=%llu\n",
                    static_cast<unsigned long long>(first_rows.gpu.draw_calls - before_rows.gpu.draw_calls),
                    static_cast<unsigned long long>(repeated_rows.gpu.draw_calls - first_rows.gpu.draw_calls),
                    static_cast<unsigned long long>(edited_rows.gpu.draw_calls - repeated_rows.gpu.draw_calls));
                if (edited_rows.gpu.draw_calls - repeated_rows.gpu.draw_calls >=
                        first_rows.gpu.draw_calls - before_rows.gpu.draw_calls ||
                    edited_rows.gpu.draw_calls - repeated_rows.gpu.draw_calls <=
                        repeated_rows.gpu.draw_calls - first_rows.gpu.draw_calls)
                    result = 49;
                if (first_rows.compositor.raster_cache.misses < before_rows.compositor.raster_cache.misses + 2 ||
                    repeated_rows.compositor.raster_cache.hits < first_rows.compositor.raster_cache.hits + 2 ||
                    edited_rows.compositor.raster_cache.hits < repeated_rows.compositor.raster_cache.hits + 2 ||
                    // The edited row draws directly until its content repeats;
                    // only the enclosing custom-node raster misses immediately.
                    edited_rows.compositor.raster_cache.misses != repeated_rows.compositor.raster_cache.misses + 1)
                    result = 48;
            }
            // Unicode forces a fresh native layout but unchanged rows must
            // retain their raster identity after glyph equivalence is checked.
            nkcanvas_renderer_stats unicode_rows{};
            if (!result && (nkcanvas_text_layout_edit(wrapped_rows, 4, 5, "é") != NKCANVAS_OK ||
                nkui_layout_session_render_frame(renderer, session, surface, &frame_info, 0) != NKCANVAS_OK ||
                nkcanvas_renderer_get_stats(renderer, &unicode_rows) != NKCANVAS_OK))
                result = 50;
            if (!result && (unicode_rows.compositor.raster_cache.hits < edited_rows.compositor.raster_cache.hits + 2 ||
                unicode_rows.compositor.raster_cache.misses != edited_rows.compositor.raster_cache.misses + 1)) {
                std::fprintf(stderr, "Unicode row edit rebuilt unchanged rasters\n");
                result = 51;
            }
            // Admit the edited row once it stops changing, then verify that
            // insertion/deletion reuses those publications at new line indices.
            if (!result && (nkui_layout_session_render_frame(renderer, session, surface, &frame_info, 0) != NKCANVAS_OK ||
                nkui_layout_session_render_frame(renderer, session, surface, &frame_info, 0) != NKCANVAS_OK ||
                nkcanvas_renderer_get_stats(renderer, &unicode_rows) != NKCANVAS_OK)) result = 51;
            std::vector<uint8_t> original_pixels(framebuffer_width * framebuffer_height * 4);
            if (!result)
                glReadPixels(0, 0, framebuffer_width, framebuffer_height, GL_RGBA,
                             GL_UNSIGNED_BYTE, original_pixels.data());
            nkcanvas_renderer_stats moved_rows{}, restored_rows{};
            if (!result && (nkcanvas_text_layout_edit(wrapped_rows, 0, 0, "\n") != NKCANVAS_OK ||
                nkui_layout_session_render_frame(renderer, session, surface, &frame_info, 0) != NKCANVAS_OK ||
                nkcanvas_renderer_get_stats(renderer, &moved_rows) != NKCANVAS_OK))
                result = 52;
            // The inserted row is blank and has no glyph texture. Only the
            // enclosing custom-node raster misses; moved text rows must hit.
            if (!result && (moved_rows.compositor.raster_cache.hits < unicode_rows.compositor.raster_cache.hits + 2 ||
                moved_rows.compositor.raster_cache.misses != unicode_rows.compositor.raster_cache.misses + 1)) {
                std::fprintf(stderr, "Newline insertion discarded moved row rasters\n");
                result = 53;
            }
            if (!result) {
                std::vector<uint8_t> moved_pixels(original_pixels.size());
                glReadPixels(0, 0, framebuffer_width, framebuffer_height, GL_RGBA,
                             GL_UNSIGNED_BYTE, moved_pixels.data());
                // The second original row moves down by the explicit line height.
                for (int y = 28; y < 52; ++y)
                    for (int x = 8; x < 148; ++x)
                        for (int channel = 0; channel < 4; ++channel) {
                            const auto old_pixel = ((framebuffer_height - y - 1) *
                                                    framebuffer_width + x) * 4 + channel;
                            const auto new_pixel = ((framebuffer_height - y - 25) *
                                                    framebuffer_width + x) * 4 + channel;
                            if (original_pixels[old_pixel] != moved_pixels[new_pixel])
                                result = 57;
                        }
            }
            if (!result && (nkcanvas_text_layout_edit(wrapped_rows, 0, 1, "") != NKCANVAS_OK ||
                nkui_layout_session_render_frame(renderer, session, surface, &frame_info, 0) != NKCANVAS_OK ||
                nkcanvas_renderer_get_stats(renderer, &restored_rows) != NKCANVAS_OK))
                result = 54;
            if (!result && (restored_rows.compositor.raster_cache.hits < moved_rows.compositor.raster_cache.hits + 2 ||
                restored_rows.compositor.raster_cache.misses != moved_rows.compositor.raster_cache.misses + 1))
                result = 55;
            if (!result) {
                std::vector<uint8_t> restored_pixels(original_pixels.size());
                glReadPixels(0, 0, framebuffer_width, framebuffer_height, GL_RGBA,
                             GL_UNSIGNED_BYTE, restored_pixels.data());
                if (restored_pixels != original_pixels)
                    result = 56;
            }
            if (!result)
                std::printf("moved row raster cache: inserted hits=%llu misses=%llu; deleted hits=%llu misses=%llu\n",
                    static_cast<unsigned long long>(moved_rows.compositor.raster_cache.hits - unicode_rows.compositor.raster_cache.hits),
                    static_cast<unsigned long long>(moved_rows.compositor.raster_cache.misses - unicode_rows.compositor.raster_cache.misses),
                    static_cast<unsigned long long>(restored_rows.compositor.raster_cache.hits - moved_rows.compositor.raster_cache.hits),
                    static_cast<unsigned long long>(restored_rows.compositor.raster_cache.misses - moved_rows.compositor.raster_cache.misses));


        }
        // Cached row origins use layout coordinates even when raster density changes.
        // Read back separated glyph rows to catch double zoom and disappearing rows.
        if (!result && (nkcanvas_text_layout_set_text(wrapped_rows, "Hg\nHg\nHg\nHg") != NKCANVAS_OK ||
            nkcanvas_text_layout_set_color(wrapped_rows, {0.0f, 0.0f, 0.85f, 1.0f}) != NKCANVAS_OK))
            result = 57;
        for (float zoom : {1.5f, 2.0f}) {
            for (float scroll : {0.0f, 24.0f}) {
                if (result) break;
                std::vector<uint8_t> zoom_commands;
                append_bytes(zoom_commands, nkcanvas_transform_command{
                    {NKCANVAS_COMMAND_SET_TRANSFORM, NKCANVAS_COMMAND_VERSION, sizeof(nkcanvas_transform_command)},
                    {1.0f, 0.0f, 0.0f, 1.0f, 8.0f, 4.0f - scroll}});
                append_bytes(zoom_commands, nkcanvas_draw_rect_command{
                    {NKCANVAS_COMMAND_DRAW_TEXT_LAYOUT, NKCANVAS_COMMAND_VERSION, sizeof(nkcanvas_draw_rect_command)},
                    wrapped_rows, 0.0f, 0.0f, 0.0f, 0.0f});
                const nkcanvas_frame_info zoom_info{sizeof(zoom_info), framebuffer_width / zoom,
                    framebuffer_height / zoom, framebuffer_width, framebuffer_height, zoom};
                if (nkcanvas_display_list_submit(text_list, zoom_commands.data(),
                    static_cast<uint32_t>(zoom_commands.size())) != NKCANVAS_OK ||
                    nkui_layout_session_render_frame(renderer, session, surface, &zoom_info, 0) != NKCANVAS_OK) {
                    result = 58;
                    break;
                }
                std::vector<uint8_t> pixels(framebuffer_width * framebuffer_height * 4);
                glReadPixels(0, 0, framebuffer_width, framebuffer_height, GL_RGBA, GL_UNSIGNED_BYTE, pixels.data());
                std::vector<int> starts;
                int band_start = -1;
                // transaction() places the custom node at y=20 with height=64.
                // Compare complete glyph bands from the top: clipped bands
                // have truncated bounds and cannot establish row spacing.
                const int clip_top = static_cast<int>(std::ceil(20.0f * zoom));
                const int clip_bottom = static_cast<int>(std::floor(84.0f * zoom));
                for (int y = 0; y <= framebuffer_height; ++y) {
                    bool ink = false;
                    for (int x = 0; y < framebuffer_height && x < framebuffer_width; ++x) {
                        const auto *rgba = &pixels[((framebuffer_height - y - 1) * framebuffer_width + x) * 4];
                        ink = ink || (rgba[2] > 150 && rgba[0] < 80 && rgba[1] < 80);
                    }
                    if (ink && band_start < 0) band_start = y;
                    if (!ink && band_start >= 0) {
                        if (band_start > clip_top && y < clip_bottom) starts.push_back(band_start);
                        band_start = -1;
                    }
                }
                if (starts.size() < 2 || starts.size() > 4) result = 59;
                for (size_t row = 1; row < starts.size(); ++row)
                    if (std::abs((starts[row] - starts[row - 1]) - 24.0f * zoom) > 1.0f) result = 60;
                if (result) std::fprintf(stderr, "zoom row regression: zoom=%.1f scroll=%.1f rows=%zu code=%d\n",
                    zoom, scroll, starts.size(), result);
            }
        }
        // Custom-paint text sharing the session's font collection can expand the shared
        // glyph atlas page during custom plan preparation after the layout pass was compiled.
        // The session must recompile its layout text against the expanded atlas generation.
        if (!result) {
            nkcanvas_resource shared_fonts{};
            nkui_layout_session shared_session{};
            nkcanvas_display_list expand_list{};
            std::vector<nkcanvas_resource> expand_layouts;
            if (nkcanvas_font_collection_create(&shared_fonts) != NKCANVAS_OK ||
                nkcanvas_font_collection_add(shared_fonts, NKUI_TEST_FONT_PATH,
                                             NKCANVAS_FONT_FAMILY_DEFAULT) != NKCANVAS_OK ||
                nkui_layout_session_create(&shared_session) != NKCANVAS_OK ||
                nkui_layout_session_set_font_collection(shared_session, shared_fonts) != NKCANVAS_OK ||
                nkcanvas_display_list_create(&expand_list) != NKCANVAS_OK) {
                result = 62;
            }
            static constexpr char kExpandGlyphs[] =
                "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789!@#$%^&*()-_=+[]{}|;:',.<>?/";
            std::vector<uint8_t> expand_commands;
            for (const float size : {20.0f, 24.0f, 28.0f, 32.0f}) {
                if (result) break;
                nkcanvas_resource layout_res{};
                if (nkcanvas_text_layout_create(shared_fonts, kExpandGlyphs, 2000.0f, size,
                                                &layout_res) != NKCANVAS_OK) {
                    result = 63;
                    break;
                }
                expand_layouts.push_back(layout_res);
                append_bytes(expand_commands, nkcanvas_draw_rect_command{
                    {NKCANVAS_COMMAND_DRAW_TEXT_LAYOUT, NKCANVAS_COMMAND_VERSION,
                     sizeof(nkcanvas_draw_rect_command)},
                    layout_res, 0.0f, 0.0f, 0.0f, 0.0f});
            }
            auto shared_tree = transaction(width, height);
            shared_tree.nodes[1].visual_kind = NKUI_LAYOUT_VISUAL_CUSTOM;
            nkui_layout_session_stats shared_stats{};
            if (!result && (nkcanvas_display_list_submit(expand_list, expand_commands.data(),
                                static_cast<uint32_t>(expand_commands.size())) != NKCANVAS_OK ||
                            fixture::submit_published(shared_session, shared_tree, &frame) != NKCANVAS_OK ||
                            nkui_layout_session_set_custom_paint(shared_session, 2, expand_list) != NKCANVAS_OK ||
                            nkui_layout_session_render_frame(renderer, shared_session, surface,
                                                             &frame_info, 0) != NKCANVAS_OK ||
                            nkui_layout_session_get_stats(shared_session, &shared_stats) != NKCANVAS_OK ||
                            shared_stats.render_plan_compiles != 1)) {
                std::fprintf(stderr, "shared glyph atlas expansion during custom paint failed (compiles=%llu)\n",
                             static_cast<unsigned long long>(shared_stats.render_plan_compiles));
                result = 64;
            }
            for (const auto layout_res : expand_layouts)
                nkcanvas_resource_destroy(layout_res);
            if (expand_list.id) nkcanvas_display_list_destroy(expand_list);
            if (shared_session.id) nkui_layout_session_destroy(shared_session);
            if (shared_fonts.id) nkcanvas_resource_destroy(shared_fonts);
        }
        if (wrapped_rows.id)
            nkcanvas_resource_destroy(wrapped_rows);
        nkui_layout_session_clear_custom_paints(session);
        nkcanvas_display_list_destroy(text_list);
        nkcanvas_resource_destroy(text_layout);
        nkcanvas_display_list_destroy(custom_list);
        nkcanvas_resource_destroy(custom_path);
        nkcanvas_resource_destroy(custom_paint);
    }

    if (!result) {
        // Keep one retained border open while the host changes its render scale.
        // Isolating it exercises the same content/composite path as tooltips.
        nkcanvas_display_list border_list{}, composite_list{};
        nkcanvas_display_list_create(&border_list);
        nkcanvas_display_list_create(&composite_list);
        std::vector<uint8_t> border_commands, composite_commands;
        append_bytes(border_commands, nkcanvas_draw_rect_border_command{
            {NKCANVAS_COMMAND_DRAW_RECT_BORDER, NKCANVAS_COMMAND_VERSION,
             sizeof(nkcanvas_draw_rect_border_command)},
            0, 0, 50.4f, 32.6f, 0, {1, 1, 1, 1}});
        nkcanvas_layer_command layer{};
        layer.header = {NKCANVAS_COMMAND_BEGIN_LAYER, NKCANVAS_LAYER_COMMAND_VERSION, sizeof(layer) + sizeof(nkcanvas_effect_op_command)};
        layer.opacity = 0.99f;
        layer.composite_mode = NKCANVAS_COMPOSITE_SOURCE_OVER;
        layer.width = 50.4f;
        layer.height = 32.6f;
        layer.flags = NKCANVAS_LAYER_ISOLATED | NKCANVAS_LAYER_HAS_BOUNDS;
        layer.foreground_count = 1;
        nkcanvas_effect_op_command shadow{};
        shadow.kind = NKCANVAS_EFFECT_DROP_SHADOW;
        shadow.color_matrix[0] = 3;
        shadow.color_matrix[3] = 2;
        shadow.color_matrix[7] = 0.25f;
        append_bytes(composite_commands, layer);
        append_bytes(composite_commands, shadow);
        append_bytes(composite_commands, nkcanvas_command_header{
            NKCANVAS_COMMAND_END_LAYER, NKCANVAS_COMMAND_VERSION, sizeof(nkcanvas_command_header)});
        if (nkcanvas_display_list_submit(border_list, border_commands.data(), border_commands.size()) != NKCANVAS_OK ||
            nkcanvas_display_list_submit(composite_list, composite_commands.data(), composite_commands.size()) != NKCANVAS_OK)
            result = 90;
        for (float zoom : {1.0f, 1.1f, 1.2f, 1.25f, 1.4f, 1.5f, 1.75f, 2.0f, 2.25f, 0.9f, 1.0f}) {
            if (result) break;
            auto tree = transaction(framebuffer_width / zoom, framebuffer_height / zoom);
            auto &node = tree.nodes[1];
            node.visual_kind = NKUI_LAYOUT_VISUAL_CUSTOM;
            fixture::place(node, 0.0f, 0.0f, 50.4f, 32.6f);
            node.transform.tx = 8.2f;
            node.transform.ty = 8.3f;
            tree.nodes[2].flags = 0;
            const nkui_layout_frame_input input{sizeof(input), framebuffer_width / zoom,
                                                framebuffer_height / zoom, 0};
            const nkcanvas_frame_info info{sizeof(info), framebuffer_width / zoom, framebuffer_height / zoom,
                                       framebuffer_width, framebuffer_height, zoom};
            const auto submitted = fixture::submit_published(session, tree, &input);
            const auto painted = nkui_layout_session_set_custom_paint(session, 2, border_list);
            const auto composited = nkui_layout_session_set_custom_paint_composite(session, 2, composite_list);
            const auto rendered = nkui_layout_session_render_frame(renderer, session, surface, &info, 0);
            if (submitted != NKCANVAS_OK || painted != NKCANVAS_OK || composited != NKCANVAS_OK || rendered != NKCANVAS_OK) {
                std::fprintf(stderr, "border zoom frame failed: %.2f submit=%d paint=%d composite=%d render=%d\n",
                             zoom, submitted, painted, composited, rendered);
                result = 90;
                break;
            }
            std::vector<uint8_t> pixels(framebuffer_width * framebuffer_height * 4);
            glReadPixels(0, 0, framebuffer_width, framebuffer_height, GL_RGBA, GL_UNSIGNED_BYTE, pixels.data());
            const auto ink = [&](int x, int y) {
                return pixels[((framebuffer_height - 1 - y) * framebuffer_width + x) * 4] > 200;
            };
            const int cx = static_cast<int>((8.2f + 25.2f) * zoom);
            const int cy = static_cast<int>((8.3f + 16.3f) * zoom);
            int left = 0, right = 0, top = 0, bottom = 0;
            for (int x = 0; x < framebuffer_width; ++x)
                if (ink(x, cy)) (x < cx ? left : right)++;
            for (int y = 0; y < framebuffer_height; ++y)
                if (ink(cx, y)) (y < cy ? top : bottom)++;
            if (left != 1 || right != 1 || top != 1 || bottom != 1) {
                std::fprintf(stderr, "retained border sides differ at zoom %.2f: %d %d %d %d\n",
                             zoom, left, right, top, bottom);
                result = 91;
            }
        }
        nkui_layout_session_clear_custom_paints(session);
        nkui_layout_session_clear_custom_paint_composite(session, 2);
        nkcanvas_display_list_destroy(composite_list);
        nkcanvas_display_list_destroy(border_list);
    }

    if (nkui_layout_session_destroy(session) != NKCANVAS_OK ||
        nkui_layout_session_destroy(session) != NKCANVAS_ERROR_INVALID_HANDLE)
        result = 17;
    nkcanvas_display_list_destroy(list);
    nkcanvas_renderer_destroy(renderer);
    nkcanvas_resource_destroy(fonts);
    if (!result)
        std::printf("PASS: layout-session render path renders primitives, scales, and custom "
                    "paints\n");
    if (!result) result = run_text_run_tests(surface, framebuffer_width, framebuffer_height);
    return result;
}

static int run_composite_test(nk_window window, nk_surface surface, int width, int height,
                              bool fail_ui_step) {
    nkgpu_renderer gpu{};
    nkgpu_batch batch{};
    nkcanvas_renderer ui{};
    nkui_layout_session session{};
    nk_surface_frame frame = NK_INVALID_HANDLE;
    nk_surface_frame_step steps[2]{};
    const int queued = with_surface_frame(window, surface, width, height,
        [&](int framebuffer_width, int framebuffer_height) {
            if (nkgpu_renderer_create(surface, &gpu) != NKGPU_OK ||
                nkgpu_batch_begin(gpu, &batch) != NKGPU_OK ||
                nkcanvas_renderer_create(&ui) != NKCANVAS_OK ||
                nkui_layout_session_create(&session) != NKCANVAS_OK)
                return 110;
            nkgpu_batch_pass pass{};
            pass.struct_size = sizeof(pass);
            pass.kind = NKGPU_BATCH_PASS_WINDOW;
            pass.clear = 1;
            pass.width = framebuffer_width;
            pass.height = framebuffer_height;
            if (nkgpu_batch_append_pass(batch, &pass) != NKGPU_OK ||
                nkgpu_batch_seal(batch) != NKGPU_OK ||
                nkgpu_frame_step_batch(gpu, batch, &steps[0]) != NKGPU_OK)
                return 111;
            nk_surface_frame_target target{};
            target.struct_size = sizeof(target);
            if (nk_surface_acquire_frame(surface, &frame, &target) != NK_OK)
                return 112;
            const float scale = float(framebuffer_width) / width;
            const nkui_layout_frame_input layout{sizeof(layout), float(width), float(height), 0.0f};
            const nkcanvas_frame_info info{sizeof(info), layout.width, layout.height,
                                       framebuffer_width, framebuffer_height, scale};
            auto tree = transaction(layout.width, layout.height);
            // The composite test needs only boxes and can run without loading fonts.
            tree.nodes.resize(2);
            tree.text.clear();
            if (fixture::submit_published(session, tree, &layout) != NKCANVAS_OK ||
                nkui_frame_step_layout(ui, session, frame, &info, 1, &steps[1]) != NKCANVAS_OK)
                return 113;
            if (fail_ui_step) {
                if (nk_surface_cancel_frame(frame) != NK_OK)
                    return 117;
                frame = NK_INVALID_HANDLE;
                if (nk_surface_acquire_frame(surface, &frame, &target) != NK_OK)
                    return 117;
            }
            if (nk_surface_frame_submit(frame, steps, 2) != NK_OK)
                return 114;
            return 0;
        });
    if (queued) {
        for (auto step : steps)
            if (step != NK_INVALID_HANDLE)
                nk_surface_frame_step_destroy(step);
        if (frame != NK_INVALID_HANDLE)
            nk_surface_cancel_frame(frame);
    }
    int result = queued;
    if (!result) {
        result = 115;
        const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(10);
        while (std::chrono::steady_clock::now() < deadline) {
            nk_event event{};
            event.struct_size = sizeof(event);
            if (nk_poll_event(&event) != NK_OK)
                break;
            if (event.kind == NK_EVENT_SURFACE_FRAME_COMPLETE && event.request_id == frame) {
                const auto expected = fail_ui_step ? NK_ERROR_INVALID_ARGUMENT : NK_OK;
                result = event.source == surface && event.result == expected ? 0 : 116;
                if (result)
                    std::fprintf(stderr, "Composite frame failed with NativeKit result %d\n", event.result);
                nk_event_release(&event);
                break;
            }
            const bool idle = event.kind == NK_EVENT_NONE;
            nk_event_release(&event);
            if (idle)
                nk_wait_events_timeout(.01);
        }
    }
    if (session.id)
        nkui_layout_session_destroy(session);
    if (ui.id)
        nkcanvas_renderer_destroy(ui);
    if (batch.id)
        nkgpu_batch_destroy(batch);
    if (gpu.id)
        nkgpu_renderer_destroy(gpu);
    if (!result)
        std::puts(fail_ui_step ? "PASS: a failed render step cancelled its frame"
                              : "PASS: sealed GPU and UI work completed in one surface frame");
    return result;
}

int main(int argc, char **argv) {
    nk_init_options init{};
    init.struct_size = sizeof(init);
    init.api_version = NK_API_VERSION;
    /* These cases draw on the init thread, outside the frame path: GTK's UI thread. Elsewhere frames
       render on the backend's own thread. */
#if defined(__linux__) && !defined(__ANDROID__)
    init.render_thread = NK_RENDER_THREAD_UI;
#endif
    if (nk_init(&init) != NK_OK) {
        std::fprintf(stderr, "nk_init failed\n");
        return 1;
    }

    constexpr int width = 256;
    constexpr int height = 192;
    nk_window_options window_options{};
    window_options.struct_size = sizeof(window_options);
    window_options.width = width;
    window_options.height = height;
    window_options.title = "NativeKit layout session render";
    nk_window window = 0;
    if (nk_window_create(&window_options, &window) != NK_OK) {
        std::fprintf(stderr, "window create failed\n");
        return 2;
    }

    nk_surface_options surface_options{};
    surface_options.struct_size = sizeof(surface_options);
    surface_options.api = nkgpu_default_graphics_api();
    surface_options.flags = NK_SURFACE_STENCIL;
    if (surface_options.api == NK_GRAPHICS_OPENGL)
        surface_options.flags |= NK_SURFACE_FORWARD_COMPATIBLE;
    surface_options.major_version = 3;
    if (surface_options.api == NK_GRAPHICS_OPENGL)
        surface_options.minor_version = 3;
    surface_options.width = width;
    surface_options.height = height;
    nk_surface surface = 0;
    if (nk_surface_create(window, &surface_options, &surface) != NK_OK) {
        std::fprintf(stderr, "surface create failed\n");
        return 3;
    }

    const bool composite = argc == 2 && std::strcmp(argv[1], "--composite-only") == 0;
    const bool kept = std::getenv("NKUI_KEPT_DRAW_TEST_ONLY") != nullptr;
    int result = kept ? with_surface_frame(window, surface, width, height,
        [&](int framebuffer_width, int framebuffer_height) {
            return run_kept_draw_tests(surface, framebuffer_width, framebuffer_height);
        }) : composite ? run_composite_test(window, surface, width, height, false) :
        with_surface_frame(window, surface, width, height,
        [&](int framebuffer_width, int framebuffer_height) {
            return run_session_tests(surface, framebuffer_width, framebuffer_height);
        });
    if (composite && !result)
        result = run_composite_test(window, surface, width, height, true);
    nk_surface_destroy(surface);
    nk_window_destroy(window);
    nk_shutdown();
    return result;
}
