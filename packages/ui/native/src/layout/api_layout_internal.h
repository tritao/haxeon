// State and handle-table helpers private to the retained layout-session bridge (api_layout_*.cpp).
#pragma once

#include "nativekit_canvas_ext.h"
#include "nativekit_ui_layout.h"

#include "layout/flat_id_map.h"
#include "layout/layout_render_compiler.h"
#include "layout/paint_scene.h"

#include <array>
#include <memory>
#include <mutex>
#include <string>
#include <unordered_map>
#include <utility>
#include <vector>

namespace nkcanvas_api {

struct LayoutSessionState : std::enable_shared_from_this<LayoutSessionState> {
    std::mutex mutex;
    std::unique_ptr<nkcanvas::PaintScene> scene;
    nkcanvas::LayoutRenderCompiler compiler;
    nkcanvas::LayoutRenderFrame frame;
    struct RetainedNode {
        nkcanvas::LayoutNode *value = nullptr;
        RetainedNode *parent = nullptr;
        uint64_t visit = 0;
        uint64_t removed = 0;
        uint64_t updated = 0;
        uint64_t added_epoch = 0;
        uint64_t children_epoch = 0;
        uint64_t placed_epoch = 0;
        uint64_t verified_epoch = 0;
        uint32_t placed_parent = 0;
        RetainedNode *placed_parent_node = nullptr;
        std::vector<RetainedNode *> children;
    };
    struct NodeChunk {
        std::array<nkcanvas::LayoutNode, 128> values;
        std::array<RetainedNode, 128> nodes;
    };
    std::vector<std::unique_ptr<NodeChunk>> node_chunks;
    std::vector<RetainedNode *> free_nodes;
    RetainedNode *acquire_node(nkcanvas::LayoutNode &&value) {
        if (free_nodes.empty()) {
            auto chunk = std::make_unique<NodeChunk>();
            for (std::size_t index = chunk->nodes.size(); index > 0; --index) {
                chunk->nodes[index - 1].value = &chunk->values[index - 1];
                free_nodes.push_back(&chunk->nodes[index - 1]);
            }
            node_chunks.push_back(std::move(chunk));
        }
        auto *node = free_nodes.back(); free_nodes.pop_back();
        *node->value = std::move(value);
        node->parent = nullptr;
        node->visit = 0;
        node->removed = 0;
        node->updated = 0;
        node->added_epoch = 0;
        node->children_epoch = 0;
        node->placed_epoch = 0;
        node->verified_epoch = 0;
        node->placed_parent = 0;
        node->placed_parent_node = nullptr;
        node->children.clear();
        return node;
    }
    void release_node(RetainedNode *node) {
        if (node->value->text.capacity() > 256)
            std::string{}.swap(node->value->text);
        else
            node->value->text.clear();
        node->children.clear();
        free_nodes.push_back(node);
    }
    nkcanvas::FlatIdMap<RetainedNode *> node_storage;
    RetainedNode *root = nullptr;
    /* The nodes in tree order with their parents' positions, made when something reads them (a full submit, a rebuild
       of the paint scene, verification): a patch changes only the child lists it carries. */
    std::vector<const nkcanvas::LayoutNode *> ordered_nodes;
    std::vector<RetainedNode *> ordered_slots;
    std::vector<int32_t> ordered_parents;
    bool ordered_current = true;
    void ensure_order() {
        if (ordered_current) return;
        ordered_nodes.clear();
        ordered_slots.clear();
        ordered_parents.clear();
        std::vector<std::pair<RetainedNode *, int32_t>> stack;
        if (root) stack.push_back({root, -1});
        while (!stack.empty()) {
            const auto [slot, parent] = stack.back();
            stack.pop_back();
            const auto index = static_cast<int32_t>(ordered_nodes.size());
            slot->value->parent = parent;
            ordered_nodes.push_back(slot->value);
            ordered_slots.push_back(slot);
            ordered_parents.push_back(parent);
            for (auto child = slot->children.rbegin(); child != slot->children.rend(); ++child)
                stack.push_back({*child, index});
        }
        ordered_current = true;
    }
    std::vector<const nkcanvas::LayoutNode *> pending_nodes;
    std::vector<RetainedNode *> pending_slots;
    std::vector<int32_t> pending_parents;
    /* Patch validation/publish scratch buffers kept across commits to avoid per-frame hash-node allocations. */
    struct ParentRange {
        RetainedNode *owner = nullptr;
        std::size_t offset = 0;
        std::size_t count = 0;
    };
    std::vector<RetainedNode *> scratch_update_slots;
    std::vector<RetainedNode *> scratch_added_nodes;
    std::vector<RetainedNode *> scratch_placed;
    std::vector<RetainedNode *> scratch_child_slots;
    std::vector<ParentRange> scratch_parent_ranges;
    std::vector<RetainedNode *> scratch_removed;
    std::vector<const nkcanvas::LayoutNode *> scratch_set;
    uint64_t visit_epoch = 0;
    /* The scene store the framework writes its records into (nkui_layout_session_scene): a header, then records, words,
       text and run tables at the offsets it gives. Native owns it so that every target addresses it the same way; the capacities
       kept here, not the header's copies, bound what a commit reads. */
    struct SceneStore {
        std::unique_ptr<uint32_t[]> memory;
        std::size_t words = 0;
        uint32_t node_capacity = 0, nodes_offset = 0;
        uint32_t word_capacity = 0, words_offset = 0;
        uint32_t text_capacity = 0, text_offset = 0;
        uint32_t run_capacity = 0, runs_offset = 0;
    } scene_store;
    std::vector<nkcanvas::LayoutNode> parsed_updates;
    nkcanvas::LayoutInputChanges input_changes;
    std::unordered_map<uint32_t, nkcanvas_display_list> custom_paints;
    std::unordered_map<uint32_t, nkcanvas_display_list> custom_paint_composites;
    std::unordered_map<uint32_t, nkui_layout_cache_policy> cache_policies;
    struct CustomPlanCacheEntry {
        uint32_t list_handle = 0;
        uint64_t list_revision = 0;
        nkcanvas::ResourceId compile_target{};
        nkcanvas::RenderPlan plan;
    };
    std::unordered_map<uint32_t, CustomPlanCacheEntry> custom_plan_cache;
    bool fonts_configured = false;
    bool submitted = false;
    /* Counts the layout results this session has published; a render plan made from one stays valid until it changes. */
    uint64_t render_epoch = 1;

    /* What a sealed frame read from a mutable resource when it was built: the resource and its state then. */
    struct PlanDependency {
        nkcanvas_resource handle{};
        std::array<uint64_t, 6> state{};
    };
    /* The last sealed frame, kept so a frame whose inputs did not change submits it again instead of compiling the
       plan and publishing its glyphs a second time. */
    struct ReusablePlan {
        bool valid = false;
        /* Set once two builds in a row saw the same inputs, so one-frame promotions such as row textures have settled. */
        bool settled = false;
        bool borrowed = false;
        uint64_t epoch = 0;
        uint64_t frame_key = 0;
        uint64_t lists_key = 0;
        std::shared_ptr<const nkcanvas::SealedRenderPlan> plan;
        std::vector<nkcanvas::TextEngine *> text_engines;
        std::vector<std::shared_ptr<nkcanvas::TextEngine>> text_engine_owners;
        std::vector<PlanDependency> dependencies;
        uint64_t render_plan_commands = 0;
        uint64_t custom_paint_bytes = 0;
        uint64_t session_atlas_key = 0;
        uint64_t session_layout_generation = 0;
        uint64_t session_font_generation = 0;
    } reusable_plan;
    /* The frame the last submit was made for: the window clips to it, so it is an input beside the records. */
    float snapshot_width = -1.0f;
    float snapshot_height = -1.0f;
    nkui_layout_session_stats stats{};
};

struct LayoutSessionSlot {
    std::shared_ptr<LayoutSessionState> session;
    uint16_t generation = 1;
};

extern std::mutex layout_sessions_mutex;
extern std::vector<LayoutSessionSlot> &layout_sessions;

inline LayoutSessionState *resolve(nkui_layout_session handle) {
    const uint16_t slot = static_cast<uint16_t>(handle.id);
    const uint16_t generation = static_cast<uint16_t>(handle.id >> 16);
    if (!slot || slot > layout_sessions.size())
        return nullptr;
    auto &entry = layout_sessions[slot - 1];
    return entry.session && entry.generation == generation ? entry.session.get() : nullptr;
}

} // namespace nkcanvas_api
