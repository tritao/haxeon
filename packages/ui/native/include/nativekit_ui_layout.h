#ifndef NATIVEKIT_UI_LAYOUT_H
#define NATIVEKIT_UI_LAYOUT_H

#include "nativekit_canvas.h"

#include <stdint.h>

/*
 * This is the NativeKit/Haxe frontend bridge. It is deliberately separate
 * from nativekit_canvas.h: this batched, versioned bridge carries render/layout
 * data only. Haxe owns widgets, identity, input, accessibility, and state.
 */

#ifdef __cplusplus
extern "C" {
#endif

#if defined(_WIN32)
#if defined(NK_STATIC)
#define NKUI_API
#elif defined(NKUI_BUILDING_LIBRARY)
#define NKUI_API __declspec(dllexport)
#else
#define NKUI_API __declspec(dllimport)
#endif
#else
#define NKUI_API __attribute__((visibility("default")))
#endif

#if defined(__clang__)
#define NKUI_RETURNS_SPAN(count_function) __attribute__((annotate("hxi:returns_span")))
#else
#define NKUI_RETURNS_SPAN(count_function)
#endif

/** Layout bridge and scene store versions and limits. */
enum {
    NKUI_LAYOUT_API_VERSION = 32,
    /** The layout of the scene store: its header, nkui_layout_scene_node and the regions after them. */
    NKUI_LAYOUT_SCENE_VERSION = 2,
    /** The most a scene store may take, header and regions together. */
    NKUI_LAYOUT_SCENE_MAX_BYTES = 64 * 1024 * 1024
};

/** What a scene store's contents are, as its writer sets them before a commit or a verification. */
typedef uint32_t nkui_layout_scene_kind;
enum NK_ENUM(nkui_layout_scene_kind) {
    /** Every node of the tree, in tree order, each record's parent the index of its parent's record (-1 for the root). */
    NKUI_LAYOUT_SCENE_FULL = 1,
    /** What changed since the last commit: updated and added records, removed IDs and changed child lists. */
    NKUI_LAYOUT_SCENE_PATCH = 2
};

/** Bit flags stored in each record's `clip_flags`. */
typedef uint32_t nkui_layout_clip_flags;
enum NK_FLAGS(nkui_layout_clip_flags) {
    NKUI_LAYOUT_CLIP_HORIZONTAL = 1u << 0,
    NKUI_LAYOUT_CLIP_VERTICAL = 1u << 1
};

/** Bit flags stored in each record's `flags`. */
typedef uint32_t nkui_layout_node_flags;
enum NK_FLAGS(nkui_layout_node_flags) {
    NKUI_LAYOUT_NODE_VISIBLE = 1u << 0,
    NKUI_LAYOUT_NODE_FLOATING = 1u << 1,
    NKUI_LAYOUT_NODE_CLIP_TO_PARENT = 1u << 2,
    /** Floating overlay above ordinary content, scoped to the nearest enclosing overlay. */
    NKUI_LAYOUT_NODE_OVERLAY = 1u << 3,
    /** Layout hid the node, as a placer hides a scrollbar with nothing to scroll: not drawn. */
    NKUI_LAYOUT_NODE_HIDDEN = 1u << 4,
    /** A scroll container's content: its scroll offset moves what is below it, which renders placed against it. */
    NKUI_LAYOUT_NODE_SCROLLS = 1u << 5,
    /** Drawn: it and every ancestor visible and not hidden, as layout resolved it. */
    NKUI_LAYOUT_NODE_DRAWN = 1u << 6,
    /**
     * Clipped by its clip source's bounds on both axes, as a floating node clipped to its parent is, rather than by
     * the axes the source clips its children on.
     */
    NKUI_LAYOUT_NODE_CLIPPED_TO_SOURCE = 1u << 7
};

/** Persistent rendering policy for a retained custom-paint plane. */
typedef uint32_t nkui_layout_cache_policy;
enum NK_ENUM(nkui_layout_cache_policy) {
    NKUI_LAYOUT_CACHE_NONE = 0,
    NKUI_LAYOUT_CACHE_AUTO = 1,
    NKUI_LAYOUT_CACHE_RASTER = 2
};

/** Visual content kinds of a record. */
typedef uint32_t nkui_layout_visual_kind;
enum NK_ENUM(nkui_layout_visual_kind) {
    NKUI_LAYOUT_VISUAL_BOX = 1,
    NKUI_LAYOUT_VISUAL_TEXT = 2,
    NKUI_LAYOUT_VISUAL_IMAGE = 3,
    NKUI_LAYOUT_VISUAL_CUSTOM = 4
};

/** What a text run of a record's run table holds. */
typedef uint32_t nkui_layout_text_run_kind;
enum NK_ENUM(nkui_layout_text_run_kind) {
    /** Text shaped with one of the record's shaping styles. */
    NKUI_LAYOUT_TEXT_RUN_TEXT = 1,
    /**
     * An inline object: one code point, U+FFFC, taking the box its style's object size gives, centred on the text
     * beside it, as nkcanvas_text_run's objects are. Nothing is drawn for it.
     */
    NKUI_LAYOUT_TEXT_RUN_OBJECT = 2
};

/**
 * A distinct style a record's shaping runs use, in its run table: what nkcanvas_text_style gives a whole text, and for
 * an object's run its box, zero for text.
 */
typedef struct nkui_layout_text_shaping_style {
    /** An nkcanvas_font_family. */
    uint32_t font_family;
    float font_size;
    float letter_spacing;
    /** From 100 to 900, and an nkcanvas_font_style. */
    uint32_t font_weight;
    uint32_t font_style;
    float object_width;
    float object_height;
} nkui_layout_text_shaping_style;

/**
 * A shaping run of a record's text, in code points: its runs cover the text in order, an empty text with one run from 0
 * to 0. Neighbours of equal style shape as one.
 */
typedef struct nkui_layout_text_run {
    uint32_t start;
    uint32_t end;
    /** An nkui_layout_text_run_kind. */
    uint32_t kind;
    /** Its style: an index into the record's shaping styles. */
    uint32_t style;
} nkui_layout_text_run;

/**
 * A paint run of a record's text, in code points, as nkcanvas_text_paint_run paints a canvas text layout: sorted,
 * disjoint and nonempty. Its colours are 8-bit RGBA, red in the high byte, as glyphs are tinted.
 */
typedef struct nkui_layout_text_paint_run {
    uint32_t start;
    uint32_t end;
    /** nkcanvas_text_paint_flags. */
    uint32_t flags;
    uint32_t color;
    uint32_t decoration_color;
    uint32_t mark_color;
} nkui_layout_text_paint_run;

/** A 2D affine transform: x' = a x + c y + tx, y' = b x + d y + ty. */
typedef struct nkui_layout_scene_transform {
    float a;
    float b;
    float c;
    float d;
    float tx;
    float ty;
} nkui_layout_scene_transform;

/**
 * One node as the framework laid it out and paints it (ADR 0009), written by the framework straight into the session's
 * scene store. Its bounds are in layout coordinates, before its transform; its text goes at the text offsets from its
 * bounds, wrapped at the text width; its baseline is in layout coordinates, NaN when it has none; a scroll container's
 * content moves left and up by its scroll offsets, ahead of its own transform. Every field is four bytes, so the record
 * has the same layout on every target.
 */
typedef struct nkui_layout_scene_node {
    uint32_t id;
    /** In a full scene, the index of its parent's record, -1 for the root; ignored in a patch. */
    int32_t parent;
    /** An nkui_layout_visual_kind. */
    uint32_t visual_kind;
    /** nkui_layout_node_flags. */
    uint32_t flags;
    /** nkui_layout_clip_flags. */
    uint32_t clip_flags;
    float x;
    float y;
    float width;
    float height;
    float text_x;
    float text_y;
    float text_width;
    float baseline;
    float scroll_x;
    float scroll_y;
    nkcanvas_color background;
    float radius_top_left;
    float radius_top_right;
    float radius_bottom_left;
    float radius_bottom_right;
    nkcanvas_color border_color;
    float border_width;
    nkcanvas_color shadow_color;
    float shadow_offset_x;
    float shadow_offset_y;
    float shadow_blur_sigma;
    float shadow_spread;
    /** Its UTF-8 text: `text_length` bytes at `text_offset` in the store's text region. */
    uint32_t text_offset;
    uint32_t text_length;
    nkcanvas_color text_color;
    /** An nkcanvas_font_family. */
    uint32_t font_family;
    float font_size;
    float letter_spacing;
    /** From 100 to 900, and an nkcanvas_font_style. */
    uint32_t font_weight;
    uint32_t font_style;
    float line_height;
    /** An nkcanvas_text_wrap, nkcanvas_text_alignment and nkcanvas_text_direction. */
    uint32_t text_wrap;
    uint32_t text_alignment;
    uint32_t text_direction;
    uint32_t tab_width;
    /** Its own transform, applied about its origin. */
    nkui_layout_scene_transform transform;
    /** The transform's origin as fractions of the node's bounds; the default is its center. */
    float transform_origin_x;
    float transform_origin_y;
    /** Paint order of a floating node among its siblings' layers. */
    int32_t z_index;
    /** Paint/text revision consumed by retained render caches. */
    uint32_t content_revision;
    /** Bounds/transform/clip revision. */
    uint32_t geometry_revision;
    /** Opacity/effects revision. */
    uint32_t composite_revision;
    /**
     * Where it paints (ADR 0010, section 7): its stacking context's rank, then its order within the context, a key
     * only compared, with gaps so a node coming or going leaves the others theirs. Lower paints first.
     */
    int32_t paint_rank;
    uint32_t paint_key;
    /**
     * Its anchor: the nearest ancestor whose own transform moves its subtree as a whole (a scroll container's
     * content, or a node with a transform), by node ID, 0 for the window.
     */
    uint32_t anchor;
    /** Its transform from layout space to its anchor's: its world transform is the anchor's after this one. */
    nkui_layout_scene_transform placed;
    /**
     * Its clip source, by node ID, 0 for the window: the node whose clip it inherits, the nearest above it that clips
     * its children, or the parent a floating node is clipped to. Its clip is the source's own, narrowed by the source's
     * bounds on the axes the source clips (both with NKUI_LAYOUT_NODE_CLIPPED_TO_SOURCE); a node that moves or resizes
     * so changes the clips of what refers to it without their records changing.
     */
    uint32_t clip_source;
    /**
     * Its text's runs (ADR 0048), from word `run_offset` of the store's run region: `shaping_style_count`
     * nkui_layout_text_shaping_style, then `shaping_run_count` nkui_layout_text_run, then `paint_run_count`
     * nkui_layout_text_paint_run. Without shaping runs its text style shapes all of its text, and without paint runs its
     * text colour paints all of it; plain text has neither, and its offset is zero.
     */
    uint32_t run_offset;
    uint32_t shaping_style_count;
    uint32_t shaping_run_count;
    uint32_t paint_run_count;
} nkui_layout_scene_node;

/**
 * The start of a session's scene store. Native writes the capacities and offsets when it makes or grows the store;
 * the writer fills the rest before each nkui_layout_session_commit or nkui_layout_session_verify. Offsets are in bytes
 * from the start of the store, and each region holds its capacity.
 */
typedef struct nkui_layout_scene_header {
    /** NKUI_LAYOUT_SCENE_VERSION. */
    uint32_t version;
    /** nkui_layout_scene_node records at `nodes_offset`. */
    uint32_t node_capacity;
    uint32_t nodes_offset;
    /** uint32_t words at `words_offset`: a patch's removed IDs, then its child lists. */
    uint32_t word_capacity;
    uint32_t words_offset;
    /** Bytes of UTF-8 text at `text_offset`. */
    uint32_t text_capacity;
    uint32_t text_offset;
    /** An nkui_layout_scene_kind. */
    uint32_t kind;
    /** The records written, from the first. */
    uint32_t node_count;
    /** A patch's removed IDs: the first words. */
    uint32_t removed_count;
    /** A patch's child lists, after the removed IDs: for each changed parent its ID, its child count and its children's IDs in order. Parent zero's one child is the root. */
    uint32_t child_words;
    /** The number of nodes in the tree a patch leaves. */
    uint32_t final_count;
    /** The bytes of text written, from the start of the text region. */
    uint32_t text_bytes;
    /** uint32_t words of the records' run tables at `runs_offset`. */
    uint32_t run_capacity;
    uint32_t runs_offset;
    /** The words of run tables written, from the start of the run region. */
    uint32_t run_words;
} nkui_layout_scene_header;

/** Opaque retained layout session used by a Haxe-owned component tree. */
NK_DECLARE_HANDLE(nkui_layout_session);

/** The size text takes, measured with a layout session's fonts. */
typedef struct nkui_layout_text_measure {
    /** Set to sizeof(nkui_layout_text_measure) when returned by the API. */
    uint32_t struct_size NK_STRUCT_SIZE;
    /** Unwrapped: the advance rounded up to a whole pixel. At a width: that width. */
    float width;
    /** The line height when the paragraph sets one, else the text's height. */
    float height;
    /** The first line's baseline from the top, when `has_baseline` is nonzero. */
    float baseline;
    uint32_t has_baseline;
} nkui_layout_text_measure;

/** Per-submission logical viewport and layout timing. */
typedef struct nkui_layout_frame_input {
    /** Set to sizeof(nkui_layout_frame_input) or a larger compatible size. */
    uint32_t struct_size NK_STRUCT_SIZE;
    float width;
    float height;
    float delta_seconds;
} nkui_layout_frame_input;

/** Render-plan compilation and reuse counters for one layout session. */
typedef struct nkui_layout_session_stats {
    /** Set to sizeof(nkui_layout_session_stats) when returned by the API. */
    uint32_t struct_size NK_STRUCT_SIZE;
    /** Custom paint nodes compiled by this layout session. */
    uint64_t custom_paint_nodes;
    /** Display-list bytes used by custom paint nodes. */
    uint64_t custom_paint_bytes;
    /** Layout-session frames whose render plan was compiled. */
    uint64_t render_plan_compiles;
    /** Layout-session frames that submitted the previous render plan again. */
    uint64_t render_plan_reuses;
    /** Compiles because the session's layout changed since the previous plan. */
    uint64_t render_plan_miss_epoch;
    /** Compiles because the frame size, scale, target or load mode changed. */
    uint64_t render_plan_miss_frame;
    /** Compiles because a custom-paint display list, composite or cache policy changed. */
    uint64_t render_plan_miss_lists;
    /** Compiles because a text layout or render target the plan read changed. */
    uint64_t render_plan_miss_dependencies;
    /** Compiles because the session text engine's atlas, layout or fonts changed. */
    uint64_t render_plan_miss_atlas;
    /** Compiles of a first plan, or of a plan not yet confirmed by a second identical build. */
    uint64_t render_plan_miss_unsettled;
    /**
     * Layout-session compiles that kept the main pass of the previous plan and changed only the items of the nodes
     * that changed, rather than making every pass afresh.
     */
    uint64_t layout_passes_kept;
} nkui_layout_session_stats;

/** Creates a private layout session. */
NKUI_API nkcanvas_result NK_CALL nkui_layout_session_create(nkui_layout_session *out_session NKCANVAS_OUT);

/** Destroys a layout session and releases its retained native frame state. */
NKUI_API nkcanvas_result NK_CALL nkui_layout_session_destroy(nkui_layout_session session);

/** Returns render-plan compilation and reuse counters for a layout session. */
NKUI_API nkcanvas_result NK_CALL nkui_layout_session_get_stats(nkui_layout_session session,
                                                           nkui_layout_session_stats *out_stats NKCANVAS_OUT);

/** Copies the font collection configuration into the layout session. */
NKUI_API nkcanvas_result NK_CALL nkui_layout_session_set_font_collection(nkui_layout_session session,
                                                                     nkcanvas_resource fonts);

/**
 * Measures `text` with the session's fonts: unwrapped when `width` is zero, else laid out at `width`. Laying it out at
 * the width its node is given also shapes it for that node's next submit. With shaping runs, which cover the text as
 * nkcanvas_text_layout_create_runs takes them, the runs shape it and `text_style` is not used; with none it shapes all
 * of the text.
 */
NKUI_API nkcanvas_result NK_CALL nkui_layout_session_measure_text(
    nkui_layout_session session, const char *text NKCANVAS_NULLABLE_UTF8, float width,
    const nkcanvas_text_style *text_style, const nkcanvas_text_run *runs NKCANVAS_IN_ARRAY(run_count),
    uint32_t run_count, const nkcanvas_paragraph_style *paragraph_style,
    nkui_layout_text_measure *out_measure NKCANVAS_OUT);

/**
 * Returns the rectangles the code points `start` to `end` of `text` cover when it is laid out as
 * nkui_layout_session_measure_text lays it out at `width`: packed nkcanvas_text_rect records relative to the text's
 * origin, one for each piece of the range side by side on a line, so a range across lines or bidi runs has several.
 * A range that is exactly one inline object's run gives that object's box. Text at a width of zero, or empty, has
 * none.
 *
 * Query the required buffer size by passing NULL. On NKCANVAS_OK, `inout_bytes` is set to the exact byte count.
 */
NKUI_API nkcanvas_result NK_CALL nkui_layout_session_text_range_rects(
    nkui_layout_session session, const char *text NKCANVAS_NULLABLE_UTF8, float width,
    const nkcanvas_text_style *text_style, const nkcanvas_text_run *runs NKCANVAS_IN_ARRAY(run_count),
    uint32_t run_count, const nkcanvas_paragraph_style *paragraph_style, int32_t start, int32_t end,
    uint8_t *out_buffer NKCANVAS_OUT_BUFFER(inout_bytes), uint32_t *inout_bytes NKCANVAS_INOUT);

/** Clears all custom-paint display lists attached to the session. */
NKUI_API nkcanvas_result NK_CALL nkui_layout_session_clear_custom_paints(nkui_layout_session session);

/** Clears the retained content display list for one custom-visual node. */
NKUI_API nkcanvas_result NK_CALL nkui_layout_session_clear_custom_paint(
    nkui_layout_session session, uint32_t node_id);

/** Clears the retained composite metadata display list for one custom-visual node. */
NKUI_API nkcanvas_result NK_CALL nkui_layout_session_clear_custom_paint_composite(
    nkui_layout_session session, uint32_t node_id);

/**
 * Associates a retained display list with a custom-visual node from the most
 * recently submitted tree. The session retains the list until it is replaced,
 * cleared, or the session is destroyed. Draw commands and clips in the list
 * use node-local coordinates; layout applies the node's position, transform,
 * and ancestor clipping when the list is embedded.
 */
NKUI_API nkcanvas_result NK_CALL nkui_layout_session_set_custom_paint(nkui_layout_session session,
                                                                  uint32_t node_id,
                                                                  nkcanvas_display_list display_list);

/**
 * Associates the framework-owned composite metadata for a custom-paint node.
 *
 * The list is expected to contain the layer begin/end pair generated by the
 * UI framework. Its content is composited around the retained custom-paint
 * pixels in node-local coordinates, so changes to opacity, effects, backdrop
 * effects, or masks do not require rebuilding the draw display list.
 */
NKUI_API nkcanvas_result NK_CALL nkui_layout_session_set_custom_paint_composite(
    nkui_layout_session session, uint32_t node_id, nkcanvas_display_list display_list);

/** Selects whether a custom-paint plane is rendered as vector content or cached as a raster. */
NKUI_API nkcanvas_result NK_CALL nkui_layout_session_set_custom_paint_cache_policy(
    nkui_layout_session session, uint32_t node_id, nkui_layout_cache_policy policy);

/** Selects whether a render-node subtree is rendered normally or cached as a raster. */
NKUI_API nkcanvas_result NK_CALL nkui_layout_session_set_cache_policy(nkui_layout_session session,
                                                                  uint32_t node_id,
                                                                  nkui_layout_cache_policy policy);

/**
 * Makes the session's scene store hold at least `nodes` records, `words` words, `text_bytes` bytes of text and
 * `run_words` words of run tables, keeping what it holds. It may move: every address taken from
 * nkui_layout_session_scene before is invalid after.
 */
NKUI_API nkcanvas_result NK_CALL nkui_layout_session_reserve_scene(nkui_layout_session session, uint32_t nodes,
                                                               uint32_t words, uint32_t text_bytes,
                                                               uint32_t run_words);

/** The size of the session's scene store in 32-bit words; zero for an invalid session. */
NKUI_API size_t NK_CALL nkui_layout_session_scene_words(nkui_layout_session session);

/**
 * The session's scene store: an nkui_layout_scene_header, then its records, words, text and run tables at the offsets the header
 * gives. The memory belongs to the session; it stays valid until the next nkui_layout_session_reserve_scene or the
 * session's destruction. The caller writes the scene into it in place, with nothing encoded or copied on the way, and
 * native code reads it there. Null for an invalid session.
 */
NKUI_API uint32_t *NK_CALL nkui_layout_session_scene(nkui_layout_session session)
    NKUI_RETURNS_SPAN(nkui_layout_session_scene_words);

/**
 * Applies the scene in the session's store, as its header describes it: a full scene replaces the tree, a patch
 * changes it. A patch carries the full records of the nodes it updates or adds (their parent fields ignored), the IDs
 * it removes, and the child list of each parent whose children changed; it requires an earlier successful commit and
 * is applied whole or not at all. Native copies what it keeps before returning, so the store may be written again.
 * Each node transform is applied about its normalized resolved-box origin; clipped nodes must have an axis-aligned
 * cumulative transform.
 */
NKUI_API nkcanvas_result NK_CALL nkui_layout_session_commit(nkui_layout_session session,
                                                        const nkui_layout_frame_input *frame);

/**
 * Checks every retained native node and its order against the full scene in the session's store, without changing
 * the session.
 */
NKUI_API nkcanvas_result NK_CALL nkui_layout_session_verify(nkui_layout_session session);

/** Executes the submitted layout through the existing NativeKit renderer.
 *
 * The retained UI surface uses on-demand scheduling; request another frame
 * with nk_surface_request_frame() after state, input, or animation changes.
 * When load_existing is non-zero, the layout is composited over the current
 * surface contents instead of clearing the frame first.
 */
NKUI_API nkcanvas_result NK_CALL nkui_layout_session_render_frame(nkcanvas_renderer renderer,
                                                              nkui_layout_session session,
                                                              nk_surface surface,
                                                              const nkcanvas_frame_info *frame_info,
                                                              nk_bool load_existing);

/**
 * Executes the submitted layout into a headless offscreen canvas renderer (prepared via
 * nkcanvas_renderer_prepare_headless) with no window surface. Follow with
 * nkcanvas_renderer_read_headless_rgba() to read back top-left RGBA8 pixels.
 */
NKUI_API nkcanvas_result NK_CALL nkui_layout_session_render_headless(
    nkcanvas_renderer renderer, nkui_layout_session session, const nkcanvas_frame_info *frame_info,
    nk_bool load_existing);

/** Seals the submitted layout as a step for this acquired frame on the platform executor. */
NKUI_API nkcanvas_result NK_CALL nkui_frame_step_layout(
    nkcanvas_renderer renderer, nkui_layout_session session, nk_surface_frame frame,
    const nkcanvas_frame_info *frame_info, nk_bool load_existing,
    nk_surface_frame_step *out_step NKCANVAS_OUT);

#ifdef __cplusplus
}
#endif

#endif
