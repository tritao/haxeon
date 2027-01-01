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
    const nkcanvas_result acquire_result = acquire_render_surface(
        surface, frame_info, acquired_target, threaded, headless, frame, frame_target, frame_guard,
        frame_acquired_at_ns);
    if (acquire_result != NKCANVAS_OK)
        return acquire_result;
    if (frame != NK_INVALID_HANDLE)
        render_cost_frame.set(frame);
    const uint64_t build_started_at_ns = nk_time_now_ns();
    FrameScope scope(layout_sessions_mutex);
    const bool renderer_valid = scope.bind_renderer(renderer);
    auto *session_state = resolve(session);
    if (!renderer_valid || !session_state || !session_state->submitted) {
        // Name the failing check: a bare INVALID_HANDLE from a frame is otherwise impossible to trace.
        std::fprintf(stderr,
                     "UIKit render rejected the frame: renderer %s, session %s, submitted tree %s\n",
                     renderer_valid ? "valid" : "INVALID", session_state ? "valid" : "INVALID",
                     session_state && session_state->submitted ? "present" : "MISSING");
        return NKCANVAS_ERROR_INVALID_HANDLE;
    }
    if (!threaded) {
        const nkcanvas_result renderer_result =
            scope.ensure_inline_renderer(surface, acquired_target, frame_target, headless);
        if (renderer_result != NKCANVAS_OK)
            return renderer_result;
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
        const DisplayListView view = scope.display_list(list_handle);
        if (view)
            has_backdrop = has_backdrop || view.list->has_backdrop_effects();
    }
    for (const auto &[node_id, list_handle] : session_state->custom_paint_composites) {
        (void)node_id;
        const DisplayListView view = scope.display_list(list_handle);
        if (view)
            has_backdrop = has_backdrop || view.list->has_backdrop_effects();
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
            const DisplayListView view = scope.display_list(list_handle);
            if (!item || !view) {
                std::fprintf(stderr,
                             "UIKit render rejected the frame: custom paint for node %u has %s and %s "
                             "(display list %u)\n",
                             node_id, item ? "a layout item" : "NO layout item",
                             view ? "a live display list" : "a DESTROYED display list",
                             list_handle.id);
                return NKCANVAS_ERROR_INVALID_HANDLE;
            }
            auto cached = session_state->custom_plan_cache.find(node_id);
            const bool cache_hit =
                cached != session_state->custom_plan_cache.end() &&
                cached->second.list_handle == list_handle.id &&
                cached->second.list_revision == view.revision &&
                cached->second.compile_target.value == compile_target.value;
            if (!cache_hit) {
                nkcanvas::RenderPlan custom_plan;
                nkcanvas::CompositorError compositor_error{};
#ifdef __EMSCRIPTEN__
                const bool compiled = nkcanvas::compile_display_list_hook &&
                                      nkcanvas::compile_display_list_hook(
                                          *view.list, compile_target, custom_plan, &compositor_error);
#else
                nkcanvas::Compositor custom_compositor;
                const bool compiled = custom_compositor.compile(*view.list, compile_target,
                                                                custom_plan, &compositor_error);
#endif
                if (!compiled)
                    return NKCANVAS_ERROR_INVALID_TRANSACTION;
                auto &entry = session_state->custom_plan_cache[node_id];
                entry.list_handle = list_handle.id;
                entry.list_revision = view.revision;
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
            const DisplayListView view = scope.display_list(list_handle);
            if (!view) {
                std::fprintf(stderr,
                             "UIKit render rejected the frame: custom paint composite for node %u has a "
                             "DESTROYED display list (%u)\n",
                             node_id, list_handle.id);
                return NKCANVAS_ERROR_INVALID_HANDLE;
            }
            custom_composites.emplace(node_id, view.list);
        }
        for (const auto &[node_id, policy] : session_state->cache_policies)
            if (policy >= NKUI_LAYOUT_CACHE_AUTO)
                raster_paint_nodes.insert(node_id);
    }
    render_cost.mark(1);
    const auto submit_sealed = [&](std::shared_ptr<const nkcanvas::SealedRenderPlan> sealed_plan,
                                    std::vector<nkcanvas::TextEngine *> engines,
                                    std::vector<std::shared_ptr<nkcanvas::TextEngine>> owners) -> nkcanvas_result {
        const nkcanvas_result result = scope.submit(
            {renderer, surface, frame, frame_target, std::move(sealed_plan), std::move(engines),
             std::move(owners), session_state->shared_from_this(), &session_state->mutex},
            frame_acquired_at_ns, build_started_at_ns, frame_guard, out_step);
        if (!out_step) {
            render_cost.mark(8);
            render_cost.success = result == NKCANVAS_OK;
        }
        return result;
    };
    const bool verify_render = nkcanvas::render_verification_enabled();
    const auto execute_inline = [&](const nkcanvas::RenderPlan &plan, const nkcanvas::FrameResources &resources,
                                     const std::vector<nkcanvas::TextEngine *> &text_engines) -> nkcanvas_result {
        const nkcanvas_result ready_result = scope.ensure_inline_renderer_ready();
        if (ready_result != NKCANVAS_OK) {
            std::fprintf(stderr, "UIKit inline renderer ready failed (%d): %s\n",
                         static_cast<int>(ready_result),
                         scope.backend() && scope.backend()->lastError()
                             ? scope.backend()->lastError()
                             : "no renderer");
            return ready_result;
        }
        if (auto *text = session_state->frame.text_engine()) {
            if (!scope.backend()->uploadAtlases(*text)) {
                std::fprintf(stderr, "UIKit session atlas upload failed: %s\n",
                             scope.backend()->lastError()
                                 ? scope.backend()->lastError()
                                 : "unknown");
                return map_renderer_failure(scope.backend());
            }
        }
        for (auto *text : text_engines) {
            if (!scope.backend()->uploadAtlases(*text)) {
                std::fprintf(stderr, "UIKit custom atlas upload failed: %s\n",
                             scope.backend()->lastError()
                                 ? scope.backend()->lastError()
                                 : "unknown");
                return map_renderer_failure(scope.backend());
            }
        }
        render_cost.mark(5);
        render_cost.mark(6);
        nkcanvas::RenderExecutionError error{};
        const bool executed = nkcanvas::execute_render_plan(*scope.backend(), plan, resources, {main_target, frame_target}, &error);
        render_cost.mark(7);
        render_cost.success = executed;
        if (!executed) {
            session_state->reusable_plan.valid = false;
            std::fprintf(stderr, "UIKit render execution failed: pass %u command %u: %s\n",
                         error.pass_index, error.command_index, error.message ? error.message : "unknown renderer failure");
        }
        return executed ? NKCANVAS_OK : map_renderer_failure(scope.backend());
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
            entries += mix_render_key(mix_render_key(node_id, list_handle.id),
                                      scope.display_list(list_handle).content_hash);
        }
        reuse_lists_key = mix_render_key(reuse_lists_key, entries);
        entries = 0;
        for (const auto &[node_id, list_handle] : session_state->custom_paint_composites) {
            entries += mix_render_key(mix_render_key(node_id, list_handle.id),
                                      scope.display_list(list_handle).content_hash);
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
                ResourceDependencyState state{};
                if (!resource_dependency_state(dependency.handle, state) || state != dependency.state) {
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
            accumulate_render_plan_stats(scope.stats(), previous.borrowed ? session_state->frame.plan() : previous.plan->plan());
            scope.stats().compositor.render_plan_commands += previous.render_plan_commands;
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
    const uint64_t commands_before = scope.stats().compositor.render_plan_commands;
    const uint64_t custom_bytes_before = session_state->stats.custom_paint_bytes;
    std::vector<LayoutSessionState::PlanDependency> plan_dependencies;
    PlanResourceStorage prepared;
    bool sealable = false;
    nkcanvas::TextEngine *session_text_engine = nullptr;
    if (session_state->scene->needs_rebuild()) session_state->ensure_order();
    if (!session_state->scene->ensure(nkcanvas::LayoutNodeView(session_state->ordered_nodes),
                                      session_state->snapshot_width, session_state->snapshot_height))
        return NKCANVAS_ERROR_INVALID_TRANSACTION;
    // Settle custom-paint text layouts into their shared glyph atlases before the layout pass
    // compiles, so even band rebuilds or evictions settle in Phase 1 instead of compiling twice.
    for (const auto &[node_id, custom_plan] : custom_plan_storage) {
        if (!custom_plan) continue;
        const auto *node = session_state->scene->find(node_id);
        if (!node || !node->record) continue;
        const auto world = session_state->scene->world(*node);
        const auto &bounds = node->record->placement.bounds;
        const float scale = frame_info->pixel_scale;
        const std::array<float, 6> node_transform{
            world.a * scale,
            world.b * scale,
            world.c * scale,
            world.d * scale,
            (world.a * bounds.x + world.c * bounds.y + world.tx) * scale,
            (world.b * bounds.x + world.d * bounds.y + world.ty) * scale};
        scope.settle_plan_text_atlases(*custom_plan, node_transform, *frame_info);
    }
    for (int attempt = 0; attempt < 4; ++attempt) {
        plan_dependencies.clear();
        prepared = {};
        nkcanvas::LayoutRenderCompileError compile_error{};
        if (attempt > 0) {
            if (session_state->scene->needs_rebuild()) session_state->ensure_order();
            if (!session_state->scene->ensure(nkcanvas::LayoutNodeView(session_state->ordered_nodes),
                                              session_state->snapshot_width, session_state->snapshot_height))
                return NKCANVAS_ERROR_INVALID_TRANSACTION;
        }
        if (!session_state->compiler.compile(*session_state->scene, compile_target, frame_info->pixel_scale,
                                             session_state->frame, &compile_error, load_existing != 0, &custom_plans,
                                             &raster_paint_nodes, &custom_composites, true, verify_render)) {
            std::fprintf(stderr, "UIKit render compile failed at node %u: %s\n", compile_error.node_id,
                         compile_error.message ? compile_error.message : "unknown");
            return NKCANVAS_ERROR_INVALID_TRANSACTION;
        }
        auto &plan = session_state->frame.plan();
        if (!finalize_frame_plan(plan, compile_target, main_target, load_existing != 0,
                                 frame_info->pixel_scale))
            return NKCANVAS_ERROR_INVALID_ARGUMENT;
        session_text_engine = session_state->frame.text_engine();
        const uint64_t compiled_atlas_key =
            session_text_engine ? session_text_engine->atlas_generation_key() : 0;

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
        prepare_options.on_dependency = [](nkcanvas_resource handle, void *user) {
            auto *deps = static_cast<std::vector<LayoutSessionState::PlanDependency> *>(user);
            ResourceDependencyState state{};
            resource_dependency_state(handle, state);
            deps->push_back({handle, state});
        };
        prepare_options.on_dependency_user = &plan_dependencies;
        prepared.sealable = session_state->frame.sealable();
        const nkcanvas_result prepare_result = scope.prepare_plan(
            plan, *frame_info, frame_resources, owned_resources, prepare_options, prepared);
        if (prepare_result != NKCANVAS_OK) {
            if (prepare_result == NKCANVAS_ERROR_INVALID_HANDLE)
                std::fprintf(stderr, "UIKit render rejected the frame: %s (last step: %s)\n",
                             prepared.invalid_reason, prepared.frame_stage);
            return prepare_result;
        }
        // Custom paint text sharing the session's font collection can expand, rebuild or evict
        // a glyph atlas page after the layout pass was compiled; recompile against the settled atlas.
        if (!session_text_engine ||
            session_text_engine->atlas_generation_key() == compiled_atlas_key) {
            sealable = prepared.sealable;
            break;
        }
        if (attempt == 3) {
            std::fprintf(stderr,
                         "UIKit render rejected the frame: custom text kept mutating the shared glyph atlas\n");
            return NKCANVAS_ERROR_RENDERING;
        }
    }

    auto &plan = session_state->frame.plan();
    auto &frame_resources = session_state->frame.resources();
    auto &owned_resources = session_state->frame.owned_resources();
    if (!plan.passes.empty() && plan.passes.front().continues)
        ++session_state->stats.layout_passes_kept;
    if (render_cost.enabled()) {
        render_cost.segments_compiled = session_state->frame.compiled_segments();
        render_cost.segments_reused = session_state->frame.reused_segments();
    }
    render_cost.mark(3);
    accumulate_render_plan_stats(scope.stats(), plan);
    session_state->stats.custom_paint_nodes += compiled_custom_count;
    for (const auto &[node_id, custom_plan] : custom_plan_storage) {
        (void)custom_plan;
        const auto found = session_state->custom_paints.find(node_id);
        if (found != session_state->custom_paints.end())
            if (const DisplayListView view = scope.display_list(found->second))
                session_state->stats.custom_paint_bytes += view.list->size();
    }
    for (const auto &pass : plan.passes)
        scope.stats().compositor.render_plan_commands += nkcanvas::command_count(pass);
    auto &text_engines = prepared.text_engines;
    auto &text_engine_owners = prepared.text_engine_owners;
    if (render_cost.enabled()) {
        render_cost.passes = plan.passes.size();
        for (const auto &pass : plan.passes) render_cost.commands += nkcanvas::command_count(pass);
    }
    render_cost.mark(4);
    session_state->reusable_plan.valid = false;
    if (!sealable && threaded)
        return NKCANVAS_ERROR_RENDERING;
    const auto remember_plan = [&](std::shared_ptr<const nkcanvas::SealedRenderPlan> sealed) {
        auto &reusable = session_state->reusable_plan;
        /* Glyphs published for this frame move the atlas keys, so the states are taken once it is built. */
        for (auto &dependency : plan_dependencies) {
            ResourceDependencyState state{};
            if (resource_dependency_state(dependency.handle, state))
                dependency.state = state;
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
        reusable.render_plan_commands = scope.stats().compositor.render_plan_commands - commands_before;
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
