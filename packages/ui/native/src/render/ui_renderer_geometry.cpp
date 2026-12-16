// UI renderer kept geometry: per-command GPU meshes prepared ahead of passes, kept runs and the
// batches drawn from them (ADR 0010, sections 6 and 7).

#include "ui_renderer_internal.h"

#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdio>
#include <limits>

namespace nkui {

using namespace ui_renderer_detail;

namespace {

bool same_draw_mesh(const UiRendererImpl::State::DrawMesh &a, const UiRendererImpl::State::DrawMesh &b) {
    return a.pipeline.id == b.pipeline.id && a.sampler.id == b.sampler.id && a.image.id == b.image.id &&
        a.vertex_page == b.vertex_page && a.index_page == b.index_page && a.vertex_offset == b.vertex_offset &&
        a.index_offset == b.index_offset && a.stride == b.stride && a.count == b.count && a.indices == b.indices &&
        a.vertex_block == b.vertex_block && a.fragment_block == b.fragment_block && a.placed == b.placed &&
        a.scissor == b.scissor && a.shift == b.shift && a.identity == b.identity && a.generic == b.generic &&
        a.vertex_count == b.vertex_count && a.movable == b.movable && a.cover == b.cover && a.inside == b.inside &&
        a.instanced == b.instanced;
}

bool same_kept(const UiRendererImpl::State::KeptRun &a, const UiRendererImpl::State::KeptRun &b) {
    if (a.within != b.within || a.entries != b.entries || a.serials != b.serials || a.meshes.size() != b.meshes.size()) return false;
    for (std::size_t index = 0; index < a.meshes.size(); ++index)
        if (!same_draw_mesh(a.meshes[index], b.meshes[index])) return false;
    return true;
}

/* Whether `command` is drawn from a kept mesh when it can be: a retained node's path or glyphs, or a primitive drawn
   from its parameters alone (a box shadow, a rectangular border), which are its content. */
bool keeps_mesh(const RenderCommand &command) {
    switch (command.kind) {
    case RenderCommandKind::BoxShadow:
    case RenderCommandKind::RectBorder: return true;
    case RenderCommandKind::Path:
    case RenderCommandKind::StrokePath:
    case RenderCommandKind::GlyphBatch: return command.retained_node_id && command.content_generation;
    default: return false;
    }
}

/* A parametric primitive's content generation: its parameters, bit for bit (placement is in the key beside it). */
uint64_t parameters_generation(const RenderCommand &command) {
    uint64_t hash = UINT64_C(1469598103934665603) ^ command.content_generation;
    const auto mix = [&](float value) { hash = (hash ^ std::bit_cast<uint32_t>(value)) * UINT64_C(1099511628211); };
    if (command.kind == RenderCommandKind::BoxShadow) {
        const auto &shadow = command.box_shadow;
        for (const float value : {shadow.offset_x, shadow.offset_y, shadow.blur_sigma, shadow.spread}) mix(value);
        for (const float value : shadow.radii) mix(value);
        for (const float value : shadow.color) mix(value);
    } else {
        mix(command.rect_border.width);
        for (const float value : command.rect_border.color) mix(value);
    }
    return hash | 1;
}

/* Whether what a pipeline paints follows its vertices' positions alone (not the position before placement, as a path's
   paint does), so a copy of a mesh's vertices moved by whole pixels draws the mesh moved. */
bool movable_pipeline(const UiRendererImpl::State &state, nkgpu_pipeline pipeline) {
    if (!pipeline.id) return false;
    for (const auto movable : {state.ui_fill_pipeline, state.ui_glyph_pipeline, state.ui_shadow_pipeline,
                               state.solid_pipeline, state.fill_stencil_pipeline,
                               state.fill_stencil_even_odd_pipeline, state.fill_cover_pipeline})
        if (movable.id == pipeline.id) return true;
    return false;
}

using Pixels = std::array<int32_t, 4>;
using Area = UiRendererImpl::State::Area;

bool binds_like(const UiRendererImpl::State::DrawMesh &a, const UiRendererImpl::State::DrawMesh &b) {
    return a.image.id == b.image.id && a.sampler.id == b.sampler.id;
}

std::array<float, 2> anchor_offset(const std::vector<RenderAnchor> &anchors, uint32_t id) {
    if (id)
        for (const auto &anchor : anchors)
            if (anchor.id == id) return {anchor.x, anchor.y};
    return {0.0f, 0.0f};
}

int32_t pixel(double value) {
    return static_cast<int32_t>(std::clamp(value, -1073741824.0, 1073741824.0));
}
bool empty(const Pixels &rect) { return rect[2] <= rect[0] || rect[3] <= rect[1]; }
Pixels intersect(const Pixels &a, const Pixels &b) {
    return {std::max(a[0], b[0]), std::max(a[1], b[1]), std::min(a[2], b[2]), std::min(a[3], b[3])};
}
bool contains(const Pixels &outer, const Pixels &inner) {
    return inner[0] >= outer[0] && inner[1] >= outer[1] && inner[2] <= outer[2] && inner[3] <= outer[3];
}
/* Pixel edges (left, top, right, bottom) moved by the whole pixels `shift`. */
Pixels moved(const std::array<float, 4> &edges, const std::array<float, 2> &shift) {
    return {pixel(double(edges[0]) + shift[0]), pixel(double(edges[1]) + shift[1]), pixel(double(edges[2]) + shift[0]),
            pixel(double(edges[3]) + shift[1])};
}
/* What a scissor lets through of a target, as pixels. */
Pixels scissor_pixels(const std::array<int32_t, 5> &scissor, const Pixels &target) {
    if (!scissor[0]) return target;
    return intersect(target, {scissor[1], scissor[2], scissor[1] + scissor[3], scissor[2] + scissor[4]});
}
/* Whether two draws can paint a pixel in common; conservative, so false means they cannot. */
bool overlaps(const Area &a, const Area &b) {
    const auto common = intersect(a.rect, b.rect);
    if (empty(common)) return false;
    return !(!empty(a.hole) && contains(a.hole, common)) && !(!empty(b.hole) && contains(b.hole, common));
}

/* Where a command drawn directly can paint: its scissor, within the rectangle its kind is known to stay in. */
Area command_area(const RenderCommand &command, const std::array<float, 2> &offset, const Pixels &target) {
    Area area{target, {}};
    if (command.has_scissor) {
        std::array<int32_t, 5> scissor{};
        if (scissor_rect(true, command.scissor_x, command.scissor_y, command.scissor_width, command.scissor_height,
                         scissor))
            area.rect = scissor_pixels(scissor, target);
    }
    float left = command.x, top = command.y, right = command.x + command.width, bottom = command.y + command.height;
    switch (command.kind) {
    case RenderCommandKind::Image:
    case RenderCommandKind::CompositeTarget:
    case RenderCommandKind::RectBorder: break;
    case RenderCommandKind::BoxShadow: {
        const auto &shadow = command.box_shadow;
        const float reach = std::abs(shadow.spread) + 3.0f * shadow.blur_sigma;
        left = std::min(left, left + shadow.offset_x) - reach; top = std::min(top, top + shadow.offset_y) - reach;
        right = std::max(right, right + shadow.offset_x) + reach;
        bottom = std::max(bottom, bottom + shadow.offset_y) + reach;
        break;
    }
    default: return area;
    }
    const auto transform = placed_transform(command, offset);
    double x0 = INFINITY, y0 = INFINITY, x1 = -INFINITY, y1 = -INFINITY;
    for (const auto &[px, py] : {std::pair{left, top}, {right, top}, {right, bottom}, {left, bottom}}) {
        const double x = double(px) * transform[0] + double(py) * transform[2] + transform[4];
        const double y = double(px) * transform[1] + double(py) * transform[3] + transform[5];
        x0 = std::min(x0, x); y0 = std::min(y0, y); x1 = std::max(x1, x); y1 = std::max(y1, y);
    }
    if (!std::isfinite(x0) || !std::isfinite(y0) || !std::isfinite(x1) || !std::isfinite(y1)) return area;
    // A pixel of margin: antialiasing and filtering reach that far beyond the rectangle.
    area.rect = intersect(area.rect, {pixel(std::floor(x0) - 1), pixel(std::floor(y0) - 1), pixel(std::ceil(x1) + 1),
                                      pixel(std::ceil(y1) + 1)});
    return area;
}

/* Draws a batch: its bindings and uniforms once, a placed one's moved by its shift, and its indices in one draw. */
bool draw_batch(UiRendererImpl::State &state, const UiRendererImpl::State::PreparedPass &pass,
                const UiRendererImpl::State::Batch &batch) {
    const auto &head = batch.head;
    auto &geometry = *state.geometry;
    if (!emit_scissor(state, static_cast<uint32_t>(head.scissor[0]), head.scissor[1], head.scissor[2], head.scissor[3],
                      head.scissor[4]))
        return false;
    nkgpu_buffer vertex_buffer =
        (!batch.streamed || !batch.streamed_vertex_bytes) ? geometry.page_buffer(head.vertex_page) : nkgpu_buffer{};
    uint32_t vertex_offset = head.vertex_offset;
    // Instances are drawn without indices.
    nkgpu_buffer index_buffer =
        (!head.instanced && (!batch.streamed || !batch.count)) ? geometry.page_buffer(head.index_page) : nkgpu_buffer{};
    uint32_t index_offset = head.index_offset;
    if (batch.streamed) {
        // Both reserved before either is written, as a streamed mesh is.
        const uint64_t index_bytes = head.instanced ? 0 : uint64_t{batch.count} * sizeof(uint32_t);
        const uint64_t vertex_bytes = batch.streamed_vertex_bytes;
        if (index_bytes > UINT32_MAX || vertex_bytes > UINT32_MAX)
            return fail(state, "UI mesh batch exceeds the GPU address range");
        if ((vertex_bytes &&
             !reserve_stream(state, state.solid_vertices, static_cast<uint32_t>(vertex_bytes), vertex_buffer)) ||
            (index_bytes &&
             !reserve_stream(state, state.indices, static_cast<uint32_t>(index_bytes), index_buffer)))
            return false;
        if ((vertex_bytes &&
             !gpu_result(state, nkgpu_buffer_append(state.renderer, vertex_buffer,
                                                    pass.streamed_vertices.data() + batch.streamed_vertices,
                                                    static_cast<uint32_t>(vertex_bytes), &vertex_offset))) ||
            (index_bytes &&
             !gpu_result(state, nkgpu_buffer_append(state.renderer, index_buffer,
                                                    reinterpret_cast<const uint8_t *>(pass.streamed_indices.data() +
                                                                                      batch.streamed_indices),
                                                    static_cast<uint32_t>(index_bytes), &index_offset))))
            return false;
        state.stats.transient_bytes += vertex_bytes + index_bytes;
    }
    const auto &vertex_uniforms = geometry.block(head.vertex_block);
    const uint8_t *vertex_data = vertex_uniforms.data();
    if (head.placed && vertex_uniforms.size() >= 4 * sizeof(float)) {
        auto &placed = state.placed_uniforms;
        placed.assign(vertex_uniforms.begin(), vertex_uniforms.end());
        std::memcpy(placed.data() + 2 * sizeof(float), head.shift.data(), 2 * sizeof(float));
        vertex_data = placed.data();
    }
    const auto &fragment_uniforms = geometry.block(head.fragment_block);
    const bool use_base_instance =
        head.instanced && state.supports_base_instance && (vertex_offset % sizeof(QuadInstance) == 0);
    const uint32_t bind_vertex_offset = use_base_instance ? 0u : vertex_offset;
    const uint32_t base_instance =
        use_base_instance ? static_cast<uint32_t>(vertex_offset / sizeof(QuadInstance)) : 0u;
    if (!emit_pipeline(state, head.pipeline) || !emit_vertex_buffer(state, 0, vertex_buffer, bind_vertex_offset) ||
        (index_buffer.id && !emit_index_buffer(state, index_buffer, index_offset)) ||
        (head.image.id && !emit_image(state, 0, head.image)) ||
        (head.sampler.id && !emit_sampler(state, 0, head.sampler)) ||
        !emit_uniforms(state, 0, vertex_data, static_cast<uint32_t>(vertex_uniforms.size())) ||
        (!fragment_uniforms.empty() &&
         !emit_uniforms(state, 1, fragment_uniforms.data(), static_cast<uint32_t>(fragment_uniforms.size()))) ||
        !(head.instanced
              ? (base_instance ? emit_draw_ex(state, 0, 6, batch.count, 0, base_instance)
                               : emit_draw(state, 0, 6, batch.count))
              : emit_draw(state, 0, batch.count, 1)))
        return false;
    if (!state.encoding_pass) {
        ++state.stats.pipeline_changes;
        ++state.stats.binding_changes;
    }
    ++state.stats.draws;
    return true;
}

} // namespace

bool UiRendererImpl::prepareCommands(const RenderPlan &plan, const FrameResources &resources,
                                      int width, int height) {
    using DrawMesh = State::DrawMesh;
    using KeptRun = State::KeptRun;
    using Batch = State::Batch;
    using KeptBatch = State::KeptBatch;
    using ItemRecord = State::ItemRecord;
    if (!state_->in_frame || state_->in_pass) return fail(*state_, "geometry preparation requires a frame between passes");
    // Ensure any lazily-initialized pipelines needed by live commands in this plan are created
    // between render passes (nkgpu forbids shader/pipeline creation inside an active pass).
    for (const auto &pass : plan.passes) {
        if (pass.kind == RenderPassKind::Effect) {
            bool ok = true;
            if (pass.effect.kind == EffectKind::Blur)
                ok = ensure_blur_pipeline(*state_);
            else if (pass.effect.kind == EffectKind::DropShadow)
                ok = ensure_drop_shadow_pipeline(*state_);
            else if (pass.effect.kind != EffectKind::Custom)
                ok = ensure_effect_pipeline(*state_);
            if (!ok)
                return false;
        } else if (pass.kind == RenderPassKind::Mask) {
            if (!ensure_mask_pipeline(*state_))
                return false;
        }
        for (const auto &command : pass.commands) {
            if (command.kind == RenderCommandKind::Image ||
                command.kind == RenderCommandKind::CompositeTarget) {
                if (!ensure_composite_pipeline(*state_))
                    return false;
            } else if ((command.kind == RenderCommandKind::Path ||
                        command.kind == RenderCommandKind::StrokePath) &&
                       !keeps_mesh(command)) {
                if (!ensure_fill_stencil_pipeline(*state_, false) ||
                    !ensure_fill_stencil_pipeline(*state_, true) ||
                    !ensure_path_pipeline(*state_) ||
                    !ensure_path_cover_pipeline(*state_) ||
                    !ensure_path_fringe_pipeline(*state_))
                    return false;
            }
        }
    }
    state_->prepared_passes.resize(plan.passes.size());
    for (auto &pass : state_->prepared_passes) pass.prepared = false;
    const auto available = state_->stream_config.memory_budget_bytes - state_->stream_bytes;
    const auto budget = std::min<uint64_t>(4 * 1024 * 1024, std::min<uint64_t>(available,
                                                      state_->stream_config.memory_budget_bytes / 4));
    if (!state_->geometry && budget >= 128 * 1024) state_->geometry = std::make_unique<RetainedGeometry>(budget);
    if (!state_->geometry) return true;
    auto &geometry = *state_->geometry;
    geometry.limit(budget);
    geometry.begin(state_->frame_serial);
    const uint64_t frame = state_->frame_serial;
    const bool verify = render_verification_enabled();
    const bool batching = render_batching_enabled();
    // A kept run gives back its holds when it is made again or goes.
    const auto release = [&](KeptRun &kept) {
        if (kept.valid)
            for (std::size_t index = 0; index < kept.entries.size(); ++index)
                if (kept.entries[index]) geometry.release_hold(kept.entries[index], kept.serials[index]);
        kept = {};
    };

    // Its kept mesh: made now unless one was kept for its placement, or null for a command drawn directly.
    bool ready = true;
    const auto prepare = [&](const RenderCommand &command, const std::array<float, 2> &offset, int pass_width,
                             int pass_height, std::array<float, 2> &shift) -> RetainedGeometry::Entry * {
        if (!keeps_mesh(command)) return nullptr;
        const bool parametric = command.kind == RenderCommandKind::BoxShadow ||
            command.kind == RenderCommandKind::RectBorder;
        // A run's command points at what it draws; another's is bound by resource.
        PreparedPathRef run_path{};
        const PreparedPathRef *path = nullptr;
        if (parametric) {
        } else if (command.kind != RenderCommandKind::GlyphBatch) {
            if (command.prepared) {
                run_path = {&static_cast<const PreparedPath *>(command.prepared)->data(), 0};
                path = &run_path;
            } else path = resources.path(command.resource);
        }
        const auto *glyphs = command.kind == RenderCommandKind::GlyphBatch
            ? (command.prepared ? static_cast<const PreparedGlyphs *>(command.prepared) : resources.text(command.resource))
            : nullptr;
        if ((path && !path->path->textures().empty()) || (!parametric && !path && !glyphs)) return nullptr;
        GeometryKey key;
        key.generation = parametric ? parameters_generation(command) : command.content_generation;
        key.kind = static_cast<uint32_t>(command.kind);
        key.width = pass_width; key.height = pass_height;
        const auto placement = kept_placement(command, offset);
        shift = placement.shift;
        const auto &local = placement.local;
        const std::array<float, 11> values{command.x, command.y, command.width, command.height, command.opacity,
            local[0], local[1], local[2], local[3], local[4], local[5]};
        for (std::size_t index = 0; index < values.size(); ++index) key.placement[index] = std::bit_cast<uint32_t>(values[index]);
        auto *entry = geometry.find(key);
        if (entry && !verify) return entry;
        // A scrolling run often enters the viewport a few commands at a time. Prepare
        // its meshes immediately so direct draws do not split the surrounding batches.
        if (!entry && offset[1] == 0.0f && !geometry.admit(key)) return nullptr;
        auto &meshes = state_->scratch_meshes;
        meshes.clear();
        state_->preparing = &meshes; state_->prepare_width = pass_width; state_->prepare_height = pass_height;
        state_->prepare_atlas = {};
        const bool made =
            command.kind == RenderCommandKind::BoxShadow ?
                drawBoxShadow(command.x, command.y, command.width, command.height, local.data(), command.opacity,
                              command.box_shadow) :
            command.kind == RenderCommandKind::RectBorder ?
                drawRectBorder(command.x, command.y, command.width, command.height, local.data(), command.opacity,
                               command.rect_border) :
            path ? drawPath(*path->path, path->operation_index, local.data(), command.opacity) :
                   drawGlyphs(*glyphs, local.data(), command.x, command.y, command.opacity);
        state_->preparing = nullptr; state_->prepare_atlas = {};
        if (!made) { ready = false; return nullptr; }
        if (entry) {
            if (!geometry.matches(*entry, meshes)) {
                std::fprintf(stderr, "UI retained GPU geometry differs from full preparation: node=%u\n",
                             command.retained_node_id);
                ready = fail(*state_, "retained GPU geometry differs from full preparation");
                return nullptr;
            }
            return entry;
        }
        return geometry.insert(key, meshes);
    };
    // What a command with a kept entry draws, shifted by `shift`; false with nothing added when it is drawn directly.
    const auto draw_meshes = [&](const RenderCommand &command, RetainedGeometry::Entry &entry,
                                 const std::array<float, 2> &shift, std::vector<DrawMesh> &out) {
        std::array<int32_t, 5> scissor{};
        if (entry.meshes.size() > 255 ||
            !scissor_rect(command.has_scissor, command.scissor_x, command.scissor_y, command.scissor_width,
                          command.scissor_height, scissor))
            return false;
        for (std::size_t index = 0; index < entry.meshes.size(); ++index) {
            auto &mesh = entry.meshes[index];
            if (!mesh.count) continue;
            DrawMesh draw;
            draw.pipeline = mesh.pipeline;
            draw.sampler = mesh.sampler;
            draw.image = mesh.image;
            if (mesh.atlas.texture.value) {
                if (mesh.atlas_epoch != state_->atlas_epoch) {
                    const auto atlas = state_->atlases.find(mesh.atlas);
                    if (atlas == state_->atlases.end()) return false;
                    mesh.atlas_image = atlas->second.image;
                    mesh.atlas_epoch = state_->atlas_epoch;
                }
                draw.image = mesh.atlas_image;
            }
            draw.vertex_page = mesh.vertices.page;
            draw.vertex_offset = mesh.vertices.offset;
            draw.index_page = mesh.indices.page;
            draw.index_offset = mesh.indices.offset;
            draw.stride = mesh.stride;
            draw.count = mesh.count;
            draw.vertex_count = mesh.stride ? mesh.vertices.size / mesh.stride : 0;
            draw.movable = movable_pipeline(*state_, mesh.pipeline);
            draw.cover = mesh.cover;
            draw.inside = mesh.inside;
            draw.instanced = mesh.instanced;
            draw.indices = mesh.instanced ? nullptr : reinterpret_cast<const uint32_t *>(geometry.data(mesh.indices));
            draw.vertex_block = mesh.vertex_block;
            draw.fragment_block = mesh.fragment_block;
            draw.placed = mesh.placed;
            draw.scissor = scissor;
            draw.shift = shift;
            draw.identity = (entry.serial << 8) | index;
            out.push_back(draw);
        }
        return true;
    };

    for (std::size_t pass_index = 0; pass_index < plan.passes.size(); ++pass_index) {
        const auto &pass = plan.passes[pass_index];
        auto &out = state_->prepared_passes[pass_index];
        const int pass_width = pass.target_descriptor.width > 0 ? pass.target_descriptor.width :
            pass.target_descriptor.logical_width > 0 ? static_cast<int>(std::ceil(pass.target_descriptor.logical_width)) : width;
        const int pass_height = pass.target_descriptor.height > 0 ? pass.target_descriptor.height :
            pass.target_descriptor.logical_height > 0 ? static_cast<int>(std::ceil(pass.target_descriptor.logical_height)) : height;
        uint32_t command_index = 0;

        // Its item records: the last ones with the plan's edits applied when its items continue them, else made
        // afresh, keeping what was made for each run still in it. An inserted record is made below.
        bool continued_records = false;
        {
            auto &records = out.records;
            const bool continues = pass.continues && pass.continues == out.revision && out.width == pass_width &&
                out.height == pass_height && out.atlas_epoch == state_->atlas_epoch;
            bool applied = continues;
            // Edits that each put back as many items as they take leave every other record where it is: theirs are
            // made below, in place.
            const bool in_place = continues && records.size() == pass.items.size() &&
                std::all_of(pass.edits.begin(), pass.edits.end(), [&](const auto &edit) {
                    return edit.erased == edit.inserted && edit.position <= records.size() &&
                        edit.erased <= records.size() - edit.position;
                });
            if (in_place)
                for (const auto &edit : pass.edits)
                    for (uint32_t index = edit.position; index < edit.position + edit.erased; ++index) {
                        release(records[index].kept);
                        records[index].run = nullptr;
                    }
            else if (continues && !pass.edits.empty()) {
                // The edits in one pass, in increasing position: each record kept is moved once.
                auto &next = state_->next_records;
                next.clear();
                next.reserve(pass.items.size());
                std::size_t from = 0;
                for (const auto &edit : pass.edits) {
                    if (edit.position < next.size() || edit.position - next.size() > records.size() - from ||
                        edit.erased > records.size() - from - (edit.position - next.size())) {
                        applied = false;
                        break;
                    }
                    while (next.size() < edit.position) next.push_back(std::move(records[from++]));
                    for (uint32_t erased = 0; erased < edit.erased; ++erased) release(records[from++].kept);
                    next.resize(next.size() + edit.inserted);
                }
                if (applied) {
                    while (from < records.size()) next.push_back(std::move(records[from++]));
                    records.swap(next);
                } else
                    // What was not reached keeps its holds until the records are made afresh below.
                    for (auto &record : next) {
                        if (record.run) records.push_back(std::move(record));
                    }
                next.clear();
            }
            if (!applied || records.size() != pass.items.size()) {
                // Made afresh, what was made for a run still drawn is taken over by its new record.
                std::unordered_map<const RenderRun *, KeptRun> before;
                if (out.width == pass_width && out.height == pass_height && out.atlas_epoch == state_->atlas_epoch)
                    for (auto &record : records)
                        if (record.run && record.kept.valid) before.emplace(record.run.get(), std::move(record.kept));
                for (auto &record : records) release(record.kept);
                records.assign(pass.items.size(), ItemRecord{});
                for (std::size_t index = 0; index < records.size(); ++index) {
                    records[index].run = pass.items[index].run;
                    if (!records[index].run) continue;
                    const auto found = before.find(records[index].run.get());
                    if (found == before.end()) continue;
                    records[index].kept = std::move(found->second);
                    before.erase(found);
                }
                for (auto &[run, kept] : before) {
                    (void)run;
                    release(kept);
                }
            } else {
                continued_records = true;
                for (std::size_t index = 0; index < records.size(); ++index)
                    if (!records[index].run) records[index].run = pass.items[index].run;
            }
            out.revision = pass.revision;
            out.width = pass_width;
            out.height = pass_height;
            out.atlas_epoch = state_->atlas_epoch;
        }

        // Unchanged prefix reuse for continuing passes (disabled under verification so the full path is checked):
        // find the earliest item that changed, had an anchor move, or is not a valid kept run.
        const bool can_incremental = continued_records && pass.commands.empty() && !verify && out.batching == batching;
        const Pixels target{0, 0, pass_width, pass_height};
        // Whole-pass vertical scroll fast-path: when no items changed and only anchor Y offsets moved by whole pixels
        // without changing any mesh's visibility or horizontal clip state, shift the kept batches in place.
        if (can_incremental && pass.edits.empty() && !out.steps.empty() && !out.batches.empty() && out.pass_clips_valid) {
            bool can_shift = true;
            for (const auto &s : out.steps) {
                if (s.batch == UINT32_MAX || s.batch >= out.batches.size()) { can_shift = false; break; }
                const auto &b = out.batches[s.batch];
                if (b.streamed || !b.single_anchor || (b.anchor && !b.head.placed)) { can_shift = false; break; }
            }
            if (can_shift) {
                for (std::size_t b = 0; b < out.batches.size(); ++b) {
                    const uint64_t key = b < out.kept_keys.size() ? out.kept_keys[b] : 0;
                    if (!key) continue;
                    const auto found = state_->kept_batches.find(key);
                    if (found == state_->kept_batches.end() || !found->second.stored) { can_shift = false; break; }
                    const auto &batch = out.batches[b];
                    const auto &kept = found->second;
                    if ((!batch.head.instanced &&
                         (batch.head.index_page != kept.range.page || batch.head.index_offset != kept.range.offset)) ||
                        (kept.copied && (batch.head.vertex_page != kept.vertices.page ||
                                         batch.head.vertex_offset != kept.vertices.offset + kept.start))) {
                        can_shift = false;
                        break;
                    }
                }
            }
            if (can_shift) {
                for (const auto &[clip_key, expected_id] : out.pass_clipped_keys) {
                    const auto found = state_->clipped_meshes.find(clip_key);
                    if (found == state_->clipped_meshes.end() || found->second.identity != expected_id) {
                        can_shift = false;
                        break;
                    }
                }
            }
            if (can_shift) {
                if (out.anchors.size() != pass.anchors.size()) can_shift = false;
                for (std::size_t a = 0; can_shift && a < pass.anchors.size(); ++a) {
                    const auto &anchor = pass.anchors[a];
                    const auto prev = anchor_offset(out.anchors, anchor.id);
                    if (prev[0] != anchor.x) { can_shift = false; break; }
                    if (prev[1] == anchor.y) continue;
                    const float prev_whole = std::floor(prev[1]);
                    const float new_whole = std::floor(anchor.y);
                    if (prev_whole == 0.0f || new_whole == 0.0f ||
                        std::bit_cast<uint32_t>(prev[1] - prev_whole) != std::bit_cast<uint32_t>(anchor.y - new_whole)) {
                        can_shift = false;
                        break;
                    }
                }
            }
            uint64_t fast_hits = 0;
            if (can_shift) {
                for (std::size_t index = 0; index < pass.items.size(); ++index) {
                    const auto &item = pass.items[index];
                    const auto &record = out.records[index];
                    if (!item.run || record.run != item.run || !record.kept.valid || !record.kept.bounded) {
                        can_shift = false;
                        break;
                    }
                    fast_hits += record.kept.kept_meshes;
                    const uint32_t anchor_id = item.run->anchor;
                    if (!anchor_id) continue;
                    const auto prev = anchor_offset(out.anchors, anchor_id);
                    const auto next = run_offset(pass, *item.run);
                    if (prev[0] != next[0]) { can_shift = false; break; }
                    if (prev[1] == next[1]) continue;
                    const float prev_whole_y = std::floor(prev[1]);
                    const float new_whole_y = std::floor(next[1]);
                    const float whole_x = std::floor(next[0]);
                    if (std::bit_cast<uint32_t>(next[1] - new_whole_y) != std::bit_cast<uint32_t>(record.kept.within[1])) {
                        can_shift = false;
                        break;
                    }
                    for (const auto &mesh : record.kept.meshes) {
                        if (mesh.generic >= 0 || !mesh.placed) { can_shift = false; break; }
                        const std::array<float, 2> prev_shift{whole_x + mesh.shift[0], prev_whole_y + mesh.shift[1]};
                        const std::array<float, 2> new_shift{whole_x + mesh.shift[0], new_whole_y + mesh.shift[1]};
                        const Pixels clip = scissor_pixels(mesh.scissor, target);
                        const Pixels prev_reach = intersect(moved(mesh.cover, prev_shift), target);
                        const Pixels new_reach = intersect(moved(mesh.cover, new_shift), target);
                        const Pixels prev_area = intersect(prev_reach, clip);
                        const Pixels new_area = intersect(new_reach, clip);
                        const Pixels prev_hole = moved(mesh.inside, prev_shift);
                        const Pixels new_hole = moved(mesh.inside, new_shift);
                        const bool prev_vis = !empty(prev_area) && (empty(prev_hole) || !contains(prev_hole, prev_area));
                        const bool new_vis = !empty(new_area) && (empty(new_hole) || !contains(new_hole, new_area));
                        if (prev_vis != new_vis) { can_shift = false; break; }
                        if (new_vis) {
                            const bool prev_cut_x = prev_area[0] != prev_reach[0] || prev_area[2] != prev_reach[2];
                            const bool new_cut_x = new_area[0] != new_reach[0] || new_area[2] != new_reach[2];
                            if (prev_cut_x != new_cut_x || (new_cut_x && (prev_area == prev_reach) != (new_area == new_reach))) {
                                can_shift = false;
                                break;
                            }
                        }
                    }
                    if (!can_shift) break;
                }
            }
            if (can_shift) {
                for (const uint64_t key : out.kept_keys)
                    if (key) state_->kept_batches[key].used = frame;
                for (const auto &[clip_key, expected_id] : out.pass_clipped_keys) {
                    (void)expected_id;
                    state_->clipped_meshes[clip_key].used = frame;
                }
                for (auto &batch : out.batches) {
                    if (!batch.anchor) continue;
                    const auto prev = anchor_offset(out.anchors, batch.anchor);
                    const auto next = anchor_offset(pass.anchors, batch.anchor);
                    batch.head.shift[1] += std::floor(next[1]) - std::floor(prev[1]);
                }
                geometry.hits += fast_hits;
                out.anchors = pass.anchors;
                out.batching = batching;
                out.prepared = true;
                continue;
            }
        }
        out.steps.clear();
        out.batches.clear();
        out.streamed_indices.clear();
        out.streamed_vertices.clear();
        out.pass_clipped_keys.clear();
        out.pass_clips_valid = true;
        std::size_t first_dirty = 0;
        if (can_incremental) {
            first_dirty = pass.items.size();
            for (const auto &edit : pass.edits)
                first_dirty = std::min<std::size_t>(first_dirty, edit.position);
            for (std::size_t index = 0; index < first_dirty; ++index) {
                const auto &item = pass.items[index];
                const auto &record = out.records[index];
                if (!item.run || record.run != item.run || !record.kept.valid) {
                    first_dirty = index;
                    break;
                }
                const auto offset = run_offset(pass, *item.run);
                if (item.run->anchor) {
                    const auto prev_offset = anchor_offset(out.anchors, item.run->anchor);
                    if (std::bit_cast<uint64_t>(offset) != std::bit_cast<uint64_t>(prev_offset)) {
                        first_dirty = index;
                        break;
                    }
                }
                const std::array<float, 2> within{offset[0] - std::floor(offset[0]), offset[1] - std::floor(offset[1])};
                if (std::bit_cast<uint64_t>(record.kept.within) != std::bit_cast<uint64_t>(within)) {
                    first_dirty = index;
                    break;
                }
            }
        } else {
            out.prefix.clear();
        }

        bool reused_prefix = false;
        if (can_incremental && out.prefix.item_count > 0 && first_dirty >= out.prefix.item_count) {
            bool valid = true;
            for (std::size_t b = 0; b < out.prefix.batches.size(); ++b) {
                const uint64_t key = out.prefix.kept_keys[b];
                if (!key) continue;
                const auto found = state_->kept_batches.find(key);
                if (found == state_->kept_batches.end() || !found->second.stored) {
                    valid = false;
                    break;
                }
                const auto &batch = out.prefix.batches[b];
                const auto &kept = found->second;
                if ((!batch.head.instanced &&
                     (batch.head.index_page != kept.range.page || batch.head.index_offset != kept.range.offset)) ||
                    (kept.copied && (batch.head.vertex_page != kept.vertices.page ||
                                     batch.head.vertex_offset != kept.vertices.offset + kept.start))) {
                    valid = false;
                    break;
                }
            }
            if (valid) {
                for (const auto &[clip_key, expected_id] : out.prefix.clipped_keys) {
                    const auto found = state_->clipped_meshes.find(clip_key);
                    if (found == state_->clipped_meshes.end() || found->second.identity != expected_id) {
                        valid = false;
                        break;
                    }
                }
            }
            if (valid) {
                reused_prefix = true;
            } else {
                out.prefix.clear();
            }
        } else if (out.prefix.item_count > 0) {
            out.prefix.clear();
        }

        // The pass's steps as gathered (ADR 0010, section 6): commands drawn directly, and batches a mesh joins when
        // it draws as their members do and nothing between them and it can paint where it can.
        auto &gathered = state_->gathered;
        std::size_t steps = 0;
        uint32_t order = 0;
        std::size_t start_item = 0;
        if (reused_prefix) {
            for (const uint64_t key : out.prefix.kept_keys)
                if (key) state_->kept_batches[key].used = frame;
            for (const auto &[clip_key, expected_id] : out.prefix.clipped_keys) {
                state_->clipped_meshes[clip_key].used = frame;
                out.pass_clipped_keys.push_back({clip_key, expected_id});
            }
            out.steps = out.prefix.steps;
            out.batches = out.prefix.batches;
            state_->next_kept_keys = out.prefix.kept_keys;
            steps = out.prefix.tail_gathered.size();
            if (gathered.size() < steps) gathered.resize(steps);
            for (std::size_t i = 0; i < steps; ++i) gathered[i] = out.prefix.tail_gathered[i];
            command_index = out.prefix.command_index;
            order = out.prefix.order;
            geometry.hits += out.prefix.kept_meshes;
            start_item = out.prefix.item_count;
        } else {
            state_->next_kept_keys.clear();
        }
        const std::size_t capture_at = (!reused_prefix && can_incremental && first_dirty > 0) ? first_dirty : 0;
        bool recording_prefix_clips = capture_at > 0;
        bool prefix_clip_failed = false;
        std::vector<std::pair<State::ClipKey, uint64_t>> captured_clips;
        std::size_t captured_frozen_steps = 0;
        uint32_t captured_command_index = 0;
        uint32_t captured_order = 0;
        uint64_t captured_kept_meshes = 0;
        const auto step = [&](bool batch) -> State::Gathered & {
            if (steps == gathered.size()) gathered.emplace_back();
            auto &next = gathered[steps++];
            next.batch = batch; next.command = nullptr; next.copied = false; next.copy_bytes = 0;
            next.anchor = 0; next.single_anchor = true;
            next.members.clear(); next.areas.clear();
            next.bounds = {0, 0, 0, 0};
            return next;
        };
        const auto paints = [](State::Gathered &into, const Area &area) {
            into.bounds = into.areas.empty() ? area.rect :
                Pixels{std::min(into.bounds[0], area.rect[0]), std::min(into.bounds[1], area.rect[1]),
                       std::max(into.bounds[2], area.rect[2]), std::max(into.bounds[3], area.rect[3])};
            into.areas.push_back(area);
        };
        // How far back a mesh looks for its batch, so gathering stays linear in the pass's draws.
        constexpr std::size_t lookback = 32;
        // Whether a mesh joins a batch only as a copy: moved by other whole pixels than the batch's first, or with
        // vertices not a whole number of strides from the batch's in its page; instances, drawn without indices,
        // unless they follow the last member's in its page.
        const auto apart = [](const State::Gathered &batch, const DrawMesh &mesh, const std::array<float, 2> &own) {
            const auto &head = batch.head;
            if (own != batch.members.front().own || mesh.vertex_page != head.vertex_page) return true;
            if (mesh.instanced) {
                const auto &last = batch.members.back().mesh;
                return mesh.vertex_offset != last.vertex_offset + last.vertex_count * last.stride;
            }
            const uint32_t distance = mesh.vertex_offset > head.vertex_offset ? mesh.vertex_offset - head.vertex_offset
                                                                              : head.vertex_offset - mesh.vertex_offset;
            return distance % head.stride != 0;
        };
        // A copy of a kept ui_quad mesh with `clip` in each instance, kept while drawn; false when there is no room,
        // and the mesh keeps to its scissor.
        const auto clip_copy = [&](DrawMesh &mesh, const Pixels &clip) {
            const State::ClipKey key{mesh.identity, clip};
            auto &copy = state_->clipped_meshes[key];
            if (!copy.identity) {
                auto &bytes = state_->clip_scratch;
                const RetainedGeometry::Range source{mesh.vertex_page, mesh.vertex_offset,
                                                     mesh.vertex_count * mesh.stride};
                bytes.assign(geometry.data(source), geometry.data(source) + source.size);
                const auto edges = quad_clip(clip);
                for (uint32_t quad = 0; quad < mesh.vertex_count; ++quad)
                    std::memcpy(bytes.data() + std::size_t{quad} * mesh.stride + offsetof(QuadInstance, clip),
                                edges.data(), sizeof(edges));
                if (!geometry.keep_vertices(bytes.data(), bytes.size(), mesh.stride, copy.vertices)) {
                    state_->clipped_meshes.erase(key);
                    if (recording_prefix_clips) prefix_clip_failed = true;
                    out.pass_clips_valid = false;
                    return false;
                }
                copy.identity = (uint64_t{1} << 63) | ++state_->clipped_serial;
            }
            copy.used = frame;
            out.pass_clipped_keys.push_back({key, copy.identity});
            if (recording_prefix_clips) captured_clips.push_back({key, copy.identity});
            mesh.vertex_page = copy.vertices.page;
            mesh.vertex_offset = copy.vertices.offset;
            mesh.identity = copy.identity;
            return true;
        };
        // A mesh drawn at its anchor's whole pixels `anchor` and its own beyond them `own`.
        const auto add = [&](DrawMesh mesh, std::array<float, 2> anchor, std::array<float, 2> own, uint32_t anchor_id) {
            // A batch is drawn at one shift and copies a member moved by its own whole pixels only when the copy's
            // positions are what the shader would have made: one sum, the member's own pixels or the anchor's alone.
            if (!mesh.movable || (own != std::array<float, 2>{} && anchor != std::array<float, 2>{})) {
                anchor = {anchor[0] + own[0], anchor[1] + own[1]};
                own = {};
            }
            const std::array<float, 2> shift{anchor[0] + own[0], anchor[1] + own[1]};
            // An unplaced mesh's positions are not in the target's pixels: it can reach all its scissor lets through.
            const Pixels reach = mesh.placed ? intersect(moved(mesh.cover, shift), target) : target;
            const Pixels clip = scissor_pixels(mesh.scissor, target);
            Area area{intersect(reach, clip), {}};
            if (mesh.placed) area.hole = moved(mesh.inside, shift);
            // Clipped away, or wholly within its own hole: it paints nothing.
            if (empty(area.rect) || (!empty(area.hole) && contains(area.hole, area.rect))) return true;
            // Keep a scrolling band's vertical scissor on the draw. A row crossing its
            // top or bottom can then reuse the same instances as a fully visible row.
            // A narrower horizontal clip still travels with the affected instances.
            const bool quads = batching && mesh.instanced && mesh.placed;
            const bool scrolling = quads && anchor[1] != 0.0f;
            const bool cut_x = area.rect[0] != reach[0] || area.rect[2] != reach[2];
            if (quads && (!scrolling || cut_x))
                mesh.clipped = area.rect == reach || clip_copy(mesh, clip);
            const uint32_t at = order++;
            const auto joins = [&](const State::Gathered &batch) {
                const auto &head = batch.head;
                if (!batching || !batch.batch || mesh.pipeline.id != head.pipeline.id ||
                    !binds_like(mesh, head) || !mesh.stride ||
                    mesh.stride != head.stride || mesh.vertex_block != head.vertex_block ||
                    mesh.fragment_block != head.fragment_block || mesh.placed != head.placed ||
                    (mesh.placed && anchor != batch.shift))
                    return false;
                // Another scissor joins when it lets through the same pixels of the mesh as the batch's does; a mesh
                // that clips itself, when the batch's lets through all it paints.
                if (mesh.clipped ? !contains(batch.clip, area.rect)
                                 : mesh.scissor != head.scissor && area.rect != intersect(reach, batch.clip))
                    return false;
                return !(batch.copied || apart(batch, mesh, own)) ||
                    batch.copy_bytes + uint64_t{mesh.vertex_count} * mesh.stride <= RetainedGeometry::page_bytes;
            };
            // The latest batch it joins, unless a step after that batch can paint where it can.
            State::Gathered *into = nullptr;
            for (std::size_t index = steps; index > (steps > lookback ? steps - lookback : 0); --index) {
                auto &candidate = gathered[index - 1];
                if (joins(candidate)) { into = &candidate; break; }
                if (empty(intersect(candidate.bounds, area.rect))) continue;
                if (std::any_of(candidate.areas.begin(), candidate.areas.end(),
                                [&](const Area &other) { return overlaps(other, area); }))
                    break;
            }
            if (!into) {
                into = &step(true);
                into->head = mesh;
                into->shift = anchor;
                into->clip = clip;
                into->anchor = anchor_id;
                into->single_anchor = true;
                if (scrolling && (!cut_x || mesh.clipped)) {
                    into->clip = {0, clip[1], pass_width, clip[3]};
                    into->head.scissor = {1, 0, clip[1], pass_width, clip[3] - clip[1]};
                } else if (mesh.clipped) {
                    into->clip = target;
                    into->head.scissor = {};
                }
            } else {
                if (into->anchor != anchor_id) into->single_anchor = false;
                if (into->copied || apart(*into, mesh, own)) {
                    if (!into->copied)
                        for (const auto &member : into->members)
                            into->copy_bytes += uint64_t{member.mesh.vertex_count} * member.mesh.stride;
                    into->copied = true;
                }
            }
            if (into->copied) into->copy_bytes += uint64_t{mesh.vertex_count} * mesh.stride;
            into->members.push_back({mesh, own, at});
            paints(*into, area);
            return true;
        };
        const auto direct = [&](const RenderCommand &command, const std::array<float, 2> &offset, uint32_t at) {
            auto &next = step(false);
            next.command = &command;
            next.offset = offset;
            next.command_index = at;
            next.order = order++;
            paints(next, command_area(command, offset, target));
            return true;
        };
        // The gathered steps, in order: each batch's indices joined, over its members' vertices in place or over a
        // copy moved by their own whole pixels; kept in pages once drawn the same two frames running, streamed before.
        const auto finish = [&]() {
            // Under verification nothing moved ahead of a draw it can paint over, and every member draws as its own
            // draw would have.
            if (verify) {
                std::vector<std::pair<uint32_t, const Area *>> placed;
                for (std::size_t index = 0; index < steps; ++index) {
                    const auto &gathered_step = gathered[index];
                    for (std::size_t member = 0; member < gathered_step.areas.size(); ++member)
                        placed.emplace_back(
                            gathered_step.batch ? gathered_step.members[member].order : gathered_step.order,
                            &gathered_step.areas[member]);
                }
                for (std::size_t later = 0; later < placed.size(); ++later)
                    for (std::size_t earlier = later + 1; earlier < placed.size(); ++earlier)
                        if (placed[earlier].first < placed[later].first &&
                            overlaps(*placed[earlier].second, *placed[later].second))
                            return fail(*state_, "a batch moved a draw ahead of one it paints over");
                for (std::size_t index = 0; index < steps; ++index) {
                    const auto &batch = gathered[index];
                    if (!batch.batch) continue;
                    for (const auto &member : batch.members) {
                        const auto &mesh = member.mesh;
                        const auto shift = std::array<float, 2>{batch.shift[0] + member.own[0],
                                                                batch.shift[1] + member.own[1]};
                        const Pixels reach = mesh.placed ? intersect(moved(mesh.cover, shift), target) : target;
                        const Pixels clip = scissor_pixels(mesh.scissor, target);
                        const Pixels area = intersect(reach, clip);
                        // One that clips itself and its scissor cuts carries the scissor's pixels in every instance.
                        const auto carries = [&] {
                            if (!mesh.instanced) return false;
                            const auto edges = quad_clip(clip);
                            const uint8_t *quads = geometry.data(RetainedGeometry::Range{
                                mesh.vertex_page, mesh.vertex_offset, mesh.vertex_count * mesh.stride});
                            for (uint32_t quad = 0; quad < mesh.vertex_count; ++quad) {
                                const uint8_t *at = quads + std::size_t{quad} * mesh.stride;
                                if (std::memcmp(at + offsetof(QuadInstance, clip), edges.data(), sizeof(edges)))
                                    return false;
                            }
                            return true;
                        };
                        if (mesh.pipeline.id != batch.head.pipeline.id || !binds_like(mesh, batch.head) ||
                            mesh.stride != batch.head.stride || mesh.instanced != batch.head.instanced ||
                            mesh.vertex_block != batch.head.vertex_block ||
                            mesh.fragment_block != batch.head.fragment_block ||
                            (!mesh.movable && member.own != std::array<float, 2>{}) ||
                            (mesh.clipped ? !contains(batch.clip, area) || (area != reach && !carries())
                                          : area != intersect(reach, batch.clip)))
                            return fail(*state_, "a batch joins meshes that draw differently");
                    }
                }
            }
            auto &kept_keys = state_->next_kept_keys;
            for (std::size_t index = 0; index < steps; ++index) {
                auto &gathered_step = gathered[index];
                if (!gathered_step.batch) {
                    out.steps.push_back({UINT32_MAX, gathered_step.command, gathered_step.offset,
                                         gathered_step.command_index});
                    continue;
                }
                const auto &members = gathered_step.members;
                const auto &first = members.front();
                Batch batch;
                batch.head = gathered_step.head;
                batch.anchor = gathered_step.anchor;
                batch.single_anchor = gathered_step.single_anchor;
                // In place, the members share their own whole pixels, which the batch's shift takes on.
                batch.head.shift = gathered_step.copied ? gathered_step.shift :
                    std::array<float, 2>{gathered_step.shift[0] + first.own[0], gathered_step.shift[1] + first.own[1]};
                kept_keys.push_back(0);
                if (members.size() == 1) {
                    batch.count = first.mesh.count;
                } else {
                    const bool copied = gathered_step.copied;
                    uint32_t base = UINT32_MAX;
                    uint64_t total = 0, vertices = 0;
                    auto &identities = state_->batch_identities;
                    auto &counts = state_->batch_counts;
                    identities.clear();
                    counts.clear();
                    uint64_t hash = copied ? UINT64_C(0x9e3779b97f4a7c15) : UINT64_C(1469598103934665603);
                    for (const auto &member : members) {
                        identities.push_back(member.mesh.identity);
                        if (copied)
                            identities.push_back(uint64_t{std::bit_cast<uint32_t>(member.own[0])} << 32 |
                                                 std::bit_cast<uint32_t>(member.own[1]));
                        if (copied && member.mesh.instanced) counts.push_back(member.mesh.vertex_count);
                        base = std::min(base, member.mesh.vertex_offset);
                        total += member.mesh.count;
                        vertices += member.mesh.vertex_count;
                    }
                    for (const auto identity : identities) hash = (hash ^ identity) * UINT64_C(1099511628211);
                    if (total > UINT32_MAX / sizeof(uint32_t))
                        return fail(*state_, "UI mesh batch exceeds the GPU address range");
                    batch.count = static_cast<uint32_t>(total);
                    // Instances in place follow one another from the first member's: drawn as they are, nothing kept.
                    const bool instanced = batch.head.instanced;
                    if (instanced && !copied) {
                        batch.head.vertex_offset = base;
                        out.steps.push_back({static_cast<uint32_t>(out.batches.size())});
                        out.batches.push_back(std::move(batch));
                        continue;
                    }
                    const std::size_t index_count = instanced ? 0 : batch.count;
                    // An instance's position is its four corners.
                    const uint32_t points = instanced ? 4 : 1;
                    const uint32_t stride = batch.head.stride;
                    // Built at the end of the pass's streamed bytes; taken back off them unless streamed.
                    auto &built = out.streamed_indices;
                    auto &copy = out.streamed_vertices;
                    const std::size_t built_at = built.size(), copy_at = copy.size();
                    // Bound the product before narrowing to size_t on wasm32 or rebasing the copied vertices.
                    if (!stride || (copied && vertices > UINT32_MAX / stride))
                        return fail(*state_, "UI mesh batch exceeds the GPU address range");
                    const std::size_t copy_bytes = copied ? static_cast<std::size_t>(vertices) * stride : 0;
                    if (index_count > built.max_size() - built_at || copy_bytes > copy.max_size() - copy_at)
                        return fail(*state_, "UI mesh batch exceeds the available stream size");
                    const auto build = [&] {
                        built.resize(built_at + index_count);
                        uint32_t *at = built.data() + built_at;
                        uint32_t next = 0;
                        copy.resize(copy_at + copy_bytes);
                        for (const auto &member : members) {
                            const auto &mesh = member.mesh;
                            const uint32_t rebase = copied ? next : (mesh.vertex_offset - base) / stride;
                            if (!instanced)
                                for (uint32_t index = 0; index < mesh.count; ++index)
                                    *at++ = mesh.indices[index] + rebase;
                            if (!copied) continue;
                            // Each vertex's position (an instance's corners) moved by the member's own whole pixels;
                            // what else it carries is the same, so it paints what the member paints, moved.
                            uint8_t *into = copy.data() + copy_at + std::size_t{next} * stride;
                            const RetainedGeometry::Range range{mesh.vertex_page, mesh.vertex_offset,
                                                                mesh.vertex_count * stride};
                            std::memcpy(into, geometry.data(range), range.size);
                            if (member.own != std::array<float, 2>{})
                                for (uint32_t vertex = 0; vertex < mesh.vertex_count; ++vertex)
                                    for (uint32_t point = 0; point < points; ++point) {
                                        uint8_t *corner =
                                            into + std::size_t{vertex} * stride + point * 2 * sizeof(float);
                                        float position[2];
                                        std::memcpy(position, corner, sizeof(position));
                                        position[0] += member.own[0];
                                        position[1] += member.own[1];
                                        std::memcpy(corner, position, sizeof(position));
                                    }
                            next += mesh.vertex_count;
                        }
                    };
                    auto found = state_->kept_batches.find(hash);
                    bool seen = found != state_->kept_batches.end() && found->second.copied == copied &&
                        found->second.meshes == identities;
                    const bool moving = instanced && copied && gathered_step.shift[1] != 0.0f;
                    // Only rewrite a previous copy that no draw in this frame has claimed.
                    // Stationary batches keep their member offsets. Scrolling batches can slide.
                    const auto rewrite = [&]() {
                        const std::size_t place = out.batches.size();
                        if (!instanced || place >= out.kept_keys.size() || !out.kept_keys[place] ||
                            out.kept_keys[place] == hash ||
                            (found != state_->kept_batches.end() && found->second.stored))
                            return false;
                        const auto previous = state_->kept_batches.find(out.kept_keys[place]);
                        if (previous == state_->kept_batches.end() || !previous->second.stored ||
                            !previous->second.copied || previous->second.used == frame ||
                            previous->second.counts.empty() || previous->second.stride != stride || previous->second.vertices.size < copy_bytes ||
                            (!moving && previous->second.counts != counts))
                            return false;
                        if (!moving || verify) build();
                        auto node = state_->kept_batches.extract(previous);
                        auto &kept = node.mapped();
                        if (moving) {
                            // Align the middle member with its previous address. A repeated ID may
                            // choose a less useful position, but every range is checked below.
                            const auto mid = counts.size() / 2;
                            int64_t start = kept.start;
                            for (std::size_t i = 0; i < mid; ++i) start -= counts[i] * stride;
                            std::size_t old = 0;
                            while (old < kept.counts.size() && kept.meshes[2 * old] != identities[2 * mid])
                                start += kept.counts[old++] * stride;
                            if (old == kept.counts.size()) start = kept.start;
                            kept.start = RetainedGeometry::window_start(kept.vertices.size, copy_bytes, stride, start);
                        }
                        const auto *before = geometry.data(kept.vertices) + kept.start;
                        uint32_t at = 0;
                        for (std::size_t i = 0; i < counts.size(); ++i) {
                            const auto size = counts[i] * stride;
                            if (moving) {
                                // add() folds a nonzero own shift into the moving anchor. The
                                // instance bytes are already final, so skip the staging copy.
                                const auto &mesh = members[i].mesh;
                                const auto *source = geometry.data({mesh.vertex_page, mesh.vertex_offset, size});
                                if (std::memcmp(before + at, source, size))
                                    geometry.write(kept.vertices, kept.start + at, source, size);
                            } else if (kept.meshes[2 * i] != identities[2 * i] ||
                                       kept.meshes[2 * i + 1] != identities[2 * i + 1])
                                geometry.write(kept.vertices, kept.start + at, copy.data() + copy_at + at, size);
                            at += size;
                        }
                        kept.counts = counts;
                        const bool differs = verify && std::memcmp(before, copy.data() + copy_at, copy_bytes);
                        built.resize(built_at);
                        copy.resize(copy_at);
                        if (differs) {
                            ready = fail(*state_, "a rewritten kept batch differs from the batch built afresh");
                            return false;
                        }
                        kept.meshes = identities;
                        if (found != state_->kept_batches.end()) state_->kept_batches.erase(found);
                        node.key() = hash;
                        found = state_->kept_batches.insert(std::move(node)).position;
                        return true;
                    };
                    if (seen && found->second.stored) {
                        if (verify) {
                            build();
                            const auto &kept = found->second;
                            const bool differs =
                                (index_count && std::memcmp(geometry.data(kept.range), built.data() + built_at,
                                                            index_count * sizeof(uint32_t))) ||
                                (copied &&
                                 std::memcmp(geometry.data(kept.vertices) + kept.start, copy.data() + copy_at, copy_bytes));
                            built.resize(built_at);
                            copy.resize(copy_at);
                            if (differs) return fail(*state_, "kept batch indices differ from the batch built afresh");
                        }
                    } else if (rewrite()) {
                    } else if (!ready) {
                        return false;
                    } else {
                        build();
                        RetainedGeometry::Range range{}, kept_vertices{};
                        if (!seen && instanced && gathered_step.shift[1] != 0.0f &&
                            found == state_->kept_batches.end()) {
                            // A moving band can be visible for only a few frames. Keep its first copy.
                            found = state_->kept_batches
                                        .emplace(hash, KeptBatch{identities, {}, {}, false, copied, 0, counts})
                                        .first;
                            seen = true;
                        }
                        bool stored = seen && (instanced || geometry.keep_indices(built.data() + built_at,
                                                                                    batch.count, range));
                        if (stored && moving && geometry.reserve_window(copy_bytes, stride, kept_vertices)) {
                            geometry.write(kept_vertices, 0, copy.data() + copy_at, copy_bytes);
                        } else if (stored && copied &&
                            !geometry.keep_vertices(copy.data() + copy_at, copy_bytes, stride, kept_vertices)) {
                            geometry.release(range);
                            stored = false;
                        }
                        if (stored) {
                            found->second.stride = stride;
                            found->second.range = range;
                            found->second.vertices = kept_vertices;
                            found->second.stored = true;
                            built.resize(built_at);
                            copy.resize(copy_at);
                        } else {
                            // Seen first now, or no room: streamed this frame, kept if drawn again soon.
                            if (found != state_->kept_batches.end() && !seen) {
                                if (found->second.stored) {
                                    geometry.release(found->second.range);
                                    if (found->second.copied) geometry.release(found->second.vertices);
                                }
                                found->second = {identities, {}, {}, false, copied, 0, counts};
                            } else if (found == state_->kept_batches.end())
                                found = state_->kept_batches
                                            .emplace(hash, KeptBatch{identities, {}, {}, false, copied, 0, counts})
                                            .first;
                            batch.streamed = true;
                            batch.streamed_indices = built_at;
                            batch.streamed_vertices = copy_at;
                            batch.streamed_vertex_bytes = copy_bytes;
                        }
                    }
                    found->second.used = frame;
                    // A place keeps the last copy it had kept: a batch streamed there for a frame (split around a
                    // command whose new content is not kept yet) leaves it to the composition that comes back.
                    const std::size_t place = out.batches.size();
                    kept_keys.back() = found->second.stored || place >= out.kept_keys.size() ? hash
                                                                                              : out.kept_keys[place];
                    if (found->second.stored) {
                        batch.head.index_page = found->second.range.page;
                        batch.head.index_offset = found->second.range.offset;
                        if (copied) {
                            batch.head.vertex_page = found->second.vertices.page;
                            batch.head.vertex_offset = found->second.vertices.offset + found->second.start;
                        } else
                            batch.head.vertex_offset = base;
                    } else if (!copied)
                        batch.head.vertex_offset = base;
                }
                out.steps.push_back({static_cast<uint32_t>(out.batches.size())});
                out.batches.push_back(std::move(batch));
            }
            out.kept_keys.swap(kept_keys);
            return true;
        };
        std::vector<DrawMesh> &scratch = state_->draw_scratch;
        // A command not in a kept run: its kept meshes, or itself drawn directly.
        const auto add_command = [&](const RenderCommand &command, const std::array<float, 2> &offset) {
            const uint32_t at = command_index++;
            std::array<float, 2> shift{};
            auto *entry = prepare(command, offset, pass_width, pass_height, shift);
            if (!ready) return false;
            scratch.clear();
            if (!entry || !draw_meshes(command, *entry, shift, scratch)) return direct(command, offset, at);
            for (const auto &mesh : scratch)
                if (!add(mesh, {0.0f, 0.0f}, mesh.shift, 0)) return false;
            return true;
        };
        static constexpr std::array<float, 2> none{0.0f, 0.0f};
        const auto add_commands = [&](const std::vector<RenderCommand> &commands) {
            for (const auto &command : commands)
                if (!add_command(command, none)) return false;
            return true;
        };
        // A run's item, drawn from what its record keeps for it; made afresh when it holds nothing, or was made for
        // another part of a pixel. Under verification it is made afresh always and compared with what was kept.
        const auto add_run = [&](const std::shared_ptr<const RenderRun> &run, KeptRun &record) {
            const auto offset = run_offset(pass, *run);
            const std::array<float, 2> whole{std::floor(offset[0]), std::floor(offset[1])};
            const std::array<float, 2> within{offset[0] - whole[0], offset[1] - whole[1]};
            const uint32_t first = command_index;
            const auto draw_kept = [&](const KeptRun &kept) {
                // Every mesh of a run wholly outside the target is clipped away by `add`, so none is visited. The
                // margin takes in the rounding between this sum and each mesh's own.
                constexpr double margin = 2.0;
                const auto &reach = kept.reach;
                if (kept.bounded &&
                    (reach[2] + whole[0] + margin <= target[0] || reach[0] + whole[0] - margin >= target[2] ||
                     reach[3] + whole[1] + margin <= target[1] || reach[1] + whole[1] - margin >= target[3])) {
                    command_index = first + static_cast<uint32_t>(run->commands.size());
                    return true;
                }
                for (const auto &mesh : kept.meshes) {
                    if (mesh.generic >= 0) {
                        if (!direct(run->commands[mesh.generic], offset, first + mesh.generic)) return false;
                        continue;
                    }
                    if (!add(mesh, whole, mesh.shift, run->anchor)) return false;
                }
                command_index = first + static_cast<uint32_t>(run->commands.size());
                return true;
            };
            const bool current =
                record.valid && std::bit_cast<uint64_t>(record.within) == std::bit_cast<uint64_t>(within);
            if (current && !verify) {
                geometry.hits += record.kept_meshes;
                return draw_kept(record);
            }
            KeptRun kept;
            kept.within = within;
            kept.entries.reserve(run->commands.size());
            kept.serials.reserve(run->commands.size());
            bool keepable = true;
            for (std::size_t index = 0; index < run->commands.size(); ++index) {
                const auto &command = run->commands[index];
                std::array<float, 2> shift{};
                auto *entry = prepare(command, offset, pass_width, pass_height, shift);
                if (!ready) return false;
                const std::size_t before = kept.meshes.size();
                if (entry && draw_meshes(command, *entry, shift, kept.meshes)) {
                    for (std::size_t mesh = before; mesh < kept.meshes.size(); ++mesh)
                        kept.meshes[mesh].shift = {kept.meshes[mesh].shift[0] - whole[0],
                                                   kept.meshes[mesh].shift[1] - whole[1]};
                } else {
                    kept.meshes.resize(before);
                    DrawMesh generic;
                    generic.generic = static_cast<int32_t>(index);
                    kept.meshes.push_back(generic);
                    // One that could have a kept mesh but has none yet, first seen this frame, makes the run again.
                    if (keeps_mesh(command)) keepable = false;
                }
                kept.entries.push_back(entry);
                kept.serials.push_back(entry ? entry->serial : 0);
            }
            kept.bounded = true;
            kept.reach = {std::numeric_limits<double>::infinity(), std::numeric_limits<double>::infinity(),
                          -std::numeric_limits<double>::infinity(), -std::numeric_limits<double>::infinity()};
            for (const auto &mesh : kept.meshes) {
                kept.kept_meshes += mesh.generic < 0;
                kept.bounded = kept.bounded && mesh.generic < 0 && mesh.placed;
                for (std::size_t edge = 0; edge < 4; ++edge) {
                    const double at = double(mesh.cover[edge]) + mesh.shift[edge % 2];
                    kept.reach[edge] = edge < 2 ? std::min(kept.reach[edge], at) : std::max(kept.reach[edge], at);
                }
            }
            // Under verification the kept run, still current, must be what making it afresh made.
            if (current && verify && !same_kept(kept, record)) {
                std::fprintf(stderr, "UI kept run differs from its full preparation: pass=%zu command=%u\n", pass_index, first);
                return fail(*state_, "kept run differs from its full preparation");
            }
            if (!draw_kept(kept)) return false;
            release(record);
            if (keepable) {
                kept.valid = true;
                for (auto *entry : kept.entries)
                    if (entry) geometry.hold(entry);
                record = std::move(kept);
            }
            return true;
        };
        if (!add_commands(pass.commands)) {
            out.prefix.clear();
            return false;
        }
        for (std::size_t index = start_item; index < pass.items.size(); ++index) {
            const auto &item = pass.items[index];
            if (!(item.run ? add_run(item.run, out.records[index].kept) : add_commands(item.commands))) {
                out.prefix.clear();
                return false;
            }
            if (capture_at > 0 && index + 1 == capture_at) {
                recording_prefix_clips = false;
                if (!prefix_clip_failed) {
                    captured_frozen_steps = steps > lookback ? steps - lookback : 0;
                    captured_command_index = command_index;
                    captured_order = order;
                    captured_kept_meshes = 0;
                    for (std::size_t i = 0; i < capture_at; ++i)
                        captured_kept_meshes += out.records[i].kept.kept_meshes;
                    out.prefix.tail_gathered.resize(steps - captured_frozen_steps);
                    for (std::size_t i = captured_frozen_steps; i < steps; ++i)
                        out.prefix.tail_gathered[i - captured_frozen_steps] = gathered[i];
                }
            }
        }
        if (!finish()) {
            out.prefix.clear();
            return false;
        }
        if (capture_at > 0 && !prefix_clip_failed) {
            bool can_freeze = true;
            std::size_t frozen_batches = 0;
            for (std::size_t s = 0; s < captured_frozen_steps; ++s) {
                if (out.steps[s].batch != UINT32_MAX) {
                    const uint32_t b = out.steps[s].batch;
                    if (out.batches[b].streamed) {
                        can_freeze = false;
                        break;
                    }
                    frozen_batches = b + 1;
                }
            }
            if (can_freeze) {
                out.prefix.item_count = capture_at;
                out.prefix.command_index = captured_command_index;
                out.prefix.order = captured_order;
                out.prefix.kept_meshes = captured_kept_meshes;
                out.prefix.steps.assign(out.steps.begin(), out.steps.begin() + captured_frozen_steps);
                out.prefix.batches.assign(out.batches.begin(), out.batches.begin() + frozen_batches);
                out.prefix.kept_keys.assign(out.kept_keys.begin(), out.kept_keys.begin() + frozen_batches);
                out.prefix.clipped_keys = std::move(captured_clips);
            } else {
                out.prefix.clear();
            }
        }
        out.bands.clear();
        for (uint32_t s = 0; s < static_cast<uint32_t>(out.steps.size()); ++s) {
            const uint32_t b = out.steps[s].batch;
            const uint32_t anchor = b == UINT32_MAX ? 0u : out.batches[b].anchor;
            const bool single = b != UINT32_MAX && out.batches[b].single_anchor;
            if (!out.bands.empty() && out.bands.back().anchor == anchor &&
                out.bands.back().single_anchor == single) {
                ++out.bands.back().step_count;
            } else {
                out.bands.push_back({s, 1u, anchor, single});
            }
        }
        out.anchors = pass.anchors;
        out.batching = batching;
        out.prepared = true;
    }
    // A batch not drawn for a few frames gives back what it kept: one gone for a moment (a row hovered, then left)
    // comes back to its pages instead of storing them again, which would upload them whole.
    constexpr uint64_t kept_batch_frames = 8;
    std::erase_if(state_->kept_batches, [&](auto &kept) {
        if (frame - kept.second.used <= kept_batch_frames) return false;
        if (kept.second.stored) {
            geometry.release(kept.second.range);
            if (kept.second.copied) geometry.release(kept.second.vertices);
        }
        return true;
    });
    // A batch drawn from a clipped copy was drawn when it was, so no kept batch outlives the copies it joins.
    std::erase_if(state_->clipped_meshes, [&](auto &copy) {
        if (frame - copy.second.used <= kept_batch_frames) return false;
        geometry.release(copy.second.vertices);
        return true;
    });
    // Upload only pages actually bound by prepared draws this frame. Entry pages only copied
    // into a batch window keep their dirty ranges intact until a future frame binds them.
    bool uploaded = true;
    for (const auto &pass : state_->prepared_passes) {
        if (!pass.prepared) continue;
        for (const auto &step : pass.steps) {
            if (step.batch == UINT32_MAX) continue;
            const auto &batch = pass.batches[step.batch];
            const auto &head = batch.head;
            const bool uses_vertex_page = !batch.streamed || !batch.streamed_vertex_bytes;
            const bool uses_index_page = !head.instanced && (!batch.streamed || !batch.count);
            if ((uses_vertex_page && !geometry.upload_page(state_->renderer, head.vertex_page)) ||
                (uses_index_page && !geometry.upload_page(state_->renderer, head.index_page))) {
                uploaded = false;
                break;
            }
        }
        if (!uploaded) break;
    }
    if (!uploaded) {
        state_->resource_limited = geometry.last_result == NKGPU_ERROR_OUT_OF_MEMORY;
        for (auto &pass : state_->prepared_passes) {
            pass.prepared = false;
            pass.prefix.clear();
        }
        return gpu_result(*state_, geometry.last_result);
    }
    return true;
}

bool UiRendererImpl::preparedPass(std::size_t pass) const {
    return pass < state_->prepared_passes.size() && state_->prepared_passes[pass].prepared;
}

bool UiRendererImpl::drawPreparedPass(std::size_t pass, const PreparedCommandDraw &draw) {
    if (!preparedPass(pass)) return fail(*state_, "pass was not prepared");
    const auto &prepared = state_->prepared_passes[pass];
    for (const auto &band : prepared.bands) {
        const uint32_t end = band.first_step + band.step_count;
        for (uint32_t s = band.first_step; s < end; ++s) {
            const auto &step = prepared.steps[s];
            if (step.batch == UINT32_MAX) {
                if (!draw(*step.command, step.offset, step.command_index)) return false;
                continue;
            }
            if (!draw_batch(*state_, prepared, prepared.batches[step.batch])) return false;
        }
    }
    return true;
}

std::array<uint64_t, 3> UiRendererImpl::geometryCacheStats() const {
    return state_->geometry ? std::array<uint64_t, 3>{state_->geometry->hits, state_->geometry->misses,
                                                     state_->geometry->size_bytes()} : std::array<uint64_t, 3>{};
}

} // namespace nkui
