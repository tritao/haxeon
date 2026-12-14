#include "render/sealed_render_plan.h"

#include <atomic>
#include <unordered_set>
#include <utility>

namespace nkui {
namespace {

void fail(RenderPlanSealError *error, const char *message) {
    if (error)
        error->message = message;
}

/* Whether `plan` can be sealed with `resources`: every target it samples is made by one of its passes or owned. */
bool sealable(const RenderPlan &plan, const OwnedFrameResources &resources, RenderPlanSealError *error) {
    std::unordered_set<uint32_t> internal_targets;
    internal_targets.reserve(plan.passes.size());
    for (const auto &pass : plan.passes)
        internal_targets.insert(pass.target.value);
    for (const auto &dependency : plan.dependencies) {
        if (internal_targets.count(dependency.producer.value))
            continue;
        if (resources.graphics_image(dependency.producer) || resources.surface(dependency.producer))
            continue;
        fail(error, "sealed render plans require an owned surface dependency");
        return false;
    }
    if (error)
        error->message = nullptr;
    return true;
}

} // namespace

std::shared_ptr<const SealedRenderPlan>
SealedRenderPlan::seal(RenderPlan plan, OwnedFrameResources resources, RenderPlanSealError *error) {
    if (!sealable(plan, resources, error)) return nullptr;
    return std::shared_ptr<const SealedRenderPlan>(
        new SealedRenderPlan(std::move(plan), std::move(resources)));
}

std::shared_ptr<const SealedRenderPlan>
SealedRenderPlan::seal(const RenderPlan &plan, OwnedFrameResources resources,
                       const std::shared_ptr<const SealedRenderPlan> &spent, RenderPlanSealError *error) {
    if (!sealable(plan, resources, error)) return nullptr;
    if (!spent || spent.use_count() != 1)
        return std::shared_ptr<const SealedRenderPlan>(new SealedRenderPlan(plan, std::move(resources)));
    // The count is read relaxed: the fence orders the last other holder's reads, before its release, ahead of these
    // writes. The plan was made non-const by `seal`, so it can be written once no one else sees it.
    std::atomic_thread_fence(std::memory_order_acquire);
    auto &reused = const_cast<SealedRenderPlan &>(*spent);
    reused.borrowed_plan_ = nullptr;
    reused.plan_ = plan;
    reused.resources_ = std::move(resources);
    return spent;
}

std::shared_ptr<const SealedRenderPlan>
SealedRenderPlan::borrow(const RenderPlan &plan, OwnedFrameResources resources, RenderPlanSealError *error) {
    if (!sealable(plan, resources, error)) return nullptr;
    return std::shared_ptr<const SealedRenderPlan>(
        new SealedRenderPlan(&plan, std::move(resources)));
}

void SealedRenderPlan::materialize(const SealedRenderPlan &sealed) {
    if (!sealed.borrowed_plan_) return;
    auto &mut = const_cast<SealedRenderPlan &>(sealed);
    mut.plan_ = *mut.borrowed_plan_;
    mut.borrowed_plan_ = nullptr;
}

} // namespace nkui
