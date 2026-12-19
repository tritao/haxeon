#include "layout/paint_scene.h"

#include <algorithm>
#include <cmath>
#include <iterator>
#include <limits>
#include <string>
#include <unordered_set>

namespace nkcanvas {
namespace {

// Layouts kept besides the painted ones: room for the texts of the pages a user moves between, so coming back to one
// shapes nothing again.
constexpr std::size_t kKeptTextLayouts = 512;
// A submit that removes more than this many entries from paint order compacts once in O(N) instead of erasing one by one.
constexpr std::size_t kLinearCompactLeaving = 2;

void sort_paint_entries(std::vector<PaintEntry> &values, bool (*less)(const PaintEntry &, const PaintEntry &)) {
    const std::size_t n = values.size();
    if (n < 2) return;
    auto sift = [&](std::size_t root, std::size_t end) {
        while (root * 2 + 1 < end) {
            std::size_t child = root * 2 + 1;
            if (child + 1 < end && less(values[child], values[child + 1])) ++child;
            if (!less(values[root], values[child])) return;
            std::swap(values[root], values[child]);
            root = child;
        }
    };
    for (std::size_t i = n / 2; i > 0; --i) sift(i - 1, n);
    for (std::size_t end = n - 1; end > 0; --end) {
        std::swap(values[0], values[end]);
        sift(0, end);
    }
}

TextLayoutOptions text_options(const LayoutNode &node) {
    TextLayoutOptions options;
    options.font_size = node.text_style.font_size;
    options.letter_spacing = node.text_style.letter_spacing;
    options.font_weight = node.text_style.font_weight;
    options.font_style = node.text_style.font_style;
    options.line_height = node.paragraph_style.line_height;
    options.tab_width = node.paragraph_style.tab_width;
    options.family = node.text_style.family;
    options.wrap = node.paragraph_style.wrap;
    options.alignment = node.paragraph_style.alignment;
    options.direction = node.paragraph_style.direction;
    return options;
}

LayoutTransform compose(const LayoutTransform &outer, const LayoutTransform &inner) {
    return {outer.a * inner.a + outer.c * inner.b,
            outer.b * inner.a + outer.d * inner.b,
            outer.a * inner.c + outer.c * inner.d,
            outer.b * inner.c + outer.d * inner.d,
            outer.a * inner.tx + outer.c * inner.ty + outer.tx,
            outer.b * inner.tx + outer.d * inner.ty + outer.ty};
}

LayoutRect transform_bounds(LayoutRect rect, const LayoutTransform &transform) {
    const auto x = [&](float px, float py) { return transform.a * px + transform.c * py + transform.tx; };
    const auto y = [&](float px, float py) { return transform.b * px + transform.d * py + transform.ty; };
    const float x0 = x(rect.x, rect.y), x1 = x(rect.x + rect.width, rect.y);
    const float x2 = x(rect.x, rect.y + rect.height), x3 = x(rect.x + rect.width, rect.y + rect.height);
    const float y0 = y(rect.x, rect.y), y1 = y(rect.x + rect.width, rect.y);
    const float y2 = y(rect.x, rect.y + rect.height), y3 = y(rect.x + rect.width, rect.y + rect.height);
    const float left = std::min({x0, x1, x2, x3});
    const float top = std::min({y0, y1, y2, y3});
    return {left, top, std::max({x0, x1, x2, x3}) - left, std::max({y0, y1, y2, y3}) - top};
}

bool finite_transform(const LayoutTransform &transform) {
    return std::isfinite(transform.a) && std::isfinite(transform.b) && std::isfinite(transform.c) &&
           std::isfinite(transform.d) && std::isfinite(transform.tx) && std::isfinite(transform.ty);
}

bool before(const PaintEntry &left, const PaintEntry &right) {
    return left.rank < right.rank || (left.rank == right.rank && left.key < right.key);
}

bool fail(LayoutError *error, std::size_t index, const char *message) {
    if (error) *error = {index, message};
    return false;
}

} // namespace

PaintScene::PaintScene(std::shared_ptr<FontCollection> fonts)
    : text_(fonts ? std::move(fonts) : std::make_shared<FontCollection>(), TextLayoutMutability::Immutable) {}

const PaintNode *PaintScene::find(uint32_t id) const {
    const auto found = nodes_.find(id);
    return found == nodes_.end() ? nullptr : found->second;
}

PaintNode *PaintScene::acquire(uint32_t id) {
    PaintNode *node;
    if (free_.empty()) {
        pool_.push_back(std::make_unique<PaintNode>());
        node = pool_.back().get();
    } else {
        node = free_.back();
        free_.pop_back();
    }
    *node = {};
    if (free_slots_.empty()) node->slot = next_slot_++;
    else {
        node->slot = free_slots_.back();
        free_slots_.pop_back();
    }
    nodes_.emplace(id, node);
    return node;
}

void PaintScene::release(PaintNode *node) {
    if (node->text) text_.release_layout(node->text->id);
    unretained_ -= node->unretained;
    node->unretained = false;
    unlink(*node);
    // What still names it is removed with it or set again in the same submit, as references point up the tree.
    for (auto *dependent : node->anchored) dependent->anchor = nullptr;
    for (auto *dependent : node->clipped) dependent->clip_source = nullptr;
    node->anchored.clear();
    node->clipped.clear();
    if (node->anchors_at >= 0) {
        anchors_[node->anchors_at] = anchors_.back();
        anchors_[node->anchors_at]->anchors_at = node->anchors_at;
        anchors_.pop_back();
    }

    free_slots_.push_back(node->slot);
    released_slots_.push_back(node->slot);
    *node = {};
    free_.push_back(node);
}

bool PaintScene::resolve_references(PaintNode &node, LayoutError *error, std::size_t index) {
    const auto &paint = node.record->paint;
    const PaintNode *anchor = nullptr, *clip_source = nullptr;
    const auto reference = [&](uint32_t id, const PaintNode *&out) {
        out = nullptr;
        if (!id) return true;
        const auto found = nodes_.find(id);
        if (found == nodes_.end() || found->second == &node) return false;
        out = found->second;
        return true;
    };
    if (!reference(paint.anchor, anchor) || !reference(paint.clip_source, clip_source))
        return fail(error, index, "a layout node names an anchor or clip source that is not in the tree");
    if (anchor != node.anchor || clip_source != node.clip_source) {
        unlink(node);
        link(node, anchor, clip_source);
    }
    return true;
}

/* Takes `node` out of its anchor's and its clip source's lists of the nodes that name them. */
void PaintScene::unlink(PaintNode &node) {
    const auto drop = [](std::vector<PaintNode *> &list, uint32_t at, uint32_t PaintNode::*where) {
        list[at] = list.back();
        list[at]->*where = at;
        list.pop_back();
    };
    if (auto *anchor = const_cast<PaintNode *>(node.anchor)) {
        drop(anchor->anchored, node.anchored_at, &PaintNode::anchored_at);
        if (anchor->anchored.empty() && anchor->anchors_at >= 0) {
            anchors_[anchor->anchors_at] = anchors_.back();
            anchors_[anchor->anchors_at]->anchors_at = anchor->anchors_at;
            anchors_.pop_back();
            anchor->anchors_at = -1;
        }
    }
    if (auto *source = const_cast<PaintNode *>(node.clip_source))
        drop(source->clipped, node.clipped_at, &PaintNode::clipped_at);
    node.anchor = nullptr;
    node.clip_source = nullptr;
}

void PaintScene::link(PaintNode &node, const PaintNode *anchor, const PaintNode *clip_source) {
    node.anchor = anchor;
    node.clip_source = clip_source;
    if (auto *mutable_anchor = const_cast<PaintNode *>(anchor)) {
        node.anchored_at = static_cast<uint32_t>(mutable_anchor->anchored.size());
        mutable_anchor->anchored.push_back(&node);
        if (mutable_anchor->anchors_at < 0) {
            mutable_anchor->anchors_at = static_cast<int32_t>(anchors_.size());
            anchors_.push_back(mutable_anchor);
        }
    }
    if (auto *mutable_source = const_cast<PaintNode *>(clip_source)) {
        node.clipped_at = static_cast<uint32_t>(mutable_source->clipped.size());
        mutable_source->clipped.push_back(&node);
    }
}

std::vector<PaintNode *> PaintScene::take_set() {
    // A node released since is no longer pending, and a node taken twice is taken once.
    std::vector<PaintNode *> set;
    set.reserve(set_since_.size());
    for (auto *node : set_since_)
        if (node->pending) {
            node->pending = false;
            set.push_back(node);
        }
    set_since_.clear();
    return set;
}

bool PaintScene::shape(PaintNode &node) {
    const LayoutNode &record = *node.record;
    const float width = record.placement.text_width;
    if (record.visual_kind != LayoutVisualKind::Text || record.text.empty() || !(width > 0.0f)) {
        if (node.text) text_.release_layout(node.text->id);
        node.text.reset();
        return true;
    }
    const TextLayoutOptions options = text_options(record);
    if (node.text && node.shaped_fonts == fonts_ && node.shaped_width == width && node.shaped_options == options &&
        node.shaped_runs == record.shaping_runs && node.text->text == record.text) {
        // Colour, paint runs and decoration are not shaped; they come from the record as it is now.
        node.text->text_style = record.text_style;
        node.text->paragraph_style = record.paragraph_style;
        return true;
    }
    TextLayoutResult shaped;
    if (!text_.layout_utf8(record.text.c_str(), width, options, record.shaping_runs, &shaped) || shaped.id == 0)
        return false;
    LayoutTextLayout layout;
    layout.id = shaped.id;
    layout.node_id = record.id;
    layout.text = record.text;
    layout.width = width;
    layout.height = shaped.bounds.height;
    const TextCaret first_caret = text_.caret({0, 0});
    layout.first_line_baseline = first_caret.y;
    layout.has_baseline = std::isfinite(first_caret.y);
    layout.text_style = record.text_style;
    layout.paragraph_style = record.paragraph_style;
    layout.lines.reserve(shaped.lines.size());
    for (const TextLayoutLine &line : shaped.lines) {
        if (line.text_offset > record.text.size() || line.text_length > record.text.size() - line.text_offset)
            return false;
        layout.lines.push_back(
            {line.text_offset, line.text_length, {line.bounds.x, line.bounds.y, line.bounds.width, line.bounds.height}});
    }
    // The node holds its layout, so the text engine keeps it while the node shows it.
    text_.retain_layout(layout.id);
    if (node.text) text_.release_layout(node.text->id);
    node.text = std::move(layout);
    node.shaped_width = width;
    node.shaped_options = options;
    node.shaped_runs = record.shaping_runs;
    node.shaped_fonts = fonts_;
    return true;
}

bool PaintScene::reorder(const std::vector<PaintNode *> &moved, bool all) {
    if (all) {
        order_.clear();
        order_.reserve(nodes_.size());
        const auto append = [&](PaintNode *node) {
            node->rank = node->record->paint.rank;
            node->key = node->record->paint.key;
            node->ordered = true;
            order_.push_back({node->rank, node->key, node});
        };
        // A complete submission often already follows paint order. Keep that order instead
        // of losing it to hash iteration. Stacking contexts can still reorder siblings.
        if (touched_.size() == nodes_.size()) {
            for (PaintNode *node : touched_) append(node);
        } else {
            for (const auto &entry : nodes_) append(entry.second);
        }
        if (!std::is_sorted(order_.begin(), order_.end(), before))
            sort_paint_entries(order_, before);
        for (std::size_t index = 1; index < order_.size(); ++index)
            if (!before(order_[index - 1], order_[index])) return false;
        return true;
    }
    if (moved.size() > 8) {
        // O(N + K log K) sorted merge when a patch adds/moves a batch of nodes (e.g. virtual-list rows).
        incoming_.clear();
        incoming_.reserve(moved.size());
        for (PaintNode *node : moved) {
            node->rank = node->record->paint.rank;
            node->key = node->record->paint.key;
            node->ordered = true;
            incoming_.push_back({node->rank, node->key, node});
        }
        if (!std::is_sorted(incoming_.begin(), incoming_.end(), before))
            sort_paint_entries(incoming_, before);
        merged_.clear();
        merged_.reserve(order_.size() + incoming_.size());
        std::merge(order_.begin(), order_.end(), incoming_.begin(), incoming_.end(), std::back_inserter(merged_), before);
        for (std::size_t index = 1; index < merged_.size(); ++index)
            if (!before(merged_[index - 1], merged_[index])) return false;
        order_.swap(merged_);
        return true;
    }
    for (PaintNode *node : moved) {
        const PaintEntry entry{node->record->paint.rank, node->record->paint.key, node};
        const auto at = order_.insert(std::lower_bound(order_.begin(), order_.end(), entry, before), entry);
        if ((at + 1 != order_.end() && !before(entry, *(at + 1))) || (at != order_.begin() && !before(*(at - 1), entry)))
            return false;
        node->rank = entry.rank;
        node->key = entry.key;
        node->ordered = true;
    }
    return true;
}

bool PaintScene::update(const LayoutNodeView &nodes, const std::vector<const LayoutNode *> &set,
                        const std::vector<uint32_t> &removed,
                        const LayoutChildLists &children, bool full, float width,
                        float height, LayoutError *error) {
    if (error) *error = {};
    if (!valid() || (full && nodes.empty()) || !std::isfinite(width) || !std::isfinite(height) || width <= 0.0f ||
        height <= 0.0f)
        return fail(error, 0, "invalid layout input");
    width_ = width;
    height_ = height;
    ++epoch_;
    if (broken_) {
        if (!full) return fail(error, 0, "the paint scene must be rebuilt from every record first");
        return rebuild(nodes, error);
    }
    broken_ = true;

    // A full submit carries every node: those it does not carry are gone.
    std::vector<uint32_t> gone;
    const std::vector<uint32_t> *removals = &removed;
    if (full) {
        if (nodes.size() != set.size()) return fail(error, 0, "a full submit sets every node");
        for (const LayoutNode *record : set) {
            if (const auto found = nodes_.find(record->id); found != nodes_.end())
                found->second->kept_epoch = epoch_;
        }
        for (const auto &[id, node] : nodes_) {
            if (node->kept_epoch != epoch_) gone.push_back(id);
        }
        removals = &gone;
        // Every parent index is new: the tree is checked whole, as the patch path checks the nodes it reaches.
        std::size_t roots = 0;
        for (std::size_t index = 0; index < nodes.size(); ++index) {
            const auto parent = nodes[index].parent;
            if (parent < 0) ++roots;
            else if (static_cast<std::size_t>(parent) >= nodes.size())
                return fail(error, index, "layout node parent is out of range");
        }
        if (roots != 1) return fail(error, 0, "layout tree must have exactly one root");
        std::vector<uint8_t> state(nodes.size(), 0);
        std::vector<std::size_t> path;
        for (std::size_t start = 0; start < nodes.size(); ++start) {
            std::size_t index = start;
            path.clear();
            while (state[index] == 0) {
                state[index] = 1;
                path.push_back(index);
                const auto parent = nodes[index].parent;
                if (parent < 0) break;
                index = static_cast<std::size_t>(parent);
            }
            if (state[index] == 1 && nodes[index].parent >= 0)
                return fail(error, index, "layout tree contains a cycle or disconnected node");
            for (const auto visited : path) state[visited] = 2;
        }
    }

    released_.clear();
    for (const uint32_t id : *removals) {
        const auto found = nodes_.find(id);
        if (found == nodes_.end()) return fail(error, 0, "a removed layout node is not in the tree");
        released_.push_back(found->second);
        nodes_.erase(found);
    }

    touched_.clear();
    for (std::size_t index = 0; index < set.size(); ++index) {
        const LayoutNode *record = set[index];
        if (!record->id) return fail(error, index, "layout node IDs must be unique and non-zero");
        auto found = nodes_.find(record->id);
        PaintNode *node;
        if (found == nodes_.end()) node = acquire(record->id);
        else node = found->second;
        node->record = record;
        node->revision = ++revision_;
        const bool unretained = !record->content_revision || !record->geometry_revision || !record->composite_revision;
        unretained_ += unretained;
        unretained_ -= node->unretained;
        node->unretained = unretained;
        touched_.push_back(node);
        if (!node->pending) {
            node->pending = true;
            set_since_.push_back(node);
        }
        if (record->style.overlay && record->style.positioning != LayoutPositioning::Absolute)
            return fail(error, index, "layout overlays require absolute positioning");
        const auto &placed = record->paint.placed;
        const float determinant = placed.a * placed.d - placed.b * placed.c;
        if (!finite_transform(placed) || !std::isfinite(determinant) || std::abs(determinant) < 0.000001f)
            return fail(error, index, "layout transform is not finite and invertible");
    }
    for (std::size_t index = 0; index < touched_.size(); ++index) {
        PaintNode &node = *touched_[index];
        if (!resolve_references(node, error, index)) return false;
        // A full submit's parents are positions in it; a patch places its nodes by the child lists it carries.
        if (!full) continue;
        const auto parent = node.record->parent;
        node.parent = nullptr;
        if (parent >= 0) {
            if (static_cast<std::size_t>(parent) >= nodes.size())
                return fail(error, index, "layout node parent is out of range");
            node.parent = find(nodes[static_cast<std::size_t>(parent)].id);
            if (!node.parent) return fail(error, index, "layout node parent is not in the tree");
        }
    }
    // A node moved under another parent is in that parent's new child list, whether or not its record was set.
    if (!full)
        for (const auto &range : children.ranges) {
            const PaintNode *parent = range.parent ? find(range.parent) : nullptr;
            if (range.parent && !parent) return fail(error, 0, "a child list names a parent that is not in the tree");
            const uint32_t end = range.offset + range.count;
            for (uint32_t i = range.offset; i < end; ++i) {
                const auto found = nodes_.find(children.ids[i]);
                if (found == nodes_.end()) return fail(error, 0, "a child list names a node that is not in the tree");
                found->second->parent = parent;
            }
        }
    for (std::size_t index = 0; index < touched_.size(); ++index) {
        const PaintNode &node = *touched_[index];
        const auto &style = node.record->style;
        if (!(style.clip_horizontal || style.clip_vertical)) continue;
        const LayoutTransform transform = world(node);
        if (std::abs(transform.b) > 0.00001f || std::abs(transform.c) > 0.00001f)
            return fail(error, index, "rotated or skewed clipping is not supported");
    }

    // Paint order: the entries of the nodes that left or moved come out, theirs go back in where they now stand.
    moved_.clear();
    leaving_.clear();
    for (PaintNode *node : released_)
        if (node->ordered) leaving_.push_back(node);
    for (PaintNode *node : touched_) {
        if (!node->ordered) moved_.push_back(node);
        else if (node->rank != node->record->paint.rank || node->key != node->record->paint.key) {
            leaving_.push_back(node);
            moved_.push_back(node);
        }
    }
    const bool all = full;
    if (!all && !leaving_.empty()) {
        if (leaving_.size() <= kLinearCompactLeaving) {
            for (const PaintNode *node : leaving_) {
                const PaintEntry entry{node->rank, node->key, nullptr};
                auto at = std::lower_bound(order_.begin(), order_.end(), entry, before);
                while (at != order_.end() && at->node != node && !before(entry, *at)) ++at;
                if (at == order_.end() || at->node != node) return fail(error, 0, "the paint order lost a node");
                order_.erase(at);
            }
        } else {
            // Compact in one sequential O(N) pass without hash-map iteration.
            for (PaintNode *node : leaving_) node->ordered = false;
            std::size_t write = 0;
            for (std::size_t read = 0; read < order_.size(); ++read)
                if (order_[read].node->ordered) order_[write++] = order_[read];
            if (order_.size() - write != leaving_.size()) return fail(error, 0, "the paint order lost a node");
            order_.resize(write);
        }
    }
    for (PaintNode *node : released_) release(node);
    if (!reorder(moved_, all)) return fail(error, 0, "two layout nodes share a paint position");

    // Text, shaped for the records set; every text again when the fonts changed.
    const uint64_t fonts = text_.font_collection_generation();
    if (fonts != fonts_) {
        fonts_ = fonts;
        for (const auto &[id, node] : nodes_) {
            (void)id;
            if (!shape(*node)) return fail(error, 0, "text could not be shaped at its width");
        }
    } else
        for (std::size_t index = 0; index < touched_.size(); ++index)
            if (!shape(*touched_[index])) return fail(error, index, "text could not be shaped at its width");
    // Layouts no node holds any more wait, most recently used last, for a page coming back.
    text_.trim_layout_cache(kKeptTextLayouts);
    broken_ = false;
    return true;
}

bool PaintScene::rebuild(const LayoutNodeView &nodes, LayoutError *error) {
    set_since_.clear();
    for (const auto &[id, node] : nodes_) {
        (void)id;
        node->anchored.clear();
        node->clipped.clear();
        node->anchor = nullptr;
        node->clip_source = nullptr;
        node->anchors_at = -1;
        release(node);
    }
    anchors_.clear();
    nodes_.clear();
    order_.clear();
    broken_ = false;
    std::vector<const LayoutNode *> all;
    all.reserve(nodes.size());
    for (const LayoutNode &node : nodes) all.push_back(&node);
    return update(nodes, all, {}, {}, true, width_, height_, error);
}

bool PaintScene::ensure(const LayoutNodeView &nodes, float width, float height) {
    if (!broken_) return true;
    width_ = width;
    height_ = height;
    ++epoch_;
    return rebuild(nodes, nullptr);
}

LayoutTransform PaintScene::world(const PaintNode &node) const {
    if (node.world_epoch == epoch_) return node.world;
    const auto &placed = node.record->paint.placed;
    node.world = node.anchor ? compose(world(*node.anchor), placed) : placed;
    node.world_epoch = epoch_;
    return node.world;
}

LayoutRect PaintScene::world_bounds(const PaintNode &node) const {
    return transform_bounds(node.record->placement.bounds, world(node));
}

LayoutRect PaintScene::clip(const PaintNode &node) const {
    if (node.clip_epoch == epoch_) return node.clip;
    node.clip = clip_of_source(node);
    node.clip_epoch = epoch_;
    return node.clip;
}

LayoutRect PaintScene::clip_of_source(const PaintNode &node) const {
    LayoutRect clip{0.0f, 0.0f, width_, height_};
    const PaintNode *source = node.clip_source;
    if (!source) return clip;
    clip = this->clip(*source);
    const auto &style = source->record->style;
    const bool both = node.record->paint.clipped_to_source;
    const LayoutRect bounds = world_bounds(*source);
    if (both || style.clip_horizontal) {
        const float left = std::max(clip.x, bounds.x);
        const float right = std::min(clip.x + clip.width, bounds.x + bounds.width);
        clip.x = left;
        clip.width = std::max(0.0f, right - left);
    }
    if (both || style.clip_vertical) {
        const float top = std::max(clip.y, bounds.y);
        const float bottom = std::min(clip.y + clip.height, bounds.y + bounds.height);
        clip.y = top;
        clip.height = std::max(0.0f, bottom - top);
    }
    return clip;
}

std::optional<LayoutRect> PaintScene::clip_within(const PaintNode &node, const PaintNode &root,
                                                  const LayoutRect &extent) const {
    const PaintNode *source = node.clip_source;
    if (!source || !within(*source, root)) return std::nullopt;
    LayoutRect clip = clip_within(*source, root, extent).value_or(extent);
    const auto &style = source->record->style;
    const bool both = node.record->paint.clipped_to_source;
    const LayoutRect bounds = world_bounds(*source);
    if (both || style.clip_horizontal) {
        const float left = std::max(clip.x, bounds.x);
        const float right = std::min(clip.x + clip.width, bounds.x + bounds.width);
        clip.x = left;
        clip.width = std::max(0.0f, right - left);
    }
    if (both || style.clip_vertical) {
        const float top = std::max(clip.y, bounds.y);
        const float bottom = std::min(clip.y + clip.height, bounds.y + bounds.height);
        clip.y = top;
        clip.height = std::max(0.0f, bottom - top);
    }
    return clip;
}

bool PaintScene::within(const PaintNode &node, const PaintNode &root) const {
    for (const PaintNode *at = &node; at; at = at->parent)
        if (at == &root) return true;
    return false;
}

const char *PaintScene::difference(const LayoutNodeView &nodes) const {
    static thread_local std::string message;
    const auto describe = [&](const char *what, uint32_t id) {
        message = std::string(what) + " of node " + std::to_string(id);
        return message.c_str();
    };
    if (broken_) return "the scene was left by a failed update";
    if (nodes.size() != nodes_.size() || order_.size() != nodes_.size())
        return "the scene and the records hold different nodes";
    std::vector<PaintEntry> expected;
    expected.reserve(nodes.size());
    std::size_t naming_anchor = 0, naming_source = 0, listed_anchored = 0, listed_clipped = 0, unretained = 0;
    for (std::size_t index = 0; index < nodes.size(); ++index) {
        const LayoutNode &record = nodes[index];
        const PaintNode *node = find(record.id);
        if (!node || node->record != &record) return describe("record", record.id);
        const auto named = [&](uint32_t id) { return id ? find(id) : nullptr; };
        if (node->anchor != named(record.paint.anchor)) return describe("anchor", record.id);
        if (node->clip_source != named(record.paint.clip_source)) return describe("clip source", record.id);
        // The lists of who names a node hold exactly the nodes naming it.
        if ((node->anchor && (node->anchored_at >= node->anchor->anchored.size() ||
                              node->anchor->anchored[node->anchored_at] != node)) ||
            (node->clip_source && (node->clipped_at >= node->clip_source->clipped.size() ||
                                   node->clip_source->clipped[node->clipped_at] != node)) ||
            node->anchored.empty() != (node->anchors_at < 0) ||
            (node->anchors_at >= 0 && (static_cast<std::size_t>(node->anchors_at) >= anchors_.size() ||
                                       anchors_[node->anchors_at] != node)))
            return describe("references kept back", record.id);
        unretained += !record.content_revision || !record.geometry_revision || !record.composite_revision;
        naming_anchor += node->anchor != nullptr;
        naming_source += node->clip_source != nullptr;
        listed_anchored += node->anchored.size();
        listed_clipped += node->clipped.size();
        const PaintNode *parent = record.parent >= 0 ? find(nodes[static_cast<std::size_t>(record.parent)].id) : nullptr;
        if (node->parent != parent) return describe("parent", record.id);
        if (node->rank != record.paint.rank || node->key != record.paint.key) return describe("paint position", record.id);
        const bool shaped = record.visual_kind == LayoutVisualKind::Text && !record.text.empty() &&
                            record.placement.text_width > 0.0f;
        if (shaped != node->text.has_value() ||
            (shaped && (node->text->text != record.text || node->shaped_width != record.placement.text_width ||
                        node->shaped_options != text_options(record) || node->shaped_runs != record.shaping_runs ||
                        node->shaped_fonts != fonts_)))
            return describe("shaped text", record.id);
        expected.push_back({record.paint.rank, record.paint.key, const_cast<PaintNode *>(node)});
    }
    if (naming_anchor != listed_anchored || naming_source != listed_clipped)
        return "the lists of who names a node hold others";
    if (unretained != unretained_) return "the count of records without revisions is off";
    sort_paint_entries(expected, before);
    for (std::size_t index = 0; index < expected.size(); ++index)
        if (expected[index].node != order_[index].node) return describe("paint order", expected[index].node->record->id);
    return nullptr;
}

} // namespace nkcanvas
