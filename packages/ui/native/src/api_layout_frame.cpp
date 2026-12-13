// Frames built from a layout session's paint scene: nkui_layout_session_render_frame and nkui_frame_step_layout.

#include "api_internal.h"

#include "nativekit_time.h"

#include "core/executor.hpp"
#include "core/frame_backend.hpp"
#include "prepare/image_pixels.h"
#include "prepare/text_raster.h"
#include "render/render_cost.h"
#include "render/render_plan_executor.h"

#include <algorithm>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <limits>

using namespace nkui_api;

namespace {

uint64_t mix_render_key(uint64_t hash, uint64_t value) {
    return hash ^ (value + UINT64_C(0x9e3779b97f4a7c15) + (hash << 6) + (hash >> 2));
}

uint64_t float_key(float value) {
    uint32_t bits = 0;
    std::memcpy(&bits, &value, sizeof(bits));
    return bits;
}

/* The state of a mutable resource that a built frame depends on, compared again before the frame is submitted twice. */
std::array<uint64_t, 6> plan_dependency_state(const ResourceSlot &slot) {
    std::array<uint64_t, 6> state{};
    if (slot.kind == nkui::ResourceKind::TextLayout && slot.text) {
        state[0] = slot.text_content_revision;
        state[1] = slot.text->layout_generation();
        state[2] = slot.text->font_collection_generation();
        state[3] = slot.text->atlas_generation_key();
        state[4] = reinterpret_cast<uintptr_t>(slot.text.get());
    } else if (slot.kind == nkui::ResourceKind::RenderTarget) {
        state[0] = slot.graphics_image.id;
        if (slot.surface) {
            const nk_graphics_image published = slot.surface->retained_image();
            state[1] = published.id;
            state[2] = static_cast<uint64_t>(slot.surface->generation());
        }
    }
    return state;
}

} // namespace

static nkui_result layout_session_render_frame(nkui_renderer renderer,
                                               nkui_layout_session session,
                                               nk_surface surface,
                                               const nkui_frame_info *frame_info,
                                               nk_bool load_existing,
                                               const nk_surface_frame_target *acquired_target,
                                               nk_surface_frame_step *out_step = nullptr) {
    nkui::RenderCostFrame render_cost_frame;
    nkui::RenderCostProbe render_cost("frontend", {"acquire", "custom_plans", "reuse_check",
        "layout_plan", "resources", "atlas_upload", "seal", "execute", "enqueue"});
    if (!frame_info || frame_info->struct_size < sizeof(*frame_info) ||
        !std::isfinite(frame_info->logical_width) || !std::isfinite(frame_info->logical_height) ||
        !std::isfinite(frame_info->pixel_scale) || frame_info->logical_width <= 0.0f ||
        frame_info->logical_height <= 0.0f || frame_info->framebuffer_width <= 0 ||
        frame_info->framebuffer_height <= 0 || frame_info->pixel_scale <= 0.0f)
        return NKUI_ERROR_INVALID_ARGUMENT;
    const bool threaded = out_step || (!acquired_target && nk::core::render_executor_physical());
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
        if (frame_target.width != frame_info->framebuffer_width ||
            frame_target.height != frame_info->framebuffer_height)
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
            nk::core::drain_standalone_frame_completions();
            const nk_result retry_status = nk_surface_acquire_frame(surface, &frame, &frame_target);
            if (retry_status != NK_OK)
                return map_surface_status(retry_status);
        }
        frame_guard.frame = frame;
        frame_acquired_at_ns = nk_time_now_ns();
        render_cost_frame.set(frame);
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
    std::unique_lock<std::mutex> sessions_lock(layout_sessions_mutex, std::defer_lock);
    std::lock(renderer_lock, lists_lock, resources_lock, sessions_lock);
    std::unique_lock<std::mutex> cpu_lock(renderer_cpu_mutex);
    auto *renderer_slot = resolve(renderer);
    auto *session_state = resolve(session);
    if (!renderer_slot || !session_state || !session_state->submitted) {
        // Name the failing check: a bare INVALID_HANDLE from a frame is otherwise impossible to trace.
        std::fprintf(stderr,
                     "UIKit render rejected the frame: renderer %s, session %s, submitted tree %s\n",
                     renderer_slot ? "valid" : "INVALID", session_state ? "valid" : "INVALID",
                     session_state && session_state->submitted ? "present" : "MISSING");
        return NKUI_ERROR_INVALID_HANDLE;
    }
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
    if (render_cost.enabled()) {
        render_cost.nodes = session_state->scene->size();
    }
    render_cost.mark(0);
    const nkui::ResourceId main_target =
        nkui::make_resource_id(nkui::ResourceKind::RenderTarget, 1, 1);
    bool has_backdrop = false;
    for (const auto &[node_id, list_handle] : session_state->custom_paints) {
        (void)node_id;
        auto *list_slot = resolve(list_handle);
        if (list_slot && list_slot->list)
            has_backdrop = has_backdrop || list_slot->list->has_backdrop_effects();
    }
    for (const auto &[node_id, list_handle] : session_state->custom_paint_composites) {
        (void)node_id;
        auto *list_slot = resolve(list_handle);
        if (list_slot && list_slot->list)
            has_backdrop = has_backdrop || list_slot->list->has_backdrop_effects();
    }
    const nkui::ResourceId compile_target = has_backdrop ? backdrop_root_target() : main_target;
    std::vector<uint32_t> compiled_custom_nodes;
    std::vector<uint32_t> custom_plan_nodes;
    std::vector<std::pair<uint32_t, const nkui::RenderPlan *>> custom_plan_storage;
    nkui::LayoutRenderCompiler::CustomPaintPlans custom_plans;
    nkui::LayoutRenderCompiler::CustomPaintComposites custom_composites;
    nkui::LayoutRenderCompiler::RasterPaintNodes raster_paint_nodes;
    {
        compiled_custom_nodes.reserve(session_state->custom_paints.size());
        custom_plan_nodes.reserve(session_state->custom_paints.size());
        session_state->custom_plan_cache.reserve(session_state->custom_paints.size() * 2 + 1);
        custom_composites.reserve(session_state->custom_paint_composites.size());
        for (const auto &[node_id, list_handle] : session_state->custom_paints) {
            const auto *item = session_state->scene->find(node_id);
            auto *list_slot = resolve(list_handle);
            if (!item || !list_slot) {
                std::fprintf(stderr,
                             "UIKit render rejected the frame: custom paint for node %u has %s and %s "
                             "(display list %u)\n",
                             node_id, item ? "a layout item" : "NO layout item",
                             list_slot ? "a live display list" : "a DESTROYED display list",
                             list_handle.id);
                return NKUI_ERROR_INVALID_HANDLE;
            }
            auto cached = session_state->custom_plan_cache.find(node_id);
            const bool cache_hit =
                cached != session_state->custom_plan_cache.end() &&
                cached->second.list_handle == list_handle.id &&
                cached->second.list_revision == list_slot->revision &&
                cached->second.compile_target.value == compile_target.value;
            if (!cache_hit) {
                nkui::RenderPlan custom_plan;
                nkui::Compositor custom_compositor;
                nkui::CompositorError compositor_error{};
                if (!custom_compositor.compile(*list_slot->list, compile_target, custom_plan,
                                               &compositor_error))
                    return NKUI_ERROR_INVALID_TRANSACTION;
                auto &entry = session_state->custom_plan_cache[node_id];
                entry.list_handle = list_handle.id;
                entry.list_revision = list_slot->revision;
                entry.compile_target = compile_target;
                entry.plan = std::move(custom_plan);
                compiled_custom_nodes.push_back(node_id);
            }
            custom_plan_nodes.push_back(node_id);
        }
        custom_plan_storage.reserve(custom_plan_nodes.size());
        for (const auto node_id : custom_plan_nodes) {
            const auto cached = session_state->custom_plan_cache.find(node_id);
            if (cached == session_state->custom_plan_cache.end())
                return NKUI_ERROR_INVALID_TRANSACTION;
            custom_plan_storage.emplace_back(node_id, &cached->second.plan);
        }
        custom_plans.reserve(custom_plan_storage.size());
        for (const auto &[node_id, custom_plan] : custom_plan_storage) {
            custom_plans.emplace(node_id, custom_plan);
        }
        for (const auto &[node_id, list_handle] : session_state->custom_paint_composites) {
            auto *list_slot = resolve(list_handle);
            if (!list_slot || !list_slot->list) {
                std::fprintf(stderr,
                             "UIKit render rejected the frame: custom paint composite for node %u has a "
                             "DESTROYED display list (%u)\n",
                             node_id, list_handle.id);
                return NKUI_ERROR_INVALID_HANDLE;
            }
            custom_composites.emplace(node_id, list_slot->list.get());
        }
        for (const auto &[node_id, policy] : session_state->cache_policies)
            if (policy >= NKUI_LAYOUT_CACHE_AUTO)
                raster_paint_nodes.insert(node_id);
    }
    render_cost.mark(1);
    const auto submit_sealed = [&](std::shared_ptr<const nkui::SealedRenderPlan> sealed_plan,
                                    std::vector<nkui::TextEngine *> engines,
                                    std::vector<std::shared_ptr<nkui::TextEngine>> owners) -> nkui_result {
        auto submission = std::unique_ptr<RenderSubmission>(new RenderSubmission{renderer,
                                                surface,
                                                frame,
                                                frame_target,
                                                std::move(sealed_plan),
                                                std::move(engines),
                                                std::move(owners),
                                                session_state->shared_from_this()});
        submission->acquired_at_ns = frame_acquired_at_ns;
        submission->build_time_ns = elapsed_ns(build_started_at_ns, nk_time_now_ns());
        if (out_step) {
            ++renderer_slot->steps_to_run;
            submission->counted = true;
        }
        renderer_lock.unlock();
        lists_lock.unlock();
        resources_lock.unlock();
        sessions_lock.unlock();
        cpu_lock.unlock();
        if (out_step)
            return register_ui_frame_step(std::move(submission), out_step);
        const bool enqueued = submit_standalone_frame(std::move(submission));
        render_cost.mark(8);
        if (!enqueued)
            return NKUI_ERROR_RENDERING;
        render_cost.success = true;
        frame_guard.handed_off = true;
        return NKUI_OK;
    };
    const bool verify_render = nkui::render_verification_enabled();
    const auto execute_inline = [&](const nkui::RenderPlan &plan, const nkui::FrameResources &resources,
                                     const std::vector<nkui::TextEngine *> &text_engines) -> nkui_result {
        const bool new_backend = !renderer_slot->renderer->valid();
        if (new_backend && !renderer_slot->renderer->initialize())
            return map_renderer_failure(renderer_slot->renderer.get());
        if (new_backend) {
            const nkui_result effects_result = register_custom_effects(*renderer_slot);
            if (effects_result != NKUI_OK)
                return effects_result;
        }
        if (auto *text = session_state->frame.text_engine()) {
            if (!renderer_slot->renderer->uploadAtlases(*text))
                return map_renderer_failure(renderer_slot->renderer.get());
        }
        for (auto *text : text_engines) {
            if (!renderer_slot->renderer->uploadAtlases(*text))
                return map_renderer_failure(renderer_slot->renderer.get());
        }
        render_cost.mark(5);
        render_cost.mark(6);
        nkui::RenderExecutionError error{};
        const bool executed = nkui::execute_render_plan(*renderer_slot->renderer, plan, resources, {main_target, frame_target}, &error);
        render_cost.mark(7);
        render_cost.success = executed;
        if (!executed) {
            session_state->reusable_plan.valid = false;
            std::fprintf(stderr, "UIKit render execution failed: pass %u command %u: %s\n",
                         error.pass_index, error.command_index, error.message ? error.message : "unknown renderer failure");
        }
        return executed ? NKUI_OK : map_renderer_failure(renderer_slot->renderer.get());
    };
    /* A frame whose layout, display lists, text and targets are exactly those of the last one renders the same plan.
       Compiling it again and publishing every visible row's glyphs again only reproduces it. */
    uint64_t reuse_frame_key = 0;
    uint64_t reuse_lists_key = 0;
    {
        reuse_frame_key = mix_render_key(0, compile_target.value);
        reuse_frame_key = mix_render_key(reuse_frame_key, has_backdrop ? 1u : 0u);
        reuse_frame_key = mix_render_key(reuse_frame_key, load_existing ? 1u : 0u);
        reuse_frame_key = mix_render_key(reuse_frame_key, float_key(frame_info->pixel_scale));
        reuse_frame_key = mix_render_key(reuse_frame_key, float_key(frame_info->logical_width));
        reuse_frame_key = mix_render_key(reuse_frame_key, float_key(frame_info->logical_height));
        reuse_frame_key = mix_render_key(reuse_frame_key, static_cast<uint64_t>(frame_info->framebuffer_width));
        reuse_frame_key = mix_render_key(reuse_frame_key, static_cast<uint64_t>(frame_info->framebuffer_height));
        /* Unordered maps iterate in no fixed order, so each entry is mixed on its own and the results are summed. */
        uint64_t entries = 0;
        for (const auto &[node_id, list_handle] : session_state->custom_paints) {
            const auto *list_slot = resolve(list_handle);
            entries += mix_render_key(mix_render_key(node_id, list_handle.id), list_slot ? list_slot->content_hash : 0);
        }
        reuse_lists_key = mix_render_key(reuse_lists_key, entries);
        entries = 0;
        for (const auto &[node_id, list_handle] : session_state->custom_paint_composites) {
            const auto *list_slot = resolve(list_handle);
            entries += mix_render_key(mix_render_key(node_id, list_handle.id), list_slot ? list_slot->content_hash : 0);
        }
        reuse_lists_key = mix_render_key(reuse_lists_key, entries);
        entries = 0;
        for (const auto &[node_id, policy] : session_state->cache_policies)
            entries += mix_render_key(node_id, static_cast<uint64_t>(policy));
        reuse_lists_key = mix_render_key(reuse_lists_key, entries);
        const auto &previous = session_state->reusable_plan;
        /* The first reason a frame cannot reuse the last plan, counted so a capture shows why it was compiled. */
        uint64_t nkui_renderer_stats::*miss = nullptr;
        if (!previous.valid || (!previous.plan && (threaded || !previous.borrowed)))
            miss = &nkui_renderer_stats::render_plan_miss_unsettled;
        else if (previous.epoch != session_state->render_epoch)
            miss = &nkui_renderer_stats::render_plan_miss_epoch;
        else if (previous.frame_key != reuse_frame_key)
            miss = &nkui_renderer_stats::render_plan_miss_frame;
        else if (previous.lists_key != reuse_lists_key)
            miss = &nkui_renderer_stats::render_plan_miss_lists;
        if (!miss) {
            bool dependencies_current = true;
            for (const auto &dependency : previous.dependencies) {
                const auto *dependency_slot =
                    resolve_retained(dependency.handle, nkui::ResourceKind::TextLayout);
                if (!dependency_slot)
                    dependency_slot = resolve_retained(dependency.handle, nkui::ResourceKind::RenderTarget);
                if (!dependency_slot || plan_dependency_state(*dependency_slot) != dependency.state) {
                    dependencies_current = false;
                    break;
                }
            }
            const auto *layout_text_engine = session_state->scene->text_engine();
            if (!dependencies_current)
                miss = &nkui_renderer_stats::render_plan_miss_dependencies;
            else if (layout_text_engine &&
                     /* The session's own glyphs live in an atlas that another publication could have repacked, and
                        added fonts change which glyphs exist. */
                     (previous.session_atlas_key != layout_text_engine->atlas_generation_key() ||
                      previous.session_layout_generation != layout_text_engine->layout_generation() ||
                      previous.session_font_generation != layout_text_engine->font_collection_generation()))
                miss = &nkui_renderer_stats::render_plan_miss_atlas;
            else if (!previous.settled)
                miss = &nkui_renderer_stats::render_plan_miss_unsettled;
        }
        if (!miss && !verify_render) {
            render_cost.reused = true;
            render_cost.mark(2);
            ++renderer_slot->stats.render_plan_reuses;
            accumulate_render_plan_stats(renderer_slot->stats, previous.borrowed ? session_state->frame.plan() : previous.plan->plan());
            renderer_slot->stats.render_plan_commands += previous.render_plan_commands;
            renderer_slot->stats.custom_paint_bytes += previous.custom_paint_bytes;
            if (threaded) return submit_sealed(previous.plan, previous.text_engines, previous.text_engine_owners);
            render_cost.mark(4);
            return execute_inline(session_state->frame.plan(), session_state->frame.resources(), previous.text_engines);
        }
        if (miss) ++(renderer_slot->stats.*miss);
    }
    render_cost.mark(2);
    ++renderer_slot->stats.render_plan_compiles;
    const uint64_t commands_before = renderer_slot->stats.render_plan_commands;
    const uint64_t custom_bytes_before = renderer_slot->stats.custom_paint_bytes;
    std::vector<LayoutSessionState::PlanDependency> plan_dependencies;
    nkui::LayoutRenderCompileError compile_error{};
    if (session_state->scene->needs_rebuild()) session_state->ensure_order();
    if (!session_state->scene->ensure(nkui::LayoutNodeView(session_state->ordered_nodes),
                                      session_state->snapshot_width, session_state->snapshot_height))
        return NKUI_ERROR_INVALID_TRANSACTION;
    if (!session_state->compiler.compile(*session_state->scene, compile_target, frame_info->pixel_scale,
                                         session_state->frame, &compile_error, load_existing != 0, &custom_plans,
                                         &raster_paint_nodes, &custom_composites, true, verify_render)) {
        std::fprintf(stderr, "UIKit render compile failed at node %u: %s\n", compile_error.node_id,
                     compile_error.message ? compile_error.message : "unknown");
        return NKUI_ERROR_INVALID_TRANSACTION;
    }

    if (!session_state->frame.plan().passes.empty() && session_state->frame.plan().passes.front().continues)
        ++renderer_slot->stats.layout_passes_kept;
    if (render_cost.enabled()) {
        render_cost.segments_compiled = session_state->frame.compiled_segments();
        render_cost.segments_reused = session_state->frame.reused_segments();
    }
    render_cost.mark(3);
    if (has_backdrop)
        append_backdrop_window_composite(session_state->frame.plan(), compile_target, main_target,
                                         load_existing != 0);

    auto &plan = session_state->frame.plan();
    if (!nkui::resolve_render_target_sampling(plan, frame_info->pixel_scale))
        return NKUI_ERROR_INVALID_ARGUMENT;
    add_effect_cache_pixel_scale(plan, frame_info->pixel_scale);
    accumulate_render_plan_stats(renderer_slot->stats, plan);
    for (const auto node_id : compiled_custom_nodes) {
        (void)node_id;
        ++renderer_slot->stats.custom_paint_nodes;
    }
    for (const auto &[node_id, custom_plan] : custom_plan_storage) {
        (void)custom_plan;
        const auto found = session_state->custom_paints.find(node_id);
        if (found != session_state->custom_paints.end())
            if (auto *list_slot = resolve(found->second))
                renderer_slot->stats.custom_paint_bytes += list_slot->list->size();
    }
    for (const auto &pass : plan.passes)
        renderer_slot->stats.render_plan_commands += nkui::command_count(pass);
    auto &frame_resources = session_state->frame.resources();
    auto &owned_resources = session_state->frame.owned_resources();
    bool sealable = session_state->frame.sealable();
    std::vector<std::shared_ptr<nkui::PreparedPath>> custom_paths;
    std::vector<std::shared_ptr<nkui::PreparedTexture>> custom_images;
    std::vector<nkui::TextEngine *> text_engines;
    std::vector<std::shared_ptr<nkui::TextEngine>> text_engine_owners;
    std::vector<std::shared_ptr<nkui::PreparedGlyphs>> prepared_text_owners;
    std::vector<std::pair<ResourceSlot *, nkui::PreparedGlyphs *>> prepared_texts;
    struct SessionRowBind {
        nkui::ResourceId id{};
        ResourceSlot *layout = nullptr;
        std::shared_ptr<const nkui::PreparedGlyphs> glyphs;
        uint32_t line_index = 0;
        float pixel_scale = 1.0f;
        uint64_t content_generation = 0;
        nkui::GlyphWindow window;
    };
    std::vector<SessionRowBind> session_row_binds;
    std::vector<nkui::RenderPass> session_row_rasters;
    std::vector<nkui::RenderDependency> session_row_dependencies;
    std::unordered_set<uint32_t> occupied_row_targets;
    // Only a pass's own commands composite targets; a run draws paths and glyphs, so its commands are not read.
    for (auto &existing_pass : plan.passes) {
        occupied_row_targets.insert(existing_pass.target.value);
        nkui::visit_own_commands(existing_pass, [&](const std::vector<nkui::RenderCommand> &commands) {
            for (const auto &existing_command : commands)
                if (existing_command.kind == nkui::RenderCommandKind::CompositeTarget)
                    occupied_row_targets.insert(existing_command.resource.value);
        });
    }
    uint32_t next_row_target_slot = UINT16_MAX;
    const auto allocate_row_target = [&]() -> nkui::ResourceId {
        while (next_row_target_slot >= 0x8000u) {
            const auto candidate = nkui::make_resource_id(
                nkui::ResourceKind::RenderTarget, 1,
                static_cast<uint16_t>(next_row_target_slot--));
            if (occupied_row_targets.insert(candidate.value).second)
                return candidate;
        }
        return {};
    };
    uint32_t prepared_slot = 1;
    bool valid = true;
    const char *invalid_reason = "a frame resource could not be prepared";
    // The last resource step attempted, reported with the reason so a failure can be traced to one step.
    const char *frame_stage = "start";
    for (auto &pass : plan.passes) {
        if (pass.kind == nkui::RenderPassKind::Mask && pass.mask.kind == nkui::MaskKind::Image) {
            frame_stage = "mask image";
            auto *image =
                resolve_retained(nkui_resource{pass.mask.image.value}, nkui::ResourceKind::Image);
            if (!image) {
                valid = false;
                invalid_reason = "a mask image resource was destroyed";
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
            custom_images.push_back(std::move(prepared));
            if (!frame_resources.bind_image(pass.mask.image, *prepared_image,
                                            static_cast<uint64_t>(pass.mask.image.value))) {
                valid = false;
                break;
            }
            if (!owned_resources.bind_image(pass.mask.image, custom_images.back(),
                                            static_cast<uint64_t>(pass.mask.image.value)))
                sealable = false;
        }
        // Custom paint is a pass's own commands; a run's are ready. Commands whose path has nothing to draw are removed
        // from their list once it has been walked.
        nkui::visit_own_commands(pass, [&](std::vector<nkui::RenderCommand> &commands) {
        if (!valid) return;
        std::vector<size_t> dropped_commands;
        for (size_t command_index = 0; command_index < commands.size(); ++command_index) {
            auto &command = commands[command_index];
            if (!command.custom_payload)
                continue;
            if (command.kind == nkui::RenderCommandKind::Path ||
                command.kind == nkui::RenderCommandKind::StrokePath) {
                frame_stage = "custom path: resolve resources";
                auto *path = resolve_retained(nkui_resource{command.resource.value},
                                              nkui::ResourceKind::Path);
                auto *paint = command.paint.value
                                  ? resolve_retained(nkui_resource{command.paint.value},
                                                     nkui::ResourceKind::Paint)
                                  : nullptr;
                if (!path || (command.paint.value && !paint) ||
                    prepared_slot > std::numeric_limits<uint16_t>::max()) {
                    valid = false;
                    invalid_reason = !path ? "a custom-paint path resource was destroyed"
                                     : (command.paint.value && !paint)
                                         ? "a custom-paint paint resource was destroyed"
                                         : "too many prepared resources in one frame";
                    break;
                }
                const auto transform = command.transform;
                const auto tessellation = tessellation_transform(transform);
                const nkui_resource path_handle{command.resource.value};
                frame_stage = "custom path: prepare cached geometry";
                const auto cached =
                    prepare_cached_path(*renderer_slot, path_handle, *path, tessellation,
                                        frame_info->pixel_scale, command);
                auto prepared = std::make_shared<nkui::PreparedPath>();
                const auto kind = command.kind == nkui::RenderCommandKind::StrokePath
                                      ? nkui::PreparedPathKind::Stroke
                                      : nkui::PreparedPathKind::Fill;
                if (!prepared) {
                    valid = false;
                    invalid_reason = "out of memory preparing a custom-paint path";
                    break;
                }
                // A path that tessellates to nothing (empty, degenerate, or collapsed by its transform)
                // has nothing to draw. Skip it: failing here would reject the whole frame and end the app.
                if (!cached ||
                    !prepared->set_view(kind, cached->geometry, paint_color(paint, tessellation))) {
                    static uint32_t skipped_reports = 0;
                    if (skipped_reports < 8) {
                        ++skipped_reports;
                        std::fprintf(stderr,
                                     "UIKit render skipped a custom %s path with no drawable geometry "
                                     "(width %g, device scale %g, transform %g %g %g %g %g %g)\n",
                                     command.kind == nkui::RenderCommandKind::StrokePath ? "stroke"
                                                                                         : "fill",
                                     static_cast<double>(command.stroke_width),
                                     static_cast<double>(frame_info->pixel_scale),
                                     static_cast<double>(tessellation[0]),
                                     static_cast<double>(tessellation[1]),
                                     static_cast<double>(tessellation[2]),
                                     static_cast<double>(tessellation[3]),
                                     static_cast<double>(tessellation[4]),
                                     static_cast<double>(tessellation[5]));
                    }
                    dropped_commands.push_back(command_index);
                    continue;
                }
                auto *prepared_path = prepared.get();
                custom_paths.push_back(std::move(prepared));
                const auto prepared_id = nkui::make_resource_id(
                    nkui::ResourceKind::Path, 0x0FFD, static_cast<uint16_t>(prepared_slot++));
                command.resource = prepared_id;
                command.transform = placement_transform(transform);
                command.content_generation = (static_cast<uint64_t>(PathCacheKeyHash{}(
                    path_cache_key(path_handle, tessellation, frame_info->pixel_scale, command))) ^
                    (static_cast<uint64_t>(command.paint.value) << 32)) * UINT64_C(1099511628211);
                if (!command.content_generation) command.content_generation = 1;
                frame_stage = "custom path: bind";
                valid = frame_resources.bind_path(prepared_id, *prepared_path, 0,
                                                  command.content_generation);
                if (valid && !owned_resources.bind_path(prepared_id, custom_paths.back(), 0,
                                                        command.content_generation))
                    sealable = false;
            } else if (command.kind == nkui::RenderCommandKind::Image) {
                const uint32_t source_resource = command.resource.value;
                frame_stage = "custom image: resolve resource";
                auto *image = resolve_retained(nkui_resource{command.resource.value},
                                               nkui::ResourceKind::Image);
                if (!image || prepared_slot > std::numeric_limits<uint16_t>::max()) {
                    valid = false;
                    invalid_reason = !image ? "a custom-paint image resource was destroyed"
                                            : "too many prepared resources in one frame";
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
                custom_images.push_back(std::move(prepared));
                const auto prepared_id = nkui::make_resource_id(
                    nkui::ResourceKind::Image, 0x0FFD, static_cast<uint16_t>(prepared_slot++));
                command.resource = prepared_id;
                frame_stage = "custom image: bind";
                valid = frame_resources.bind_image(prepared_id, *prepared_image,
                                                   static_cast<uint64_t>(source_resource));
                if (valid && !owned_resources.bind_image(prepared_id, custom_images.back(),
                                                         static_cast<uint64_t>(source_resource)))
                    sealable = false;
            } else if (command.kind == nkui::RenderCommandKind::GlyphBatch) {
                const uint32_t source_resource = command.resource.value;
                frame_stage = "custom glyph batch: resolve text layout";
                auto *layout = resolve_retained(nkui_resource{command.resource.value},
                                                nkui::ResourceKind::TextLayout);
                if (!layout || !layout->text ||
                    prepared_slot > std::numeric_limits<uint16_t>::max()) {
                    valid = false;
                    invalid_reason = !layout ? "a custom-paint text layout resource was destroyed"
                                     : !layout->text ? "a custom-paint text layout has no text engine"
                                                     : "too many prepared resources in one frame";
                    break;
                }
                plan_dependencies.push_back({nkui_resource{command.resource.value},
                                             plan_dependency_state(*layout)});
                const auto scale = nkui::text_raster_scale_for_transform(command.transform.data());
                if (!scale.key) {
                    valid = false;
                    invalid_reason = "custom text raster scale is invalid";
                    break;
                }
                const int32_t raster_scale_key = scale.key;
                const float raster_scale = scale.value;
                const auto visible = visible_text_line_range(*layout, command, command.transform,
                                                               *frame_info, pass.target_descriptor);
                const uint32_t row_count = visible.second - visible.first;
                const auto base_window = visible_text_window(command, command.transform, *frame_info,
                                                             pass.target_descriptor);
                auto placement = command.transform;
                // Whole-pixel movement can reuse canonical row textures; only
                // a changed subpixel phase or linear transform requires direct drawing.
                const float origin_x = command.x * command.transform[0] + command.y * command.transform[2] + command.transform[4];
                const float origin_y = command.x * command.transform[1] + command.y * command.transform[3] + command.transform[5];
                placement[4] = origin_x - std::floor(origin_x);
                placement[5] = origin_y - std::floor(origin_y);
                const bool stable_placement = layout->row_placement_known && layout->row_placement == placement;
                layout->row_placement = placement;
                layout->row_placement_known = true;
                auto &raster_candidates = layout->row_raster_candidates;
                if (row_count <= 1 || row_count > 96) raster_candidates.clear();
                else for (auto &[publication, seen] : raster_candidates) seen = false;
                // Single-line paragraphs use the same row cache, so a very long
                // unwrapped line publishes only the window the clip shows.
                if (row_count >= 1 &&
                    row_count <=
                    std::numeric_limits<uint16_t>::max() - prepared_slot + 1) {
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
                            invalid_reason = "a visible text row could not be prepared";
                            break;
                        }
                        bool stable_content = false;
                        if (row_count > 1 && row_count <= 96) {
                            const auto [candidate, inserted] =
                                raster_candidates.try_emplace(row->publication_key, true);
                            stable_content = !inserted;
                            candidate->second = true;
                        }
                        auto row_command = command;
                        row_command.resource = nkui::make_resource_id(
                            nkui::ResourceKind::TextLayout, 0x0FFD,
                            static_cast<uint16_t>(prepared_slot++));
                        const auto glyph_id = row_command.resource;
                        // Row origins stay in layout units; the device transform applies zoom.
                        row_command.x += bounds.x;
                        row_command.y += bounds.y;
                        row_command.width = bounds.width;
                        row_command.height = bounds.height;
                        row_command.content_generation =
                            (static_cast<uint64_t>(source_resource) << 32) ^ row->publication_key;
                        if (!row_command.content_generation) row_command.content_generation = 1;
                        row_command.custom_payload = false;
                        valid = frame_resources.bind_text(row_command.resource, *row,
                                                          row_command.content_generation, {source_resource});
                        if (valid && !owned_resources.bind_text(row_command.resource, row,
                                                                 row_command.content_generation, {source_resource}))
                            sealable = false;
                        if (!valid)
                            break;
                        // Single-line custom-paint text (e.g. per-row terminal canvases with CachePolicy.None) draws
                        // directly from the glyph atlas in the main pass; promoting each line to a full-framebuffer
                        // Raster pass thrashes the 128-target cache and breaks incremental pass reuse (passes.size() == 1).
                        if (stable_placement && stable_content && row_count > 1 && row_count <= 96 && command.transform[1] == 0.0f &&
                            command.transform[2] == 0.0f && command.transform[0] > 0.0f &&
                            command.transform[3] > 0.0f && !row->vertices.empty()) {
                            float min_y = INFINITY, max_y = -INFINITY;
                            for (const auto &vertex : row->vertices) {
                                min_y = std::min(min_y, vertex.y);
                                max_y = std::max(max_y, vertex.y);
                            }
                            const double top_value = std::floor(
                                (min_y + row_command.y) * command.transform[3] +
                                command.transform[5] - 2.0f);
                            const double bottom_value = std::ceil(
                                (max_y + row_command.y) * command.transform[3] +
                                command.transform[5] + 2.0f);
                            const int target_width = pass.target_descriptor.width > 0
                                ? pass.target_descriptor.width : frame_info->framebuffer_width;
                            if (std::isfinite(top_value) && std::isfinite(bottom_value) &&
                                top_value >= INT32_MIN && bottom_value <= INT32_MAX &&
                                bottom_value > top_value &&
                                bottom_value - top_value <= INT32_MAX && target_width > 0) {
                                const int top = static_cast<int>(top_value);
                                const int height = static_cast<int>(bottom_value - top_value);
                                const auto target = allocate_row_target();
                                if (target.value) {
                                    nkui::RenderPass raster;
                                    raster.kind = nkui::RenderPassKind::Raster;
                                    raster.target = target;
                                    raster.target_descriptor.width = target_width;
                                    raster.target_descriptor.height = height;
                                    raster.cache_key = row_command.content_generation;
                                    auto raster_command = row_command;
                                    // Canonical row-local translation remains identical
                                    // when a row moves by whole pixels in the parent.
                                    raster_command.transform[5] += raster_command.y *
                                        raster_command.transform[3] - static_cast<float>(top);
                                    raster_command.y = 0.0f;
                                    raster_command.has_scissor = false;
                                    raster_command.opacity = 1.0f;
                                    raster.commands.push_back(std::move(raster_command));
                                    session_row_rasters.push_back(std::move(raster));
                                    session_row_dependencies.push_back({target, pass.target});
                                    row_command.kind = nkui::RenderCommandKind::CompositeTarget;
                                    row_command.resource = target;
                                    row_command.x = 0.0f;
                                    row_command.y = static_cast<float>(top);
                                    row_command.width = static_cast<float>(target_width);
                                    row_command.height = static_cast<float>(height);
                                    row_command.transform = {1.0f, 0.0f, 0.0f, 1.0f, 0.0f, 0.0f};
                                }
                            }
                        }
                        // Fold row origin into placement translation so whole-pixel relocation
                        // (e.g. scrolling terminal rows or gutter labels) hits RetainedGeometry
                        // instead of hashing command.x/command.y into GeometryKey.
                        if (row_command.kind == nkui::RenderCommandKind::GlyphBatch) {
                            if (row_command.x != 0.0f || row_command.y != 0.0f) {
                                row_command.transform[4] += row_command.x * row_command.transform[0] +
                                                            row_command.y * row_command.transform[2];
                                row_command.transform[5] += row_command.x * row_command.transform[1] +
                                                            row_command.y * row_command.transform[3];
                            }
                            row_command.x = 0.0f;
                            row_command.y = 0.0f;
                        }
                        session_row_binds.push_back({glyph_id, layout, std::move(row),
                                                     row_index, raster_scale,
                                                     row_command.content_generation, window});
                        row_commands.push_back(std::move(row_command));
                    }
                    std::erase_if(raster_candidates, [](const auto &entry) { return !entry.second; });
                    if (!valid)
                        break;
                    retain_text_engine(layout->text, text_engines, text_engine_owners);
                    command = std::move(row_commands.front());
                    commands.insert(commands.begin() + command_index + 1,
                                         std::make_move_iterator(row_commands.begin() + 1),
                                         std::make_move_iterator(row_commands.end()));
                    renderer_slot->stats.render_plan_commands += row_count - 1;
                    command_index += row_count - 1;
                    continue;
                }
                auto viewport_glyphs = prepare_visible_text(*layout, command, command.transform,
                                                            *frame_info, pass.target_descriptor, raster_scale_key, raster_scale);
                valid = viewport_glyphs != nullptr;
                auto *glyphs = viewport_glyphs.get();
                if (valid)
                    prepared_text_owners.push_back(std::move(viewport_glyphs));
                if (!valid)
                    break;
                prepared_texts.push_back({layout, glyphs});
                const auto prepared_id = nkui::make_resource_id(
                    nkui::ResourceKind::TextLayout, 0x0FFD, static_cast<uint16_t>(prepared_slot++));
                frame_stage = "custom glyph batch: bind glyphs";
                auto snapshot = layout->text->published_glyphs_for_lines(
                    layout->text->active_layout_id(), glyphs->first_line, glyphs->end_line,
                    0.0f, 0.0f, raster_scale,
                    nkui::GlyphMode::Alpha, glyph_tint_from_color(layout->text_color), layout->text_color_ranges);
                uint64_t fallback_generation =
                    snapshot ? ((static_cast<uint64_t>(source_resource) << 32) ^ snapshot->publication_key)
                             : ((static_cast<uint64_t>(source_resource) << 32) ^
                                layout->text->layout_generation() ^
                                (layout->text->font_collection_generation() +
                                 layout->text_content_revision * UINT64_C(0x9e3779b97f4a7c15)) ^
                                (static_cast<uint64_t>(glyphs->first_line) << 16) ^
                                static_cast<uint64_t>(glyphs->end_line));
                if (!fallback_generation) fallback_generation = 1;
                valid = frame_resources.bind_text(prepared_id, *glyphs, fallback_generation, {source_resource});
                if (valid) {
                    if (!snapshot ||
                        !owned_resources.bind_text(prepared_id, std::move(snapshot), fallback_generation,
                                                   {source_resource}))
                        sealable = false;
                }
                command.resource = prepared_id;
                command.content_generation = fallback_generation;
                command.custom_payload = false;
                if (command.x != 0.0f || command.y != 0.0f) {
                    command.transform[4] += command.x * command.transform[0] +
                                            command.y * command.transform[2];
                    command.transform[5] += command.x * command.transform[1] +
                                            command.y * command.transform[3];
                }
                command.x = 0.0f;
                command.y = 0.0f;
                retain_text_engine(layout->text, text_engines, text_engine_owners);
            } else if (command.kind == nkui::RenderCommandKind::CompositeTarget) {
                frame_stage = "composite target: check resource id";
                if (!nkui::is_resource_id(command.resource, nkui::ResourceKind::RenderTarget)) {
                    valid = false;
                    invalid_reason = "a composite target is not a render target resource";
                    break;
                }
                const uint16_t target_slot = static_cast<uint16_t>(command.resource.value);
                if (target_slot < nkui::kFirstTransientRenderTargetSlot &&
                    command.resource.value != compile_target.value) {
                    frame_stage = "composite target: resolve retained render target";
                    auto *surface_slot = resolve_retained(nkui_resource{command.resource.value},
                                                          nkui::ResourceKind::RenderTarget);
                    if (!surface_slot) {
                        valid = false;
                        invalid_reason = "a composited render target was destroyed";
                        break;
                    }
                    plan_dependencies.push_back({nkui_resource{command.resource.value},
                                                 plan_dependency_state(*surface_slot)});
                    if (surface_slot->graphics_image.id) {
                        frame_stage = "composite target: bind graphics image";
                        valid = frame_resources.bind_graphics_image(command.resource,
                                                                    surface_slot->graphics_image);
                        if (valid && !owned_resources.bind_graphics_image(
                                         command.resource, surface_slot->graphics_image))
                            sealable = false;
                    } else if (surface_slot->surface) {
                        const nk_graphics_image published = surface_slot->surface->retained_image();
                        if (published.id) {
                            const auto generation =
                                static_cast<uint64_t>(surface_slot->surface->generation());
                            frame_stage = "composite target: bind published surface image";
                            valid = frame_resources.bind_graphics_image(command.resource, published,
                                                                        generation);
                            if (valid && !owned_resources.bind_graphics_image(
                                             command.resource, published, generation))
                                sealable = false;
                        } else {
                            frame_stage = "composite target: bind live surface";
                            const std::weak_ptr<const void> owner = surface_slot->surface;
                            valid = frame_resources.bind_surface(command.resource,
                                                                 *surface_slot->surface, 0, owner);
                            if (valid && !owned_resources.bind_surface_snapshot(
                                             command.resource, *surface_slot->surface, owner))
                                sealable = false;
                        }
                    }
                }
            }
            if (!valid)
                break;
        }
        for (auto dropped = dropped_commands.rbegin(); dropped != dropped_commands.rend(); ++dropped)
            commands.erase(commands.begin() + static_cast<std::ptrdiff_t>(*dropped));
        });
        if (!valid)
            break;
    }
    for (auto &row_pass : session_row_rasters)
        plan.passes.push_back(std::move(row_pass));
    plan.dependencies.insert(plan.dependencies.end(), session_row_dependencies.begin(),
                             session_row_dependencies.end());
    renderer_slot->stats.render_plan_commands += session_row_rasters.size();
    if (!valid) {
        std::fprintf(stderr, "UIKit render rejected the frame: %s (last step: %s)\n", invalid_reason,
                     frame_stage);
        return text_resource_failure(NKUI_ERROR_INVALID_HANDLE);
    }
    for (auto &[layout, glyphs] : prepared_texts) {
        if (!layout->text->prepared_glyphs_current(*glyphs)) {
            if (!layout->text->prepare_glyphs_for_lines(glyphs->first_line, glyphs->end_line,
                    glyphs->origin_x, glyphs->origin_y, glyphs->pixel_scale, glyphs->mode, *glyphs))
                return text_resource_failure(NKUI_ERROR_RENDERING);
            tint_text_glyphs(*glyphs, layout->text_color, layout->text_color_ranges);
        }
    }
    for (auto &bind : session_row_binds) {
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
            if (!owned_resources.bind_text(bind.id, bind.glyphs,
                                           bind.content_generation,
                                           frame_resources.source_identity(bind.id)))
                sealable = false;
        }
    }
    if (render_cost.enabled()) {
        render_cost.passes = plan.passes.size();
        for (const auto &pass : plan.passes) render_cost.commands += nkui::command_count(pass);
    }
    render_cost.mark(4);
    auto *session_text_engine = session_state->frame.text_engine();
    session_state->reusable_plan.valid = false;
    if (!sealable && threaded)
        return NKUI_ERROR_RENDERING;
    const auto remember_plan = [&](std::shared_ptr<const nkui::SealedRenderPlan> sealed) {
        auto &reusable = session_state->reusable_plan;
        /* Glyphs published for this frame move the atlas keys, so the states are taken once it is built. */
        for (auto &dependency : plan_dependencies) {
            const auto *dependency_slot =
                resolve_retained(dependency.handle, nkui::ResourceKind::TextLayout);
            if (!dependency_slot)
                dependency_slot = resolve_retained(dependency.handle, nkui::ResourceKind::RenderTarget);
            if (dependency_slot)
                dependency.state = plan_dependency_state(*dependency_slot);
        }
        const bool same_inputs =
            reusable.epoch == session_state->render_epoch && reusable.frame_key == reuse_frame_key &&
            reusable.lists_key == reuse_lists_key && reusable.dependencies.size() == plan_dependencies.size() &&
            std::equal(reusable.dependencies.begin(), reusable.dependencies.end(),
                       plan_dependencies.begin(),
                       [](const auto &left, const auto &right) {
                           return left.handle.id == right.handle.id && left.state == right.state;
                       }) &&
            reusable.session_atlas_key ==
                (session_text_engine ? session_text_engine->atlas_generation_key() : 0);
        reusable.settled = (reusable.plan != nullptr || reusable.borrowed) && same_inputs;
        reusable.valid = sealable;
        reusable.borrowed = !threaded && sealable;
        reusable.epoch = session_state->render_epoch;
        reusable.frame_key = reuse_frame_key;
        reusable.lists_key = reuse_lists_key;
        reusable.plan = sealed;
        reusable.text_engines = text_engines;
        reusable.text_engine_owners = text_engine_owners;
        reusable.dependencies = std::move(plan_dependencies);
        reusable.render_plan_commands = renderer_slot->stats.render_plan_commands - commands_before;
        reusable.custom_paint_bytes = renderer_slot->stats.custom_paint_bytes - custom_bytes_before;
        reusable.session_atlas_key = session_text_engine ? session_text_engine->atlas_generation_key() : 0;
        reusable.session_layout_generation = session_text_engine ? session_text_engine->layout_generation() : 0;
        reusable.session_font_generation =
            session_text_engine ? session_text_engine->font_collection_generation() : 0;
    };
    if (threaded) {
        render_cost.mark(5);
        nkui::RenderPlanSealError seal_error;
        // A copy is sealed: the frame keeps its plan, whose main pass the next compile edits rather than makes again.
        // The last plan sealed is replaced below, so its storage takes the copy once the renderer is done with it.
        auto sealed = nkui::SealedRenderPlan::seal(session_state->frame.plan(), std::move(owned_resources),
                                                  session_state->reusable_plan.plan, &seal_error);
        if (!sealed) return NKUI_ERROR_OUT_OF_MEMORY;
        render_cost.mark(6);
        if (session_text_engine) text_engines.push_back(session_text_engine);
        remember_plan(sealed);
        return submit_sealed(std::move(sealed), std::move(text_engines), std::move(text_engine_owners));
    }
    const auto result = execute_inline(plan, frame_resources, text_engines);
    if (result == NKUI_OK && sealable) remember_plan(nullptr);
    return result;
}

extern "C" nkui_result nkui_layout_session_render_frame(nkui_renderer renderer,
                                                        nkui_layout_session session,
                                                        nk_surface surface,
                                                        const nkui_frame_info *frame_info,
                                                        nk_bool load_existing) {
    return layout_session_render_frame(renderer, session, surface, frame_info, load_existing, nullptr);
}

extern "C" nkui_result nkui_frame_step_layout(nkui_renderer renderer, nkui_layout_session session,
                                               nk_surface_frame frame, const nkui_frame_info *frame_info,
                                               nk_bool load_existing, nk_surface_frame_step *out_step) {
    if (!out_step || load_existing > 1 || !nk_executor_is_current(NK_EXECUTOR_PLATFORM))
        return NKUI_ERROR_INVALID_ARGUMENT;
    nk::core::FrameTicket ticket{};
    if (!nk::core::lookup_frame_ticket(frame, &ticket) || ticket.queue_owned)
        return NKUI_ERROR_INVALID_HANDLE;
    return layout_session_render_frame(renderer, session, ticket.surface, frame_info, load_existing,
                                       &ticket.target, out_step);
}
