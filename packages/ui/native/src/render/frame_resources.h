#ifndef NATIVEKIT_UI_FRAME_RESOURCES_H
#define NATIVEKIT_UI_FRAME_RESOURCES_H

#include "display_list/display_list.h"
#include "nativekit_graphics.h"
#include "prepare/nanovg_path.h"
#include "prepare/text_engine.h"

#include <cstdint>
#include <memory>
#include <unordered_map>
#include <vector>

namespace nkui {

class UiRenderer;

enum class SurfacePixelFormat : uint8_t {
    Rgba8 = 1,
};

enum class SurfaceAlphaMode : uint8_t {
    Opaque = 1,
    Premultiplied,
};

enum class SurfaceFilter : uint8_t {
    Nearest = 1,
    Linear,
};

enum class SurfaceColorSpace : uint8_t {
    Linear = 1,
    // Reserved for the sRGB pipeline family; the current backend rejects it explicitly.
    Srgb,
};

struct SurfaceDescriptor {
    int width = 0;
    int height = 0;
    SurfacePixelFormat format = SurfacePixelFormat::Rgba8;
    SurfaceAlphaMode alpha = SurfaceAlphaMode::Premultiplied;
    SurfaceFilter filter = SurfaceFilter::Nearest;
    SurfaceColorSpace color_space = SurfaceColorSpace::Linear;
};

enum class SurfaceRenderResult : uint8_t {
    Rendered = 1,
    Unavailable,
    Failed,
};

class SurfaceProducer {
  public:
    virtual ~SurfaceProducer() = default;
    virtual bool is_mesh_surface() const { return false; }
    // Return false when no new frame can be acquired. The executor may keep using the last valid
    // target in that case.
    virtual bool ready() const = 0;
    // Resolve the producer's output for the requested consumer size. The returned dimensions are
    // the dimensions used for the producer target and may differ from the consumer size.
    virtual bool describe(int requested_width, int requested_height,
                          SurfaceDescriptor &description) const = 0;
    // Return a non-zero revision for the pixels produced by this surface. The backend may reuse
    // the target while this revision and the resolved descriptor remain unchanged.
    virtual uint32_t generation() const = 0;
    /**
     * Return a borrowed retained image when this producer publishes its
     * output instead of rendering through a callback. The frame planner
     * retains the image while sealing an asynchronous submission. Returning a
     * zero handle keeps the legacy callback path unchanged.
     */
    virtual nk_graphics_image retained_image() const { return {}; }
    /** Captures independent native state for render-executor submission, when supported. */
    virtual std::shared_ptr<const SurfaceProducer> snapshot_for_frame() const { return {}; }
    // Return Unavailable for a transient synchronization miss; Failed aborts the frame.
    virtual SurfaceRenderResult render(UiRenderer &renderer, ResourceId target,
                                       const SurfaceDescriptor &description) const = 0;
};

struct PreparedPathRef {
    const PreparedPathData *path = nullptr;
    uint32_t operation_index = 0;
};

struct PreparedImageRef {
    const PreparedTexture *image = nullptr;
};

/** Reuses binding storage; reset expires values immediately and prunes unused slots one frame later. */
/*
 * A frame's bindings by resource id. A frame binds mostly transient ids whose slots (the id's low 16 bits) count up
 * from one, so a row is kept per slot and found by it, checked against the full id; an id whose slot another id holds
 * this frame goes to a map beside it. Rows of earlier frames are stale by their frame stamp, so a reset touches only
 * that map.
 */
template <class Value> class FrameBindings {
  public:
    Value &bind(uint32_t id) {
        const uint32_t slot = id & 0xFFFFu;
        if (slot >= rows_.size())
            rows_.resize(slot + 1);
        auto &row = rows_[slot];
        if (row.frame == frame_ && row.id != id) {
            auto &other = overflow_[id];
            other.id = id;
            other.frame = frame_;
            return other.value;
        }
        row.id = id;
        row.frame = frame_;
        return row.value;
    }
    const Value *get(uint32_t id) const {
        const uint32_t slot = id & 0xFFFFu;
        if (slot < rows_.size() && rows_[slot].frame == frame_ && rows_[slot].id == id)
            return &rows_[slot].value;
        if (overflow_.empty())
            return nullptr;
        const auto found = overflow_.find(id);
        return found == overflow_.end() || found->second.frame != frame_ ? nullptr : &found->second.value;
    }
    void reset() {
        overflow_.clear();
        if (++frame_ == 0) {
            rows_.clear();
            frame_ = 1;
        }
    }
  private:
    struct Row { Value value{}; uint32_t id = 0; uint64_t frame = 0; };
    uint64_t frame_ = 1;
    std::vector<Row> rows_;
    std::unordered_map<uint32_t, Row> overflow_;
};

/**
 * Bindings from resource ids to prepared frame data for immediate execution.
 *
 * This set borrows everything it references, so it is only valid while the
 * frame, session, or producer that built it is alive. Data that has to outlive
 * its builder belongs in an OwnedFrameResources, which sealing requires.
 */
class FrameResources {
  public:
    bool bind_path(ResourceId id, const PreparedPathData &path, uint32_t operation_index,
                   uint64_t content_generation = 0);
    bool bind_path(ResourceId id, const PreparedPath &path, uint32_t operation_index,
                   uint64_t content_generation = 0);
    bool bind_image(ResourceId id, const PreparedTexture &image, uint64_t content_generation = 0);
    // source_identity names the persistent source when id is a temporary frame slot.
    // Its generation must describe the complete bound paint; zero uses id itself.
    bool bind_text(ResourceId id, const PreparedGlyphs &glyphs, uint64_t content_generation = 0,
                   ResourceId source_identity = {});
    // `owner` lives as long as the surface's resource: the renderer keeps the surface's target until it expires.
    bool bind_surface(ResourceId id, const SurfaceProducer &producer, uint64_t content_generation,
                      std::weak_ptr<const void> owner);
    bool bind_graphics_image(ResourceId id, nk_graphics_image image,
                             uint64_t content_generation = 0);
    const PreparedPathRef *path(ResourceId id) const;
    const PreparedImageRef *image(ResourceId id) const;
    const PreparedGlyphs *text(ResourceId id) const;
    const SurfaceProducer *surface(ResourceId id) const;
    /* The owner bound with the surface `id`; empty when there is none. */
    std::weak_ptr<const void> surface_owner(ResourceId id) const;
    const nk_graphics_image *graphics_image(ResourceId id) const;
    uint64_t content_generation(ResourceId id) const;
    ResourceId source_identity(ResourceId id) const;
    void reset();

  private:
    FrameBindings<PreparedPathRef> paths_;
    FrameBindings<PreparedImageRef> images_;
    FrameBindings<const PreparedGlyphs *> texts_;
    FrameBindings<const SurfaceProducer *> surfaces_;
    FrameBindings<std::weak_ptr<const void>> surface_owners_;
    FrameBindings<nk_graphics_image> graphics_images_;
    FrameBindings<uint64_t> content_generations_;
    FrameBindings<ResourceId> source_identities_;
};

/**
 * Resource bindings that keep everything they reference alive.
 *
 * The type is the contract: borrowed bindings and live surface producers do not
 * exist here, so an owned set stays valid after the frame, session, or display
 * list that produced it is gone. Prepared data is shared as immutable objects,
 * and graphics images are retained until the set is destroyed.
 */
class OwnedFrameResources final : public FrameResources {
  public:
    bool bind_path(ResourceId id, std::shared_ptr<const PreparedPath> path,
                   uint32_t operation_index, uint64_t content_generation = 0);
    bool bind_image(ResourceId id, std::shared_ptr<const PreparedTexture> image,
                    uint64_t content_generation = 0);
    bool bind_text(ResourceId id, std::shared_ptr<const PreparedGlyphs> glyphs,
                   uint64_t content_generation = 0, ResourceId source_identity = {});
    /** Binds a graphics image and retains it until this set is destroyed. */
    bool bind_graphics_image(ResourceId id, nk_graphics_image image,
                             uint64_t content_generation = 0);

    bool bind_surface_snapshot(ResourceId id, const SurfaceProducer &producer, std::weak_ptr<const void> owner);

    /* Borrowed bindings and live producers cannot belong to an owned set. */
    bool bind_path(ResourceId, const PreparedPathData &, uint32_t, uint64_t) = delete;
    bool bind_path(ResourceId, const PreparedPath &, uint32_t, uint64_t) = delete;
    bool bind_image(ResourceId, const PreparedTexture &, uint64_t) = delete;
    bool bind_text(ResourceId, const PreparedGlyphs &, uint64_t, ResourceId = {}) = delete;
    bool bind_surface(ResourceId, const SurfaceProducer &, uint64_t, std::weak_ptr<const void>) = delete;

    void reset();

  private:
    struct GraphicsImageLease {
        nk_graphics_image image{};
        ~GraphicsImageLease();
    };

    std::vector<std::shared_ptr<const void>> owners_;
    std::unordered_map<uint32_t, std::shared_ptr<const GraphicsImageLease>> graphics_image_leases_;
};

} // namespace nkui

#endif
