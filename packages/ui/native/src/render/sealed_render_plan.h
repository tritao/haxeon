#ifndef NATIVEKIT_UI_SEALED_RENDER_PLAN_H
#define NATIVEKIT_UI_SEALED_RENDER_PLAN_H

#include "compositor/render_plan.h"
#include "render/frame_resources.h"

#include <cstdint>
#include <memory>
#include <utility>

namespace nkui {

/** Describes why a render plan could not be sealed. */
struct RenderPlanSealError {
    const char *message = nullptr;
};

/**
 * Immutable render plan with everything it needs kept alive.
 *
 * Sealing is the boundary between building a frame and rendering it: the plan
 * and its resource set are owned by this object, no layout frame, session, or
 * display list has to stay alive, and nothing in it points at a language
 * binding or a callback. A sealed plan is reference counted, so frame N can be
 * rendered while frame N+1 is built.
 */
class SealedRenderPlan {
  public:
    /**
     * Seals one compiled plan and the resources it renders with.
     *
     * The owned resource set is the contract: borrowed bindings and live
     * surface producers cannot be part of it, so sealing cannot capture
     * something that changes or dangles later. The remaining failure is
     * allocation.
     */
    static std::shared_ptr<const SealedRenderPlan>
    seal(RenderPlan plan, OwnedFrameResources resources, RenderPlanSealError *error = nullptr);

    /**
     * Seals a copy of `plan`, made in `spent`'s storage when nothing else holds that plan any more, and then returns
     * `spent` itself.
     *
     * A frame sealed after the one `spent` was sealed from shares most of its runs: assigned over themselves, they
     * keep their counts, so only what changed is counted and released. No one can see the reuse, since the plan had
     * no other holder.
     */
    static std::shared_ptr<const SealedRenderPlan>
    seal(const RenderPlan &plan, OwnedFrameResources resources, const std::shared_ptr<const SealedRenderPlan> &spent,
         RenderPlanSealError *error = nullptr);

    const RenderPlan &plan() const { return plan_; }
    /** Execution view of the owned resources. */
    const FrameResources &resources() const { return resources_; }
    uint32_t pass_count() const { return static_cast<uint32_t>(plan_.passes.size()); }

  private:
    SealedRenderPlan(RenderPlan plan, OwnedFrameResources resources)
        : plan_(std::move(plan)), resources_(std::move(resources)) {}

    RenderPlan plan_;
    OwnedFrameResources resources_;
};

} // namespace nkui

#endif
