#include "nativekit.h"
#include "nativekit_graphics.h"
#include "nativekit_gpu.h"
#include "nativekit_time.h"
#include "nativekit_ui.h"
#include "nativekit_ui_layout.h"
#include "scene_record.h"
#include "nativekit_window.h"
#include "adapter_internal.h"
#include "core/executor.hpp"
#include "core/frame_backend.hpp"
#include "core/graphics_image_registry.h"
#include "testing.h"

#include <chrono>
#include <condition_variable>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

#if defined(_WIN32)
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <d3d11.h>
#include <wrl/client.h>
#endif

namespace {

/* Where every runtime the test starts renders (main's --render-thread=ui). */
nk_render_thread chosen_render_thread = NK_RENDER_THREAD_DEFAULT;

bool check(bool result, const char *operation) {
    if (result)
        return true;
    std::fprintf(stderr, "backend renderer smoke: %s failed: %s\n", operation, nk_last_error());
    return false;
}

bool acquire_surface_frame(nk_window window, nk_surface surface, int32_t &width, int32_t &height,
                           nk_surface_frame_target &target) {
    if (!check(nk_window_activate(window) == NK_OK, "nk_window_activate"))
        return false;
    for (int attempt = 0; attempt < 500; ++attempt) {
        nk_event event{};
        event.struct_size = sizeof(event);
        if (!check(nk_poll_event(&event) == NK_OK, "nk_poll_event"))
            return false;
        nk_event_release(&event);

        const nk_result current = nk_surface_make_current(surface);
        if (current == NK_OK) {
            if (!check(nk_surface_get_framebuffer_size(surface, &width, &height) == NK_OK,
                       "nk_surface_get_framebuffer_size"))
                return false;
            target.struct_size = sizeof(target);
            if (!check(nk_surface_get_frame_target(surface, &target) == NK_OK,
                       "nk_surface_get_frame_target"))
                return false;
            if (width > 0 && height > 0 && target.width == width && target.height == height)
                return true;
        } else if (current != NK_ERROR_INVALID_REQUEST) {
            return check(false, "nk_surface_make_current");
        }
        if (!check(nk_wait_events_timeout(0.01) == NK_OK, "nk_wait_events_timeout"))
            return false;
    }
    std::fprintf(stderr, "backend renderer smoke: surface frame did not become available\n");
    return false;
}

struct RenderTask {
    using Function = void (*)(RenderTask &) noexcept;

    std::mutex mutex;
    std::condition_variable condition;
    Function function = nullptr;
    bool complete = false;
    bool success = false;
    nk_surface surface = NK_INVALID_HANDLE;
    nk_surface_frame_target target{};
    nkgpu_renderer producer{};
    nkgpu_image image_resource{};
    nk_graphics_image image{};
    void *payload = nullptr;
};

struct BlockingRenderTask {
    std::mutex mutex;
    std::condition_variable condition;
    bool entered = false;
    bool release = false;
    bool complete = false;
};

void NK_CALL run_blocking_render_task(void *data) {
    auto &task = *static_cast<BlockingRenderTask *>(data);
    std::unique_lock lock(task.mutex);
    task.entered = true;
    task.condition.notify_one();
    task.condition.wait(lock, [&task] { return task.release; });
    task.complete = true;
    task.condition.notify_one();
}

bool start_blocking_render_task(BlockingRenderTask &task) {
    if (!check(nk::core::dispatch_to_render(&run_blocking_render_task, &task, nullptr,
                                            sizeof(task)) == NK_OK,
               "dispatch blocking render task"))
        return false;
    std::unique_lock lock(task.mutex);
    if (!task.condition.wait_for(lock, std::chrono::seconds(5), [&task] { return task.entered; })) {
        std::fprintf(stderr, "backend renderer smoke: blocking render task did not start\n");
        return false;
    }
    return true;
}

/* A GL surface of `window` on the graphics device of `shared`, with the options nkgpu_surface_create gives a GL
   surface. */
bool create_shared_gl_surface(nk_window window, nk_graphics_api api, int32_t width, int32_t height,
                              nk_surface shared, nk_surface *out) {
    nk_surface_options options{};
    options.struct_size = sizeof(options);
    options.flags = api == NK_GRAPHICS_OPENGL ? NK_SURFACE_FORWARD_COMPATIBLE : 0;
    options.api = api;
    options.major_version = 3;
    options.minor_version = api == NK_GRAPHICS_OPENGL ? 3 : 0;
    options.width = width;
    options.height = height;
    options.share_surface = shared;
    return nk_surface_create(window, &options, out) == NK_OK;
}

bool wait_surface_ready(nk_window window, nk_surface surface, int32_t &width, int32_t &height,
                        nk_surface_frame_target &target) {
    if (!check(nk_window_activate(window) == NK_OK, "activate scheduler stress window"))
        return false;
    const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(5);
    while (std::chrono::steady_clock::now() < deadline) {
        nk_event event{};
        event.struct_size = sizeof(event);
        if (!check(nk_poll_event(&event) == NK_OK, "poll scheduler stress event"))
            return false;
        nk_event_release(&event);
        if (nk_surface_make_current(surface) == NK_OK &&
            nk_surface_get_framebuffer_size(surface, &width, &height) == NK_OK && width > 0 &&
            height > 0) {
            target.struct_size = sizeof(target);
            if (nk_surface_get_frame_target(surface, &target) == NK_OK && target.width == width &&
                target.height == height)
                return true;
        }
        std::this_thread::sleep_for(std::chrono::milliseconds(1));
    }
    std::fprintf(stderr, "backend renderer smoke: scheduler stress surface did not become ready\n");
    return false;
}

void NK_CALL run_render_task(void *data) {
    auto &task = *static_cast<RenderTask *>(data);
    if (!nk_executor_is_current(NK_EXECUTOR_RENDER)) {
        std::lock_guard lock(task.mutex);
        task.complete = true;
        task.condition.notify_one();
        return;
    }
    task.function(task);
    {
        std::lock_guard lock(task.mutex);
        task.complete = true;
    }
    task.condition.notify_one();
}

bool dispatch_render_task(RenderTask &task) {
    if (!nk::core::render_executor_physical()) {
        task.function(task);
        return task.success;
    }
    if (!check(nk::core::dispatch_to_render(&run_render_task, &task, nullptr, sizeof(task)) ==
                   NK_OK,
               "dispatch render task"))
        return false;
    std::unique_lock lock(task.mutex);
    if (!task.condition.wait_for(lock, std::chrono::seconds(5),
                                 [&task] { return task.complete; })) {
        std::fprintf(stderr, "backend renderer smoke: render task timed out\n");
        task.condition.wait(lock, [&task] { return task.complete; });
    }
    return task.success;
}

#if defined(_WIN32)
struct TextRowReadback {
    std::vector<Microsoft::WRL::ComPtr<ID3D11Texture2D>> sources;
    Microsoft::WRL::ComPtr<ID3D11Texture2D> staging;
    ID3D11DeviceContext *context = nullptr;
};

void prepare_text_row_readback(RenderTask &task) noexcept {
    auto &readback = *static_cast<TextRowReadback *>(task.payload);
    auto *swapchain = reinterpret_cast<IDXGISwapChain *>(task.target.native_present_target);
    auto *device = reinterpret_cast<ID3D11Device *>(task.target.native_device);
    readback.context = reinterpret_cast<ID3D11DeviceContext *>(task.target.native_context);
    DXGI_SWAP_CHAIN_DESC swapchain_desc{};
    if (FAILED(swapchain->GetDesc(&swapchain_desc)))
        return;
    // Submission can acquire a different buffer than PLATFORM's current one.
    // Keep the flip-sequential buffers alive and inspect the rendered one.
    for (UINT index = 0; index < swapchain_desc.BufferCount; ++index) {
        Microsoft::WRL::ComPtr<ID3D11Texture2D> source;
        if (FAILED(swapchain->GetBuffer(index, IID_PPV_ARGS(&source))))
            return;
        readback.sources.push_back(std::move(source));
    }
    D3D11_TEXTURE2D_DESC desc{};
    readback.sources.front()->GetDesc(&desc);
    desc.Usage = D3D11_USAGE_STAGING;
    desc.BindFlags = 0;
    desc.CPUAccessFlags = D3D11_CPU_ACCESS_READ;
    desc.MiscFlags = 0;
    task.success = SUCCEEDED(device->CreateTexture2D(&desc, nullptr, &readback.staging));
}

void compare_text_row_pixels(RenderTask &task) noexcept {
    auto &readback = *static_cast<TextRowReadback *>(task.payload);
    for (const auto &source : readback.sources) {
        readback.context->CopyResource(readback.staging.Get(), source.Get());
        D3D11_MAPPED_SUBRESOURCE mapped{};
        if (FAILED(readback.context->Map(readback.staging.Get(), 0, D3D11_MAP_READ, 0, &mapped)))
            return;
        int dark_pixels = 0, white_pixels = 0, different_pixels = 0;
        for (int y = 0; y < 48; ++y) {
            for (int x = 0; x < 200; ++x) {
                const auto *cached = static_cast<const uint8_t *>(mapped.pData) +
                                     (y + 8) * mapped.RowPitch + (x + 8) * 4;
                const auto *direct = static_cast<const uint8_t *>(mapped.pData) +
                                     (y + 80) * mapped.RowPitch + (x + 8) * 4;
                dark_pixels += cached[0] < 200 && cached[1] < 200 && cached[2] < 200;
                white_pixels += cached[0] == 255 && cached[1] == 255 && cached[2] == 255;
                bool different = false;
                for (int channel = 0; channel < 3; ++channel)
                    different |= std::abs(int(cached[channel]) - int(direct[channel])) > 2;
                different_pixels += different;
            }
        }
        readback.context->Unmap(readback.staging.Get(), 0);
        if (dark_pixels > 20 && white_pixels > 1000 && different_pixels == 0) {
            task.success = true;
            return;
        }
        std::fprintf(stderr, "cached text buffer pixels: dark=%d white=%d different=%d\n",
                     dark_pixels, white_pixels, different_pixels);
    }
}
#endif

bool check_cached_text_rows(nk_window window, nk_surface surface) {
    nkui_resource fonts{}, text{}, background{};
    nkui_resource direct_text[2]{};
    std::vector<nkui_resource> held_resources;
    nkui_display_list list{};
    nkui_layout_session session{};
    nkui_renderer renderer{};
    const bool success = [&]() {
        // Exercise real rendering above the former atlas namespace boundary.
        for (int index = 0; index < 4100; ++index) {
            nkui_resource held{};
            if (nkui_font_collection_create(&held) != NKUI_OK) return false;
            held_resources.push_back(held);
        }
        const nkui_text_style style{sizeof(style), NKUI_FONT_FAMILY_DEFAULT, 18.0f, 0.0f};
        const nkui_paragraph_style paragraph{sizeof(paragraph), 24.0f, NKUI_TEXT_WRAP_NONE,
                                              NKUI_TEXT_ALIGN_START, NKUI_TEXT_DIRECTION_AUTO};
        if (!check(nkui_font_collection_create(&fonts) == NKUI_OK &&
                       nkui_font_collection_add(fonts, NKUI_TEST_FONT_PATH,
                                                NKUI_FONT_FAMILY_DEFAULT) == NKUI_OK &&
                       nkui_text_layout_create_styled(fonts, "Cached editor row\nSecond row", 200.0f,
                                                       &style, &paragraph, &text) == NKUI_OK &&
                       nkui_text_layout_set_color(text, {0.12f, 0.16f, 0.21f, 1.0f}) == NKUI_OK &&
                       nkui_display_list_create(&list) == NKUI_OK &&
                       nkui_layout_session_create(&session) == NKUI_OK &&
                       nkui_renderer_create(&renderer) == NKUI_OK,
                   "cached text row resources"))
            return false;
        const char *reference_rows[] = {"Cached editor row", "Second row"};
        for (int row = 0; row < 2; ++row) {
            // Long unwrapped paragraphs use the existing direct glyph path.
            // Trailing spaces keep the visible glyphs identical to the cached row.
            const std::string reference = std::string(reference_rows[row]) + std::string(2049, ' ');
            if (nkui_text_layout_create_styled(fonts, reference.c_str(), 200.0f, &style, &paragraph,
                                                &direct_text[row]) != NKUI_OK ||
                nkui_text_layout_set_color(direct_text[row], {0.12f, 0.16f, 0.21f, 1.0f}) != NKUI_OK)
                return false;
        }
        const uint8_t white[] = {255, 255, 255, 255};
        if (nkui_image_create(1, 1, NKUI_IMAGE_RGBA8, white, sizeof(white), &background) != NKUI_OK)
            return false;
        nkui_draw_rect_command fill{};
        fill.header = {NKUI_COMMAND_DRAW_IMAGE, NKUI_COMMAND_VERSION, sizeof(fill)};
        fill.resource = background;
        fill.width = 240.0f;
        fill.height = 160.0f;
        nkui_draw_rect_command draw{};
        draw.header = {NKUI_COMMAND_DRAW_TEXT_LAYOUT, NKUI_COMMAND_VERSION, sizeof(draw)};
        draw.resource = text;
        draw.x = 8.0f;
        draw.y = 8.0f;
        std::vector<uint8_t> commands;
        const auto append = [&](const auto &command) {
            const auto *bytes = reinterpret_cast<const uint8_t *>(&command);
            commands.insert(commands.end(), bytes, bytes + sizeof(command));
        };
        append(fill);
        append(draw);
        for (int row = 0; row < 2; ++row) {
            draw.resource = direct_text[row];
            draw.y = 80.0f + row * 24.0f;
            append(draw);
        }
        if (!check(nkui_display_list_submit(list, commands.data(),
                                            static_cast<uint32_t>(commands.size())) == NKUI_OK,
                   "cached text custom paint"))
            return false;
        std::vector<uint8_t> transaction(NKUI_LAYOUT_TRANSACTION_HEADER_BYTES +
                                         NKUI_LAYOUT_NODE_RECORD_BYTES);
        const auto write = [&](size_t offset, const auto &value) {
            std::memcpy(transaction.data() + offset, &value, sizeof(value));
        };
        write(0, uint32_t{NKUI_LAYOUT_TRANSACTION_VERSION});
        write(4, uint32_t{1});
        write(8, uint32_t{NKUI_LAYOUT_NODE_RECORD_BYTES});
        write(12, static_cast<uint32_t>(transaction.size()));
        const size_t node = NKUI_LAYOUT_TRANSACTION_HEADER_BYTES;
        write(node + NKUI_LAYOUT_NODE_ID_OFFSET, uint32_t{1});
        write(node + NKUI_LAYOUT_NODE_PARENT_OFFSET, int32_t{-1});
        write(node + NKUI_LAYOUT_NODE_VISUAL_KIND_OFFSET, uint32_t{NKUI_LAYOUT_VISUAL_CUSTOM});
        write(node + NKUI_LAYOUT_NODE_FLAGS_OFFSET, uint32_t{NKUI_LAYOUT_NODE_VISIBLE});
        write(node + NKUI_LAYOUT_NODE_TRANSFORM_A_OFFSET, 1.0f);
        write(node + NKUI_LAYOUT_NODE_TRANSFORM_D_OFFSET, 1.0f);
        write(node + NKUI_LAYOUT_NODE_FONT_SIZE_OFFSET, 18.0f);
        write(node + NKUI_LAYOUT_NODE_TEXT_OFFSET_OFFSET, static_cast<uint32_t>(transaction.size()));
        fixture::place(transaction.data() + node, 0.0f, 0.0f, 240.0f, 160.0f);
        const nkui_layout_frame_input layout_frame{sizeof(layout_frame), 256.0f, 192.0f, 0.0f};
        if (!check(fixture::submit_published(session, transaction.data(),
                                              static_cast<uint32_t>(transaction.size()),
                                              &layout_frame) == NKUI_OK &&
                       nkui_layout_session_set_custom_paint(session, 1, list) == NKUI_OK,
                   "cached text layout submission"))
            return false;
        // The first frame establishes placement, the second builds stable
        // row rasters, and the third reuses them. Moving rows stay direct.
        nkui_renderer_stats stats[3]{};
        for (int repeat = 0; repeat < 3; ++repeat) {
            int32_t width = 0, height = 0;
            nk_surface_frame_target target{};
            if (!acquire_surface_frame(window, surface, width, height, target))
                return false;
#if defined(_WIN32)
            TextRowReadback readback;
            if (target.api == NK_GRAPHICS_D3D11) {
                RenderTask prepare{};
                prepare.target = target;
                prepare.payload = &readback;
                prepare.function = &prepare_text_row_readback;
                if (!dispatch_render_task(prepare))
                    return false;
            }
#endif
            const nkui_frame_info frame{sizeof(frame), static_cast<float>(width),
                                        static_cast<float>(height), width, height, 1.0f};
            if (!check(nkui_layout_session_render_frame(renderer, session, surface, &frame, 0) ==
                           NKUI_OK,
                       "cached text render"))
                return false;
            RenderTask barrier{};
            barrier.function = [](RenderTask &task) noexcept { task.success = true; };
            if (!dispatch_render_task(barrier) ||
                !check(nkui_renderer_get_stats(renderer, &stats[repeat]) == NKUI_OK &&
                           stats[repeat].render_submission_failures == 0 &&
                           stats[repeat].gpu_frames >= static_cast<uint64_t>(repeat + 1),
                       "cached text GPU execution"))
                return false;
#if defined(_WIN32)
            if (target.api == NK_GRAPHICS_D3D11) {
                RenderTask compare{};
                compare.payload = &readback;
                compare.function = &compare_text_row_pixels;
                if (!dispatch_render_task(compare))
                    return false;
            }
#endif
            if (!nk::core::render_executor_physical() && nk_surface_present(surface) != NK_OK)
                return false;
        }
        if (!check(stats[0].raster_cache_misses == 0 &&
                         stats[1].raster_cache_misses >= 2 &&
                         stats[2].raster_cache_misses == stats[1].raster_cache_misses &&
                         stats[2].raster_cache_hits >= stats[1].raster_cache_hits + 2,
                     "cached text row reuse")) return false;
        if (!check(stats[2].atlas_pages > 0, "text created cached atlas pages")) return false;
        // A stationary paragraph that changes every frame must stay on the
        // glyph path. Placement alone cannot justify allocating a row texture.
        const auto render_text_frame = [&](nkui_renderer_stats &result) {
            int32_t width = 0, height = 0;
            nk_surface_frame_target target{};
            if (!acquire_surface_frame(window, surface, width, height, target)) return false;
            const nkui_frame_info frame{sizeof(frame), static_cast<float>(width),
                                        static_cast<float>(height), width, height, 1.0f};
            if (nkui_layout_session_render_frame(renderer, session, surface, &frame, 0) != NKUI_OK)
                return false;
            RenderTask barrier{};
            barrier.function = [](RenderTask &task) noexcept { task.success = true; };
            if (!dispatch_render_task(barrier) ||
                nkui_renderer_get_stats(renderer, &result) != NKUI_OK ||
                result.render_submission_failures != 0) return false;
            return nk::core::render_executor_physical() || nk_surface_present(surface) == NK_OK;
        };
        auto previous = stats[2];
        for (int change = 0; change < 3; ++change) {
            const std::string edited = "Edited row " + std::to_string(change) + "\nSecond edited row";
            if (nkui_text_layout_set_text(text, edited.c_str()) != NKUI_OK) return false;
            nkui_renderer_stats current{};
            if (!render_text_frame(current) ||
                !check(current.raster_cache_misses == previous.raster_cache_misses,
                       "changing text does not allocate row rasters")) return false;
            previous = current;
        }
        nkui_renderer_stats admitted{}, reused{};
        if (!render_text_frame(admitted) || !render_text_frame(reused) ||
            !check(admitted.raster_cache_misses >= previous.raster_cache_misses + 2 &&
                       reused.raster_cache_misses == admitted.raster_cache_misses &&
                       reused.raster_cache_hits >= admitted.raster_cache_hits + 2,
                   "text caches again after editing stops")) return false;
        previous = reused;
        for (int change = 0; change < 3; ++change) {
            if (nkui_text_layout_set_color(text, {0.2f + change * 0.1f, 0.3f, 0.4f, 1.0f}) != NKUI_OK)
                return false;
            nkui_renderer_stats current{};
            if (!render_text_frame(current) ||
                !check(current.raster_cache_misses == previous.raster_cache_misses,
                       "changing text colors do not allocate row rasters")) return false;
            previous = current;
        }
        // Release the source engines, then submit empty frames to retire GPU
        // atlas pages after any queued frame owners have drained.
        if (nkui_layout_session_destroy(session) != NKUI_OK ||
            nkui_display_list_destroy(list) != NKUI_OK ||
            nkui_resource_destroy(text) != NKUI_OK) return false;
        session = {}; list = {}; text = {};
        for (auto &reference : direct_text) {
            if (nkui_resource_destroy(reference) != NKUI_OK) return false;
            reference = {};
        }
        if (nkui_display_list_create(&list) != NKUI_OK) return false;
        const nkui_frame_info empty_frame{sizeof(empty_frame), 256, 192, 256, 192, 1};
        for (int repeat = 0; repeat < 3; ++repeat) {
            if (nkui_renderer_render_frame(renderer, list, surface, &empty_frame) != NKUI_OK)
                return false;
            RenderTask barrier{};
            barrier.function = [](RenderTask &task) noexcept { task.success = true; };
            if (!dispatch_render_task(barrier)) return false;
        }
        nkui_renderer_stats retired{};
        return check(nkui_renderer_get_stats(renderer, &retired) == NKUI_OK && retired.atlas_pages == 0,
                     "released text engines retire cached atlas pages");
    }();
    if (renderer.id) nkui_renderer_destroy(renderer);
    if (session.id) nkui_layout_session_destroy(session);
    if (list.id) nkui_display_list_destroy(list);
    if (text.id) nkui_resource_destroy(text);
    for (auto reference : direct_text)
        if (reference.id) nkui_resource_destroy(reference);
    if (background.id) nkui_resource_destroy(background);
    if (fonts.id) nkui_resource_destroy(fonts);
    for (auto held : held_resources) nkui_resource_destroy(held);
    return success;
}

// Layout-session render plans are reused while nothing they depend on changes, and every kind of change
// recompiles. GPU timing enabled before the backend exists must still report once frames complete.
bool check_plan_reuse(nk_window window, nk_surface surface) {
    nkui_resource fonts{}, text{};
    nkui_display_list list{};
    nkui_layout_session session{};
    nkui_renderer renderer{};
    const bool success = [&]() {
        const nkui_text_style style{sizeof(style), NKUI_FONT_FAMILY_DEFAULT, 18.0f, 0.0f};
        const nkui_paragraph_style paragraph{sizeof(paragraph), 24.0f, NKUI_TEXT_WRAP_NONE,
                                              NKUI_TEXT_ALIGN_START, NKUI_TEXT_DIRECTION_AUTO};
        if (!check(nkui_font_collection_create(&fonts) == NKUI_OK &&
                       nkui_font_collection_add(fonts, NKUI_TEST_FONT_PATH,
                                                NKUI_FONT_FAMILY_DEFAULT) == NKUI_OK &&
                       nkui_text_layout_create_styled(fonts, "Plan reuse", 200.0f, &style,
                                                       &paragraph, &text) == NKUI_OK &&
                       nkui_text_layout_set_color(text, {0.12f, 0.16f, 0.21f, 1.0f}) == NKUI_OK &&
                       nkui_display_list_create(&list) == NKUI_OK &&
                       nkui_layout_session_create(&session) == NKUI_OK &&
                       nkui_layout_session_set_font_collection(session, fonts) == NKUI_OK &&
                       nkui_renderer_create(&renderer) == NKUI_OK &&
                       // Enabled before the first frame, so the backend is created later on the render thread.
                       nkui_renderer_set_gpu_frame_timing(renderer, 1) == NKUI_OK,
                   "plan reuse resources"))
            return false;
        const auto set_commands = [&](float x) {
            nkui_transform_command transform{};
            transform.header = {NKUI_COMMAND_SET_TRANSFORM, NKUI_COMMAND_VERSION, sizeof(transform)};
            const float matrix[6] = {1.0f, 0.0f, 0.0f, 1.0f, x, 8.0f};
            std::memcpy(transform.matrix, matrix, sizeof(matrix));
            nkui_draw_rect_command draw{};
            draw.header = {NKUI_COMMAND_DRAW_TEXT_LAYOUT, NKUI_COMMAND_VERSION, sizeof(draw)};
            draw.resource = text;
            std::vector<uint8_t> commands(sizeof(transform) + sizeof(draw));
            std::memcpy(commands.data(), &transform, sizeof(transform));
            std::memcpy(commands.data() + sizeof(transform), &draw, sizeof(draw));
            return nkui_display_list_submit(list, commands.data(),
                                            static_cast<uint32_t>(commands.size())) == NKUI_OK;
        };
        std::vector<uint8_t> transaction(NKUI_LAYOUT_TRANSACTION_HEADER_BYTES +
                                         NKUI_LAYOUT_NODE_RECORD_BYTES);
        const auto write = [&](size_t offset, const auto &value) {
            std::memcpy(transaction.data() + offset, &value, sizeof(value));
        };
        write(0, uint32_t{NKUI_LAYOUT_TRANSACTION_VERSION});
        write(4, uint32_t{1});
        write(8, uint32_t{NKUI_LAYOUT_NODE_RECORD_BYTES});
        write(12, static_cast<uint32_t>(transaction.size()));
        const size_t node = NKUI_LAYOUT_TRANSACTION_HEADER_BYTES;
        write(node + NKUI_LAYOUT_NODE_ID_OFFSET, uint32_t{1});
        write(node + NKUI_LAYOUT_NODE_PARENT_OFFSET, int32_t{-1});
        write(node + NKUI_LAYOUT_NODE_VISUAL_KIND_OFFSET, uint32_t{NKUI_LAYOUT_VISUAL_CUSTOM});
        write(node + NKUI_LAYOUT_NODE_FLAGS_OFFSET, uint32_t{NKUI_LAYOUT_NODE_VISIBLE});
        write(node + NKUI_LAYOUT_NODE_TRANSFORM_A_OFFSET, 1.0f);
        write(node + NKUI_LAYOUT_NODE_TRANSFORM_D_OFFSET, 1.0f);
        write(node + NKUI_LAYOUT_NODE_FONT_SIZE_OFFSET, 18.0f);
        write(node + NKUI_LAYOUT_NODE_TEXT_OFFSET_OFFSET, static_cast<uint32_t>(transaction.size()));
        fixture::place(transaction.data() + node, 0.0f, 0.0f, 240.0f, 160.0f);
        const nkui_layout_frame_input layout_frame{sizeof(layout_frame), 256.0f, 192.0f, 0.0f};
        const auto submit_layout = [&]() {
            return fixture::submit_published(session, transaction.data(),
                                              static_cast<uint32_t>(transaction.size()),
                                              &layout_frame) == NKUI_OK;
        };
        if (!check(set_commands(0.0f) && submit_layout() &&
                       nkui_layout_session_set_custom_paint(session, 1, list) == NKUI_OK,
                   "plan reuse submission"))
            return false;

        nkui_renderer_stats latest{};
        const auto render = [&](float scale) {
            int32_t width = 0, height = 0;
            nk_surface_frame_target target{};
            if (!acquire_surface_frame(window, surface, width, height, target))
                return false;
            const nkui_frame_info frame{sizeof(frame), width / scale, height / scale, width, height,
                                        scale};
            if (!check(nkui_layout_session_render_frame(renderer, session, surface, &frame, 0) ==
                           NKUI_OK,
                       "plan reuse render"))
                return false;
            RenderTask barrier{};
            barrier.function = [](RenderTask &task) noexcept { task.success = true; };
            if (!dispatch_render_task(barrier) ||
                !check(nkui_renderer_get_stats(renderer, &latest) == NKUI_OK &&
                           latest.render_submission_failures == 0,
                       "plan reuse stats"))
                return false;
            return nk::core::render_executor_physical() || nk_surface_present(surface) == NK_OK;
        };
        // A plan is reused once a second identical build has confirmed it.
        for (int warmup = 0; warmup < 3; ++warmup)
            if (!render(1.0f)) return false;
        const auto steady = latest;
        for (int repeat = 0; repeat < 3; ++repeat)
            if (!render(1.0f)) return false;
        if (!check(latest.render_plan_compiles == steady.render_plan_compiles &&
                       latest.render_plan_reuses == steady.render_plan_reuses + 3,
                   "unchanged frames reuse the render plan"))
            return false;

        // Submitting a snapshot identical to the previous one is not a layout change.
        auto before = latest;
        if (!submit_layout() || !render(1.0f) ||
            !check(latest.render_plan_compiles == before.render_plan_compiles,
                   "an identical layout submit keeps the render plan"))
            return false;

        // Submitting the same commands again is not a change either.
        before = latest;
        if (!set_commands(0.0f) || !render(1.0f) ||
            !check(latest.render_plan_compiles == before.render_plan_compiles,
                   "identical display list commands keep the render plan"))
            return false;

        const auto settle = [&](float scale) {
            for (int repeat = 0; repeat < 3; ++repeat)
                if (!render(scale)) return false;
            return true;
        };
        const auto recompiles = [&](float scale, const char *what) {
            before = latest;
            return render(scale) &&
                   check(latest.render_plan_compiles == before.render_plan_compiles + 1, what);
        };
        if (nkui_text_layout_set_color(text, {0.9f, 0.2f, 0.1f, 1.0f}) != NKUI_OK ||
            !recompiles(1.0f, "a text colour change recompiles") || !settle(1.0f))
            return false;
        if (!set_commands(6.0f) || !recompiles(1.0f, "a display list change recompiles") ||
            !settle(1.0f))
            return false;
        if (!recompiles(2.0f, "a pixel scale change recompiles") || !settle(2.0f))
            return false;
        // The reuse-miss counters name every compile.
        if (nk::core::render_executor_physical() &&
            !check(latest.render_plan_compiles ==
                       latest.render_plan_miss_epoch + latest.render_plan_miss_frame +
                           latest.render_plan_miss_lists + latest.render_plan_miss_dependencies +
                           latest.render_plan_miss_atlas + latest.render_plan_miss_unsettled,
                   "every compile is attributed to a miss reason"))
            return false;

        // GPU time arrives a few frames after its frame, where the backend can measure it.
        uint64_t gpu_ns = 0, gpu_frames = 0;
        for (int attempt = 0; attempt < 240 && gpu_frames == 0; ++attempt) {
            if (!render(1.0f)) return false;
            if (nkui_renderer_get_gpu_frame_time(renderer, &gpu_ns, &gpu_frames) != NKUI_OK)
                return false;
            if (!gpu_frames)
                std::this_thread::sleep_for(std::chrono::milliseconds(5));
        }
#if defined(_WIN32)
        return check(gpu_frames > 0 && gpu_ns > 0, "GPU frame time is reported in threaded mode");
#else
        return true;
#endif
    }();
    if (renderer.id) nkui_renderer_destroy(renderer);
    if (session.id) nkui_layout_session_destroy(session);
    if (list.id) nkui_display_list_destroy(list);
    if (text.id) nkui_resource_destroy(text);
    if (fonts.id) nkui_resource_destroy(fonts);
    return success;
}

void create_offscreen_resources(RenderTask &task) noexcept {
    const nkgpu_result created =
        nk::core::render_executor_physical()
            ? nkgpu_renderer_create_for_frame_target(task.surface, &task.target, &task.producer)
            : nkgpu_renderer_create(task.surface, &task.producer);
    if (created != NKGPU_OK)
        return;
    nkgpu_image_desc image_desc{};
    image_desc.struct_size = sizeof(image_desc);
    image_desc.width = 32;
    image_desc.height = 32;
    image_desc.format = NKGPU_IMAGEFORMAT_RGBA8;
    image_desc.usage = NKGPU_IMAGE_SAMPLED | NKGPU_IMAGE_RENDER_TARGET;
    if (nkgpu_image_create_desc(task.producer, &image_desc, &task.image_resource) != NKGPU_OK)
        return;
    const nkgpu_result frame = nk::core::render_executor_physical()
                                   ? nkgpu_frame_begin_with_target(task.producer, &task.target)
                                   : nkgpu_frame_begin(task.producer);
    if (frame != NKGPU_OK)
        return;
    nkgpu_render_pass_desc pass{};
    pass.struct_size = sizeof(pass);
    pass.color_count = 1;
    pass.colors[0].image = task.image_resource;
    pass.colors[0].action.load_action = NKGPU_LOADACTION_CLEAR;
    pass.colors[0].action.store_action = NKGPU_STOREACTION_STORE;
    pass.colors[0].action.clear_color = {0.0f, 0.0f, 0.0f, 1.0f};
    if (nkgpu_begin_render_pass(task.producer, &pass) != NKGPU_OK)
        return;
    if (nkgpu_end_pass(task.producer) != NKGPU_OK)
        return;
    if (nkgpu_end_frame_deferred_present(task.producer) != NKGPU_OK)
        return;
    if (nkgpu_image_get_graphics_image(task.producer, task.image_resource, &task.image) !=
        NKGPU_OK)
        return;
    task.success = true;
}

void destroy_offscreen_resources(RenderTask &task) noexcept {
    (void)nkgpu_end_pass(task.producer);
    (void)nkgpu_end_frame_deferred_present(task.producer);
    if (task.image_resource.id)
        (void)nkgpu_image_destroy(task.producer, task.image_resource);
    if (task.producer.id)
        (void)nkgpu_renderer_destroy(task.producer);
    task.image_resource = {};
    task.producer = {};
    task.image = {};
    task.success = true;
}

bool run_shutdown_orphan_completion_test() {
    if (!nk::core::render_executor_physical())
        return true;

    nk_init_options init{};
    init.struct_size = sizeof(init);
    init.api_version = NK_API_VERSION;
    init.render_thread = chosen_render_thread;
    bool initialized = false;
    nk_window first_window{};
    nk_surface first_surface{};
    nk_window second_window{};
    nk_surface second_surface{};
    nkui_display_list list{};
    nkui_renderer renderer{};

    auto shutdown_runtime = [&] {
        if (initialized) {
            nk_shutdown();
            initialized = false;
        }
    };
    auto release_blocker = [](BlockingRenderTask &task) {
        {
            std::lock_guard lock(task.mutex);
            task.release = true;
        }
        task.condition.notify_one();
    };
    auto fail = [&](const char *operation) {
        std::fprintf(stderr, "backend renderer smoke: shutdown orphan test: %s failed: %s\n",
                     operation, nk_last_error());
        shutdown_runtime();
        return false;
    };

    if (!check(nk_init(&init) == NK_OK, "shutdown orphan nk_init"))
        return false;
    initialized = true;
    nk_window_options options{};
    options.struct_size = sizeof(options);
    options.width = 256;
    options.height = 192;
    options.title = "NativeKit shutdown orphan smoke";
    if (!check(nk_window_create(&options, &first_window) == NK_OK,
               "create shutdown orphan window") ||
        !check(nkgpu_surface_create(first_window, options.width, options.height, &first_surface) ==
                   NKGPU_OK,
               "create shutdown orphan surface"))
        return fail("create first shutdown orphan runtime");
    int32_t width = 0;
    int32_t height = 0;
    nk_surface_frame_target target{};
    if (!wait_surface_ready(first_window, first_surface, width, height, target))
        return fail("wait for first shutdown orphan surface");
    if (!check(nkui_display_list_create(&list) == NKUI_OK, "create shutdown orphan display list") ||
        !check(nkui_renderer_create(&renderer) == NKUI_OK, "create shutdown orphan renderer"))
        return fail("create shutdown orphan UI resources");

    const nkui_frame_info frame{sizeof(frame),
                                static_cast<float>(options.width),
                                static_cast<float>(options.height),
                                width,
                                height,
                                1.0f};
    BlockingRenderTask blocker{};
    if (!start_blocking_render_task(blocker)) {
        release_blocker(blocker);
        return fail("start shutdown orphan blocker");
    }
    nk::core::reset_render_surface_api_violations();
    nk::core::set_render_surface_api_guard(true);
    nkgpu_test_forbid_surface_target_queries();
    const nkui_result submitted = nkui_renderer_render_frame(renderer, list, first_surface, &frame);
    if (submitted != NKUI_OK) {
        nk::core::set_render_surface_api_guard(false);
        nkgpu_test_allow_surface_target_queries();
        release_blocker(blocker);
        return fail("submit shutdown orphan frame");
    }
    release_blocker(blocker);
    RenderTask barrier{};
    barrier.function = [](RenderTask &task) noexcept { task.success = true; };
    if (!dispatch_render_task(barrier)) {
        nk::core::set_render_surface_api_guard(false);
        nkgpu_test_allow_surface_target_queries();
        return fail("drain shutdown orphan render task");
    }
    const uint64_t surface_call_violations = nk::core::render_surface_api_violations();
    nk::core::set_render_surface_api_guard(false);
    nkgpu_test_allow_surface_target_queries();
    nkui_renderer_stats stats{};
    if (!check(surface_call_violations == 0, "shutdown orphan render surface API ownership") ||
        !check(nkui_renderer_get_stats(renderer, &stats) == NKUI_OK,
               "read shutdown orphan stats") ||
        !check(stats.render_submission_failures == 0, "shutdown completion failure accounting") ||
        !check(nk::core::frame_ticket_count() == 1, "shutdown orphan frame ticket remains open")) {
        shutdown_runtime();
        return false;
    }

    if (!check(nkui_renderer_destroy(renderer) == NKUI_OK, "destroy shutdown orphan renderer") ||
        !check(nkui_display_list_destroy(list) == NKUI_OK,
               "destroy shutdown orphan display list")) {
        shutdown_runtime();
        return false;
    }
    renderer = {};
    list = {};

    shutdown_runtime();
    if (!check(nk::core::frame_ticket_count() == 0, "shutdown orphan frame tickets cleared"))
        return false;

    if (!check(nk_init(&init) == NK_OK, "reinitialize after shutdown orphan"))
        return false;
    initialized = true;
    if (!check(nk_window_create(&options, &second_window) == NK_OK,
               "create reinitialized shutdown orphan window") ||
        !check(nkgpu_surface_create(second_window, options.width, options.height,
                                    &second_surface) == NKGPU_OK,
               "create reinitialized shutdown orphan surface"))
        return fail("create reinitialized shutdown orphan runtime");
    if (!wait_surface_ready(second_window, second_surface, width, height, target))
        return fail("wait for reinitialized shutdown orphan surface");
    nk_surface_frame frame_token = NK_INVALID_HANDLE;
    target.struct_size = sizeof(target);
    if (!check(nk_surface_acquire_frame(second_surface, &frame_token, &target) == NK_OK,
               "acquire frame after shutdown orphan") ||
        !check(nk_surface_cancel_frame(frame_token) == NK_OK,
               "cancel frame after shutdown orphan")) {
        if (frame_token != NK_INVALID_HANDLE)
            (void)nk_surface_cancel_frame(frame_token);
        return fail("verify reinitialized shutdown orphan frame");
    }
    if (!check(nk_surface_destroy(second_surface) == NK_OK,
               "destroy reinitialized shutdown orphan surface") ||
        !check(nk_window_destroy(second_window) == NK_OK,
               "destroy reinitialized shutdown orphan window"))
        return fail("destroy reinitialized shutdown orphan runtime");
    shutdown_runtime();
    return true;
}

/*
 * Destroying a renderer releases its GPU resources before it returns, as an app's shutdown needs:
 * it closes the surface next, which fails while the device is still retained. The render thread is
 * busy with earlier work when the renderer is destroyed, so a destroy that only queued the release
 * would return with the device still held.
 */
bool run_renderer_release_test() {
    if (!nk::core::render_executor_physical())
        return true;

    nk_init_options init{};
    init.struct_size = sizeof(init);
    init.api_version = NK_API_VERSION;
    init.render_thread = chosen_render_thread;
    if (!check(nk_init(&init) == NK_OK, "renderer release nk_init"))
        return false;
    nk_window window{};
    nk_surface surface{};
    nkui_display_list list{};
    nkui_renderer renderer{};
    BlockingRenderTask blocker{};
    auto release_blocker = [&blocker] {
        {
            std::lock_guard lock(blocker.mutex);
            blocker.release = true;
        }
        blocker.condition.notify_one();
    };
    const bool success = [&] {
        nk_window_options options{};
        options.struct_size = sizeof(options);
        options.width = 256;
        options.height = 192;
        options.title = "NativeKit renderer release smoke";
        int32_t width = 0;
        int32_t height = 0;
        nk_surface_frame_target target{};
        if (!check(nk_window_create(&options, &window) == NK_OK,
                   "create renderer release window") ||
            !check(nkgpu_surface_create(window, options.width, options.height, &surface) ==
                       NKGPU_OK,
                   "create renderer release surface") ||
            !wait_surface_ready(window, surface, width, height, target) ||
            !check(nkui_display_list_create(&list) == NKUI_OK,
                   "create renderer release display list") ||
            !check(nkui_renderer_create(&renderer) == NKUI_OK,
                   "create renderer release renderer"))
            return false;
        const nkui_frame_info frame{sizeof(frame),
                                    static_cast<float>(options.width),
                                    static_cast<float>(options.height),
                                    width,
                                    height,
                                    1.0f};
        RenderTask barrier{};
        barrier.function = [](RenderTask &task) noexcept { task.success = true; };
        if (!check(nkui_renderer_render_frame(renderer, list, surface, &frame) == NKUI_OK,
                   "render before the renderer release") ||
            !dispatch_render_task(barrier) ||
            !check(nk_core_graphics_device_has_references(target.device) != 0,
                   "the rendered renderer retains the device") ||
            !start_blocking_render_task(blocker))
            return false;
        std::thread releaser([&] {
            std::this_thread::sleep_for(std::chrono::milliseconds(50));
            release_blocker();
        });
        const nkui_result destroyed = nkui_renderer_destroy(renderer);
        releaser.join();
        if (!check(destroyed == NKUI_OK, "destroy the renderer while the render thread is busy"))
            return false;
        renderer = {};
        return check(nk_core_graphics_device_has_references(target.device) == 0,
                     "the renderer released the device before its destroy returned");
    }();
    release_blocker();
    // The surface closes right after the renderer, as in an app's shutdown.
    bool closed = true;
    if (renderer.id)
        (void)nkui_renderer_destroy(renderer);
    if (list.id)
        closed = check(nkui_display_list_destroy(list) == NKUI_OK,
                       "destroy renderer release display list") &&
                 closed;
    if (surface)
        closed = check(nk_surface_destroy(surface) == NK_OK,
                       "close the surface after the renderer") &&
                 closed;
    if (window)
        closed = check(nk_window_destroy(window) == NK_OK, "close the window after the renderer") &&
                 closed;
    nk_shutdown();
    return success && closed;
}

} // namespace

int main(int argc, char **argv) {
    /* `--render-thread=ui` renders on the UI thread, which GTK offers beside its render thread. */
    for (int index = 1; index < argc; ++index) {
        if (std::strcmp(argv[index], "--render-thread=ui") != 0) {
            std::fprintf(stderr, "unknown argument %s\n", argv[index]);
            return 2;
        }
        chosen_render_thread = NK_RENDER_THREAD_UI;
    }
    nk_window window{};
    nk_surface surface{};
    nkgpu_renderer producer{};
    nkgpu_image image_resource{};
    nk_graphics_image image{};
    nk_graphics_image_info image_info{};
    nkui_resource imported_surface{};
    nkui_display_list list{};
    nkui_display_list scheduler_list{};
    nkui_renderer renderer{};
    nkui_renderer recovery_renderer{};
    nkui_resource scheduler_image{};
    nk_window scheduler_windows[2]{};
    nk_surface scheduler_surfaces[2]{};
    nk_surface_frame_target scheduler_targets[2]{};
    nkui_draw_rect_command composite{};
    bool initialized = false;
    int result = 0;
    int32_t surface_width = 0;
    int32_t surface_height = 0;
    nk_surface_frame_target setup_target{};
    RenderTask setup_task{};
    RenderTask destroy_task{};
    bool setup_ok = false;
    uint64_t setup_surface_call_violations = 0;

    nk_init_options init{};
    init.struct_size = sizeof(init);
    init.api_version = NK_API_VERSION;
    init.render_thread = chosen_render_thread;
    if (!check(nk_init(&init) == NK_OK, "nk_init"))
        return 1;
    initialized = true;

    nk_window_options window_options{};
    window_options.struct_size = sizeof(window_options);
    window_options.width = 256;
    window_options.height = 192;
    window_options.title = "NativeKit explicit-backend UI smoke";
    if (!check(nk_window_create(&window_options, &window) == NK_OK, "nk_window_create")) {
        result = 2;
        goto cleanup;
    }
    if (!check(nkgpu_surface_create(window, window_options.width, window_options.height,
                                    &surface) == NKGPU_OK,
               "nkgpu_surface_create")) {
        result = 3;
        goto cleanup;
    }

    {
        const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(5);
        bool ready = false;
        while (!ready && std::chrono::steady_clock::now() < deadline) {
            nk_event event{};
            event.struct_size = sizeof(event);
            if (nk_poll_event(&event) != NK_OK) {
                result = 4;
                goto cleanup;
            }
            ready = event.kind == NK_EVENT_SURFACE_READY && event.source == surface;
            nk_event_release(&event);
            if (!ready)
                std::this_thread::sleep_for(std::chrono::milliseconds(1));
        }
        if (!ready) {
            std::fprintf(stderr, "backend renderer smoke: surface did not become ready\n");
            result = 5;
            goto cleanup;
        }
    }

    if (!acquire_surface_frame(window, surface, surface_width, surface_height, setup_target)) {
        result = 6;
        goto cleanup;
    }

    setup_task.surface = surface;
    setup_task.target = setup_target;
    setup_task.function = &create_offscreen_resources;
    if (nk::core::render_executor_physical()) {
        nk::core::reset_render_surface_api_violations();
        nk::core::set_render_surface_api_guard(true);
        nkgpu_test_forbid_surface_target_queries();
    }
    setup_ok = dispatch_render_task(setup_task);
    setup_surface_call_violations =
        nk::core::render_executor_physical() ? nk::core::render_surface_api_violations() : 0;
    if (nk::core::render_executor_physical()) {
        nk::core::set_render_surface_api_guard(false);
        nkgpu_test_allow_surface_target_queries();
    }
    if (setup_surface_call_violations != 0) {
        std::fprintf(stderr,
                     "backend renderer smoke: setup touched the surface API on RENDER (%llu)\n",
                     static_cast<unsigned long long>(setup_surface_call_violations));
        result = 7;
        goto cleanup;
    }
    producer = setup_task.producer;
    image_resource = setup_task.image_resource;
    image = setup_task.image;
    if (!setup_ok) {
        std::fprintf(stderr, "backend renderer smoke: offscreen setup failed: %s\n",
                     nkgpu_last_error());
        result = 7;
        goto cleanup;
    }
    image_info.struct_size = sizeof(image_info);
    if (!check(nk_graphics_image_get_info(image, &image_info) == NK_OK && image_info.width == 32 &&
                   image_info.height == 32 &&
                   image_info.api == nkgpu_query_graphics_api(producer) &&
                   image_info.device.id != 0,
               "offscreen graphics image metadata")) {
        result = 8;
        goto cleanup;
    }
    if (!check(nk_surface_present(surface) == NK_OK, "close setup frame")) {
        result = 9;
        goto cleanup;
    }
    if (!check(nkui_graphics_surface_create(image, &imported_surface) == NKUI_OK,
               "nkui_graphics_surface_create")) {
        result = 11;
        goto cleanup;
    }

    if (!check(nkui_display_list_create(&list) == NKUI_OK, "nkui_display_list_create")) {
        result = 12;
        goto cleanup;
    }
    composite.header = {NKUI_COMMAND_DRAW_RENDER_TARGET, NKUI_COMMAND_VERSION,
                        sizeof(nkui_draw_rect_command)};
    composite.resource = imported_surface;
    composite.x = 16.0f;
    composite.y = 16.0f;
    composite.width = 64.0f;
    composite.height = 64.0f;
    if (!check(nkui_display_list_submit(list, reinterpret_cast<const uint8_t *>(&composite),
                                        sizeof(composite)) == NKUI_OK,
               "submit imported image")) {
        result = 13;
        goto cleanup;
    }
    if (!check(nkui_renderer_create(&renderer) == NKUI_OK, "nkui_renderer_create")) {
        result = 14;
        goto cleanup;
    }

    {
        int32_t width = 0;
        int32_t height = 0;
        nkui_frame_info frame{};
        frame.struct_size = sizeof(frame);
        if (!check(nk_surface_get_framebuffer_size(surface, &width, &height) == NK_OK &&
                       width > 0 && height > 0,
                   "framebuffer before UI draw")) {
            result = 15;
            goto cleanup;
        }
        frame.logical_width = static_cast<float>(window_options.width);
        frame.logical_height = static_cast<float>(window_options.height);
        frame.framebuffer_width = width;
        frame.framebuffer_height = height;
        frame.pixel_scale = static_cast<float>(width) / window_options.width;
        nk::core::reset_render_surface_api_violations();
        nk::core::set_render_surface_api_guard(true);
        nkgpu_test_forbid_surface_target_queries();
        const nkui_result render_result =
            nkui_renderer_render_frame(renderer, list, surface, &frame);
        if (render_result != NKUI_OK) {
            nk::core::set_render_surface_api_guard(false);
            nkgpu_test_allow_surface_target_queries();
            std::fprintf(stderr,
                         "backend renderer smoke: render imported image failed: result=%d, "
                         "gpu=%s, window=%s\n",
                         static_cast<int>(render_result), nkgpu_last_error(), nk_last_error());
            result = 16;
            goto cleanup;
        }
        RenderTask barrier{};
        barrier.function = [](RenderTask &task) noexcept { task.success = true; };
        if (!dispatch_render_task(barrier)) {
            nk::core::set_render_surface_api_guard(false);
            nkgpu_test_allow_surface_target_queries();
            result = 17;
            goto cleanup;
        }
        const uint64_t surface_call_violations = nk::core::render_surface_api_violations();
        nk::core::set_render_surface_api_guard(false);
        nkgpu_test_allow_surface_target_queries();
        if (!check(surface_call_violations == 0, "render surface API ownership")) {
            result = 17;
            goto cleanup;
        }
        nk_event completion_event{};
        completion_event.struct_size = sizeof(completion_event);
        if (!check(nk_poll_event(&completion_event) == NK_OK, "drain render completion")) {
            result = 18;
            goto cleanup;
        }
        nk_event_release(&completion_event);
        if (!nk::core::render_executor_physical() &&
            !check(nk_surface_present(surface) == NK_OK, "nk_surface_present")) {
            result = 19;
            goto cleanup;
        }
    }

    if (!check_plan_reuse(window, surface)) {
        result = 41;
        goto cleanup;
    }

    if (!check_cached_text_rows(window, surface)) {
        result = 40;
        goto cleanup;
    }

    if (nk::core::render_executor_physical()) {
        nkui_renderer scheduler_renderers[2]{};
        struct SchedulerRenderers {
            nkui_renderer *renderers;
            ~SchedulerRenderers() {
                for (size_t index = 0; index < 2; ++index)
                    if (renderers[index].id) (void)nkui_renderer_destroy(renderers[index]);
            }
        } scheduler_cleanup{scheduler_renderers};
        for (auto &scheduler_renderer : scheduler_renderers) {
            if (!check(nkui_renderer_create(&scheduler_renderer) == NKUI_OK,
                       "create scheduler renderer")) {
                result = 26;
                goto cleanup;
            }
        }
        int32_t scheduler_width[2]{};
        int32_t scheduler_height[2]{};
        nk_window_options scheduler_window_options = window_options;
        scheduler_window_options.title = "NativeKit scheduler stress";
        /* Direct3D 11 and Metal surfaces share the process's device. A GL device is shared only on request, so on GL
           the second surface shares the first's, and both render on one device as they do there. */
        const nk_graphics_api scheduler_api = nkgpu_default_graphics_api();
        const bool scheduler_shares_explicitly =
            scheduler_api == NK_GRAPHICS_OPENGL || scheduler_api == NK_GRAPHICS_OPENGL_ES;
        for (size_t index = 0; index < 2; ++index) {
            if (!check(nk_window_create(&scheduler_window_options, &scheduler_windows[index]) ==
                           NK_OK,
                       "create scheduler stress window") ||
                !check(index == 1 && scheduler_shares_explicitly
                           ? create_shared_gl_surface(scheduler_windows[index], scheduler_api,
                                                      scheduler_window_options.width,
                                                      scheduler_window_options.height,
                                                      scheduler_surfaces[0], &scheduler_surfaces[index])
                           : nkgpu_surface_create(scheduler_windows[index],
                                                  scheduler_window_options.width,
                                                  scheduler_window_options.height,
                                                  &scheduler_surfaces[index]) == NKGPU_OK,
                       "create scheduler stress surface") ||
                !wait_surface_ready(scheduler_windows[index], scheduler_surfaces[index],
                                    scheduler_width[index], scheduler_height[index],
                                    scheduler_targets[index])) {
                result = 26;
                goto cleanup;
            }
        }

        /* Exercise the frame-ticket lifecycle at the same platform boundary
           used by the asynchronous scheduler.  A resize while a frame is
           open must not mutate the immutable target snapshot; the resize is
           applied when the ticket is cancelled and the next acquire observes
           the new dimensions. */
        {
            nk_surface_frame lifecycle_frame = NK_INVALID_HANDLE;
            nk_surface_frame_target lifecycle_target{};
            lifecycle_target.struct_size = sizeof(lifecycle_target);
            if (!check(nk_surface_acquire_frame(scheduler_surfaces[1], &lifecycle_frame,
                                                &lifecycle_target) == NK_OK,
                       "acquire lifecycle frame") ||
                !check(lifecycle_target.frame == lifecycle_frame, "lifecycle frame target token")) {
                result = 26;
                goto cleanup;
            }
            const int32_t previous_width = lifecycle_target.width;
            const int32_t previous_height = lifecycle_target.height;
            const int32_t resized_logical_width = scheduler_window_options.width + 32;
            const int32_t resized_logical_height = scheduler_window_options.height + 16;
            if (!check(nkgpu_surface_resize(scheduler_surfaces[1], resized_logical_width,
                                            resized_logical_height) == NKGPU_OK,
                       "resize open lifecycle frame") ||
                !check(lifecycle_target.width == previous_width &&
                           lifecycle_target.height == previous_height,
                       "immutable lifecycle frame target")) {
                (void)nk_surface_cancel_frame(lifecycle_frame);
                result = 26;
                goto cleanup;
            }
            if (!check(nk_surface_cancel_frame(lifecycle_frame) == NK_OK,
                       "cancel lifecycle frame") ||
                !check(nk_surface_cancel_frame(lifecycle_frame) == NK_ERROR_INVALID_HANDLE,
                       "reject repeated lifecycle cancel")) {
                result = 26;
                goto cleanup;
            }

            int32_t resized_width = 0;
            int32_t resized_height = 0;
            nk_surface_frame_target resized_target{};
            if (!wait_surface_ready(scheduler_windows[1], scheduler_surfaces[1], resized_width,
                                    resized_height, resized_target) ||
                !check(resized_width > 0 && resized_height > 0 &&
                           (resized_width != previous_width || resized_height != previous_height),
                       "observe resized lifecycle surface")) {
                result = 26;
                goto cleanup;
            }
            nk_surface_frame resized_frame = NK_INVALID_HANDLE;
            nk_surface_frame_target resized_frame_target{};
            resized_frame_target.struct_size = sizeof(resized_frame_target);
            if (!check(nk_surface_acquire_frame(scheduler_surfaces[1], &resized_frame,
                                                &resized_frame_target) == NK_OK,
                       "acquire resized lifecycle frame") ||
                !check(resized_frame_target.width == resized_width &&
                           resized_frame_target.height == resized_height,
                       "resized lifecycle frame target")) {
                (void)nk_surface_cancel_frame(resized_frame);
                result = 26;
                goto cleanup;
            }
            if (!check(nk_surface_cancel_frame(resized_frame) == NK_OK,
                       "cancel resized lifecycle frame") ||
                !check(nkgpu_surface_resize(scheduler_surfaces[1], scheduler_window_options.width,
                                            scheduler_window_options.height) == NKGPU_OK,
                       "restore lifecycle surface size")) {
                result = 26;
                goto cleanup;
            }
            int32_t restored_width = 0;
            int32_t restored_height = 0;
            nk_surface_frame_target restored_target{};
            if (!wait_surface_ready(scheduler_windows[1], scheduler_surfaces[1], restored_width,
                                    restored_height, restored_target)) {
                result = 26;
                goto cleanup;
            }
        }

        if (!check(nkui_display_list_create(&scheduler_list) == NKUI_OK,
                   "create scheduler display list")) {
            result = 26;
            goto cleanup;
        }
        const uint8_t scheduler_pixels[] = {64, 160, 240, 255};
        if (!check(nkui_image_create(1, 1, NKUI_IMAGE_RGBA8, scheduler_pixels,
                                     sizeof(scheduler_pixels), &scheduler_image) == NKUI_OK,
                   "create scheduler image")) {
            result = 26;
            goto cleanup;
        }
        nkui_draw_rect_command scheduler_composite{};
        scheduler_composite.header = {NKUI_COMMAND_DRAW_IMAGE, NKUI_COMMAND_VERSION,
                                      sizeof(nkui_draw_rect_command)};
        scheduler_composite.resource = scheduler_image;
        scheduler_composite.x = 16.0f;
        scheduler_composite.y = 16.0f;
        scheduler_composite.width = 64.0f;
        scheduler_composite.height = 64.0f;
        if (!check(nkui_display_list_submit(scheduler_list,
                                            reinterpret_cast<const uint8_t *>(&scheduler_composite),
                                            sizeof(scheduler_composite)) == NKUI_OK,
                   "submit scheduler display list")) {
            result = 26;
            goto cleanup;
        }

        BlockingRenderTask blocker{};
        if (!start_blocking_render_task(blocker)) {
            result = 27;
            goto cleanup;
        }
        nk::core::reset_render_surface_api_violations();
        nk::core::set_render_surface_api_guard(true);
        nkgpu_test_forbid_surface_target_queries();
        for (size_t index = 0; index < 2 && !result; ++index) {
            const nkui_frame_info scheduler_frame{sizeof(scheduler_frame),
                                                  static_cast<float>(scheduler_width[index]),
                                                  static_cast<float>(scheduler_height[index]),
                                                  scheduler_width[index], scheduler_height[index], 1.0f};
            const nkui_result submitted = nkui_renderer_render_frame(
                scheduler_renderers[index], scheduler_list, scheduler_surfaces[index], &scheduler_frame);
            if (submitted != NKUI_OK) {
                std::fprintf(stderr,
                             "backend renderer smoke: scheduler submission %zu failed: %d\n", index,
                             submitted);
                result = 28;
            }
        }
        {
            std::lock_guard lock(blocker.mutex);
            blocker.release = true;
        }
        blocker.condition.notify_one();
        RenderTask scheduler_barrier{};
        scheduler_barrier.function = [](RenderTask &task) noexcept { task.success = true; };
        if (!result && !dispatch_render_task(scheduler_barrier))
            result = 29;
        if (!result) {
            nk_event completion_event{};
            completion_event.struct_size = sizeof(completion_event);
            if (!check(nk_poll_event(&completion_event) == NK_OK, "drain scheduler completion"))
                result = 29;
            nk_event_release(&completion_event);
        }
        const uint64_t scheduler_surface_call_violations =
            nk::core::render_surface_api_violations();
        nk::core::set_render_surface_api_guard(false);
        nkgpu_test_allow_surface_target_queries();
        if (!result && !check(scheduler_surface_call_violations == 0,
                              "scheduler render surface API ownership"))
            result = 29;
        const bool shared_native_device =
            scheduler_targets[0].native_device != 0 &&
            scheduler_targets[0].native_device == scheduler_targets[1].native_device;
        for (auto scheduler_renderer : scheduler_renderers) {
            nkui_renderer_stats stats{};
            if (!result && !check(nkui_renderer_get_stats(scheduler_renderer, &stats) == NKUI_OK &&
                                      stats.render_submissions == 1 &&
                                      stats.render_submission_executions == 1 &&
                                      stats.render_submission_replacements == 0 &&
                                      stats.render_submission_cancellations == 0 &&
                                      stats.render_submission_failures == 0 &&
                                      stats.gpu_frames == 1,
                                  "both queued surfaces independently render and present")) {
                std::fprintf(stderr,
                             "backend renderer smoke: scheduler stats submissions=%llu "
                             "executions=%llu replacements=%llu cancellations=%llu failures=%llu "
                             "gpu_frames=%llu\n",
                             static_cast<unsigned long long>(stats.render_submissions),
                             static_cast<unsigned long long>(stats.render_submission_executions),
                             static_cast<unsigned long long>(stats.render_submission_replacements),
                             static_cast<unsigned long long>(stats.render_submission_cancellations),
                             static_cast<unsigned long long>(stats.render_submission_failures),
                             static_cast<unsigned long long>(stats.gpu_frames));
                result = 30;
            }
        }
        const nkui_frame_info scheduler_frame{sizeof(scheduler_frame),
                                              static_cast<float>(scheduler_width[0]),
                                              static_cast<float>(scheduler_height[0]),
                                              scheduler_width[0], scheduler_height[0], 1.0f};

        /* Resize a surface while its ticket is owned by RENDER.  The backend
           must defer swapchain/drawable mutation until the frame finishes, so
           the next acquire observes the new dimensions. */
        if (!result) {
            BlockingRenderTask resize_blocker{};
            if (!start_blocking_render_task(resize_blocker)) {
                result = 36;
                goto cleanup;
            }
            nk::core::reset_render_surface_api_violations();
            nk::core::set_render_surface_api_guard(true);
            nkgpu_test_forbid_surface_target_queries();
            const int32_t previous_width = scheduler_width[0];
            const int32_t previous_height = scheduler_height[0];
            const int32_t resized_logical_width = scheduler_window_options.width + 64;
            const int32_t resized_logical_height = scheduler_window_options.height + 48;
            if (!check(nkui_renderer_render_frame(renderer, scheduler_list, scheduler_surfaces[0],
                                                  &scheduler_frame) == NKUI_OK,
                       "submit resize-boundary frame") ||
                !check(nkgpu_surface_resize(scheduler_surfaces[0], resized_logical_width,
                                            resized_logical_height) == NKGPU_OK,
                       "resize render-owned surface")) {
                nk::core::set_render_surface_api_guard(false);
                nkgpu_test_allow_surface_target_queries();
                {
                    std::lock_guard lock(resize_blocker.mutex);
                    resize_blocker.release = true;
                }
                resize_blocker.condition.notify_one();
                result = 36;
                goto cleanup;
            }
            {
                std::lock_guard lock(resize_blocker.mutex);
                resize_blocker.release = true;
            }
            resize_blocker.condition.notify_one();
            RenderTask resize_barrier{};
            resize_barrier.function = [](RenderTask &task) noexcept { task.success = true; };
            if (!dispatch_render_task(resize_barrier)) {
                nk::core::set_render_surface_api_guard(false);
                nkgpu_test_allow_surface_target_queries();
                result = 36;
                goto cleanup;
            }
            nk_event resize_completion{};
            resize_completion.struct_size = sizeof(resize_completion);
            if (!check(nk_poll_event(&resize_completion) == NK_OK,
                       "drain resize-boundary completion")) {
                nk::core::set_render_surface_api_guard(false);
                nkgpu_test_allow_surface_target_queries();
                result = 36;
                goto cleanup;
            }
            nk_event_release(&resize_completion);
            const uint64_t resize_surface_call_violations =
                nk::core::render_surface_api_violations();
            nk::core::set_render_surface_api_guard(false);
            nkgpu_test_allow_surface_target_queries();
            int32_t resized_width = 0;
            int32_t resized_height = 0;
            nk_surface_frame_target resized_target{};
            if (!check(resize_surface_call_violations == 0,
                       "resize-boundary render surface API ownership") ||
                !check(wait_surface_ready(scheduler_windows[0], scheduler_surfaces[0],
                                          resized_width, resized_height, resized_target),
                       "observe resize-boundary dimensions") ||
                !check(resized_width != previous_width || resized_height != previous_height,
                       "resize-boundary dimensions changed")) {
                result = 36;
                goto cleanup;
            }
            nk_surface_frame resized_frame = NK_INVALID_HANDLE;
            nk_surface_frame_target resized_frame_target{};
            resized_frame_target.struct_size = sizeof(resized_frame_target);
            if (!check(nk_surface_acquire_frame(scheduler_surfaces[0], &resized_frame,
                                                &resized_frame_target) == NK_OK,
                       "acquire resized render-owned surface") ||
                !check(resized_frame_target.width == resized_width &&
                           resized_frame_target.height == resized_height,
                       "resized render-owned frame target")) {
                if (resized_frame != NK_INVALID_HANDLE)
                    (void)nk_surface_cancel_frame(resized_frame);
                result = 36;
                goto cleanup;
            }
            if (!check(nk_surface_cancel_frame(resized_frame) == NK_OK,
                       "cancel resized render-owned surface")) {
                result = 36;
                goto cleanup;
            }
            if (!check(nkgpu_surface_resize(scheduler_surfaces[0], scheduler_window_options.width,
                                            scheduler_window_options.height) == NKGPU_OK,
                       "restore resize-boundary surface")) {
                result = 36;
                goto cleanup;
            }
            int32_t restored_width = 0;
            int32_t restored_height = 0;
            nk_surface_frame_target restored_target{};
            if (!wait_surface_ready(scheduler_windows[0], scheduler_surfaces[0], restored_width,
                                    restored_height, restored_target)) {
                result = 36;
                goto cleanup;
            }
        }

        /* The next standalone submission drains completed work before acquiring
           another frame on the same surface, even without an intervening poll. */
        if (!result) {
            BlockingRenderTask orphan_blocker{};
            if (!start_blocking_render_task(orphan_blocker)) {
                result = 35;
                goto cleanup;
            }
            nkui_renderer_stats before_orphan_stats{};
            if (!check(nkui_renderer_get_stats(renderer, &before_orphan_stats) == NKUI_OK,
                       "read pre-orphan stats")) {
                {
                    std::lock_guard lock(orphan_blocker.mutex);
                    orphan_blocker.release = true;
                }
                orphan_blocker.condition.notify_one();
                result = 35;
                goto cleanup;
            }
            nk::core::reset_render_surface_api_violations();
            nk::core::set_render_surface_api_guard(true);
            nkgpu_test_forbid_surface_target_queries();
            if (!check(nkui_renderer_render_frame(renderer, scheduler_list, scheduler_surfaces[0],
                                                  &scheduler_frame) == NKUI_OK,
                       "submit orphan completion frame")) {
                nk::core::set_render_surface_api_guard(false);
                nkgpu_test_allow_surface_target_queries();
                {
                    std::lock_guard lock(orphan_blocker.mutex);
                    orphan_blocker.release = true;
                }
                orphan_blocker.condition.notify_one();
                result = 35;
                goto cleanup;
            }
            {
                std::lock_guard lock(orphan_blocker.mutex);
                orphan_blocker.release = true;
            }
            orphan_blocker.condition.notify_one();
            RenderTask orphan_barrier{};
            orphan_barrier.function = [](RenderTask &task) noexcept { task.success = true; };
            if (!dispatch_render_task(orphan_barrier)) {
                nk::core::set_render_surface_api_guard(false);
                nkgpu_test_allow_surface_target_queries();
                result = 35;
                goto cleanup;
            }

            if (!check(nkui_renderer_render_frame(renderer, scheduler_list, scheduler_surfaces[0],
                                                  &scheduler_frame) == NKUI_OK,
                       "submit post-orphan frame")) {
                nk::core::set_render_surface_api_guard(false);
                nkgpu_test_allow_surface_target_queries();
                result = 35;
                goto cleanup;
            }
            RenderTask post_orphan_barrier{};
            post_orphan_barrier.function = [](RenderTask &task) noexcept { task.success = true; };
            if (!dispatch_render_task(post_orphan_barrier)) {
                nk::core::set_render_surface_api_guard(false);
                nkgpu_test_allow_surface_target_queries();
                result = 35;
                goto cleanup;
            }
            nk_event completion_event{};
            completion_event.struct_size = sizeof(completion_event);
            if (!check(nk_poll_event(&completion_event) == NK_OK, "drain post-orphan completion")) {
                nk::core::set_render_surface_api_guard(false);
                nkgpu_test_allow_surface_target_queries();
                result = 35;
                goto cleanup;
            }
            nk_event_release(&completion_event);
            const uint64_t orphan_surface_call_violations =
                nk::core::render_surface_api_violations();
            nk::core::set_render_surface_api_guard(false);
            nkgpu_test_allow_surface_target_queries();
            nkui_renderer_stats orphan_stats{};
            nk_surface_frame probe_frame = NK_INVALID_HANDLE;
            nk_surface_frame_target probe_target{};
            probe_target.struct_size = sizeof(probe_target);
            if (!check(orphan_surface_call_violations == 0,
                       "orphan completion render surface API ownership") ||
                !check(nkui_renderer_get_stats(renderer, &orphan_stats) == NKUI_OK,
                       "read post-orphan stats") ||
                !check(!shared_native_device || orphan_stats.render_submission_failures ==
                           before_orphan_stats.render_submission_failures,
                       "completion on the shared device") ||
                !check(orphan_stats.render_submission_cancellations -
                           before_orphan_stats.render_submission_cancellations ==
                       orphan_stats.render_submission_failures -
                           before_orphan_stats.render_submission_failures,
                       "failed completed frames are cancelled") ||
                !check(nk_surface_acquire_frame(scheduler_surfaces[0], &probe_frame,
                                                &probe_target) == NK_OK,
                       "acquire after orphan completion")) {
                if (probe_frame != NK_INVALID_HANDLE)
                    (void)nk_surface_cancel_frame(probe_frame);
                result = 35;
                goto cleanup;
            }
            if (!check(nk_surface_cancel_frame(probe_frame) == NK_OK,
                       "cancel orphan probe frame")) {
                result = 35;
                goto cleanup;
            }
        }

        /* Device loss is recoverable at the scheduler boundary: the first
           submission observes the invalidated renderer, and the next sealed
           plan retires it and creates a fresh GPU renderer on RENDER. */
        if (!result) {
            if (!check(nkui_renderer_create(&recovery_renderer) == NKUI_OK,
                       "create recovery renderer")) {
                result = 31;
                goto cleanup;
            }
            nk::core::reset_render_surface_api_violations();
            nk::core::set_render_surface_api_guard(true);
            nkgpu_test_forbid_surface_target_queries();
            const nk_surface recovery_surface =
                shared_native_device ? scheduler_surfaces[1] : surface;
            const int32_t recovery_width =
                shared_native_device ? scheduler_width[1] : surface_width;
            const int32_t recovery_height =
                shared_native_device ? scheduler_height[1] : surface_height;
            const nkui_frame_info recovery_frame{
                sizeof(recovery_frame),
                static_cast<float>(scheduler_window_options.width),
                static_cast<float>(scheduler_window_options.height),
                recovery_width,
                recovery_height,
                1.0f};
            auto submit_and_drain = [&](nkui_renderer frame_renderer, const char *operation) {
                if (nkui_renderer_render_frame(frame_renderer, scheduler_list, recovery_surface,
                                               &recovery_frame) != NKUI_OK) {
                    std::fprintf(stderr, "backend renderer smoke: %s submission failed\n",
                                 operation);
                    return false;
                }
                RenderTask barrier{};
                barrier.function = [](RenderTask &task) noexcept { task.success = true; };
                if (!dispatch_render_task(barrier))
                    return false;
                nk_event completion_event{};
                completion_event.struct_size = sizeof(completion_event);
                if (nk_poll_event(&completion_event) != NK_OK)
                    return false;
                nk_event_release(&completion_event);
                return true;
            };
            if (!submit_and_drain(recovery_renderer, "recovery warmup") ||
                !check(nk::core::render_surface_api_violations() == 0,
                       "recovery warmup render surface API ownership")) {
                nk::core::set_render_surface_api_guard(false);
                nkgpu_test_allow_surface_target_queries();
                result = 31;
                goto cleanup;
            }
            nkui_renderer_stats before_loss_stats{};
            if (!check(nkui_renderer_get_stats(recovery_renderer, &before_loss_stats) == NKUI_OK,
                       "read pre-loss stats")) {
                result = 31;
                goto cleanup;
            }
            nkgpu_test_invalidate_all();
            nk::core::reset_render_surface_api_violations();
            if (!submit_and_drain(recovery_renderer, "device-loss") ||
                !check(nk::core::render_surface_api_violations() == 0,
                       "device-loss render surface API ownership")) {
                nk::core::set_render_surface_api_guard(false);
                nkgpu_test_allow_surface_target_queries();
                result = 31;
                goto cleanup;
            }
            nkui_renderer_stats after_loss_stats{};
            if (!check(nkui_renderer_get_stats(recovery_renderer, &after_loss_stats) == NKUI_OK,
                       "read post-loss stats") ||
                !check(after_loss_stats.render_submissions ==
                           before_loss_stats.render_submissions + 1,
                       "device-loss submission count") ||
                !check(after_loss_stats.render_submission_executions ==
                           before_loss_stats.render_submission_executions + 1,
                       "device-loss execution count")) {
                nk::core::set_render_surface_api_guard(false);
                nkgpu_test_allow_surface_target_queries();
                result = 32;
                goto cleanup;
            }
            if (!submit_and_drain(recovery_renderer, "device-loss recovery") ||
                !check(nk::core::render_surface_api_violations() == 0,
                       "recovery render surface API ownership")) {
                nk::core::set_render_surface_api_guard(false);
                nkgpu_test_allow_surface_target_queries();
                result = 33;
                goto cleanup;
            }
            nkui_renderer_stats recovered_stats{};
            nk::core::set_render_surface_api_guard(false);
            nkgpu_test_allow_surface_target_queries();
            if (!check(nkui_renderer_get_stats(recovery_renderer, &recovered_stats) == NKUI_OK,
                       "read recovered stats") ||
                !check(recovered_stats.render_submissions ==
                           before_loss_stats.render_submissions + 2,
                       "recovery submission count") ||
                !check(recovered_stats.render_submission_executions ==
                           before_loss_stats.render_submission_executions + 2,
                       "recovery execution count") ||
                !check(recovered_stats.device_losses > before_loss_stats.device_losses,
                       "device-loss accounting") ||
                !check(recovered_stats.gpu_frames >= before_loss_stats.gpu_frames + 1,
                       "recovery completed frame")) {
                std::fprintf(
                    stderr,
                    "backend renderer smoke: loss stats before=(sub=%llu exec=%llu "
                    "fail=%llu passes=%llu draws=%llu frames=%llu losses=%llu) "
                    "after=(sub=%llu exec=%llu fail=%llu passes=%llu draws=%llu "
                    "frames=%llu losses=%llu) recovered=(sub=%llu exec=%llu fail=%llu "
                    "passes=%llu draws=%llu frames=%llu losses=%llu)\n",
                    static_cast<unsigned long long>(before_loss_stats.render_submissions),
                    static_cast<unsigned long long>(before_loss_stats.render_submission_executions),
                    static_cast<unsigned long long>(before_loss_stats.render_submission_failures),
                    static_cast<unsigned long long>(before_loss_stats.gpu_passes),
                    static_cast<unsigned long long>(before_loss_stats.gpu_draw_calls),
                    static_cast<unsigned long long>(before_loss_stats.gpu_frames),
                    static_cast<unsigned long long>(before_loss_stats.device_losses),
                    static_cast<unsigned long long>(after_loss_stats.render_submissions),
                    static_cast<unsigned long long>(after_loss_stats.render_submission_executions),
                    static_cast<unsigned long long>(after_loss_stats.render_submission_failures),
                    static_cast<unsigned long long>(after_loss_stats.gpu_passes),
                    static_cast<unsigned long long>(after_loss_stats.gpu_draw_calls),
                    static_cast<unsigned long long>(after_loss_stats.gpu_frames),
                    static_cast<unsigned long long>(after_loss_stats.device_losses),
                    static_cast<unsigned long long>(recovered_stats.render_submissions),
                    static_cast<unsigned long long>(recovered_stats.render_submission_executions),
                    static_cast<unsigned long long>(recovered_stats.render_submission_failures),
                    static_cast<unsigned long long>(recovered_stats.gpu_passes),
                    static_cast<unsigned long long>(recovered_stats.gpu_draw_calls),
                    static_cast<unsigned long long>(recovered_stats.gpu_frames),
                    static_cast<unsigned long long>(recovered_stats.device_losses));
                result = 34;
                goto cleanup;
            }
        }
    }
cleanup:
    nk::core::set_render_surface_api_guard(false);
    if (renderer.id && nkui_renderer_destroy(renderer) != NKUI_OK)
        result = result ? result : 20;
    if (recovery_renderer.id && nkui_renderer_destroy(recovery_renderer) != NKUI_OK)
        result = result ? result : 20;
    if (scheduler_list.id && nkui_display_list_destroy(scheduler_list) != NKUI_OK)
        result = result ? result : 21;
    if (list.id && nkui_display_list_destroy(list) != NKUI_OK)
        result = result ? result : 22;
    if (imported_surface.id && nkui_resource_destroy(imported_surface) != NKUI_OK)
        result = result ? result : 23;
    if (scheduler_image.id && nkui_resource_destroy(scheduler_image) != NKUI_OK)
        result = result ? result : 23;
    if (producer.id) {
        destroy_task.surface = surface;
        destroy_task.producer = producer;
        destroy_task.image_resource = image_resource;
        destroy_task.function = &destroy_offscreen_resources;
        if (!dispatch_render_task(destroy_task))
            result = result ? result : 24;
    }
    if (surface && nk_surface_destroy(surface) != NK_OK)
        result = result ? result : 25;
    if (window && nk_window_destroy(window) != NK_OK)
        result = result ? result : 26;
    /* The second scheduler surface may share the first's device, which then closes last. */
    for (size_t index = 2; index-- > 0;) {
        if (scheduler_surfaces[index] && nk_surface_destroy(scheduler_surfaces[index]) != NK_OK)
            result = result ? result : 27;
        if (scheduler_windows[index] && nk_window_destroy(scheduler_windows[index]) != NK_OK)
            result = result ? result : 28;
    }
    if (initialized)
        nk_shutdown();
    if (!result && !run_shutdown_orphan_completion_test())
        result = 35;
    if (!result && !run_renderer_release_test())
        result = 36;
    return result;
}
