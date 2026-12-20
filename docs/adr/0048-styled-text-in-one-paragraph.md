# 48. Styled text in one paragraph: runs through the text path, spans in the cascade

Date: 2026-12-19

## Status

Accepted; all six steps done. Builds on
[ADR 0043](0043-one-cascade-for-style.md), whose decision 3 made text styling part of the cascade, on
[ADR 0009](0009-retained-layout-engine.md), whose solver measures text and whose scene record carries it, and on
[ADR 0012](0012-text-model.md) for positions in text.

## Context

A text node holds one string in one style. `Text` resolves one `ComputedStyle` and gives the node one `TextStyle` (font
family, size, letter spacing), one `ParagraphStyle` and one colour; `LayoutSession.measureText` measures it with those,
and the scene record carries the text with one `text_style` that the scene builder shapes it with. So:

1. **Nothing can be emphasised inside a sentence.** "**3** files changed", a word in bold or italics, inline code, a
   link inside a paragraph, a keyword in another colour: each needs a node of its own, and a row of nodes does not wrap
   as one paragraph. A markdown, help, chat or log view cannot be written.
2. **There is no weight or slant at all.** `FontFamily` is `Default`, `Emoji` or `Monospace`; neither a span nor a
   whole node can be bold or italic. Headings differ from body text by size only. The shipped assets hold IBM Plex Sans
   Regular alone. A desktop `UiHost` takes every face from system font fallback, which loads one regular face per
   script, so a weight there would find no face even with the engine asking for it.
3. **Styled text has two ad hoc paths, both outside the text path.** `HighlightedText` marks search matches by turning
   its node into custom content (`LayoutVisualKind.Custom` with a `SearchTextLayout`) that owns a `TextLayout`,
   measures it itself and paints rectangles under it. It loses what the solver and scene give text: truncation,
   baselines, the scene's text cache, the shared measurement per node. The editor colours tokens with
   `TextLayout.setColorRanges` (and its packed twin), which NativeKit applies when it emits glyphs
   (`text_engine_glyphs.cpp`) and the web engine by cutting a run's rasterised quad at grapheme edges, so on both a
   colour changes paint and never shaping. A paint boundary inside a ligature colours the whole cluster by its first
   code point.
4. **Skribidi can already do it, and needs no change.** Our fork lays a paragraph out from content runs
   (`skb_layout_set_from_runs`, `skb_content_run_make_utf8`), each with its own attribute set: font family, size,
   weight, style, letter and word spacing, baseline shift. It lays out object runs sized by the caller
   (`skb_content_run_make_object`) and reports each layout run's bounds and baseline. It reads a face's weight and
   style from the font file and matches weights as CSS does, in steps of 100. Its reflow without shaping
   (`skb_layout_create_reflowed`) carries content runs; its incremental edit (`skb_layout_create_ascii_edit`, which
   NativeKit calls) holds for exactly one content run of ASCII. A render glyph names its font and size, and a face's
   metrics give underline and strikeout offsets and thicknesses. It has no variable-font axes, only synthetic
   emboldening and slant, which its own header says real faces always beat. NativeKit's `TextEngine` builds every
   layout from a single attribute set.
5. **The web engine is a second engine to keep in step.** The browser canvas engine (`web_canvas_text_engine.cpp`) is
   the default on the web. It resolves each line's bidi runs with SheenBidi, rasterises each visual run once, and
   follows Skribidi's carets (the caret parity test, `modules/canvas/tests/text_caret_parity.cpp`, holds both to the
   same answers). It shapes a whole layout with one CSS font string, takes line metrics from the faces a line uses
   measured once per layout, and registers each font file as a CSS family of its own, with no weight or style
   descriptors.
6. **Text is plumbed as a `String`.** `Text.value`, `RenderNode.text`, the frame comparison and the solver's measure
   keys compare strings; a theme, token or state change restyles a node by building its body again (a body is kept
   only while its style inputs are unchanged); interaction states, focus and accessibility elements are keyed by `NodeId`; the solver's only text query is
   `nkui_layout_session_measure_text`.

What is missing is a value for styled text, a way for its spans to take their style from the cascade, one run model
through the text path from measurement to the scene record and both engines, and the queries a link inside text needs.

## Decision

1. **Weight and style are inherited text properties.** `FontWeight` and `FontStyle` (`Normal`, `Italic`) join the
   cascade beside `Font` and `FontSize`, and `TextStyle` gains both. `FontWeight` is a type over the CSS number from
   100 to 900, with the named weights as its values (`FontWeight.Regular`, `FontWeight.Bold` and their kin) and a
   checked constructor for any other (`new FontWeight(550)`); the engines match it in steps of 100 today, and since it
   is a number, variable fonts, once Skribidi has variation axes, change no style API. A face declares its own weight
   and style, read from the font file: native needs no new parameter to `FontCollection.add` and `addData`, and the
   web engine registers every face of a family under that family's one CSS name with weight and style descriptors
   read from the same file. The engine picks the nearest face the family has. Nothing is synthesised: the web
   showcase ships the faces it uses (IBM Plex Sans Regular, Bold, Italic), and a system face loaded by fallback comes
   with its family's bold, italic and bold italic faces where the platform has them (Fontconfig and CoreText find
   them; the Windows candidates already hold a family's styles), so bold on a desktop `UiHost` is a real face. A role
   may set a weight: headings take `headingFontWeight`, `SemiBold` by default, through `StyleValue.fontWeightToken`.
2. **Text content is styled text, and plain text stays a string.** `StyledText` is an abstract over a struct of the
   whole text and its spans, none for plain text, with an inline `@:from String` (a struct cannot convert implicitly,
   an abstract over one can, at no cost): a string is styled text with no spans, and converting one allocates nothing. `Text`, `Text.makeNode`, truncation and `LiveText` take `StyledText` alone, so
   there is one content type. `RenderNode.text` stays the flat `String`, and the node gains its runs, null for plain
   text, so every existing string comparison, measure key and cache key is unchanged for plain text. Styled text is
   built by appending: `StyledText.of("3 ").span(Text.StrongClass, "files").plain(" changed")`, so code never computes
   an offset. Appending is linear: the texts of one chain share their pieces and spans, the newest pushes onto them, a
   branch copies its own, and the text is joined once when it is read. A span is a range of the text, the style classes it adds, an optional local `TextStyleOverride`, and
   either a link (decision 6) or an inline object (decision 7). Spans are not nodes: they have no box and no layout
   style, and they nest only by classes, not by tree. A link, and an inline view, owns one child node of its text
   node, which layout places over the span (decision 6); the span itself still styles and shapes as a span.
3. **A span's style comes from the cascade, and follows it.** A span resolves under its paragraph's computed style as
   the style type `Text.SpanKind` with its classes, through a resolution that takes the span's states explicitly
   rather than reading them by node: none for a plain span, its own for a link. One `StyleIdentity` is interned per
   distinct class set, as `Text`'s role identities are, so a span costs one resolver lookup and no allocation. Only
   inherited text properties apply to it: font, size, weight, style, letter spacing, colour, and the new
   `TextDecorationLine` (none, underline or line-through, with its colour; `TextDecoration` already names the editor's
   decorations) and `TextMark` (a background colour behind the span's glyphs). Box, paragraph and layout properties of
   a span rule are ignored, and a rule that sets a span-only property for anything but a span is refused when it is
   made. Spans resolve when their text node is built, and restyle as every node does: a theme, token or sheet change
   builds again the bodies whose styles it changes, and their spans with them, and a `LiveText` derives its runs again
   when its value changes, without a build. A node whose runs change over the same text is a text layout change when
   its shaping runs changed, and paint only when only its paint runs did. The theme gives rules over tokens for `StrongClass` (weight), `EmphasisClass` (italic),
   `CodeClass` (monospace, a mark colour), `MarkClass` (the search highlight) and `LinkClass` (accent colour,
   underline), beside `Text`'s own rules.
4. **One run model with two halves: shaping runs and paint runs.** A text node's resolved spans give two sorted,
   disjoint lists over its text, in code points as native text ranges are:
   - **Shaping runs** carry what changes glyphs or their advances: font, size, weight, style, letter spacing, and an
     object's size. They are Skribidi's content runs, and the only attributes Skribidi sees. Adjacent spans with equal
     shaping attributes are one run, so a span that changes only paint never splits shaping, and text of one shaping
     run is built as exactly one content run, which keeps the ASCII edit path. The paragraph's line height, wrap,
     alignment, direction and tab width apply to every run.
   - **Paint runs** carry what is drawn over shaped glyphs: colour, decoration and mark. Both engines apply them when
     they emit glyphs, as they applied colour ranges. Marks and decorations are quads in the glyph geometry itself,
     sampling the fully covered middle of a solid pattern the atlas keeps resident, so they share the glyphs' batches,
     rows, windows, publications and recolouring, and the canvas text command and the UI scene draw them with no
     path of their own. A decoration sits where the faces of the glyphs it lies under put underlines and strikeouts,
     placed as Skribidi places its own decorations (the underline below the lowest face's, the strikeout through the
     faces' average), snapped to device pixels; its extents, like a mark's, are the visual pieces of its range on each
     line, one per bidi run, from the selection rectangle path. Paint order is mark, glyphs, decoration. Changing a
     paint run never lays the text out again: colours recolour prepared glyphs, and marks and decorations are prepared
     again with them.

   This is the only way text is styled within a node. `setColorRanges` and `setColorRangesPacked` go, replaced by the
   canvas layout's `setPaintRuns` (a `TextPaintRun` is a range and a shared, immutable `TextPaint`: colour,
   `TextDecorationLine`, line colour, mark; a run holds no colour itself, so making one boxes nothing) and, for the
   editor's token colours, `setColorRunsPacked`, which writes paint runs that only colour without allocating.
5. **Runs go through the text path, plain text unchanged.** `LayoutSession.measureText` and
   `nkui_layout_session_measure_text` take the shaping runs; paint runs do not reach measurement. The solver's measure
   keys add weight and style, and the shaping runs' equality. Truncation cuts the text and its runs together, keeping
   each run's style up to the ellipsis, which takes the style of the run it follows. A node holds its runs as
   `RenderNode.textRuns`, an immutable `TextRuns` of both lists compared by value, null for plain text. The scene store
   gains a run region, and a record gains its tables there: its distinct shaping styles, its shaping runs (each run's
   range, its kind, text or object, and an index into those styles), then its paint runs with 8-bit colours. A node
   whose shaping runs all take its own style writes no shaping tables, and plain text writes no tables at all, so its
   record and its cache keys are what they are today. NativeKit's `TextEngine` lays the shaping runs out with
   `skb_layout_set_from_runs`. The web engine splits each line's visual runs at shaping-run boundaries as well as bidi
   levels, gives each piece its run's CSS font string, takes a line's ascent, descent and baseline as the largest over
   the runs on it, as Skribidi does, and measures grapheme edges per piece.
6. **A link is a span with a node laid over it.** `StyledText.link(text, target)` appends a `LinkClass` span that
   carries its target, and activating it calls its `Text`'s `onLink` with the target. Hit testing, interaction states,
   the cursor, focus order, Enter and Space, accessibility records and their actions all work on render nodes, so each
   link is one: `Text` makes a child of its text node per link, keyed by the link's ordinal (`link:0`, `link:1`), which
   is focusable, shows the hand cursor, reads as `AccessibilityRole.Link` with the span's text as its label, and
   activates. `RenderNode.setTextRange` lays such a child over a range of its parent's text: the solver places it, in
   the same solve, at the union of the range's rectangles where the parent shows them, from one session text query
   (`nkui_layout_session_text_range_rects`, the rectangles of a code-point range of text laid out as measurement lays it
   out, which both engines answer from their layout caches), found again only when the parent's text is laid out again
   or the range changes. A truncation that cuts the range out hides the child, so it is neither drawn, hit nor
   focused, and one that cuts into it narrows it. The child takes the pointer only over the range's own rectangles, so
   a wrapped link's union does not catch the text beside it, and a miss falls through to the paragraph. Its bounds are
   right by construction, for accessibility as for anything that reads node bounds. The span takes its node's
   interaction states (`BuildContext.spanStates`, read tracked), so state rules on `LinkClass` style it: the theme
   colours a hovered and a pressed link and marks a focused one, and since that is a paint run, hovering lays nothing
   out again. Tab follows the tree, so links take focus in text order. A paragraph without links has no children and
   costs nothing new. `LiveText`, written without a build, cannot make nodes, and refuses text with links.
7. **Inline icons and views are object runs.** An inline object is a shaping run of one object-replacement code point
   (U+FFFC) with a box, carried by `nkcanvas_text_run` and by the scene record as a run of kind
   `NKUI_LAYOUT_TEXT_RUN_OBJECT` whose shaping style holds the box. NativeKit lays it out with
   `skb_content_run_make_object`; the web engine gives it its box as its width and one grapheme, draws nothing for it,
   and centres it as Skribidi does, on half the cap height of the text after it on the line, else before it. Objects
   never merge with their neighbours, and the caret parity test checks their stops and their boxes on both engines.
   Neither engine draws an object; `TextEngine::object_rect` reports where it sits, and the session's range query
   answers a range of exactly one object with that box rather than the line's height across it. An icon
   (`StyledText.icon(name, label)`) is such a run an em square in its span's text size, with a child node over its
   code point (`icon:0`, `icon:1`) placed as a link's is (decision 6) and painting the icon's path in its span's colour;
   it takes no pointer, and the paragraph's accessible text reads its label in its place, or skips it when it has none.
   A truncation that cuts it out hides it. Skribidi's icon runs, which need an icon collection the text engine does not
   use, are not used. An inline view (a chip, a keycap) would be the same run with a child node the solver lays out
   first, at its fit size, passing that size, all within the one solve; it waits for a widget that needs one.
8. **The search highlight moves onto spans.** `HighlightedText` becomes styled text whose matches are `MarkClass`
   spans, and `SearchTextLayout` and its custom content go.

Not part of this decision: blocks (lists, paragraph spacing, quotes, tables), which a document view composes from
paragraphs in a column; editable rich text; selecting static text; transitions per span; and variable fonts, which
need variation axes in Skribidi and the web engine and change nothing here when they come (decision 1).

## Steps

1. Weight and style (decision 1): the two cascade properties and `TextStyle` fields through the C API, the scene record
   and the solver's measure keys; faces by weight and style on both engines (web descriptors, one CSS family per
   family), the faces in the web showcase, a system face's styles loaded with it; heading weight from a token.
2. Shaping and paint runs on native (decisions 4 and 5): canvas `TextLayout` and the layout session from runs, paint
   runs with decorations from face metrics, `RenderNode.textRuns` and the scene record's run tables, truncation across
   runs; the editor's token colours as paint runs, and `setColorRanges` deleted.
3. The same runs on the web engine (decision 5's web half), marks and decorations included. The caret parity test gains mixed-weight, mixed-size and
   paint-split lines, and both engines pass it before this step lands.
4. `StyledText` as `Text`'s content and span rules (decisions 2 and 3), restyling spans without a build, the theme's
   span classes, and `HighlightedText` on it (decision 8).
5. Links (decision 6): the session's range query on both engines, link nodes laid over their spans by the solver,
   their states, focus order and accessibility records.
6. Inline icons as object runs (decision 7): object runs on both engines with their boxes in the caret parity test,
   the scene record's object runs, `StyledText.icon` and its nodes, and icons on the showcase page.

Each step keeps behaviour for plain text: retained frames equal full ones (the UI framework test, the marks fuzz), the
soak's retention check, and the native and web visual checks, whose goldens change only for text that now uses a
weight, a style or runs. The soak's `build_per_frame` and the census bound what a step may add for plain text: none of
them should allocate more per frame or keep more live. Step 2 keeps the editor's per-keystroke cost (its ASCII edit path
and paint-only recolouring) where it is. Step 4, once `Text` takes styled text, adds a render-cost scene of a long
paragraph in mixed runs (the showcase's `--ui-styled-measure`); steps 4 and 5 add a showcase page of styled paragraphs with links, checked on both targets.

## Consequences

- Emphasis, inline code, links and highlights are spans of one paragraph, which wraps, truncates and measures as one.
- Text in a node is styled one way: shaping runs and paint runs. Colour ranges and the search highlight's custom
  content are gone.
- A colour, mark or decoration change, a link's hover included, is paint only, and never breaks shaping.
- Bold and italic exist, for whole nodes and for spans, from faces the program ships or the system has, named as
  `FontWeight.Bold` rather than a number.
- A span is styled by classes and theme tokens like any node, follows theme changes as its node does, and a misspelt
  class is still a compile error.
- Plain text is a `String` end to end and costs what it does today.
- The scene record, the measurement API and the session's text query carry runs, and the web engine must keep
  matching Skribidi across them; the caret parity test covers both.
- Inline icons and inline views are one mechanism.
- Skribidi gains no features; variable fonts, when wanted, are a change to it and the web engine alone. One bug in it
  was fixed on the way: a range's bounds were reported again at every later run of their line, so a mark or a line was
  drawn once per run.
- A program that uses bold or italic faces ships them, which adds to the web download until variable fonts.
