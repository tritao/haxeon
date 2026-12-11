// Renderer lifecycle, sealed-plan submission on the render thread, stats and GPU frame timing.

#include "api_internal.h"

#include "nativekit_gpu.h"
#include "nativekit_time.h"

#include "core/executor.hpp"
#include "core/frame_backend.hpp"
#include "render/render_cost.h"
#include "render/render_plan_executor.h"

#include <algorithm>
#include <cmath>
#include <condition_variable>
#include <cstdio>

using namespace nkui_api;

static void apply_gpu_frame_timing(RendererSlot &slot);

namespace {

void accumulate_gpu_lifetime(nkui::UiGpuStats &total, const nkui::UiGpuStats &current) {
    total.frames += current.frames;
    total.passes += current.passes;
    total.draw_calls += current.draw_calls;
    total.upload_bytes += current.upload_bytes;
    total.resource_creations += current.resource_creations;
    total.resource_destructions += current.resource_destructions;
    total.surface_recreations += current.surface_recreations;
    total.device_losses += current.device_losses;
    total.failed_allocations += current.failed_allocations;
}

} // namespace

namespace nkui_api {

nkui_result map_surface_status(nk_result status) {
    return status == NK_ERROR_SURFACE_LOST ? NKUI_ERROR_RESOURCE_LIMIT : NKUI_ERROR_RENDERING;
}

nkui_result map_renderer_failure(const nkui::UiRenderer *renderer) {
    return renderer && (renderer->resourceLimited() || renderer->lost())
               ? NKUI_ERROR_RESOURCE_LIMIT
               : NKUI_ERROR_RENDERING;
}

void discard_stale_renderer(RendererSlot &slot, const nk_surface_frame_target &target) {
    if (!slot.renderer)
        return;
    const bool was_lost = slot.renderer->lost();
    const bool api_changed = slot.backend_api != target.api;
    const bool device_changed = slot.backend_native_device && target.native_device
                                    ? slot.backend_native_device != target.native_device
                                    : slot.backend_device.id != target.device.id;
    const bool context_changed =
        (slot.backend_native_context && target.native_context &&
         slot.backend_native_context != target.native_context) ||
        slot.backend_context_generation != target.reserved[0];
    if (!was_lost && !api_changed && !device_changed && !context_changed)
        return;
    const nkui::UiRendererStats old_stats = slot.renderer->stats();
    const nkui::UiGpuStats &old = old_stats.gpu;
    accumulate_gpu_lifetime(slot.retired_gpu, old);
    slot.retired_gpu.resource_destructions += old.buffers_live + old.images_live +
                                              old.samplers_live + old.shaders_live +
                                              old.pipelines_live + old.render_targets_live;
    if (old.device_losses == 0 && (was_lost || api_changed || device_changed || context_changed))
        ++slot.retired_gpu.device_losses;
    if (old.surface_recreations == 0 && (api_changed || device_changed || context_changed))
        ++slot.retired_gpu.surface_recreations;
    slot.stats.glyph_uploads += old_stats.glyph_uploads;
    slot.stats.atlas_rebuilds += old_stats.atlas_rebuilds;
    slot.stats.atlas_partial_updates += old_stats.atlas_partial_updates;
    slot.stats.atlas_dirty_upload_bytes += old_stats.atlas_dirty_upload_bytes;
    slot.stats.atlas_scale_generation =
        std::max<uint64_t>(slot.stats.atlas_scale_generation, old_stats.atlas_scale_generation);
    slot.stats.transient_target_pool_hits += old_stats.transient_target_pool_hits;
    slot.stats.transient_target_pool_misses += old_stats.transient_target_pool_misses;
    slot.stats.effect_cache_hits += old_stats.effect_cache_hits;
    slot.stats.effect_cache_misses += old_stats.effect_cache_misses;
    slot.stats.raster_cache_hits += old_stats.raster_cache_hits;
    slot.stats.raster_cache_misses += old_stats.raster_cache_misses;
    slot.renderer.reset();
    slot.registered_custom_effects = 0;
}

nkui_result register_custom_effects(RendererSlot &slot) {
    while (slot.registered_custom_effects < slot.custom_effects.size()) {
        const auto &stored = slot.custom_effects[slot.registered_custom_effects];
        const auto registration = stored.native();
        if (!slot.renderer->registerCustomEffect(registration)) {
            const nkui_result failure = map_renderer_failure(slot.renderer.get());
            slot.renderer.reset();
            slot.registered_custom_effects = 0;
            return failure;
        }
        ++slot.registered_custom_effects;
    }
    return NKUI_OK;
}

void retain_text_engine(const std::shared_ptr<nkui::TextEngine> &engine,
                        std::vector<nkui::TextEngine *> &engines,
                        std::vector<std::shared_ptr<nkui::TextEngine>> &owners) {
    if (!engine || std::find(engines.begin(), engines.end(), engine.get()) != engines.end())
        return;
    engines.push_back(engine.get());
    owners.push_back(engine);
}

} // namespace nkui_api

namespace {

void finish_counted_step(RenderSubmission &submission) noexcept {
    if (!submission.counted)
        return;
    submission.counted = false;
    std::lock_guard lock(renderers_mutex);
    if (auto *slot = resolve(submission.renderer))
        --slot->steps_to_run;
}

/* A renderer's backend handed to the render thread to release. The waiting caller and the task
   share it. */
struct RendererRelease {
    std::unique_ptr<nkui::UiRenderer> renderer;
    std::mutex mutex;
    std::condition_variable condition;
    bool released = false;
};

void record_render_submission_stat(nkui_renderer renderer,
                                   uint64_t nkui_renderer_stats::*counter) noexcept {
    std::lock_guard lock(renderers_mutex);
    if (auto *slot = resolve(renderer))
        ++(slot->stats.*counter);
}

void record_render_submission_value(nkui_renderer renderer, uint64_t nkui_renderer_stats::*counter,
                                    uint64_t value) noexcept {
    std::lock_guard lock(renderers_mutex);
    if (auto *slot = resolve(renderer))
        slot->stats.*counter += value;
}

void NK_CALL run_renderer_release(void *data) {
    (*static_cast<std::shared_ptr<RendererRelease> *>(data))->renderer.reset();
}

/* Runs after the task, or instead of it when a stopping executor discards it, so the caller
   always wakes. */
void finish_renderer_release(void *data) noexcept {
    auto *task = static_cast<std::shared_ptr<RendererRelease> *>(data);
    auto &release = **task;
    release.renderer.reset();
    {
        std::lock_guard<std::mutex> lock(release.mutex);
        release.released = true;
    }
    release.condition.notify_all();
    delete task;
}

/* Releases a renderer's backend before returning, on every platform: a surface cannot close while
   its GPU resources remain. With a render thread the backend belongs to that thread, so the
   release runs there, after the work queued before it that still uses the backend. */
void run_after_render_work(std::unique_ptr<nkui::UiRenderer> renderer);

void release_renderer_backend(std::unique_ptr<nkui::UiRenderer> renderer) {
    if (!renderer)
        return;
    if (!nk::core::render_executor_physical() || nk_executor_is_current(NK_EXECUTOR_RENDER)) {
        renderer.reset();
        return;
    }
    run_after_render_work(std::move(renderer));
}

/* Waits for the render work queued so far, releasing `renderer` (when there is one) on the render
   thread after it. */
void run_after_render_work(std::unique_ptr<nkui::UiRenderer> renderer) {
    auto release = std::make_shared<RendererRelease>();
    release->renderer = std::move(renderer);
    auto *task = new std::shared_ptr<RendererRelease>(release);
    if (nk::core::dispatch_to_render(&run_renderer_release, task, &finish_renderer_release,
                                     sizeof(RendererRelease)) != NK_OK) {
        /* An executor that is not running, or is stopping, takes no task; nothing else uses the
           backend then. */
        release->renderer.reset();
        delete task;
        return;
    }
    std::unique_lock<std::mutex> lock(release->mutex);
    release->condition.wait(lock, [&] { return release->released; });
}

bool render_sealed_submission(RenderSubmission &submission, bool target_bound = false) {
    nkui::RenderCostFrame render_cost_frame(submission.frame);
    nkui::RenderCostProbe render_cost("worker", {"bind", "backend", "atlas_upload", "execute", "cleanup", "completion"});
    const uint64_t execution_started_at_ns = nk_time_now_ns();
    record_render_submission_value(submission.renderer,
                                   &nkui_renderer_stats::render_submission_queue_latency_ns,
                                   elapsed_ns(submission.enqueued_at_ns, execution_started_at_ns));
    record_render_submission_stat(submission.renderer,
                                  &nkui_renderer_stats::render_submission_executions);
    bool success = false;
    /* The stage a failed submission stopped at; the plan's execution reports its own failures. */
    const char *failed_stage = "binding the frame target";
    const bool context_backend = submission.frame_target.api == NK_GRAPHICS_OPENGL ||
                                 submission.frame_target.api == NK_GRAPHICS_OPENGL_ES;
    const bool bound =
        target_bound || !context_backend || nkgpu_bind_frame_target(&submission.frame_target) == NKGPU_OK;
    if (!bound && context_backend && nk::core::render_executor_physical())
        /* A failed bind may follow a surface-destroy callback while a prior
           frame left the context current on this thread. */
        nk_graphics_unbind_frame_target(&submission.frame_target);
    render_cost.mark(0);
    nkui::UiRenderer *renderer_impl = nullptr;
    bool new_backend = false;
    nkgpu_frame_timing gpu_timing{};
    bool have_gpu_timing = false;
    if (bound) {
        std::shared_lock<std::shared_mutex> renderer_execution_lock(renderer_execution_mutex,
                                                                    std::defer_lock);
        {
            std::lock_guard<std::mutex> lock(renderers_mutex);
            renderer_execution_lock.lock();
            auto *slot = resolve(submission.renderer);
            failed_stage = "resolving the renderer";
            if (slot) {
                failed_stage = "creating the backend";
                {
                    std::lock_guard<std::mutex> cpu_lock(renderer_cpu_mutex);
                    discard_stale_renderer(*slot, submission.frame_target);
                }
                if (!slot->renderer) {
                    slot->renderer =
                        nkui::create_ui_renderer(submission.surface, &submission.frame_target);
                    slot->backend_api = submission.frame_target.api;
                    slot->backend_device = submission.frame_target.device;
                    slot->backend_native_device = submission.frame_target.native_device;
                    slot->backend_native_context = submission.frame_target.native_context;
                    slot->backend_context_generation = submission.frame_target.reserved[0];
                }
                if (slot->renderer) {
                    new_backend = !slot->renderer->valid();
                    failed_stage = "initializing the backend";
                    success = !new_backend || slot->renderer->initialize();
                    if (success) {
                        failed_stage = "registering custom effects";
                        success = register_custom_effects(*slot) == NKUI_OK;
                    }
                    if (success)
                        renderer_impl = slot->renderer.get();
                    /* The backend is created here, after the toggle was recorded, and again after device loss. */
                    if (renderer_impl)
                        apply_gpu_frame_timing(*slot);
                }
            }
        }

        render_cost.mark(1);
        if (renderer_impl && success) {
            failed_stage = "uploading glyph atlases";
            if (submission.session_owner) {
                std::scoped_lock upload_lock(resources_mutex, submission.session_owner->mutex);
                for (auto *engine : submission.text_engines)
                    if (success)
                        success = renderer_impl->uploadAtlases(*engine);
            } else {
                std::lock_guard<std::mutex> upload_lock(resources_mutex);
                for (auto *engine : submission.text_engines)
                    if (success)
                        success = renderer_impl->uploadAtlases(*engine);
            }
            render_cost.mark(2);
            if (success) {
                failed_stage = nullptr;
                nkui::RenderExecutionError execution_error{};
                success = nkui::execute_render_plan(
                    *renderer_impl, *submission.plan,
                    {nkui::make_resource_id(nkui::ResourceKind::RenderTarget, 1, 1),
                     submission.frame_target},
                    &execution_error);
                if (!success)
                    std::fprintf(stderr,
                                 "nativekit ui: render submission failed at pass=%u command=%u: %s "
                                 "(renderer=%s, gpu=%s)\n",
                                 execution_error.pass_index, execution_error.command_index,
                                 execution_error.message ? execution_error.message : "unknown",
                                 renderer_impl->lastError(), nkgpu_last_error());
            }
        }
        render_cost.mark(3);
        if (renderer_impl && success && renderer_impl->gpuRenderer().id) {
            gpu_timing.struct_size = sizeof(gpu_timing);
            have_gpu_timing =
                nkgpu_get_frame_timing(renderer_impl->gpuRenderer(), &gpu_timing) == NKGPU_OK;
        }
        /* Stats are protected by renderers_mutex.  Do not reacquire it while
           the shared execution lock is held: nkui_renderer_get_stats takes
           those locks in the opposite order. */
        if (renderer_execution_lock.owns_lock())
            renderer_execution_lock.unlock();
    }
    if (have_gpu_timing) {
        std::lock_guard lock(renderers_mutex);
        if (auto *slot = resolve(submission.renderer)) {
            slot->gpu_last_frame_ns = gpu_timing.last_frame_nanoseconds;
            slot->gpu_timed_frames = gpu_timing.timed_frames;
        }
    }

    /* GL/EGL retains a thread-local context through submit so sealed-plan
       resource destructors can release external images on RENDER. */
    if (bound && nk::core::render_executor_physical() && context_backend) {
        submission.plan.reset();
        if (!target_bound)
            nk_graphics_unbind_frame_target(&submission.frame_target);
    }

    render_cost.mark(4);
    render_cost.success = success;
    const uint64_t execution_finished_at_ns = nk_time_now_ns();
    record_render_submission_value(submission.renderer,
                                   &nkui_renderer_stats::render_submission_execution_ns,
                                   elapsed_ns(execution_started_at_ns, execution_finished_at_ns));
    if (!success) {
        if (failed_stage)
            std::fprintf(stderr, "nativekit ui: render submission failed %s (renderer=%s, gpu=%s)\n",
                         failed_stage, renderer_impl ? renderer_impl->lastError() : "none",
                         nkgpu_last_error());
        record_render_submission_stat(submission.renderer,
                                      &nkui_renderer_stats::render_submission_failures);
    }
    return success;
}

void clear_path_cache(RendererSlot &renderer) {
    renderer.paths.clear();
    renderer.path_recency.clear();
    renderer.stats.path_geometry_bytes_retained = 0;
}

} // namespace

namespace nkui_api {

nkui_result register_ui_frame_step(std::unique_ptr<RenderSubmission> submission,
                                  nk_surface_frame_step *out_step) {
    submission->frame = submission->frame_target.frame;
    submission->enqueued_at_ns = nk_time_now_ns();
    auto release = [](RenderSubmission *data) noexcept {
        finish_counted_step(*data);
        delete data;
    };
    std::shared_ptr<RenderSubmission> retained(submission.release(), release);
    const auto execute = [](void *data, const nk::core::FrameTicket &ticket) -> nk_result {
        auto &ui = *static_cast<RenderSubmission *>(data);
        if (ui.frame != ticket.frame)
            return NK_ERROR_INVALID_ARGUMENT;
        const bool rendered = render_sealed_submission(ui, true);
        finish_counted_step(ui);
        return rendered ? NK_OK : NK_ERROR_UNKNOWN;
    };
    return nk::core::register_frame_step({std::move(retained), execute}, out_step) == NK_OK
        ? NKUI_OK : NKUI_ERROR_RENDERING;
}

bool submit_standalone_frame(std::unique_ptr<RenderSubmission> submission) {
    const auto renderer = submission->renderer;
    const auto frame = submission->frame;
    submission->enqueued_at_ns = nk_time_now_ns();
    record_render_submission_stat(renderer, &nkui_renderer_stats::render_submissions);
    record_render_submission_value(renderer, &nkui_renderer_stats::render_submission_build_ns,
                                   submission->build_time_ns);
    auto execute = [](void *data, const nk::core::FrameTicket &) -> nk_result {
        auto &submission = *static_cast<RenderSubmission *>(data);
        submission.render_failed = !render_sealed_submission(submission, true);
        return submission.render_failed ? NK_ERROR_UNKNOWN : NK_OK;
    };
    auto complete = [](void *data, nk_result result) noexcept {
        const auto &submission = *static_cast<const RenderSubmission *>(data);
        if (result != NK_OK) {
            record_render_submission_stat(submission.renderer, &nkui_renderer_stats::render_submission_cancellations);
            if (result != NK_ERROR_CANCELLED && !submission.render_failed) {
                std::fprintf(stderr, "nativekit ui: presenting a rendered frame failed: %d\n",
                             static_cast<int>(result));
                record_render_submission_stat(submission.renderer, &nkui_renderer_stats::render_submission_failures);
            }
        }
        record_render_submission_value(submission.renderer,
            &nkui_renderer_stats::render_submission_acquire_to_present_ns,
            elapsed_ns(submission.acquired_at_ns, nk_time_now_ns()));
    };
    nk_surface_frame_step step = NK_INVALID_HANDLE;
    auto status = nk::core::register_frame_step(
        {std::shared_ptr<RenderSubmission>(std::move(submission)), execute, complete}, &step);
    if (status == NK_OK) {
        status = nk_surface_frame_submit(frame, &step, 1);
        if (status != NK_OK)
            (void)nk_surface_frame_step_destroy(step);
    }
    if (status != NK_OK)
        record_render_submission_stat(renderer, &nkui_renderer_stats::render_submission_failures);
    return status == NK_OK;
}

} // namespace nkui_api

extern "C" nkui_result nkui_renderer_create(nkui_renderer *out_renderer) {
    if (!out_renderer)
        return NKUI_ERROR_INVALID_ARGUMENT;
    out_renderer->id = 0;
    std::lock_guard<std::mutex> lock(renderers_mutex);
    {
        for (uint32_t index = 0; index < renderers.size(); ++index) {
            auto &slot = renderers[index];
            if (!slot.active) {
                slot.renderer.reset();
                slot.backend_api = 0;
                slot.backend_device = {};
                slot.backend_native_device = 0;
                slot.backend_native_context = 0;
                slot.backend_context_generation = 0;
                slot.custom_effects.clear();
                slot.registered_custom_effects = 0;
                slot.active = true;
                slot.retired_gpu = {};
                slot.stats = {};
                out_renderer->id = make_handle(slot.generation, static_cast<uint16_t>(index + 1));
                return NKUI_OK;
            }
        }
        if (renderers.size() >= UINT16_MAX)
            return NKUI_ERROR_OUT_OF_MEMORY;
        renderers.emplace_back();
        auto &slot = renderers.back();
        slot.active = true;
        slot.custom_effects.clear();
        slot.registered_custom_effects = 0;
        slot.retired_gpu = {};
        slot.stats = {};
        out_renderer->id = make_handle(1, static_cast<uint16_t>(renderers.size()));
        return NKUI_OK;
    }
}

extern "C" nkui_result nkui_renderer_prepare(nkui_renderer renderer, nk_surface surface) {
    if (!surface)
        return NKUI_ERROR_INVALID_ARGUMENT;
    if (nk::core::render_executor_physical())
        return NKUI_OK;
    nk_surface_frame_target target{};
    target.struct_size = sizeof(target);
    const nk_result current_status = nk_surface_make_current(surface);
    if (current_status != NK_OK)
        return map_surface_status(current_status);
    const nk_result target_status = nk_surface_get_frame_target(surface, &target);
    if (target_status != NK_OK)
        return map_surface_status(target_status);
    std::lock_guard<std::mutex> lock(renderers_mutex);
    std::unique_lock<std::mutex> cpu_lock(renderer_cpu_mutex);
    auto *slot = resolve(renderer);
    if (!slot)
        return NKUI_ERROR_INVALID_HANDLE;
    discard_stale_renderer(*slot, target);
    if (!slot->renderer) {
        slot->renderer = nkui::create_ui_renderer(surface);
        if (!slot->renderer)
            return NKUI_ERROR_RENDERING;
        slot->backend_api = target.api;
        slot->backend_device = target.device;
        slot->backend_native_device = target.native_device;
        slot->backend_native_context = target.native_context;
        slot->backend_context_generation = target.reserved[0];
    }
    if (!slot->renderer->valid() && !slot->renderer->initialize())
        return map_renderer_failure(slot->renderer.get());
    return register_custom_effects(*slot);
}

extern "C" nkui_result nkui_renderer_get_gpu_renderer(
    nkui_renderer renderer, uint32_t *out_gpu_renderer_id) {
    if (!out_gpu_renderer_id)
        return NKUI_ERROR_INVALID_ARGUMENT;
    *out_gpu_renderer_id = 0;
    if (nk::core::render_executor_physical())
        return NKUI_OK;
    std::lock_guard<std::mutex> lock(renderers_mutex);
    auto *slot = resolve(renderer);
    if (!slot)
        return NKUI_ERROR_INVALID_HANDLE;
    if (!slot->renderer || !slot->renderer->valid())
        return NKUI_ERROR_RENDERING;
    *out_gpu_renderer_id = slot->renderer->gpuRenderer().id;
    return *out_gpu_renderer_id ? NKUI_OK : NKUI_ERROR_RENDERING;
}

extern "C" nkui_result nkui_renderer_destroy(nkui_renderer renderer) {
    // A frame submitted before the destroy may not have run its steps yet. With a render thread it runs there, in
    // order: wait for the work queued so far, outside the lock its execution takes.
    if (nk::core::render_executor_physical() && !nk_executor_is_current(NK_EXECUTOR_RENDER)) {
        bool pending = false;
        {
            std::lock_guard<std::mutex> lock(renderers_mutex);
            auto *slot = resolve(renderer);
            if (!slot)
                return NKUI_ERROR_INVALID_HANDLE;
            pending = slot->steps_to_run != 0;
        }
        if (pending)
            run_after_render_work(nullptr);
    }
    std::unique_ptr<nkui::UiRenderer> backend;
    {
        std::lock_guard<std::mutex> lock(renderers_mutex);
        auto *slot = resolve(renderer);
        if (!slot)
            return NKUI_ERROR_INVALID_HANDLE;
        // Steps of frames not yet submitted could still run.
        if (slot->steps_to_run)
            return NKUI_ERROR_RESOURCE_LIMIT;
        std::unique_lock<std::shared_mutex> execution_lock;
        if (nk::core::render_executor_physical())
            execution_lock = std::unique_lock<std::shared_mutex>(renderer_execution_mutex);
        backend = std::move(slot->renderer);
        slot->backend_api = 0;
        slot->backend_device = {};
        slot->backend_native_device = 0;
        slot->backend_native_context = 0;
        slot->backend_context_generation = 0;
        slot->active = false;
        slot->custom_effects.clear();
        slot->registered_custom_effects = 0;
        clear_path_cache(*slot);
        slot->retired_gpu = {};
        slot->stats = {};
        slot->generation = static_cast<uint16_t>(slot->generation + 1);
        if (!slot->generation)
            slot->generation = 1;
    }
    /* Released without the locks: the render work queued before the release takes them. */
    release_renderer_backend(std::move(backend));
    return NKUI_OK;
}

extern "C" nkui_result
nkui_renderer_register_custom_effect(nkui_renderer renderer,
                                     const nkui_custom_effect_registration *registration) {
    if (!registration || registration->struct_size < sizeof(*registration) ||
        !registration->registration_id || !registration->name || !registration->name[0] ||
        registration->parameter_components > NKUI_CUSTOM_EFFECT_PARAMETER_COMPONENTS ||
        registration->pass_count != 1 || registration->sampling_inputs != 1 ||
        (!registration->glsl410_fragment && !registration->glsl300es_fragment &&
         !registration->hlsl5_fragment && !registration->metal_macos_fragment))
        return NKUI_ERROR_INVALID_ARGUMENT;
    for (const float value : registration->ink_overflow)
        if (!std::isfinite(value) || value < 0.0f)
            return NKUI_ERROR_INVALID_ARGUMENT;
    std::lock_guard<std::mutex> lock(renderers_mutex);
    auto *slot = resolve(renderer);
    if (!slot)
        return NKUI_ERROR_INVALID_HANDLE;
    for (const auto &existing : slot->custom_effects)
        if (existing.registration_id == registration->registration_id)
            return NKUI_ERROR_INVALID_ARGUMENT;
    {
        CustomEffectRegistrationStorage stored{};
        stored.registration_id = registration->registration_id;
        stored.name = registration->name;
        if (registration->glsl410_fragment)
            stored.glsl410_fragment = registration->glsl410_fragment;
        if (registration->glsl300es_fragment)
            stored.glsl300es_fragment = registration->glsl300es_fragment;
        if (registration->hlsl5_fragment)
            stored.hlsl5_fragment = registration->hlsl5_fragment;
        if (registration->metal_macos_fragment)
            stored.metal_macos_fragment = registration->metal_macos_fragment;
        stored.parameter_components = registration->parameter_components;
        stored.pass_count = registration->pass_count;
        stored.sampling_inputs = registration->sampling_inputs;
        std::copy(std::begin(registration->ink_overflow), std::end(registration->ink_overflow),
                  stored.ink_overflow.begin());
        slot->custom_effects.push_back(std::move(stored));
        if (!nk::core::render_executor_physical() && slot->renderer &&
            !slot->renderer->registerCustomEffect(slot->custom_effects.back().native())) {
            slot->custom_effects.pop_back();
            return map_renderer_failure(slot->renderer.get());
        }
        if (!nk::core::render_executor_physical() && slot->renderer)
            ++slot->registered_custom_effects;
    }
    return NKUI_OK;
}

extern "C" nkui_result nkui_renderer_get_stats(nkui_renderer renderer,
                                               nkui_renderer_stats *out_stats) {
    if (!out_stats)
        return NKUI_ERROR_INVALID_ARGUMENT;
    std::lock_guard<std::mutex> lock(renderers_mutex);
    std::unique_lock<std::shared_mutex> execution_lock;
    if (nk::core::render_executor_physical())
        execution_lock = std::unique_lock<std::shared_mutex>(renderer_execution_mutex);
    std::unique_lock<std::mutex> cpu_lock(renderer_cpu_mutex);
    auto *slot = resolve(renderer);
    if (!slot)
        return NKUI_ERROR_INVALID_HANDLE;
    *out_stats = slot->stats;
    out_stats->struct_size = sizeof(*out_stats);
    const nkui::UiGpuStats &retired = slot->retired_gpu;
    out_stats->gpu_frames = retired.frames;
    out_stats->gpu_passes = retired.passes;
    out_stats->gpu_draw_calls = retired.draw_calls;
    out_stats->upload_bytes = retired.upload_bytes;
    out_stats->resource_creations = retired.resource_creations;
    out_stats->resource_destructions = retired.resource_destructions;
    out_stats->surface_recreations = retired.surface_recreations;
    out_stats->device_losses = retired.device_losses;
    out_stats->failed_allocations = retired.failed_allocations;
    if (slot->renderer) {
        const nkui::UiRendererStats ui_stats = slot->renderer->stats();
        const nkui::UiGpuStats &gpu = ui_stats.gpu;
        out_stats->gpu_frames += gpu.frames;
        out_stats->gpu_passes += gpu.passes;
        out_stats->gpu_draw_calls += gpu.draw_calls;
        out_stats->buffers_live = gpu.buffers_live;
        out_stats->images_live = gpu.images_live;
        out_stats->samplers_live = gpu.samplers_live;
        out_stats->shaders_live = gpu.shaders_live;
        out_stats->pipelines_live = gpu.pipelines_live;
        out_stats->render_targets_live = gpu.render_targets_live;
        out_stats->buffer_bytes = gpu.buffer_bytes;
        out_stats->image_bytes = gpu.image_bytes;
        out_stats->render_target_bytes = gpu.render_target_bytes;
        out_stats->upload_bytes += gpu.upload_bytes;
        out_stats->resource_creations += gpu.resource_creations;
        out_stats->resource_destructions += gpu.resource_destructions;
        out_stats->surface_recreations += gpu.surface_recreations;
        out_stats->device_losses += gpu.device_losses;
        out_stats->failed_allocations += gpu.failed_allocations;
        out_stats->atlas_pages = ui_stats.atlas_pages;
        out_stats->atlas_bytes = ui_stats.atlas_bytes;
        out_stats->glyph_uploads = slot->stats.glyph_uploads + ui_stats.glyph_uploads;
        out_stats->glyphs_rasterized = ui_stats.glyphs_rasterized;
        out_stats->atlas_rebuilds = slot->stats.atlas_rebuilds + ui_stats.atlas_rebuilds;
        out_stats->atlas_partial_updates =
            slot->stats.atlas_partial_updates + ui_stats.atlas_partial_updates;
        out_stats->atlas_dirty_upload_bytes =
            slot->stats.atlas_dirty_upload_bytes + ui_stats.atlas_dirty_upload_bytes;
        out_stats->atlas_scale_generation =
            std::max<uint64_t>(slot->stats.atlas_scale_generation, ui_stats.atlas_scale_generation);
        out_stats->transient_target_pool_hits =
            slot->stats.transient_target_pool_hits + ui_stats.transient_target_pool_hits;
        out_stats->transient_target_pool_misses =
            slot->stats.transient_target_pool_misses + ui_stats.transient_target_pool_misses;
        out_stats->transient_target_pool_count = ui_stats.transient_target_pool_count;
        out_stats->transient_target_pool_bytes = ui_stats.transient_target_pool_bytes;
        out_stats->effect_cache_hits = slot->stats.effect_cache_hits + ui_stats.effect_cache_hits;
        out_stats->effect_cache_misses =
            slot->stats.effect_cache_misses + ui_stats.effect_cache_misses;
        out_stats->effect_cache_entries = ui_stats.effect_cache_entries;
        out_stats->effect_cache_bytes = ui_stats.effect_cache_bytes;
        out_stats->raster_cache_hits = slot->stats.raster_cache_hits + ui_stats.raster_cache_hits;
        out_stats->raster_cache_misses =
            slot->stats.raster_cache_misses + ui_stats.raster_cache_misses;
        out_stats->raster_cache_entries = ui_stats.raster_cache_entries;
        out_stats->surface_targets_live = ui_stats.surface_targets_live;
        out_stats->raster_cache_bytes = ui_stats.raster_cache_bytes;
        out_stats->cache_resources = ui_stats.cache_resources;
        out_stats->text_layout_cache_hits = ui_stats.text_layout_cache_hits;
        out_stats->text_layout_cache_misses = ui_stats.text_layout_cache_misses;
    }
    return NKUI_OK;
}

/* Hands the slot's frame-timing choice to its current backend renderer, which a surface or device loss may have
   replaced since it was set. Callers hold the renderer locks. */
static void apply_gpu_frame_timing(RendererSlot &slot) {
    if (!slot.renderer)
        return;
    const nkgpu_renderer gpu = slot.renderer->gpuRenderer();
    if (gpu.id)
        nkgpu_set_frame_timing(gpu, slot.gpu_frame_timing ? 1u : 0u);
}

extern "C" nkui_result nkui_renderer_set_gpu_frame_timing(nkui_renderer renderer, uint8_t enabled) {
    if (enabled > 1)
        return NKUI_ERROR_INVALID_ARGUMENT;
    std::lock_guard<std::mutex> lock(renderers_mutex);
    auto *slot = resolve(renderer);
    if (!slot)
        return NKUI_ERROR_INVALID_HANDLE;
    slot->gpu_frame_timing = enabled != 0;
    /* With a render thread the backend belongs to it, which applies the recorded state before its next frame; waiting
       for the frame in flight here would stall the caller. */
    if (!nk::core::render_executor_physical())
        apply_gpu_frame_timing(*slot);
    return NKUI_OK;
}

extern "C" nkui_result nkui_renderer_get_gpu_frame_time(nkui_renderer renderer,
                                                        uint64_t *out_nanoseconds,
                                                        uint64_t *out_timed_frames) {
    if (!out_nanoseconds || !out_timed_frames)
        return NKUI_ERROR_INVALID_ARGUMENT;
    std::lock_guard<std::mutex> lock(renderers_mutex);
    auto *slot = resolve(renderer);
    if (!slot)
        return NKUI_ERROR_INVALID_HANDLE;
    *out_nanoseconds = 0;
    *out_timed_frames = 0;
    if (nk::core::render_executor_physical()) {
        /* The render thread owns the backend and holds the execution lock while it draws; waiting for that lock would
           make every poll wait for the frame in flight. It publishes the newest result after each frame instead. */
        *out_nanoseconds = slot->gpu_last_frame_ns;
        *out_timed_frames = slot->gpu_timed_frames;
        return NKUI_OK;
    }
    apply_gpu_frame_timing(*slot);
    if (!slot->renderer || !slot->renderer->gpuRenderer().id)
        return NKUI_OK;
    nkgpu_frame_timing timing{};
    timing.struct_size = sizeof(timing);
    if (nkgpu_get_frame_timing(slot->renderer->gpuRenderer(), &timing) == NKGPU_OK) {
        *out_nanoseconds = timing.last_frame_nanoseconds;
        *out_timed_frames = timing.timed_frames;
    }
    return NKUI_OK;
}
