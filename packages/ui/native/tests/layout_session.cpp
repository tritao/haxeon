#include "nativekit_ui_layout.h"
#include "scene_record.h"

#include <algorithm>
#include <cmath>
#include <cstring>
#include <iostream>
#include <string>
#include <vector>

namespace {

using fixture::Scene;

void color(nkcanvas_color &out, float red, float green, float blue, float alpha) { out = {red, green, blue, alpha}; }

/* A visible box record with an identity transform, as the framework writes one. */
nkui_layout_scene_node box(uint32_t id, int32_t parent) {
    nkui_layout_scene_node record{};
    record.id = id;
    record.parent = parent;
    record.visual_kind = NKUI_LAYOUT_VISUAL_BOX;
    record.flags = NKUI_LAYOUT_NODE_VISIBLE;
    record.transform.a = 1.0f;
    record.transform.d = 1.0f;
    record.font_size = 16.0f;
    record.font_weight = 400;
    return record;
}

Scene transaction() {
    Scene scene;
    scene.nodes = {box(1, -1), box(2, 0), box(3, 1)};
    auto &root = scene.nodes[0], &panel = scene.nodes[1], &label = scene.nodes[2];
    fixture::place(root, 0.0f, 0.0f, 256.0f, 192.0f);
    color(root.background, 0.1f, 0.1f, 0.1f, 1.0f);
    fixture::place(panel, 0.0f, 0.0f, 160.0f, 64.0f);
    panel.transform.tx = 12.0f;
    panel.transform.ty = 20.0f;
    color(panel.background, 0.2f, 0.5f, 0.9f, 1.0f);
    label.visual_kind = NKUI_LAYOUT_VISUAL_TEXT;
    fixture::place(label, 0.0f, 0.0f, 54.0f, 22.0f, 54.0f, 17.0f);
    color(label.text_color, 1.0f, 1.0f, 1.0f, 1.0f);
    label.font_size = 18.0f;
    label.font_weight = 400;
    fixture::set_text(scene, 2, "Press");
    fixture::publish_paint(scene);
    return scene;
}

Scene transaction_with_nodes(uint32_t node_count) {
    Scene scene;
    for (uint32_t index = 0; index < node_count; ++index) {
        scene.nodes.push_back(box(index + 1, index == 0 ? -1 : 0));
        if (index == 0)
            fixture::place(scene.nodes.back(), 0.0f, 0.0f, 256.0f, 192.0f);
        else
            fixture::place(scene.nodes.back(), 0.0f, static_cast<float>(index - 1), 1.0f, 1.0f);
    }
    fixture::publish_paint(scene);
    return scene;
}

/* A patch of `full`: the records at `indices`, the IDs in `removed`, and the child-list words in `children`. */
Scene patch_from(const Scene &full, const std::vector<uint32_t> &indices, const std::vector<uint32_t> &removed = {},
                 const std::vector<uint32_t> &children = {}) {
    Scene patch;
    patch.kind = NKUI_LAYOUT_SCENE_PATCH;
    for (const auto index : indices) patch.nodes.push_back(full.nodes[index]);
    patch.removed = removed;
    patch.children = children;
    patch.final_count = static_cast<uint32_t>(full.nodes.size());
    patch.text = full.text;
    return patch;
}

/* The records of `after` that differ from the record with the same ID in `before`, or are new: what a patch sends. */
std::vector<uint32_t> changed_records(const Scene &before, const Scene &after) {
    std::vector<uint32_t> changed;
    for (uint32_t index = 0; index < after.nodes.size(); ++index) {
        bool same = false;
        for (const auto &other : before.nodes)
            if (std::memcmp(&after.nodes[index], &other, sizeof(other)) == 0) {
                same = true;
                break;
            }
        if (!same) changed.push_back(index);
    }
    return changed;
}

bool incremental(nkcanvas_resource fonts) {
    nkui_layout_session session{}, reference{};
    if (nkui_layout_session_create(&session) != NKCANVAS_OK || nkui_layout_session_create(&reference) != NKCANVAS_OK ||
        nkui_layout_session_set_font_collection(session, fonts) != NKCANVAS_OK ||
        nkui_layout_session_set_font_collection(reference, fonts) != NKCANVAS_OK) return false;
    nkui_layout_frame_input frame{sizeof(frame), 256, 192, 0};
    auto full = transaction_with_nodes(1201);
    const auto submit = [&](nkui_layout_session target, const Scene &scene) {
        return fixture::commit(target, scene, &frame);
    };
    // The session's retained records match the full scene, which a fresh session accepts.
    const auto matches = [&] {
        return fixture::verify(session, full) == NKCANVAS_OK && submit(reference, full) == NKCANVAS_OK;
    };
    if (submit(session, full) != NKCANVAS_OK || !matches()) return false;
    auto patch = patch_from(full, {});
    if (submit(session, patch) != NKCANVAS_OK || !matches()) return false;
    // Paint-only, geometry, text/visual-kind and floating layer changes must all match a full submit.
    for (int action = 0; action < 4; ++action) {
        const auto before = full;
        auto &changed = full.nodes[400];
        if (action == 0) color(changed.background, .3f, .2f, .1f, 1);
        if (action == 1) changed.height = 2;
        if (action == 2) {
            changed.visual_kind = NKUI_LAYOUT_VISUAL_TEXT;
            fixture::set_text(full, 400, "hello");
        }
        if (action == 3) {
            changed.flags = NKUI_LAYOUT_NODE_VISIBLE | NKUI_LAYOUT_NODE_FLOATING;
            changed.z_index = 12;
        }
        fixture::publish_paint(full);
        patch = patch_from(full, changed_records(before, full));
        if (submit(session, patch) != NKCANVAS_OK || !matches()) return false;
    }
    // Replace an identity and reverse sibling order: the new node, the changed parent's list and the records whose paint
    // order moved are sent.
    const auto before_reversal = full;
    full.nodes[1000].id = 1600;
    std::vector<uint32_t> order{1, 1200};
    for (uint32_t index = 1200; index > 0; --index) order.push_back(full.nodes[index].id);
    // Match the reference's submission order to the declared child order.
    std::reverse(full.nodes.begin() + 1, full.nodes.end());
    fixture::publish_paint(full);
    patch = patch_from(full, changed_records(before_reversal, full), {1001}, order);
    if (submit(session, patch) != NKCANVAS_OK || !matches()) return false;
    // Failed patches leave the retained input tree intact.
    auto invalid = patch_from(full, {1, 1});
    if (submit(session, invalid) != NKCANVAS_ERROR_INVALID_TRANSACTION || !matches()) return false;
    invalid = patch_from(full, {1}, {}, {1, 1, 1}); // changed input plus a cycle/disconnected tree
    invalid.nodes[0].width = 19;
    if (submit(session, invalid) != NKCANVAS_ERROR_INVALID_TRANSACTION || !matches()) return false;
    invalid = patch_from(full, {1});
    invalid.nodes[0].width = -1;
    if (submit(session, invalid) != NKCANVAS_ERROR_INVALID_TRANSACTION || !matches()) return false;
    // A child list cut short of its count, or a count of nodes and a record count beyond the store, is refused.
    invalid = patch_from(full, {}, {}, {1, 3, 2});
    if (submit(session, invalid) != NKCANVAS_ERROR_INVALID_TRANSACTION || !matches()) return false;
    invalid = patch_from(full, {1});
    invalid.final_count = 0;
    if (submit(session, invalid) != NKCANVAS_ERROR_INVALID_TRANSACTION || !matches()) return false;
    // A record whose text runs past the text written is refused.
    invalid = patch_from(full, {400});
    invalid.nodes[0].text_offset = static_cast<uint32_t>(invalid.text.size()) - 2;
    invalid.nodes[0].text_length = 5;
    if (submit(session, invalid) != NKCANVAS_ERROR_INVALID_TRANSACTION || !matches()) return false;
    // This reads successfully, then the paint scene rejects a rotated clip. Roll back actual changed inputs.
    invalid = patch_from(full, {0});
    auto &rotated = invalid.nodes[0];
    rotated.clip_flags = NKUI_LAYOUT_CLIP_HORIZONTAL;
    rotated.placed.a = .8f;
    rotated.placed.b = .6f;
    rotated.placed.c = -.6f;
    rotated.placed.d = .8f;
    if (submit(session, invalid) != NKCANVAS_ERROR_INVALID_TRANSACTION || !matches()) return false;
    // A patch is checked by what it lists. Each of these leaves a tree that is not one, and is refused whole.
    {
        uint32_t ids[3]{};
        for (uint32_t index = 0; index < 3; ++index) ids[index] = full.nodes[index + 1].id;
        std::vector<uint32_t> root_list{1, 1200};
        for (uint32_t index = 1; index <= 1200; ++index) root_list.push_back(full.nodes[index].id);
        auto dropped = root_list;
        dropped.pop_back();
        dropped[1] = 1199;
        const std::vector<std::vector<uint32_t>> lists{
            dropped,                                      // a child left out of its list, neither removed nor moved
            {ids[0], 1, ids[1]},                          // moved, its old parent's list not sent
        };
        for (const auto &list : lists)
            if (submit(session, patch_from(full, {}, {}, list)) != NKCANVAS_ERROR_INVALID_TRANSACTION || !matches())
                return false;
        auto twice = root_list;                           // a child placed in two lists
        twice.insert(twice.end(), {ids[0], 1, ids[1]});
        if (submit(session, patch_from(full, {}, {}, twice)) != NKCANVAS_ERROR_INVALID_TRANSACTION || !matches())
            return false;
        // A new node in no list, as one leaves: the count of nodes adds up, the tree does not.
        auto fresh = full;
        fresh.nodes[1].id = 9000;
        fresh.nodes[1].paint_key = 0x7ffffff0u;
        auto without = root_list;
        without.erase(std::find(without.begin() + 2, without.end(), ids[2]));
        without[1] = 1199;
        if (submit(session, patch_from(fresh, {1}, {ids[2]}, without)) != NKCANVAS_ERROR_INVALID_TRANSACTION || !matches())
            return false;
    }
    {
        // On a chain 1 > 2 > 3: 2 placed below 3, its own child, and 2 removed while 3 is left in no list.
        nkui_layout_session chain{};
        auto tree = transaction();
        if (nkui_layout_session_create(&chain) != NKCANVAS_OK || nkui_layout_session_set_font_collection(chain, fonts) != NKCANVAS_OK ||
            submit(chain, tree) != NKCANVAS_OK)
            return false;
        // The count of nodes a patch states is the one its removals leave, so only the tree's shape is wrong.
        const auto refused = [&](const std::vector<uint32_t> &removed, const std::vector<uint32_t> &children) {
            auto scene = patch_from(tree, {}, removed, children);
            scene.final_count = static_cast<uint32_t>(3 - removed.size());
            return submit(chain, scene) == NKCANVAS_ERROR_INVALID_TRANSACTION && fixture::verify(chain, tree) == NKCANVAS_OK;
        };
        if (!refused({}, {3, 1, 2, 1, 0}) || !refused({2}, {1, 0}) || nkui_layout_session_destroy(chain) != NKCANVAS_OK)
            return false;
    }
    patch = patch_from(full, {});
    if (submit(session, patch) != NKCANVAS_OK || !matches()) return false;
    auto wrong_reference = full;
    wrong_reference.nodes[1].width = 17;
    if (fixture::verify(session, wrong_reference) != NKCANVAS_ERROR_INVALID_TRANSACTION) return false;
    // A patch is no reference.
    if (fixture::verify(session, patch_from(full, {})) != NKCANVAS_ERROR_INVALID_TRANSACTION) return false;
    return nkui_layout_session_destroy(session) == NKCANVAS_OK && nkui_layout_session_destroy(reference) == NKCANVAS_OK;
}

} // namespace

int main() {
#ifndef NKUI_TEST_FONT_PATH
    std::cerr << "NKUI_TEST_FONT_PATH is required\n";
    return 2;
#else
    nkcanvas_resource fonts{};
    nkui_layout_session session{};
    if (nkcanvas_font_collection_create(&fonts) != NKCANVAS_OK ||
        nkcanvas_font_collection_add(fonts, NKUI_TEST_FONT_PATH, NKCANVAS_FONT_FAMILY_DEFAULT) != NKCANVAS_OK ||
        nkui_layout_session_create(&session) != NKCANVAS_OK ||
        nkui_layout_session_set_font_collection(session, fonts) != NKCANVAS_OK)
        return 3;

    if (!incremental(fonts)) { std::cerr << "incremental transaction regression\n"; return 90; }

    const auto bytes = transaction();
    nkui_layout_frame_input frame{sizeof(frame), 256.0f, 192.0f, 1.0f / 60.0f};
    const auto verify = [&](const Scene &full) { return fixture::verify(session, full); };
    const auto submit = [&](const Scene &scene) { return fixture::commit(session, scene, &frame); };
    if (verify(bytes) != NKCANVAS_ERROR_INVALID_TRANSACTION)
        return 12;
    // A patch needs an earlier commit.
    if (submit(patch_from(bytes, {})) != NKCANVAS_ERROR_INVALID_TRANSACTION)
        return 11;
    const nkcanvas_result initial_status = submit(bytes);
    if (initial_status != NKCANVAS_OK) {
        std::cerr << "initial submit failed: " << initial_status << "\n";
        return 4;
    }

    // Geometry must be finite, with no negative extent.
    auto invalid_geometry = transaction_with_nodes(2);
    invalid_geometry.nodes[1].width = -1.0f;
    if (submit(invalid_geometry) != NKCANVAS_ERROR_INVALID_TRANSACTION)
        return 32;
    invalid_geometry.nodes[1].width = NAN;
    if (submit(invalid_geometry) != NKCANVAS_ERROR_INVALID_TRANSACTION)
        return 33;
    invalid_geometry.nodes[1].width = 1.0f;
    invalid_geometry.nodes[1].scroll_y = INFINITY;
    if (submit(invalid_geometry) != NKCANVAS_ERROR_INVALID_TRANSACTION)
        return 34;

    // Custom-paint lists are retained by their layout session, and only
    // custom-visual nodes in the latest submission may own one.
    auto custom_tree = bytes;
    custom_tree.nodes[1].visual_kind = NKUI_LAYOUT_VISUAL_CUSTOM;
    if (submit(custom_tree) != NKCANVAS_OK)
        return 24;
    nkcanvas_display_list custom_list{};
    if (nkcanvas_display_list_create(&custom_list) != NKCANVAS_OK ||
        nkui_layout_session_set_custom_paint(session, 2, custom_list) != NKCANVAS_OK ||
        nkui_layout_session_set_custom_paint_composite(session, 2, custom_list) != NKCANVAS_OK ||
        nkui_layout_session_set_custom_paint(session, 3, custom_list) !=
            NKCANVAS_ERROR_INVALID_ARGUMENT ||
        nkcanvas_display_list_destroy(custom_list) != NKCANVAS_ERROR_INVALID_ARGUMENT ||
        nkui_layout_session_clear_custom_paint(session, 2) != NKCANVAS_OK ||
        nkcanvas_display_list_destroy(custom_list) != NKCANVAS_ERROR_INVALID_ARGUMENT ||
        nkui_layout_session_clear_custom_paint_composite(session, 2) != NKCANVAS_OK ||
        nkcanvas_display_list_destroy(custom_list) != NKCANVAS_OK)
        return 25;

    if (nkcanvas_display_list_create(&custom_list) != NKCANVAS_OK ||
        nkui_layout_session_set_custom_paint(session, 2, custom_list) != NKCANVAS_OK ||
        submit(bytes) != NKCANVAS_OK ||
        nkcanvas_display_list_destroy(custom_list) != NKCANVAS_OK)
        return 26;
    if (verify(bytes) != NKCANVAS_OK)
        return 5;

    // The store grows with the scenes written into it, keeping what it holds, and up to its limit only.
    constexpr uint32_t large_node_count = 2000;
    const auto large = transaction_with_nodes(large_node_count);
    if (submit(large) != NKCANVAS_OK)
        return 20;
    if (verify(large) != NKCANVAS_OK)
        return 21;
    const auto words_before = nkui_layout_session_scene_words(session);
    if (nkui_layout_session_reserve_scene(session, NKUI_LAYOUT_SCENE_MAX_BYTES / sizeof(nkui_layout_scene_node), 0, 0,
                                          0) != NKCANVAS_ERROR_OUT_OF_MEMORY ||
        nkui_layout_session_scene_words(session) != words_before ||
        nkui_layout_session_reserve_scene(session, large_node_count + 1, 4096, 65536, 512) != NKCANVAS_OK ||
        nkui_layout_session_scene_words(session) <= words_before || nkui_layout_session_verify(session) != NKCANVAS_OK)
        return 23;
    // Counts beyond what the store holds are refused, whatever the header says of its capacities.
    {
        auto *header = reinterpret_cast<nkui_layout_scene_header *>(nkui_layout_session_scene(session));
        const uint32_t capacity = header->node_capacity;
        header->node_capacity = UINT32_MAX;
        header->node_count = capacity + 1;
        if (nkui_layout_session_verify(session) != NKCANVAS_ERROR_INVALID_TRANSACTION ||
            nkui_layout_session_commit(session, &frame) != NKCANVAS_ERROR_INVALID_TRANSACTION)
            return 27;
        header->node_capacity = capacity;
        header->node_count = large_node_count;
        header->text_bytes = header->text_capacity + 1;
        if (nkui_layout_session_verify(session) != NKCANVAS_ERROR_INVALID_TRANSACTION)
            return 28;
        header->text_bytes = 0;
        header->run_words = header->run_capacity + 1;
        if (nkui_layout_session_verify(session) != NKCANVAS_ERROR_INVALID_TRANSACTION)
            return 29;
        header->run_words = 0;
        if (nkui_layout_session_verify(session) != NKCANVAS_OK)
            return 30;
    }

    auto floating = bytes;
    auto &floating_text = floating.nodes[2];
    floating_text.flags = NKUI_LAYOUT_NODE_VISIBLE | NKUI_LAYOUT_NODE_FLOATING | NKUI_LAYOUT_NODE_CLIP_TO_PARENT;
    fixture::place(floating_text, 20.0f, 10.0f, 54.0f, 22.0f, 54.0f, 27.0f);
    floating_text.z_index = 9;
    fixture::publish_paint(floating);
    if (submit(floating) != NKCANVAS_OK || verify(floating) != NKCANVAS_OK)
        return 18;

    auto overlay_transaction = floating;
    overlay_transaction.nodes[2].flags = NKUI_LAYOUT_NODE_VISIBLE | NKUI_LAYOUT_NODE_FLOATING | NKUI_LAYOUT_NODE_OVERLAY;
    fixture::publish_paint(overlay_transaction);
    if (submit(overlay_transaction) != NKCANVAS_OK)
        return 90;
    overlay_transaction.nodes[2].flags = NKUI_LAYOUT_NODE_VISIBLE | NKUI_LAYOUT_NODE_OVERLAY;
    fixture::publish_paint(overlay_transaction);
    if (submit(overlay_transaction) != NKCANVAS_ERROR_INVALID_TRANSACTION)
        return 91;

    auto hidden = bytes;
    hidden.nodes[1].flags = 0;
    fixture::publish_paint(hidden);
    if (submit(hidden) != NKCANVAS_OK || verify(hidden) != NKCANVAS_OK)
        return 14;
    // A hidden panel is published undrawn, its text with it.
    if ((hidden.nodes[1].flags | hidden.nodes[2].flags) & NKUI_LAYOUT_NODE_DRAWN)
        return 15;

    // A text's runs: shaping runs from the record's styles lay it out; tables outside what was written, a style the
    // record lacks, runs short of the text and unknown paint flags are refused.
    {
        const nkui_layout_text_shaping_style regular{NKCANVAS_FONT_FAMILY_DEFAULT, 18.0f, 0.0f, 400,
                                                     NKCANVAS_FONT_STYLE_NORMAL};
        const nkui_layout_text_shaping_style large{NKCANVAS_FONT_FAMILY_DEFAULT, 36.0f, 0.0f, 400,
                                                   NKCANVAS_FONT_STYLE_NORMAL};
        const nkui_layout_text_paint_run underline{1, 4, NKCANVAS_TEXT_PAINT_UNDERLINE | NKCANVAS_TEXT_PAINT_COLOR,
                                                   0xff0000ffu, 0, 0};
        auto styled = bytes;
        fixture::set_runs(styled, 2, {regular, large}, {{0, 2, NKUI_LAYOUT_TEXT_RUN_TEXT, 0}, {2, 5, NKUI_LAYOUT_TEXT_RUN_TEXT, 1}},
                          {underline});
        if (submit(styled) != NKCANVAS_OK || verify(styled) != NKCANVAS_OK)
            return 40;
        if (verify(bytes) != NKCANVAS_ERROR_INVALID_TRANSACTION)
            return 41;
        const auto refused = [&](auto change) {
            auto scene = styled;
            change(scene);
            return submit(scene) == NKCANVAS_ERROR_INVALID_TRANSACTION;
        };
        if (!refused([](Scene &scene) { scene.nodes[2].paint_run_count = 40; }) ||
            // Two styles of seven words, then two runs of four: the second run's style and end, the first's kind, and
            // then the paint run's flags; and a text run marked as an object, whose style has no box.
            !refused([](Scene &scene) { scene.runs[scene.nodes[2].run_offset + 14 + 4 + 3] = 2; }) ||
            !refused([](Scene &scene) { scene.runs[scene.nodes[2].run_offset + 14 + 2] = 7; }) ||
            !refused([](Scene &scene) { scene.runs[scene.nodes[2].run_offset + 14 + 4 + 1] = 4; }) ||
            !refused([](Scene &scene) { scene.runs[scene.nodes[2].run_offset + 14 + 8 + 2] = 1u << 7; }) ||
            !refused([](Scene &scene) {
                scene.runs[scene.nodes[2].run_offset + 14 + 2] = NKUI_LAYOUT_TEXT_RUN_OBJECT;
            }))
            return 42;
        if (submit(bytes) != NKCANVAS_OK)
            return 43;

        // Measuring from runs: a larger run widens the text; one run measures as its style does.
        nkcanvas_text_style style{sizeof(nkcanvas_text_style), NKCANVAS_FONT_FAMILY_DEFAULT, 18.0f, 0.0f, 400,
                                  NKCANVAS_FONT_STYLE_NORMAL};
        nkcanvas_text_style larger = style;
        larger.font_size = 36.0f;
        nkcanvas_paragraph_style paragraph{};
        paragraph.struct_size = sizeof(paragraph);
        const nkcanvas_text_run mixed[] = {{0, 2, style}, {2, 5, larger}};
        const nkcanvas_text_run single[] = {{0, 5, style}};
        const nkcanvas_text_run gap[] = {{0, 2, style}, {3, 5, larger}};
        nkui_layout_text_measure plain{}, runs{}, one{}, empty{};
        if (nkui_layout_session_measure_text(session, "Press", 0.0f, &style, nullptr, 0, &paragraph, &plain) !=
                NKCANVAS_OK ||
            nkui_layout_session_measure_text(session, "Press", 0.0f, &style, mixed, 2, &paragraph, &runs) !=
                NKCANVAS_OK ||
            nkui_layout_session_measure_text(session, "Press", 0.0f, &style, single, 1, &paragraph, &one) !=
                NKCANVAS_OK ||
            nkui_layout_session_measure_text(session, "Press", 0.0f, &style, gap, 2, &paragraph, &empty) !=
                NKCANVAS_ERROR_INVALID_ARGUMENT)
            return 44;
        if (!(runs.width > plain.width) || !(runs.height > plain.height) || one.width != plain.width ||
            one.height != plain.height)
            return 45;
        const nkcanvas_text_run nothing[] = {{0, 0, larger}};
        if (nkui_layout_session_measure_text(session, "", 0.0f, &style, nothing, 1, &paragraph, &empty) !=
                NKCANVAS_OK ||
            nkui_layout_session_measure_text(session, "Press", 120.0f, &style, mixed, 2, &paragraph, &runs) !=
                NKCANVAS_OK ||
            !(runs.height > plain.height))
            return 46;

        // A range's rectangles, from the layout measurement makes: one for a range within a line, more for one across
        // lines; none at a width of zero, and a size query first.
        const auto range_rects = [&](const char *text, float width, int32_t start, int32_t end,
                                     std::vector<nkcanvas_text_rect> &out) {
            uint32_t bytes_needed = 0;
            if (nkui_layout_session_text_range_rects(session, text, width, &style, nullptr, 0, &paragraph, start, end,
                                                     nullptr, &bytes_needed) != NKCANVAS_OK)
                return false;
            out.resize(bytes_needed / sizeof(nkcanvas_text_rect));
            return nkui_layout_session_text_range_rects(session, text, width, &style, nullptr, 0, &paragraph, start, end,
                                                        reinterpret_cast<uint8_t *>(out.data()),
                                                        &bytes_needed) == NKCANVAS_OK &&
                   bytes_needed == out.size() * sizeof(nkcanvas_text_rect);
        };
        paragraph.wrap = NKCANVAS_TEXT_WRAP_WORD;
        std::vector<nkcanvas_text_rect> word, wrapped, unlaid;
        const char *sentence = "Read the docs or follow the whole guide";
        if (!range_rects(sentence, 600.0f, 9, 13, word) || word.size() != 1 || !(word[0].x > 0.0f) ||
            !(word[0].width > 0.0f) || word[0].struct_size != sizeof(nkcanvas_text_rect) ||
            !range_rects(sentence, 120.0f, 9, 39, wrapped) || wrapped.size() < 2 ||
            !(wrapped[1].y > wrapped[0].y) || !range_rects(sentence, 0.0f, 9, 13, unlaid) || !unlaid.empty())
            return 47;
        // An inline object takes its box in the line: its code point's rectangle is the box's width, and a tall one
        // raises the line; two side by side stay two.
        nkcanvas_text_run object_runs[] = {{0, 2, style, 0.0f, 0.0f},
                                           {2, 3, style, 30.0f, 40.0f},
                                           {3, 4, style, 30.0f, 40.0f},
                                           {4, 7, style, 0.0f, 0.0f}};
        const char *with_objects = "Go\xef\xbf\xbc\xef\xbf\xbc on";
        nkui_layout_text_measure objects{}, text_only{};
        std::vector<nkcanvas_text_rect> object_rect;
        uint32_t object_bytes = 0;
        if (nkui_layout_session_measure_text(session, with_objects, 0.0f, &style, object_runs, 4, &paragraph,
                                             &objects) != NKCANVAS_OK ||
            nkui_layout_session_measure_text(session, "Go on", 0.0f, &style, nullptr, 0, &paragraph, &text_only) !=
                NKCANVAS_OK ||
            !(objects.width >= text_only.width + 55.0f) || !(objects.height >= 40.0f) ||
            nkui_layout_session_text_range_rects(session, with_objects, 600.0f, &style, object_runs, 4, &paragraph, 2,
                                                 3, nullptr, &object_bytes) != NKCANVAS_OK ||
            object_bytes != sizeof(nkcanvas_text_rect))
            return 49;
        object_rect.resize(1);
        if (nkui_layout_session_text_range_rects(session, with_objects, 600.0f, &style, object_runs, 4, &paragraph, 2,
                                                 3, reinterpret_cast<uint8_t *>(object_rect.data()),
                                                 &object_bytes) != NKCANVAS_OK ||
            std::fabs(object_rect[0].width - 30.0f) > 0.5f || std::fabs(object_rect[0].height - 40.0f) > 0.5f)
            return 50;
        object_runs[1].object_height = 0.0f;
        if (nkui_layout_session_measure_text(session, with_objects, 0.0f, &style, object_runs, 4, &paragraph,
                                             &objects) != NKCANVAS_ERROR_INVALID_ARGUMENT)
            return 51;
        uint32_t too_small = 4;
        uint8_t small_buffer[4];
        if (nkui_layout_session_text_range_rects(session, sentence, 600.0f, &style, nullptr, 0, &paragraph, 9, 13,
                                                 small_buffer, &too_small) != NKCANVAS_ERROR_BUFFER_TOO_SMALL ||
            too_small != sizeof(nkcanvas_text_rect) ||
            nkui_layout_session_text_range_rects(session, sentence, 600.0f, &style, nullptr, 0, &paragraph, 13, 9,
                                                 nullptr, &too_small) != NKCANVAS_ERROR_INVALID_ARGUMENT)
            return 48;
    }

    auto invalid = bytes;
    invalid.version = NKUI_LAYOUT_SCENE_VERSION + 1;
    if (submit(invalid) != NKCANVAS_ERROR_INVALID_TRANSACTION)
        return 8;
    invalid = bytes;
    invalid.kind = 3;
    if (submit(invalid) != NKCANVAS_ERROR_INVALID_TRANSACTION)
        return 10;
    invalid = bytes;
    invalid.nodes[1].flags = NKUI_LAYOUT_NODE_VISIBLE | (1u << 8);
    if (submit(invalid) != NKCANVAS_ERROR_INVALID_TRANSACTION)
        return 13;
    if (nkui_layout_session_destroy(session) != NKCANVAS_OK || verify(bytes) != NKCANVAS_ERROR_INVALID_HANDLE ||
        nkui_layout_session_scene(session) != nullptr || nkui_layout_session_scene_words(session) != 0 ||
        nkui_layout_session_commit(session, &frame) != NKCANVAS_ERROR_INVALID_HANDLE ||
        nkcanvas_resource_destroy(fonts) != NKCANVAS_OK)
        return 9;

    std::cout << "PASS: layout scene store ABI\n";
    return 0;
#endif
}
