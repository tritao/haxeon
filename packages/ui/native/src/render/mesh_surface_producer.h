#ifndef NATIVEKIT_UI_MESH_SURFACE_PRODUCER_H
#define NATIVEKIT_UI_MESH_SURFACE_PRODUCER_H

#include "frame_resources.h"
#include "ui_renderer.h"

#include <array>
#include <cstdint>
#include <memory>
#include <vector>

namespace nkui {

/** The vertices and triangle indices a mesh surface draws, shared by its frame snapshots. */
struct MeshSurfaceData {
    std::vector<SurfaceMeshVertex> vertices;
    std::vector<uint32_t> indices;
};

/** Where a mesh surface's camera looks from: the model-view matrix and a perspective projection. */
struct MeshSurfaceView {
    /** Column-major. */
    std::array<float, 16> model_view{};
    float vertical_field_of_view = 0.7853981633974483f;
    float near_plane = 0.1f;
    float far_plane = 100.0f;
};

/** A coloured, indexed triangle mesh drawn into an offscreen surface with a depth test. */
class MeshSurfaceProducer final : public SurfaceProducer {
  public:
    explicit MeshSurfaceProducer(std::shared_ptr<const MeshSurfaceData> data);

    bool is_mesh_surface() const override { return true; }
    bool ready() const override { return true; }
    bool describe(int requested_width, int requested_height,
                  SurfaceDescriptor &description) const override;
    uint32_t generation() const override { return generation_; }
    SurfaceRenderResult render(UiRenderer &renderer, ResourceId target,
                               const SurfaceDescriptor &description) const override;
    std::shared_ptr<const SurfaceProducer> snapshot_for_frame() const override;

    /** Moves the camera and invalidates the retained target. */
    void set_view(const MeshSurfaceView &view);

  private:
    std::shared_ptr<const MeshSurfaceData> data_;
    MeshSurfaceView view_;
    uint32_t generation_ = 1;
};

} // namespace nkui

#endif
