// Frames built from a display list: nkui_renderer_render_frame, nkui_frame_step_display_list, nkui_renderer_render.

#include "api_internal.h"

#include "nativekit_time.h"

#include "core/executor.hpp"
#include "core/frame_backend.hpp"
#include "prepare/image_pixels.h"
#include "prepare/text_raster.h"
#include "render/render_plan_executor.h"

#include <algorithm>
#include <cmath>
#include <cstdio>
#include <limits>

using namespace nkui_api;

namespace {

std::array<float, 6> device_transform(const std::array<float, 6> &transform, float pixel_scale) {
    std::array<float, 6> result = transform;
    for (float &value : result)
        value *= pixel_scale;
    return result;
}

} // namespace

static nkui_result renderer_render_frame_impl(nkui_renderer renderer, nkui_display_list list,
                                              nk_surface surface, const nkui_frame_info *frame_info,
                                              bool load_existing,
                                              const nk_surface_frame_target *acquired_target,
                                              nk_surface_frame_step *out_step = nullptr) {
    if (!frame_info || frame_info->struct_size < sizeof(*frame_info) ||
        !std::isfinite(frame_info->logical_width) || !std::isfinite(frame_info->logical_height) ||
        !std::isfinite(frame_info->pixel_scale) || frame_info->logical_width <= 0.0f ||
        frame_info->logical_height <= 0.0f || frame_info->framebuffer_width <= 0 ||
        frame_info->framebuffer_height <= 0 || frame_info->pixel_scale <= 0.0f)
        return NKUI_ERROR_INVALID_ARGUMENT;
    const int32_t width = frame_info->framebuffer_width;
    const int32_t height = frame_info->framebuffer_height;
    const bool threaded = out_step || nk::core::render_executor_physical();
    if (!acquired_target &&
        (!surface || nk_surface_set_frame_mode(surface, NK_SURFACE_FRAME_ON_DEMAND) != NK_OK))
        return NKUI_ERROR_INVALID_ARGUMENT;
    nk_surface_frame frame = NK_INVALID_HANDLE;
    uint64_t frame_acquired_at_ns = 0;
    struct AcquiredFrameGuard {
        nk_surface_frame frame = NK_INVALID_HANDLE;
        bool handed_off = false;
        ~AcquiredFrameGuard() {
            if (frame != NK_INVALID_HANDLE && !handed_off)
                nk_surface_cancel_frame(frame);
        }
    } frame_guard;
    nk_surface_frame_target frame_target{};
    frame_target.struct_size = sizeof(frame_target);
    if (acquired_target) {
        frame_target = *acquired_target;
        if (frame_target.width != width || frame_target.height != height)
            return NKUI_ERROR_INVALID_ARGUMENT;
    } else if (threaded) {
        nk::core::drain_standalone_frame_completions();
#if defined(__ANDROID__)
        /* The first frame can outlast the next Android frame callback. A frame still in flight on this
           surface is retryable, not a rendering failure. */
        if (nk::core::surface_has_open_frame(surface))
            return NKUI_ERROR_RESOURCE_LIMIT;
#endif
        const nk_result acquire_status = nk_surface_acquire_frame(surface, &frame, &frame_target);
        if (acquire_status != NK_OK) {
            /* A completion can be retained concurrently after the initial
               platform turn. Drain once more before declaring the surface
               unavailable, so an orphaned prior ticket cannot strand it. */
            nk::core::drain_standalone_frame_completions();
            const nk_result retry_status = nk_surface_acquire_frame(surface, &frame, &frame_target);
            if (retry_status != NK_OK)
                return map_surface_status(retry_status);
        }
        frame_guard.frame = frame;
        frame_acquired_at_ns = nk_time_now_ns();
    } else {
        const nk_result current_status = nk_surface_make_current(surface);
        if (current_status != NK_OK)
            return map_surface_status(current_status);
        const nk_result target_status = nk_surface_get_frame_target(surface, &frame_target);
        if (target_status != NK_OK)
            return map_surface_status(target_status);
    }
    const uint64_t build_started_at_ns = nk_time_now_ns();
    std::unique_lock<std::mutex> renderer_lock(renderers_mutex, std::defer_lock);
    std::unique_lock<std::mutex> lists_lock(lists_mutex, std::defer_lock);
    std::unique_lock<std::mutex> resources_lock(resources_mutex, std::defer_lock);
    std::lock(renderer_lock, lists_lock, resources_lock);
    std::unique_lock<std::mutex> cpu_lock(renderer_cpu_mutex);
    auto *renderer_slot = resolve(renderer);
    auto *list_slot = resolve(list);
    if (!renderer_slot || !list_slot)
        return NKUI_ERROR_INVALID_HANDLE;
    if (!threaded)
        discard_stale_renderer(*renderer_slot, frame_target);
    if (!threaded && !renderer_slot->renderer) {
        auto ui_renderer = nkui::create_ui_renderer(surface, acquired_target);
        if (!ui_renderer)
            return NKUI_ERROR_RENDERING;
        renderer_slot->renderer = std::move(ui_renderer);
        renderer_slot->backend_api = frame_target.api;
        renderer_slot->backend_device = frame_target.device;
        renderer_slot->backend_native_device = frame_target.native_device;
        renderer_slot->backend_native_context = frame_target.native_context;
        renderer_slot->backend_context_generation = frame_target.reserved[0];
    }
    const nkui::ResourceId main_target =
        nkui::make_resource_id(nkui::ResourceKind::RenderTarget, 1, 1);
    const bool has_backdrop = list_slot->list->has_backdrop_effects();
    const nkui::ResourceId compile_target = has_backdrop ? backdrop_root_target() : main_target;
    nkui::RenderPlan plan;
    if (!renderer_slot->compositor.compile(*list_slot->list, compile_target, plan))
        return NKUI_ERROR_INVALID_TRANSACTION;
    if (has_backdrop)
        append_backdrop_window_composite(plan, compile_target, main_target, load_existing);
    accumulate_render_plan_stats(renderer_slot->stats, plan);
    // Compositor geometry is expressed in logical pixels. Resolve bounded
    // transient targets to physical dimensions only at the frame boundary,
    // where the device pixel ratio is known.
    for (auto &pass : plan.passes) {
        if (pass.target_descriptor.logical_width > 0.0f) {
            const double width =
                static_cast<double>(pass.target_descriptor.logical_width) * frame_info->pixel_scale;
            const double height = static_cast<double>(pass.target_descriptor.logical_height) *
                                  frame_info->pixel_scale;
            if (!std::isfinite(width) || !std::isfinite(height) || width > INT32_MAX ||
                height > INT32_MAX)
                return NKUI_ERROR_INVALID_ARGUMENT;
            pass.target_descriptor.width = std::max(1, static_cast<int>(std::ceil(width)));
            pass.target_descriptor.height = std::max(1, static_cast<int>(std::ceil(height)));
        }
        if (!nkui::scale_render_plan_parameters(pass, frame_info->pixel_scale))
            return NKUI_ERROR_INVALID_ARGUMENT;
    }
    if (!nkui::resolve_render_target_sampling(plan, frame_info->pixel_scale))
        return NKUI_ERROR_INVALID_ARGUMENT;
    add_effect_cache_pixel_scale(plan, frame_info->pixel_scale);
    ++renderer_slot->stats.display_list_count;
    renderer_slot->stats.display_list_bytes += list_slot->list->size();
    for (const auto &pass : plan.passes)
        renderer_slot->stats.render_plan_commands += pass.commands.size();
    if (load_existing && !plan.passes.empty())
        plan.passes.front().load_existing = true;

    nkui::FrameResources frame_resources;
    nkui::OwnedFrameResources owned_resources;
    bool sealable = true;
    std::vector<std::shared_ptr<nkui::PreparedPath>> prepared_paths;
    std::vector<std::shared_ptr<nkui::PreparedTexture>> prepared_images;
    std::vector<nkui::TextEngine *> text_engines;
    std::vector<std::shared_ptr<nkui::TextEngine>> text_engine_owners;
    struct OwnedTextBind {
        nkui::ResourceId id{};
        ResourceSlot *layout = nullptr;
        std::shared_ptr<nkui::PreparedGlyphs> glyphs;
        uint64_t content_generation = 0;
    };
    std::vector<OwnedTextBind> owned_text_binds;
    struct OwnedRowBind {
        nkui::ResourceId id{};
        ResourceSlot *layout = nullptr;
        std::shared_ptr<const nkui::PreparedGlyphs> glyphs;
        uint32_t line_index = 0;
        float pixel_scale = 1.0f;
        uint64_t content_generation = 0;
        nkui::GlyphWindow window;
    };
    std::vector<OwnedRowBind> owned_row_binds;
    uint16_t prepared_slot = 1;
    bool valid = true;

    // Mask images are pass metadata rather than draw commands, so prepare them
    // before the ordinary command-resource walk below.
    for (const auto &pass : plan.passes) {
        if (pass.kind != nkui::RenderPassKind::Mask || pass.mask.kind != nkui::MaskKind::Image)
            continue;
        auto *image =
            resolve_retained(nkui_resource{pass.mask.image.value}, nkui::ResourceKind::Image);
        if (!image) {
            valid = false;
            break;
        }
        auto prepared = std::make_shared<nkui::PreparedTexture>();
        if (!prepared) {
            valid = false;
            break;
        }
        prepared->token = pass.mask.image.value;
        prepared->type = nkui::PreparedTextureType::Rgba;
        prepared->width = static_cast<int>(image->image_width);
        prepared->height = static_cast<int>(image->image_height);
        prepared->generation = 1;
        prepared->dirty = true;
        if (image->image_format == NKUI_IMAGE_R8) {
            prepared->pixels.resize(image->pixels.size() * 4);
            for (size_t index = 0; index < image->pixels.size(); ++index) {
                prepared->pixels[index * 4 + 0] = 255;
                prepared->pixels[index * 4 + 1] = 255;
                prepared->pixels[index * 4 + 2] = 255;
                prepared->pixels[index * 4 + 3] = image->pixels[index];
            }
        } else {
            prepared->pixels = image->pixels;
        }
        auto *prepared_image = prepared.get();
        prepared_images.push_back(std::move(prepared));
        if (!frame_resources.bind_image(pass.mask.image, *prepared_image,
                                        static_cast<uint64_t>(pass.mask.image.value))) {
            valid = false;
            break;
        }
        if (!owned_resources.bind_image(pass.mask.image, prepared_images.back(),
                                        static_cast<uint64_t>(pass.mask.image.value)))
            sealable = false;
    }

    for (auto &pass : plan.passes) {
        for (size_t command_index = 0; command_index < pass.commands.size(); ++command_index) {
            auto &command = pass.commands[command_index];
            command.scissor_x *= frame_info->pixel_scale;
            command.scissor_y *= frame_info->pixel_scale;
            command.scissor_width *= frame_info->pixel_scale;
            command.scissor_height *= frame_info->pixel_scale;
            if (command.kind == nkui::RenderCommandKind::Path ||
                command.kind == nkui::RenderCommandKind::StrokePath) {
                auto *path = resolve_retained(nkui_resource{command.resource.value},
                                              nkui::ResourceKind::Path);
                auto *paint = command.paint.value
                                  ? resolve_retained(nkui_resource{command.paint.value},
                                                     nkui::ResourceKind::Paint)
                                  : nullptr;
                if (!path || (command.paint.value && !paint) || !prepared_slot) {
                    valid = false;
                    break;
                }
                const auto transform = device_transform(command.transform, frame_info->pixel_scale);
                const auto tessellation = tessellation_transform(transform);
                const nkui_resource path_handle{command.resource.value};
                const auto cached =
                    prepare_cached_path(*renderer_slot, path_handle, *path, tessellation,
                                        frame_info->pixel_scale, command);
                if (!cached) {
                    valid = false;
                    break;
                }
                auto prepared = std::make_shared<nkui::PreparedPath>();
                const auto kind = command.kind == nkui::RenderCommandKind::StrokePath
                                      ? nkui::PreparedPathKind::Stroke
                                      : nkui::PreparedPathKind::Fill;
                if (!prepared ||
                    !prepared->set_view(kind, cached->geometry, paint_color(paint, tessellation))) {
                    valid = false;
                    break;
                }
                auto *prepared_path = prepared.get();
                prepared_paths.push_back(std::move(prepared));
                const nkui::ResourceId prepared_id =
                    nkui::make_resource_id(nkui::ResourceKind::Path, 0x0FFE, prepared_slot++);
                command.resource = prepared_id;
                command.transform = placement_transform(transform);
                valid = frame_resources.bind_path(prepared_id, *prepared_path, 0,
                                                  command.content_generation);
                if (valid && !owned_resources.bind_path(prepared_id, prepared_paths.back(), 0,
                                                        static_cast<uint64_t>(path_handle.id)))
                    sealable = false;
            } else if (command.kind == nkui::RenderCommandKind::Image) {
                const uint32_t source_resource = command.resource.value;
                auto *image = resolve_retained(nkui_resource{command.resource.value},
                                               nkui::ResourceKind::Image);
                if (!image || !prepared_slot) {
                    valid = false;
                    break;
                }
                auto prepared = std::make_shared<nkui::PreparedTexture>();
                if (!prepared) {
                    valid = false;
                    break;
                }
                prepared->token = command.resource.value;
                prepared->type = nkui::PreparedTextureType::Rgba;
                prepared->width = static_cast<int>(image->image_width);
                prepared->height = static_cast<int>(image->image_height);
                prepared->generation = 1;
                prepared->dirty = true;
                prepared->flags |= nkui::PreparedImageFlags::Premultiplied;
                if (image->image_filter == NKUI_IMAGE_FILTER_NEAREST)
                    prepared->flags |= nkui::PreparedImageFlags::Nearest;
                prepared->pixels = image->image_format == NKUI_IMAGE_R8
                                       ? nkui::prepare_alpha8_pixels(image->pixels)
                                       : nkui::prepare_rgba8_pixels(image->pixels);
                auto *prepared_image = prepared.get();
                prepared_images.push_back(std::move(prepared));
                const nkui::ResourceId prepared_id =
                    nkui::make_resource_id(nkui::ResourceKind::Image, 0x0FFE, prepared_slot++);
                command.resource = prepared_id;
                command.transform = device_transform(command.transform, frame_info->pixel_scale);
                valid = frame_resources.bind_image(prepared_id, *prepared_image,
                                                   static_cast<uint64_t>(source_resource));
                if (valid && !owned_resources.bind_image(prepared_id, prepared_images.back(),
                                                         static_cast<uint64_t>(source_resource)))
                    sealable = false;
            } else if (command.kind == nkui::RenderCommandKind::BoxShadow ||
                       command.kind == nkui::RenderCommandKind::RectBorder) {
                command.transform = device_transform(command.transform, frame_info->pixel_scale);
            } else if (command.kind == nkui::RenderCommandKind::GlyphBatch) {
                const uint32_t source_resource = command.resource.value;
                auto *layout = resolve_retained(nkui_resource{command.resource.value},
                                                nkui::ResourceKind::TextLayout);
                if (!layout || !layout->text) {
                    valid = false;
                    break;
                }
                const auto transform = device_transform(command.transform, frame_info->pixel_scale);
                const auto scale = nkui::text_raster_scale_for_transform(transform.data());
                if (!scale.key) {
                    valid = false;
                    break;
                }
                const int32_t raster_scale_key = scale.key;
                const float raster_scale = scale.value;
                const auto visible = visible_text_line_range(*layout, command, transform,
                                                               *frame_info, pass.target_descriptor);
                const auto row_count = visible.second - visible.first;
                const auto base_window = visible_text_window(command, transform, *frame_info,
                                                             pass.target_descriptor);
                // A row keeps its own immutable glyph snapshot and cache key.
                // Leave short one-row views and unusually large ranges on the bounded
                // aggregate path so transient resource IDs cannot overflow. A one-row
                // view of a very long line takes the row path to be windowed.
                if ((row_count > 1 || (row_count == 1 && layout->text->text_count() > 2048)) &&
                    row_count <= std::numeric_limits<uint16_t>::max() - prepared_slot) {
                    std::vector<nkui::RenderCommand> row_commands;
                    row_commands.reserve(row_count);
                    for (uint32_t row_index = visible.first; row_index < visible.second; ++row_index) {
                        const auto bounds = layout->text->line_bounds(row_index);
                        const auto window = row_window(base_window, bounds.x);
                        auto row = layout->text->published_glyphs_for_line(
                            layout->text->active_layout_id(), row_index, 0, 0, raster_scale,
                            nkui::GlyphMode::Alpha, glyph_tint_from_color(layout->text_color),
                            layout->text_color_ranges, nkui::GlyphPreparation::Rasterize, window);
                        if (!row) {
                            valid = false;
                            break;
                        }
                        auto row_command = command;
                        row_command.resource = nkui::make_resource_id(
                            nkui::ResourceKind::TextLayout, 0x0FFE, prepared_slot++);
                        // Row origins stay in layout units; the device transform applies zoom.
                        row_command.x += bounds.x;
                        row_command.y += bounds.y;
                        row_command.width = bounds.width;
                        row_command.height = bounds.height;
                        row_command.transform = transform;
                        const uint64_t content_generation =
                            (static_cast<uint64_t>(source_resource) << 32) ^ row->publication_key;
                        row_command.content_generation = content_generation;
                        valid = frame_resources.bind_text(row_command.resource, *row,
                                                          content_generation, {source_resource});
                        if (!valid)
                            break;
                        owned_row_binds.push_back({row_command.resource, layout, std::move(row),
                                                   row_index, raster_scale, content_generation, window});
                        row_commands.push_back(std::move(row_command));
                    }
                    if (!valid)
                        break;
                    retain_text_engine(layout->text, text_engines, text_engine_owners);
                    command = std::move(row_commands.front());
                    pass.commands.insert(pass.commands.begin() + command_index + 1,
                                         std::make_move_iterator(row_commands.begin() + 1),
                                         std::make_move_iterator(row_commands.end()));
                    renderer_slot->stats.render_plan_commands += row_count - 1;
                    command_index += row_count - 1;
                    continue;
                }
                auto viewport_glyphs = prepare_visible_text(*layout, command, transform,
                                                            *frame_info, pass.target_descriptor, raster_scale_key, raster_scale);
                valid = viewport_glyphs != nullptr;
                if (!valid)
                    break;
                auto *glyphs = viewport_glyphs.get();
                const nkui::ResourceId prepared_id =
                    nkui::make_resource_id(nkui::ResourceKind::TextLayout, 0x0FFE, prepared_slot++);
                const uint64_t content_generation =
                    (static_cast<uint64_t>(source_resource) << 32) ^
                    layout->text->layout_generation() ^
                    (layout->text->font_collection_generation() +
                     layout->text_content_revision * UINT64_C(0x9e3779b97f4a7c15));
                valid = frame_resources.bind_text(prepared_id, *glyphs, content_generation);
                if (valid)
                    owned_text_binds.push_back({prepared_id, layout, std::move(viewport_glyphs),
                                                content_generation});
                command.resource = prepared_id;
                // Skribidi's pixel scale changes atlas raster density while
                // preserving layout geometry. Keep the draw origin in layout
                // coordinates and apply the complete device transform here;
                // baking raster_scale into x/y or replacing the transform with
                // a correction scales positions but leaves glyph geometry small.
                command.transform = transform;
                retain_text_engine(layout->text, text_engines, text_engine_owners);
            } else if (command.kind == nkui::RenderCommandKind::CompositeTarget &&
                       command.resource.value < (UINT32_C(4) << 28)) {
                valid = false;
                break;
            } else if (command.kind == nkui::RenderCommandKind::CompositeTarget) {
                const uint16_t target_slot = static_cast<uint16_t>(command.resource.value);
                if (target_slot < nkui::kFirstTransientRenderTargetSlot &&
                    command.resource.value != compile_target.value) {
                    auto *surface_slot = resolve_retained(nkui_resource{command.resource.value},
                                                          nkui::ResourceKind::RenderTarget);
                    if (!surface_slot) {
                        valid = false;
                        break;
                    }
                    if (surface_slot->graphics_image.id) {
                        valid = frame_resources.bind_graphics_image(
                            command.resource, surface_slot->graphics_image,
                            static_cast<uint64_t>(surface_slot->graphics_image.id));
                        if (valid && !owned_resources.bind_graphics_image(
                                         command.resource, surface_slot->graphics_image,
                                         static_cast<uint64_t>(surface_slot->graphics_image.id)))
                            sealable = false;
                    } else if (surface_slot->surface) {
                        const nk_graphics_image published = surface_slot->surface->retained_image();
                        if (published.id) {
                            const auto generation =
                                static_cast<uint64_t>(surface_slot->surface->generation());
                            valid = frame_resources.bind_graphics_image(command.resource, published,
                                                                        generation);
                            if (valid && !owned_resources.bind_graphics_image(
                                             command.resource, published, generation))
                                sealable = false;
                        } else {
                            const std::weak_ptr<const void> owner = surface_slot->surface;
                            valid = frame_resources.bind_surface(
                                command.resource, *surface_slot->surface,
                                static_cast<uint64_t>(surface_slot->surface->generation()), owner);
                            if (valid && !owned_resources.bind_surface_snapshot(
                                             command.resource, *surface_slot->surface, owner))
                                sealable = false;
                        }
                    } else {
                        valid = false;
                    }
                    if (!valid)
                        break;
                }
                if (command.width > 0.0f && command.height > 0.0f) {
                    command.transform =
                        device_transform(command.transform, frame_info->pixel_scale);
                } else {
                    command.x *= frame_info->pixel_scale;
                    command.y *= frame_info->pixel_scale;
                    command.width *= frame_info->pixel_scale;
                    command.height *= frame_info->pixel_scale;
                }
            }
        }
        if (!valid)
            break;
    }
    if (!valid)
        return text_resource_failure(NKUI_ERROR_INVALID_HANDLE);
    for (auto &bind : owned_text_binds) {
        if (!bind.layout->text->prepared_glyphs_current(*bind.glyphs)) {
            // Atlas preparation elsewhere in this frame can retire an earlier
            // snapshot. Rebuild privately, leaving any sealed frame immutable.
            auto refreshed = std::make_shared<nkui::PreparedGlyphs>();
            const auto &old = *bind.glyphs;
            valid = bind.layout->text->prepare_glyphs_for_lines(
                old.first_line, old.end_line, old.origin_x, old.origin_y,
                old.pixel_scale, old.mode, *refreshed);
            if (!valid)
                break;
            tint_text_glyphs(*refreshed, bind.layout->text_color,
                             bind.layout->text_color_ranges);
            bind.glyphs = std::move(refreshed);
            valid = frame_resources.bind_text(bind.id, *bind.glyphs,
                                              bind.content_generation);
            if (!valid)
                break;
        }
    }
    if (!valid)
        return text_resource_failure(NKUI_ERROR_RENDERING);
    for (auto &bind : owned_row_binds) {
        if (!bind.layout->text->prepared_glyphs_current(*bind.glyphs)) {
            bind.glyphs = bind.layout->text->published_glyphs_for_line(
                bind.layout->text->active_layout_id(), bind.line_index, 0, 0,
                bind.pixel_scale, nkui::GlyphMode::Alpha,
                glyph_tint_from_color(bind.layout->text_color),
                bind.layout->text_color_ranges, nkui::GlyphPreparation::Rasterize, bind.window);
            if (!bind.glyphs ||
                !frame_resources.bind_text(bind.id, *bind.glyphs,
                                           bind.content_generation,
                                           frame_resources.source_identity(bind.id)))
                return NKUI_ERROR_RENDERING;
        }
    }
    // The viewport is already a shared prepared buffer. Sealing it here avoids
    // republishing every visible row into a second complete glyph buffer.
    for (const auto &bind : owned_text_binds) {
        if (!sealable)
            break;
        if (!owned_resources.bind_text(bind.id, bind.glyphs, bind.content_generation,
                                       frame_resources.source_identity(bind.id)))
            sealable = false;
    }
    for (const auto &bind : owned_row_binds) {
        if (!sealable)
            break;
        if (!owned_resources.bind_text(bind.id, bind.glyphs, bind.content_generation,
                                       frame_resources.source_identity(bind.id)))
            sealable = false;
    }
    if (!sealable && threaded)
        return NKUI_ERROR_RENDERING;
    if (!threaded) {
        const bool new_backend = !renderer_slot->renderer->valid();
        if (new_backend && !renderer_slot->renderer->initialize())
            return map_renderer_failure(renderer_slot->renderer.get());
        if (new_backend) {
            const nkui_result effects_result = register_custom_effects(*renderer_slot);
            if (effects_result != NKUI_OK)
                return effects_result;
        }
        for (auto *engine : text_engines) {
            if (!renderer_slot->renderer->uploadAtlases(*engine))
                return map_renderer_failure(renderer_slot->renderer.get());
        }
    }
    if (sealable) {
        nkui::RenderPlanSealError seal_error;
        auto sealed =
            nkui::SealedRenderPlan::seal(std::move(plan), std::move(owned_resources), &seal_error);
        if (!sealed)
            return NKUI_ERROR_OUT_OF_MEMORY;
        if (threaded) {
            auto submission = std::make_unique<RenderSubmission>(RenderSubmission{renderer,
                                                    surface,
                                                    frame,
                                                    frame_target,
                                                    std::move(sealed),
                                                    std::move(text_engines),
                                                    std::move(text_engine_owners),
                                                    {}});
            submission->acquired_at_ns = frame_acquired_at_ns;
            submission->build_time_ns = elapsed_ns(build_started_at_ns, nk_time_now_ns());
            if (out_step) {
                ++renderer_slot->steps_to_run;
                submission->counted = true;
            }
            renderer_lock.unlock();
            lists_lock.unlock();
            resources_lock.unlock();
            cpu_lock.unlock();
            if (out_step)
                return register_ui_frame_step(std::move(submission), out_step);
            if (!submit_standalone_frame(std::move(submission))) {
                return NKUI_ERROR_RENDERING;
            }
            frame_guard.handed_off = true;
            return NKUI_OK;
        }
        const bool sealed_executed = nkui::execute_render_plan(*renderer_slot->renderer, *sealed,
                                                               {main_target, frame_target});
        return sealed_executed ? NKUI_OK : map_renderer_failure(renderer_slot->renderer.get());
    }
    /* Frames that composite a live surface producer keep the borrowed path. */
    nkui::RenderExecutionError execution_error{};
    const bool executed = nkui::execute_render_plan(*renderer_slot->renderer, plan, frame_resources,
                                                    {main_target, frame_target}, &execution_error);
    if (!executed)
        std::fprintf(stderr, "UIKit render execution failed: pass %u command %u: %s\n",
                     execution_error.pass_index, execution_error.command_index,
                     execution_error.message ? execution_error.message : "unknown renderer failure");
    return executed ? NKUI_OK : map_renderer_failure(renderer_slot->renderer.get());
}

extern "C" nkui_result nkui_renderer_render_frame(nkui_renderer renderer, nkui_display_list list,
                                                  nk_surface surface,
                                                  const nkui_frame_info *frame_info) {
    return renderer_render_frame_impl(renderer, list, surface, frame_info, false, nullptr);
}

extern "C" nkui_result nkui_frame_step_display_list(nkui_renderer renderer,
                                                       nkui_display_list list,
                                                       nk_surface_frame frame,
                                                       const nkui_frame_info *frame_info,
                                                       nk_bool load_existing, nk_surface_frame_step *out_step) {
    if (!out_step || load_existing > 1 || !nk_executor_is_current(NK_EXECUTOR_PLATFORM))
        return NKUI_ERROR_INVALID_ARGUMENT;
    nk::core::FrameTicket ticket{};
    if (!nk::core::lookup_frame_ticket(frame, &ticket) || ticket.queue_owned)
        return NKUI_ERROR_INVALID_HANDLE;
    return renderer_render_frame_impl(renderer, list, ticket.surface, frame_info, load_existing != 0,
                                      &ticket.target, out_step);
}

extern "C" nkui_result nkui_renderer_render(nkui_renderer renderer, nkui_display_list list,
                                            nk_surface surface) {
    int32_t width = 0;
    int32_t height = 0;
    if (!surface || nk_surface_make_current(surface) != NK_OK ||
        nk_surface_get_framebuffer_size(surface, &width, &height) != NK_OK)
        return NKUI_ERROR_INVALID_ARGUMENT;
    const nkui_frame_info frame_info{sizeof(nkui_frame_info),
                                     static_cast<float>(width),
                                     static_cast<float>(height),
                                     width,
                                     height,
                                     1.0f};
    return nkui_renderer_render_frame(renderer, list, surface, &frame_info);
}
