#include "mesh_surface_producer.h"

#include <cmath>

namespace nkui {
namespace {

using Matrix = std::array<float, 16>;

Matrix multiply(const Matrix &left, const Matrix &right) {
    Matrix output{};
    for (size_t column = 0; column < 4; ++column)
        for (size_t row = 0; row < 4; ++row)
            for (size_t inner = 0; inner < 4; ++inner)
                output[column * 4 + row] += left[inner * 4 + row] * right[column * 4 + inner];
    return output;
}

Matrix perspective(const MeshSurfaceView &view, float aspect) {
    const float focal = 1.0f / std::tan(view.vertical_field_of_view * 0.5f);
    const float near_plane = view.near_plane;
    const float far_plane = view.far_plane;
    Matrix projection{};
    projection[0] = focal / aspect;
    projection[5] = focal;
    projection[10] = (far_plane + near_plane) / (near_plane - far_plane);
    projection[11] = -1.0f;
    projection[14] = (2.0f * far_plane * near_plane) / (near_plane - far_plane);
    return projection;
}

} // namespace

MeshSurfaceProducer::MeshSurfaceProducer(std::shared_ptr<const MeshSurfaceData> data)
    : data_(std::move(data)) {
    view_.model_view[0] = view_.model_view[5] = view_.model_view[10] = view_.model_view[15] = 1.0f;
}

bool MeshSurfaceProducer::describe(int requested_width, int requested_height,
                                   SurfaceDescriptor &description) const {
    if (requested_width <= 0 || requested_height <= 0)
        return false;
    // The compositor supplies framebuffer-space dimensions, already bounded to the
    // window target. Preserve them so high-DPI and fullscreen views are never upscaled.
    description.width = requested_width;
    description.height = requested_height;
    description.format = SurfacePixelFormat::Rgba8;
    description.alpha = SurfaceAlphaMode::Premultiplied;
    description.filter = SurfaceFilter::Linear;
    description.color_space = SurfaceColorSpace::Linear;
    return true;
}

void MeshSurfaceProducer::set_view(const MeshSurfaceView &view) {
    if (view.model_view == view_.model_view &&
        view.vertical_field_of_view == view_.vertical_field_of_view &&
        view.near_plane == view_.near_plane && view.far_plane == view_.far_plane)
        return;
    view_ = view;
    if (++generation_ == 0)
        generation_ = 1;
}

std::shared_ptr<const SurfaceProducer> MeshSurfaceProducer::snapshot_for_frame() const {
    return std::make_shared<const MeshSurfaceProducer>(*this);
}

SurfaceRenderResult MeshSurfaceProducer::render(UiRenderer &renderer, ResourceId target,
                                                const SurfaceDescriptor &description) const {
    if (description.width <= 0 || description.height <= 0)
        return SurfaceRenderResult::Failed;
    if (!renderer.beginSurfacePass(target, description, false))
        return SurfaceRenderResult::Failed;
    const float aspect =
        static_cast<float>(description.width) / static_cast<float>(description.height);
    SurfaceMeshView mesh{data_->vertices, data_->indices,
                         multiply(perspective(view_, aspect), view_.model_view)};
    if (!renderer.drawSurfaceMesh(mesh)) {
        renderer.endPass();
        return SurfaceRenderResult::Failed;
    }
    return renderer.endPass() ? SurfaceRenderResult::Rendered : SurfaceRenderResult::Failed;
}

} // namespace nkui
