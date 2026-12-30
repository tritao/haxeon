// Frames built from a layout session's paint scene: nkui_layout_session_render_frame and nkui_frame_step_layout.

#include "layout/api_layout_internal.h"

#include "nativekit_time.h"

#include "core/executor.hpp"
#include "render/render_cost.h"
#include "render/render_plan_executor.h"

#include <algorithm>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <limits>

using namespace nkcanvas_api;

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
    if (slot.kind == nkcanvas::ResourceKind::TextLayout) {
        if (nkcanvas::TextEngine *text = slot.text()) {
            state[0] = slot.text_content_revision;
            state[1] = text->layout_generation();
            state[2] = text->font_collection_generation();
            state[3] = text->atlas_generation_key();
            state[4] = reinterpret_cast<uintptr_t>(text);
            state[5] = slot.text_layout_held;
        }
    } else if (slot.kind == nkcanvas::ResourceKind::RenderTarget) {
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

static nkcanvas_result layout_session_render_frame(nkcanvas_renderer renderer,
                                               nkui_layout_session session,
                                               nk_surface surface,
                                               const nkcanvas_frame_info *frame_info,
                                               nk_bool load_existing,
                                               const nk_surface_frame_target *acquired_target,
                                               nk_surface_frame_step *out_step = nullptr,
                                               bool headless = false) {
    nkcanvas::RenderCostFrame render_cost_frame;
    nkcanvas::RenderCostProbe render_cost("frontend", {"acquire", "custom_plans", "reuse_check",
        "layout_plan", "resources", "atlas_upload", "seal", "execute", "enqueue"});
    if (!valid_frame_info(frame_info))
        return NKCANVAS_ERROR_INVALID_ARGUMENT;
    const bool threaded =
        !headless && (out_step || (!acquired_target && nk::core::render_executor_physical()));
    nk_surface_frame frame = NK_INVALID_HANDLE;
    uint64_t frame_acquired_at_ns = 0;
    AcquiredFrameGuard frame_guard;
    nk_surface_frame_target frame_target{};
    if (headless) {
        frame_target.struct_size = sizeof(frame_target);
        frame_target.width = frame_info->framebuffer_width;
        frame_target.height = frame_info->framebuffer_height;
    } else {
        const nkcanvas_result acquire_result =
            acquire_render_surface(surface, frame_info, acquired_target, threaded, frame,
                                   frame_target, frame_guard, frame_acquired_at_ns);
        if (acquire_result != NKCANVAS_OK)
            return acquire_result;
    }
    if (frame != NK_INVALID_HANDLE)
        render_cost_frame.set(frame);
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
        return NKCANVAS_ERROR_INVALID_HANDLE;
    }
    if (!threaded) {
        if (headless) {
            if (!renderer_slot->headless || !renderer_slot->renderer)
                return NKCANVAS_ERROR_RENDERING;
        } else {
            const nkcanvas_result renderer_result =
                ensure_inline_renderer(*renderer_slot, surface, acquired_target, frame_target);
            if (renderer_result != NKCANVAS_OK)
                return renderer_result;
        }
    }
    if (render_cost.enabled()) {
        render_cost.nodes = session_state->scene->size();
    }
    render_cost.mark(0);
    const nkcanvas::ResourceId main_target =
        nkcanvas::make_resource_id(nkcanvas::ResourceKind::RenderTarget, 1, 1);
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
    const nkcanvas::ResourceId compile_target = has_backdrop ? backdrop_root_target() : main_target;
    uint64_t compiled_custom_count = 0;
    std::vector<uint32_t> custom_plan_nodes;
    std::vector<std::pair<uint32_t, const nkcanvas::RenderPlan *>> custom_plan_storage;
    nkcanvas::LayoutRenderCompiler::CustomPaintPlans custom_plans;
    nkcanvas::LayoutRenderCompiler::CustomPaintComposites custom_composites;
    nkcanvas::LayoutRenderCompiler::RasterPaintNodes raster_paint_nodes;
    {
        if (!session_state->custom_paints.empty()) {
            custom_plan_nodes.reserve(session_state->custom_paints.size());
            session_state->custom_plan_cache.reserve(session_state->custom_paints.size() * 2 + 1);
        }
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
                return NKCANVAS_ERROR_INVALID_HANDLE;
            }
            auto cached = session_state->custom_plan_cache.find(node_id);
            const bool cache_hit =
                cached != session_state->custom_plan_cache.end() &&
                cached->second.list_handle == list_handle.id &&
                cached->second.list_revision == list_slot->revision &&
                cached->second.compile_target.value == compile_target.value;
            if (!cache_hit) {
                nkcanvas::RenderPlan custom_plan;
                nkcanvas::CompositorError compositor_error{};
#ifdef __EMSCRIPTEN__
                const bool compiled = nkcanvas::compile_display_list_hook &&
                                      nkcanvas::compile_display_list_hook(
                                          *list_slot->list, compile_target, custom_plan, &compositor_error);
#else
                nkcanvas::Compositor custom_compositor;
                const bool compiled = custom_compositor.compile(*list_slot->list, compile_target,
                                                                custom_plan, &compositor_error);
#endif
                if (!compiled)
                    return NKCANVAS_ERROR_INVALID_TRANSACTION;
                auto &entry = session_state->custom_plan_cache[node_id];
                entry.list_handle = list_handle.id;
                entry.list_revision = list_slot->revision;
                entry.compile_target = compile_target;
                entry.plan = std::move(custom_plan);
                ++compiled_custom_count;
            }
            custom_plan_nodes.push_back(node_id);
        }
        custom_plan_storage.reserve(custom_plan_nodes.size());
        for (const auto node_id : custom_plan_nodes) {
            const auto cached = session_state->custom_plan_cache.find(node_id);
            if (cached == session_state->custom_plan_cache.end())
                return NKCANVAS_ERROR_INVALID_TRANSACTION;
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
                return NKCANVAS_ERROR_INVALID_HANDLE;
            }
            custom_composites.emplace(node_id, list_slot->list.get());
        }
        for (const auto &[node_id, policy] : session_state->cache_policies)
            if (policy >= NKUI_LAYOUT_CACHE_AUTO)
                raster_paint_nodes.insert(node_id);
    }
    render_cost.mark(1);
    const auto submit_sealed = [&](std::shared_ptr<const nkcanvas::SealedRenderPlan> sealed_plan,
                                    std::vector<nkcanvas::TextEngine *> engines,
                                    std::vector<std::shared_ptr<nkcanvas::TextEngine>> owners) -> nkcanvas_result {
        auto submission = std::unique_ptr<RenderSubmission>(new RenderSubmission{renderer,
                                                surface,
                                                frame,
                                                frame_target,
                                                std::move(sealed_plan),
                                                std::move(engines),
                                                std::move(owners),
                                                session_state->shared_from_this(),
                                                &session_state->mutex});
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
            return register_canvas_frame_step(std::move(submission), out_step);
        const bool enqueued = submit_standalone_frame(std::move(submission));
        render_cost.mark(8);
        if (!enqueued)
            return NKCANVAS_ERROR_RENDERING;
        render_cost.success = true;
        frame_guard.handed_off = true;
        return NKCANVAS_OK;
    };
    const bool verify_render = nkcanvas::render_verification_enabled();
    const auto execute_inline = [&](const nkcanvas::RenderPlan &plan, const nkcanvas::FrameResources &resources,
                                     const std::vector<nkcanvas::TextEngine *> &text_engines) -> nkcanvas_result {
        const nkcanvas_result ready_result = ensure_inline_renderer_ready(*renderer_slot);
        if (ready_result != NKCANVAS_OK) {
            std::fprintf(stderr, "UIKit inline renderer ready failed (%d): %s\n",
                         static_cast<int>(ready_result),
                         renderer_slot->renderer && renderer_slot->renderer->lastError()
                             ? renderer_slot->renderer->lastError()
                             : "no renderer");
            return ready_result;
        }
        if (auto *text = session_state->frame.text_engine()) {
            if (!renderer_slot->renderer->uploadAtlases(*text)) {
                std::fprintf(stderr, "UIKit session atlas upload failed: %s\n",
                             renderer_slot->renderer->lastError()
                                 ? renderer_slot->renderer->lastError()
                                 : "unknown");
                return map_renderer_failure(renderer_slot->renderer.get());
            }
        }
        for (auto *text : text_engines) {
            if (!renderer_slot->renderer->uploadAtlases(*text)) {
                std::fprintf(stderr, "UIKit custom atlas upload failed: %s\n",
                             renderer_slot->renderer->lastError()
                                 ? renderer_slot->renderer->lastError()
                                 : "unknown");
                return map_renderer_failure(renderer_slot->renderer.get());
            }
        }
        render_cost.mark(5);
        render_cost.mark(6);
        nkcanvas::RenderExecutionError error{};
        const bool executed = nkcanvas::execute_render_plan(*renderer_slot->renderer, plan, resources, {main_target, frame_target}, &error);
        render_cost.mark(7);
        render_cost.success = executed;
        if (!executed) {
            session_state->reusable_plan.valid = false;
            std::fprintf(stderr, "UIKit render execution failed: pass %u command %u: %s\n",
                         error.pass_index, error.command_index, error.message ? error.message : "unknown renderer failure");
        }
        return executed ? NKCANVAS_OK : map_renderer_failure(renderer_slot->renderer.get());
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
        uint64_t nkui_layout_session_stats::*miss = nullptr;
        if (!previous.valid || (!previous.plan && (threaded || !previous.borrowed)) ||
            (previous.plan && previous.plan->is_borrowed() && nk::core::render_executor_physical()))
            miss = &nkui_layout_session_stats::render_plan_miss_unsettled;
        else if (previous.epoch != session_state->render_epoch)
            miss = &nkui_layout_session_stats::render_plan_miss_epoch;
        else if (previous.frame_key != reuse_frame_key)
            miss = &nkui_layout_session_stats::render_plan_miss_frame;
        else if (previous.lists_key != reuse_lists_key)
            miss = &nkui_layout_session_stats::render_plan_miss_lists;
        if (!miss) {
            bool dependencies_current = true;
            for (const auto &dependency : previous.dependencies) {
                const auto *dependency_slot =
                    resolve_retained(dependency.handle, nkcanvas::ResourceKind::TextLayout);
                if (!dependency_slot)
                    dependency_slot = resolve_retained(dependency.handle, nkcanvas::ResourceKind::RenderTarget);
                if (!dependency_slot || plan_dependency_state(*dependency_slot) != dependency.state) {
                    dependencies_current = false;
                    break;
                }
            }
            const auto *layout_text_engine = session_state->scene->text_engine();
            if (!dependencies_current)
                miss = &nkui_layout_session_stats::render_plan_miss_dependencies;
            else if (layout_text_engine &&
                     /* The session's own glyphs live in an atlas that another publication could have repacked, and
                        added fonts change which glyphs exist. */
                     (previous.session_atlas_key != layout_text_engine->atlas_generation_key() ||
                      previous.session_layout_generation != layout_text_engine->layout_generation() ||
                      previous.session_font_generation != layout_text_engine->font_collection_generation()))
                miss = &nkui_layout_session_stats::render_plan_miss_atlas;
            else if (!previous.settled)
                miss = &nkui_layout_session_stats::render_plan_miss_unsettled;
        }
        if (!miss && !verify_render) {
            render_cost.reused = true;
            render_cost.mark(2);
            ++session_state->stats.render_plan_reuses;
            accumulate_render_plan_stats(renderer_slot->stats, previous.borrowed ? session_state->frame.plan() : previous.plan->plan());
            renderer_slot->stats.compositor.render_plan_commands += previous.render_plan_commands;
            session_state->stats.custom_paint_bytes += previous.custom_paint_bytes;
            if (threaded) return submit_sealed(previous.plan, previous.text_engines, previous.text_engine_owners);
            render_cost.mark(4);
            return execute_inline(previous.plan ? previous.plan->plan() : session_state->frame.plan(),
                                  previous.plan ? previous.plan->resources() : session_state->frame.resources(),
                                  previous.text_engines);
        }
        if (miss) ++(session_state->stats.*miss);
    }
    render_cost.mark(2);
    const bool had_previous_plan =
        session_state->reusable_plan.plan != nullptr || session_state->reusable_plan.borrowed;
    if (session_state->reusable_plan.plan && session_state->reusable_plan.plan->is_borrowed()) {
        if (session_state->reusable_plan.plan.use_count() > 1)
            nkcanvas::SealedRenderPlan::materialize(*session_state->reusable_plan.plan);
        session_state->reusable_plan.plan.reset();
    }
    session_state->reusable_plan.valid = false;
    session_state->reusable_plan.borrowed = false;
    ++session_state->stats.render_plan_compiles;
    const uint64_t commands_before = renderer_slot->stats.compositor.render_plan_commands;
    const uint64_t custom_bytes_before = session_state->stats.custom_paint_bytes;
    std::vector<LayoutSessionState::PlanDependency> plan_dependencies;
    nkcanvas::LayoutRenderCompileError compile_error{};
    if (session_state->scene->needs_rebuild()) session_state->ensure_order();
    if (!session_state->scene->ensure(nkcanvas::LayoutNodeView(session_state->ordered_nodes),
                                      session_state->snapshot_width, session_state->snapshot_height))
        return NKCANVAS_ERROR_INVALID_TRANSACTION;
    if (!session_state->compiler.compile(*session_state->scene, compile_target, frame_info->pixel_scale,
                                         session_state->frame, &compile_error, load_existing != 0, &custom_plans,
                                         &raster_paint_nodes, &custom_composites, true, verify_render)) {
        std::fprintf(stderr, "UIKit render compile failed at node %u: %s\n", compile_error.node_id,
                     compile_error.message ? compile_error.message : "unknown");
        return NKCANVAS_ERROR_INVALID_TRANSACTION;
    }

    if (!session_state->frame.plan().passes.empty() && session_state->frame.plan().passes.front().continues)
        ++session_state->stats.layout_passes_kept;
    if (render_cost.enabled()) {
        render_cost.segments_compiled = session_state->frame.compiled_segments();
        render_cost.segments_reused = session_state->frame.reused_segments();
    }
    render_cost.mark(3);
    if (has_backdrop)
        append_backdrop_window_composite(session_state->frame.plan(), compile_target, main_target,
                                         load_existing != 0);

    auto &plan = session_state->frame.plan();
    if (!nkcanvas::resolve_render_target_sampling(plan, frame_info->pixel_scale))
        return NKCANVAS_ERROR_INVALID_ARGUMENT;
    add_effect_cache_pixel_scale(plan, frame_info->pixel_scale);
    accumulate_render_plan_stats(renderer_slot->stats, plan);
    session_state->stats.custom_paint_nodes += compiled_custom_count;
    for (const auto &[node_id, custom_plan] : custom_plan_storage) {
        (void)custom_plan;
        const auto found = session_state->custom_paints.find(node_id);
        if (found != session_state->custom_paints.end())
            if (auto *list_slot = resolve(found->second))
                session_state->stats.custom_paint_bytes += list_slot->list->size();
    }
    for (const auto &pass : plan.passes)
        renderer_slot->stats.compositor.render_plan_commands += nkcanvas::command_count(pass);
    auto &frame_resources = session_state->frame.resources();
    auto &owned_resources = session_state->frame.owned_resources();
    PlanResourcePrepareOptions prepare_options{};
    prepare_options.compile_target = compile_target;
    prepare_options.prepared_generation = 0x0FFD;
    prepare_options.custom_payload_only = true;
    prepare_options.scale_to_device = false;
    prepare_options.skip_empty_paths = true;
    prepare_options.promote_row_rasters = true;
    prepare_options.always_use_row_path = true;
    prepare_options.on_dependency = [](nkcanvas_resource handle, const ResourceSlot &slot, void *user) {
        auto *deps = static_cast<std::vector<LayoutSessionState::PlanDependency> *>(user);
        deps->push_back({handle, plan_dependency_state(slot)});
    };
    prepare_options.on_dependency_user = &plan_dependencies;
    PlanResourceStorage prepared;
    prepared.sealable = session_state->frame.sealable();
    const nkcanvas_result prepare_result = prepare_plan_resources(
        *renderer_slot, plan, *frame_info, frame_resources, owned_resources, prepare_options, prepared);
    if (prepare_result != NKCANVAS_OK) {
        if (prepare_result == NKCANVAS_ERROR_INVALID_HANDLE)
            std::fprintf(stderr, "UIKit render rejected the frame: %s (last step: %s)\n",
                         prepared.invalid_reason, prepared.frame_stage);
        return prepare_result;
    }
    const bool sealable = prepared.sealable;
    auto &text_engines = prepared.text_engines;
    auto &text_engine_owners = prepared.text_engine_owners;
    if (render_cost.enabled()) {
        render_cost.passes = plan.passes.size();
        for (const auto &pass : plan.passes) render_cost.commands += nkcanvas::command_count(pass);
    }
    render_cost.mark(4);
    auto *session_text_engine = session_state->frame.text_engine();
    session_state->reusable_plan.valid = false;
    if (!sealable && threaded)
        return NKCANVAS_ERROR_RENDERING;
    const auto remember_plan = [&](std::shared_ptr<const nkcanvas::SealedRenderPlan> sealed) {
        auto &reusable = session_state->reusable_plan;
        /* Glyphs published for this frame move the atlas keys, so the states are taken once it is built. */
        for (auto &dependency : plan_dependencies) {
            const auto *dependency_slot =
                resolve_retained(dependency.handle, nkcanvas::ResourceKind::TextLayout);
            if (!dependency_slot)
                dependency_slot = resolve_retained(dependency.handle, nkcanvas::ResourceKind::RenderTarget);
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
        reusable.settled = had_previous_plan && same_inputs;
        reusable.valid = sealable;
        reusable.borrowed = !threaded && sealable;
        reusable.epoch = session_state->render_epoch;
        reusable.frame_key = reuse_frame_key;
        reusable.lists_key = reuse_lists_key;
        reusable.plan = sealed;
        reusable.text_engines = text_engines;
        reusable.text_engine_owners = text_engine_owners;
        reusable.dependencies = std::move(plan_dependencies);
        reusable.render_plan_commands = renderer_slot->stats.compositor.render_plan_commands - commands_before;
        reusable.custom_paint_bytes = session_state->stats.custom_paint_bytes - custom_bytes_before;
        reusable.session_atlas_key = session_text_engine ? session_text_engine->atlas_generation_key() : 0;
        reusable.session_layout_generation = session_text_engine ? session_text_engine->layout_generation() : 0;
        reusable.session_font_generation =
            session_text_engine ? session_text_engine->font_collection_generation() : 0;
    };
    if (threaded) {
        render_cost.mark(5);
        nkcanvas::RenderPlanSealError seal_error;
        // On a physical render thread, a copy is sealed so the next compile can edit the frame's plan concurrently.
        // Without a physical render thread (single-threaded Web), the step executes synchronously on this thread, so
        // we borrow the frame's plan directly and materialize only if a new compile starts while a step is still pending.
        auto sealed = !nk::core::render_executor_physical()
                          ? nkcanvas::SealedRenderPlan::borrow(session_state->frame.plan(),
                                                           std::move(owned_resources), &seal_error)
                          : nkcanvas::SealedRenderPlan::seal(session_state->frame.plan(),
                                                         std::move(owned_resources),
                                                         session_state->reusable_plan.plan, &seal_error);
        if (!sealed) return NKCANVAS_ERROR_OUT_OF_MEMORY;
        render_cost.mark(6);
        if (session_text_engine) text_engines.push_back(session_text_engine);
        remember_plan(sealed);
        return submit_sealed(std::move(sealed), std::move(text_engines), std::move(text_engine_owners));
    }
    const auto result = execute_inline(plan, frame_resources, text_engines);
    if (result == NKCANVAS_OK && sealable) remember_plan(nullptr);
    return result;
}

extern "C" nkcanvas_result nkui_layout_session_render_frame(nkcanvas_renderer renderer,
                                                        nkui_layout_session session,
                                                        nk_surface surface,
                                                        const nkcanvas_frame_info *frame_info,
                                                        nk_bool load_existing) {
    return layout_session_render_frame(renderer, session, surface, frame_info, load_existing, nullptr);
}

extern "C" nkcanvas_result nkui_layout_session_render_headless(nkcanvas_renderer renderer,
                                                           nkui_layout_session session,
                                                           const nkcanvas_frame_info *frame_info,
                                                           nk_bool load_existing) {
    return layout_session_render_frame(renderer, session, NK_INVALID_HANDLE, frame_info, load_existing,
                                       nullptr, nullptr, true);
}

extern "C" nkcanvas_result nkui_frame_step_layout(nkcanvas_renderer renderer, nkui_layout_session session,
                                               nk_surface_frame frame, const nkcanvas_frame_info *frame_info,
                                               nk_bool load_existing, nk_surface_frame_step *out_step) {
    nk_surface surface = NK_INVALID_HANDLE;
    nk_surface_frame_target target{};
    const nkcanvas_result ticket_result =
        resolve_frame_step_ticket(frame, load_existing, out_step, surface, target);
    if (ticket_result != NKCANVAS_OK)
        return ticket_result;
    return layout_session_render_frame(renderer, session, surface, frame_info, load_existing,
                                       &target, out_step);
}
