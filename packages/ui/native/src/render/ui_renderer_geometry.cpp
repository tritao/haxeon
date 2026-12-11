// UI renderer kept geometry: per-command GPU meshes prepared ahead of passes, kept runs and the
// batches drawn from them (ADR 0010, sections 6 and 7).

#include "ui_renderer_internal.h"

#include <bit>
#include <cmath>
#include <cstdio>

namespace nkui {

using namespace ui_renderer_detail;

namespace {

bool same_draw_mesh(const UiRendererImpl::State::DrawMesh &a, const UiRendererImpl::State::DrawMesh &b) {
    return a.pipeline.id == b.pipeline.id && a.sampler.id == b.sampler.id && a.image.id == b.image.id &&
        a.vertex_page == b.vertex_page && a.index_page == b.index_page && a.vertex_offset == b.vertex_offset &&
        a.index_offset == b.index_offset && a.stride == b.stride && a.count == b.count && a.indices == b.indices &&
        a.vertex_block == b.vertex_block && a.fragment_block == b.fragment_block && a.placed == b.placed &&
        a.scissor == b.scissor && a.shift == b.shift && a.identity == b.identity && a.generic == b.generic;
}

bool same_kept(const UiRendererImpl::State::KeptRun &a, const UiRendererImpl::State::KeptRun &b) {
    if (a.within != b.within || a.entries != b.entries || a.serials != b.serials || a.meshes.size() != b.meshes.size()) return false;
    for (std::size_t index = 0; index < a.meshes.size(); ++index)
        if (!same_draw_mesh(a.meshes[index], b.meshes[index])) return false;
    return true;
}

/* Draws a batch: its bindings and uniforms once, a placed one's moved by its shift, and its indices in one draw. */
bool draw_batch(UiRendererImpl::State &state, const UiRendererImpl::State::Batch &batch) {
    const auto &head = batch.head;
    auto &geometry = *state.geometry;
    if (!emit_scissor(state, static_cast<uint32_t>(head.scissor[0]), head.scissor[1], head.scissor[2], head.scissor[3],
                      head.scissor[4]))
        return false;
    nkgpu_buffer index_buffer = geometry.page_buffer(head.index_page);
    uint32_t index_offset = head.index_offset;
    if (!batch.streamed.empty()) {
        const uint64_t index_bytes = uint64_t{batch.streamed.size()} * sizeof(uint32_t);
        if (index_bytes > UINT32_MAX) return fail(state, "UI mesh batch exceeds the GPU address range");
        if (!reserve_stream(state, state.indices, static_cast<uint32_t>(index_bytes), index_buffer) ||
            !gpu_result(state, nkgpu_buffer_append(state.renderer, index_buffer,
                                                   reinterpret_cast<const uint8_t *>(batch.streamed.data()),
                                                   static_cast<uint32_t>(index_bytes), &index_offset)))
            return false;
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
    if (!emit_pipeline(state, head.pipeline) ||
        !emit_vertex_buffer(state, 0, geometry.page_buffer(head.vertex_page), head.vertex_offset) ||
        !emit_index_buffer(state, index_buffer, index_offset) || (head.image.id && !emit_image(state, 0, head.image)) ||
        (head.sampler.id && !emit_sampler(state, 0, head.sampler)) ||
        !emit_uniforms(state, 0, vertex_data, static_cast<uint32_t>(vertex_uniforms.size())) ||
        (!fragment_uniforms.empty() &&
         !emit_uniforms(state, 1, fragment_uniforms.data(), static_cast<uint32_t>(fragment_uniforms.size()))) ||
        !emit_draw(state, 0, batch.count, 1))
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
        if (!command.retained_node_id || !command.content_generation ||
            (command.kind != RenderCommandKind::Path && command.kind != RenderCommandKind::StrokePath &&
             command.kind != RenderCommandKind::GlyphBatch)) return nullptr;
        // A run's command points at what it draws; another's is bound by resource.
        PreparedPathRef run_path{};
        const PreparedPathRef *path = nullptr;
        if (command.kind != RenderCommandKind::GlyphBatch) {
            if (command.prepared) {
                run_path = {&static_cast<const PreparedPath *>(command.prepared)->data(), 0};
                path = &run_path;
            } else path = resources.path(command.resource);
        }
        const auto *glyphs = command.kind == RenderCommandKind::GlyphBatch
            ? (command.prepared ? static_cast<const PreparedGlyphs *>(command.prepared) : resources.text(command.resource))
            : nullptr;
        if ((path && !path->path->textures().empty()) || (!path && !glyphs)) return nullptr;
        GeometryKey key;
        key.generation = command.content_generation; key.kind = static_cast<uint32_t>(command.kind);
        key.width = pass_width; key.height = pass_height;
        const auto placement = kept_placement(command, offset);
        shift = placement.shift;
        const auto &local = placement.local;
        const std::array<float, 11> values{command.x, command.y, command.width, command.height, command.opacity,
            local[0], local[1], local[2], local[3], local[4], local[5]};
        for (std::size_t index = 0; index < values.size(); ++index) key.placement[index] = std::bit_cast<uint32_t>(values[index]);
        auto *entry = geometry.find(key);
        if (entry && !verify) return entry;
        if (!entry && !geometry.admit(key)) return nullptr;
        std::vector<GeometryMesh> meshes;
        state_->preparing = &meshes; state_->prepare_width = pass_width; state_->prepare_height = pass_height;
        state_->prepare_atlas = {};
        const bool made = path ? drawPath(*path->path, path->operation_index, local.data(), command.opacity) :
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
            draw.indices = reinterpret_cast<const uint32_t *>(geometry.data(mesh.indices));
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
        out.steps.clear();
        out.batches.clear();
        const int pass_width = pass.target_descriptor.width > 0 ? pass.target_descriptor.width :
            pass.target_descriptor.logical_width > 0 ? static_cast<int>(std::ceil(pass.target_descriptor.logical_width)) : width;
        const int pass_height = pass.target_descriptor.height > 0 ? pass.target_descriptor.height :
            pass.target_descriptor.logical_height > 0 ? static_cast<int>(std::ceil(pass.target_descriptor.logical_height)) : height;
        uint32_t command_index = 0;

        // Its item records: the last ones with the plan's edits applied when its items continue them, else made
        // afresh, keeping what was made for each run still in it. An inserted record is made below.
        {
            auto &records = out.records;
            const bool continues = pass.continues && pass.continues == out.revision && out.width == pass_width &&
                out.height == pass_height && out.atlas_epoch == state_->atlas_epoch;
            bool applied = continues;
            if (continues && !pass.edits.empty()) {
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
            } else
                for (std::size_t index = 0; index < records.size(); ++index)
                    if (!records[index].run) records[index].run = pass.items[index].run;
            out.revision = pass.revision;
            out.width = pass_width;
            out.height = pass_height;
            out.atlas_epoch = state_->atlas_epoch;
        }

        // The batch being gathered: the meshes joining it, with their vertices' place after its first's.
        bool gathering = false;
        DrawMesh head;
        auto &links = state_->batch_links;
        std::vector<uint64_t> &identities = state_->batch_identities;
        links.clear();
        auto &members = state_->batch_members;
        members.clear();
        // What a mesh's own draw would emit: its scissor, bindings, and uniforms with its shift written in.
        const auto emitted = [&](const DrawMesh &mesh, std::vector<uint8_t> &uniforms) {
            uniforms = geometry.block(mesh.vertex_block);
            if (mesh.placed && uniforms.size() >= 4 * sizeof(float))
                std::memcpy(uniforms.data() + 2 * sizeof(float), mesh.shift.data(), 2 * sizeof(float));
            const auto &fragment = geometry.block(mesh.fragment_block);
            uniforms.insert(uniforms.end(), fragment.begin(), fragment.end());
        };
        const auto close = [&]() {
            if (!gathering) return true;
            gathering = false;
            // Under verification each mesh of a batch must draw as its own draw would.
            if (verify && members.size() > 1) {
                std::vector<uint8_t> first, other;
                emitted(members.front(), first);
                for (const auto &member : members) {
                    emitted(member, other);
                    if (member.pipeline.id != head.pipeline.id || member.sampler.id != head.sampler.id ||
                        member.image.id != head.image.id || member.vertex_page != head.vertex_page ||
                        member.stride != head.stride || member.scissor != head.scissor || other != first)
                        return fail(*state_, "a batch joins meshes that draw differently");
                }
            }
            members.clear();
            Batch batch;
            batch.head = head;
            if (links.size() == 1) {
                batch.count = links.front().count;
            } else {
                identities.clear();
                uint64_t hash = UINT64_C(1469598103934665603);
                uint64_t total = 0;
                for (const auto &link : links) {
                    identities.push_back(link.identity);
                    hash = (hash ^ link.identity) * UINT64_C(1099511628211);
                    total += link.count;
                }
                if (total > UINT32_MAX / sizeof(uint32_t)) return fail(*state_, "UI mesh batch exceeds the GPU address range");
                batch.count = static_cast<uint32_t>(total);
                auto &built = state_->batch_indices;
                const auto build = [&] {
                    built.resize(total);
                    uint32_t *at = built.data();
                    for (const auto &link : links)
                        for (uint32_t index = 0; index < link.count; ++index) *at++ = link.indices[index] + link.base;
                };
                auto found = state_->kept_batches.find(hash);
                const bool seen = found != state_->kept_batches.end() && found->second.meshes == identities;
                if (seen && found->second.stored) {
                    if (verify) {
                        build();
                        if (std::memcmp(geometry.data(found->second.range), built.data(), total * sizeof(uint32_t)))
                            return fail(*state_, "kept batch indices differ from the batch built afresh");
                    }
                } else {
                    build();
                    RetainedGeometry::Range range{};
                    if (seen && geometry.keep_indices(built.data(), batch.count, range)) {
                        found->second.range = range;
                        found->second.stored = true;
                    } else {
                        // Seen first now, or no room: streamed this frame, kept if drawn again the next.
                        if (found != state_->kept_batches.end() && !seen) {
                            if (found->second.stored) geometry.release(found->second.range);
                            found->second = {identities, {}, false, 0};
                        } else if (found == state_->kept_batches.end())
                            found = state_->kept_batches.emplace(hash, KeptBatch{identities, {}, false, 0}).first;
                        batch.streamed = built;
                    }
                }
                found->second.used = frame;
                if (found->second.stored) {
                    batch.head.index_page = found->second.range.page;
                    batch.head.index_offset = found->second.range.offset;
                }
            }
            links.clear();
            out.steps.push_back({static_cast<uint32_t>(out.batches.size())});
            out.batches.push_back(std::move(batch));
            return true;
        };
        const auto add = [&](const DrawMesh &mesh) {
            const bool joins = gathering && batching && mesh.pipeline.id == head.pipeline.id &&
                mesh.sampler.id == head.sampler.id && mesh.image.id == head.image.id &&
                mesh.vertex_page == head.vertex_page && mesh.stride == head.stride && mesh.stride &&
                mesh.vertex_offset >= head.vertex_offset && (mesh.vertex_offset - head.vertex_offset) % mesh.stride == 0 &&
                mesh.vertex_block == head.vertex_block && mesh.fragment_block == head.fragment_block &&
                mesh.placed == head.placed && (!mesh.placed || mesh.shift == head.shift) && mesh.scissor == head.scissor;
            if (!joins) {
                if (!close()) return false;
                gathering = true;
                head = mesh;
            }
            links.push_back({mesh.identity, mesh.stride ? (mesh.vertex_offset - head.vertex_offset) / mesh.stride : 0,
                             mesh.count, mesh.indices});
            if (verify) members.push_back(mesh);
            return true;
        };
        const auto direct = [&](const RenderCommand &command, const std::array<float, 2> &offset, uint32_t at) {
            if (!close()) return false;
            out.steps.push_back({UINT32_MAX, &command, offset, at});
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
                if (!add(mesh)) return false;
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
                for (const auto &mesh : kept.meshes) {
                    if (mesh.generic >= 0) {
                        if (!direct(run->commands[mesh.generic], offset, first + mesh.generic)) return false;
                        continue;
                    }
                    DrawMesh placed = mesh;
                    placed.shift = {whole[0] + mesh.shift[0], whole[1] + mesh.shift[1]};
                    if (!add(placed)) return false;
                }
                command_index = first + static_cast<uint32_t>(run->commands.size());
                return true;
            };
            const bool current =
                record.valid && std::bit_cast<uint64_t>(record.within) == std::bit_cast<uint64_t>(within);
            if (current && !verify) {
                for (const auto &mesh : record.meshes) geometry.hits += mesh.generic < 0;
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
                    if (command.retained_node_id && command.content_generation &&
                        (command.kind == RenderCommandKind::Path || command.kind == RenderCommandKind::StrokePath ||
                         command.kind == RenderCommandKind::GlyphBatch))
                        keepable = false;
                }
                kept.entries.push_back(entry);
                kept.serials.push_back(entry ? entry->serial : 0);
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
        if (!add_commands(pass.commands)) return false;
        for (std::size_t index = 0; index < pass.items.size(); ++index) {
            const auto &item = pass.items[index];
            if (!(item.run ? add_run(item.run, out.records[index].kept) : add_commands(item.commands))) return false;
        }
        if (!close()) return false;
        out.prepared = true;
    }
    // A batch not drawn this frame gives back its kept indices.
    std::erase_if(state_->kept_batches, [&](auto &kept) {
        if (kept.second.used == frame) return false;
        if (kept.second.stored) geometry.release(kept.second.range);
        return true;
    });
    if (!geometry.upload(state_->renderer)) {
        state_->resource_limited = geometry.last_result == NKGPU_ERROR_OUT_OF_MEMORY;
        for (auto &pass : state_->prepared_passes) pass.prepared = false;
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
    for (const auto &step : prepared.steps) {
        if (step.batch == UINT32_MAX) {
            if (!draw(*step.command, step.offset, step.command_index)) return false;
            continue;
        }
        if (!draw_batch(*state_, prepared.batches[step.batch])) return false;
    }
    return true;
}

std::array<uint64_t, 3> UiRendererImpl::geometryCacheStats() const {
    return state_->geometry ? std::array<uint64_t, 3>{state_->geometry->hits, state_->geometry->misses,
                                                     state_->geometry->size_bytes()} : std::array<uint64_t, 3>{};
}

} // namespace nkui
