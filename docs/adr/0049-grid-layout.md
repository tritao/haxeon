# 49. Grid layout: tracks sized from their content, in the one solve

Date: 2026-12-20

## Status

Accepted; all steps done (fill columns landed with step 2). Builds on [ADR 0009](0009-retained-layout-engine.md), whose
solver sizes and places every node in Haxe, on [ADR 0011](0011-frames-cost-what-changed.md), whose marks let a solve
keep what did not change, and on [ADR 0043](0043-one-cascade-for-style.md), which made layout fields cascade properties
and left grid (track) layout to a decision of its own.

## Context

A container lays its children out in one direction, `LeftToRight` or `TopToBottom`, optionally wrapping
(`LayoutStyle.direction`, `wrapMode`). Children size by their own `LayoutAxis` (fixed, fit, grow, percent) against the
room the container gives them. So:

1. **Nothing aligns across rows by content.** A form's labels, a property inspector's names, a settings page's titles
   or a table's cells line up only when the caller picks a fixed width for the column: `PropertyEditor` and
   `PropertyInspector` use a 140 px label column, `SettingsPanel` 260 px (100 compact), `TableView` and `VirtualGrid`
   fixed or user-resized column widths. A translated or longer label is cut or leaves a gap, and nothing sizes a column
   to its widest cell, which is what CSS grid's `auto` and `max-content` tracks do.
2. **Two-dimensional arrangements are nested rows and columns.** A dashboard tile that spans two columns, a card
   gallery that fits as many columns as the width allows, or a header that spans a form are built from nested
   containers whose sizes are coordinated by hand, if at all. A wrapped row (the showcase's `DemoGrid`) breaks lines
   but its items do not line up in columns.
3. **The solver's order already suits it.** One solve fits widths bottom-up (`fitAxis`), assigns them top-down
   (`assignAxis`), lays text and custom content out at the widths they got, then fits and assigns heights and arranges
   (`LayoutSolver.layOut`). Columns-then-rows is grid's order: column widths come from children's width fits, and row
   heights from their height fits at the widths the columns gave them, wrapped text included. A container is the only
   writer of its children's sizes and positions, and a kept subtree is not revisited, so whatever a grid derives must
   live on its `LayoutBox` across solves, as a wrapped row's `line`/`lines` do. No layout input reaches native (ADR 0009
   decision 2), so grid is Haxe and style alone; the scene record and both engines are untouched.
4. **Children's intrinsic sizes are max-content-like, min-content-like with one gap.** `fitWidth` is a child's width
   unconstrained and `minWidth` the least it can take, except that text gives no width minimum (it can wrap to any
   width). That is right for flow and for a track that shares leftover space; a track that must not cut its text has
   to say so with a minimum of its own (decision 2).

## Decision

1. **A container is a grid when its style holds a grid template.** `LayoutStyle.grid:Null<GridTemplate>`, a cascade
   property like the others (ADR 0043), is null for flow. A grid ignores `direction`, `wrapMode` and
   `childDistribution`; its gaps are `columnGap` and `rowGap`, each falling back to `childGap` when zero, as flow's
   do, and its padding is its padding. `GridTemplate` is an immutable class with content equality and a hash computed
   once, since the style diff and the cascade compare it: `GridTemplate.of(columns, ?rows, ?autoRows)` holds the
   column tracks, the explicit row tracks and the track implicit rows take (fit by default); `GridTemplate.fill(minWidth,
   ?rows, ?autoRows)` repeats columns (decision 5). Rows past the explicit ones are implicit; columns are always
   explicit. A template with no columns, or a track with a negative size, weight or minimum, is refused.
2. **A track is fixed, fit or a fraction, and none goes below its minimum.**
   - `GridTrack.fixed(size)`: that size.
   - `GridTrack.fit(min = 0, max = 0)`: its content, the largest fit of the items in it, between `min` and `max` (0 is no
     maximum): CSS's `auto`/`max-content`.
   - `GridTrack.fraction(weight = 1, min = 0)`: a share, by weight, of what the other tracks and the gaps leave: CSS's
     `minmax(min, Nfr)`. Its content counts towards the grid's fit as CSS's flexible tracks do: the fraction tracks
     together want `max(fit_i / weight_i) × Σ weight`, so a fraction grid in a container sized to its content shares
     exactly enough for each track's content, and nothing is cut or wraps there.

   A track's minimum is the larger of its own and its items' minimums (a fixed track's is its size). Text gives no width
   minimum, so a fraction or fit column still wraps its text when room is short; a row's minimum is its items' heights
   at their widths, so a row never overlaps the next. No percentages (a fraction of a known width is a fraction track),
   no named lines, no `minmax` of two content sizes, no subgrid: each can be added as a track kind later.
3. **An item says where it goes; otherwise it flows into the next free cell.** `LayoutStyle.gridItem`, a `GridItem`,
   holds the item's column and row `GridPlacement`s, each an immutable value like `LayoutAxis`:
   `GridPlacement.auto(span = 1)` or `GridPlacement.at(start, span = 1)`, starts counted from 0, spans at least 1
   (`GridItem.at(column, row, columnSpan, rowSpan)` and `GridItem.spanning(columnSpan, rowSpan)` for the usual cases).
   Items are placed as CSS places them: those with both starts first, which may overlap; then those with only a row
   start, each in the first free run of its row; then the rest in tree order from the placement cursor, row by row
   (sparse row flow), one with only a column start in the first row at or after the cursor free in that column. A start past the last column is moved back so its span fits,
   and a span wider than the columns is cut to them. Absolute children are not placed and are positioned as in flow.
4. **Columns are sized in the width pass and rows in the height pass, within the one solve.**
   - Fit: each track's fit and minimum come from the items in it. Items spanning one track count first; then spanning
     items, in ascending span and then tree order, each adding what its fit (and, separately, its minimum) exceeds the
     spanned tracks and gaps by, split equally over the spanned fit tracks below their maximum, else over the spanned
     fraction tracks, else not at all (all fixed: the item overflows its cells). The grid's fit on that axis is the sum
     of the fixed sizes, the fit tracks' fits, the fraction tracks' share of decision 2, the gaps and the padding; its
     minimum the sum of the tracks' minimums, gaps and padding.
   - Assign: fixed tracks take their size and fit tracks their fit; fraction tracks share what is left by weight. A
     fraction track whose share falls below its minimum is frozen at it and the rest share again (the inverse of flow's
     `grow`). If the tracks still need more room than there is, fit tracks give way towards their minimums, the largest
     first, as flow's `shrink` does, and then the grid overflows. A grid that clips the axis resolves its tracks against
     `max(inner, fit)` and shrinks nothing, as flow does, so a horizontally scrolling grid keeps its columns.
   - An item is sized in its cell, the spanned tracks and the gaps between them, as a child is across a flow container,
     with the cell as the room (`assignAxis`'s cross-axis rule): fixed is its size, fit takes up to its fit, grow fills,
     percent is of the cell, and `LayoutAxis.stretch()` fills.
   - Widths first: text and content are laid out at the widths items got, then rows are fitted from the items' height
     fits and assigned against the grid's height, which a grid always has at assign.
   - Everything a grid derives lives in one nullable field of its `LayoutBox` (non-grid boxes pay one pointer): per
     track its fit, minimum, size and offset, and per child its cell, in arrays parallel to the children. A grid that is
     refitted, because it or a child is dirty, places its items again (as cheap as its fit); one that is kept but given
     a new size reassigns its tracks from the kept fits and minimums.
5. **Columns can repeat to fill the width.** `GridTemplate.fill(minWidth)` gives as many equal fraction columns of at
   least `minWidth` as fit the grid's inner width with their gaps, at least one: CSS's
   `repeat(auto-fill, minmax(min, 1fr))`, the card gallery. Its width fit is that of all its items in one row,
   `N × max(minWidth, widest item fit) + gaps` for the N columns its items span, and its minimum one column, as a wrapped row
   reports its single line. The count is known only at width assign, so a fill grid places its items there, again
   whenever the count changes, as `breakLines` breaks a wrapped row's lines; its rows follow in the height pass as
   for any grid. Explicit column starts past the count are moved back as decision 3 says.
6. **An item aligns in its cell on both axes.** `alignSelf` becomes `alignSelfY` beside a new `alignSelfX`, mirroring
   the container's `childAlignX` and `childAlignY`: flow reads the one across its direction, a grid reads both, each
   defaulting to the grid's child alignment, start, center or end within the cell. An item that fills its cell on an
   axis is not aligned on it. `Baseline` on `alignSelfY` aligns the first baselines of a row's baseline-aligned items,
   as a row of flow does, so a form's label and field share a baseline. Baselines are known only at arrange, after rows
   are sized, so a row's height is its tallest item's and does not grow for the baseline shift (flow has the same
   limit); a spanning item aligns in its first row, an item that fills its cell vertically ignores `Baseline`, and the
   grid's own baseline is its first row's.
7. **`Grid` is the view, and a child sets its own placement.** `Grid(children, template, ?style)` makes a grid
   container. A child whose view takes a `LayoutStyle` sets `gridItem` and its self alignment there;
   `GridCell(child, ?column:GridPlacement, ?row:GridPlacement)` places a child that takes no style by holding it in a
   node of its own that fills its cell. The theme and stylesheets can set templates and placements by class, as any
   layout property.
8. **Corner radii become one value, so the style has room.** A `Diffable` struct has at most 32 fields, and
   `LayoutStyle` has 31 (`NodeStyle` 30). The four `radius*` fields become one `radius:CornerRadii` (an immutable value
   with `all`, per-corner and `top`/`bottom`/`left`/`right` factories), freeing three fields for `grid`, `gridItem` and
   `alignSelfX`. Widening `Diffable`'s masks past 32 bits is a compiler decision of its own, which the next layout
   property will need.

Not part of this decision: column flow (`grid-auto-flow: column`) and dense packing; named areas; percent tracks;
subgrid; virtualisation, which `VirtualGrid` keeps (a grid lays out all its children); and moving `TableView`,
`PropertyInspector` or `SettingsPanel` onto grids, which each can do once this lands.

## Steps

1. **Corner radii as one value** (decision 8), its own commit; no pixel changes.
2. **Grids in style and the solver** (decisions 1 to 4 and 6), one step, so no API lays out as flow on main: the values
   and their style properties, value kinds, builder, resolver and diff, the node's layout field groups and validation;
   `alignSelf` renamed to `alignSelfY` with `alignSelfX`; placement, track fitting and assignment, spans, cell sizing,
   alignment and row baselines in the solver. Tests, each retained solve checked against one from scratch
   (`HAXEON_UI_VERIFY_LAYOUT`): fixed, fit and fraction tracks; spans and their fits changing; auto and explicit
   placement, a child inserted or removed shifting auto placement, and only a child's placement changing; overlap and
   out-of-range starts; a kept grid given a new width; text growing in one cell re-laying another column's cells; a
   fraction grid in a fit container (assigned widths equal fits, nothing wraps); a form under width pressure (the field
   column reaches its minimum before the labels wrap); a clipping grid keeping its fits; a fraction row shorter than its
   wrapped text; baselines with unequal heights; an absolute child; nested grids. The marks fuzz mutates templates,
   placements and spans.
3. **Fill columns** (decision 5): tests of a width change that keeps and one that changes the column count, the count
   at exactly `N·min + (N−1)·gap` give or take an epsilon, and a start past the count.
4. **`Grid` and `GridCell`** (decision 7), and a showcase page: a form whose label column fits its longest label with
   baseline-aligned fields, a dashboard with spanning tiles, and a fill gallery that reflows with the window; checked
   by web and native visual goldens and the soak.

Each step keeps flow exactly as it is: the UI suites, the marks fuzz, the soak's retention check and every visual
golden but the new page's stay as they are, and a tree without grids costs what it does today, in the solver's
per-node work and in the style resolver's.

## Consequences

- A column can be as wide as its widest cell, a share of what is left, or fixed, and rows follow their tallest cell, so
  forms, inspectors, dashboards and galleries align without fixed widths.
- Grid is layout alone: no scene record, C API or engine change, and the web and native targets agree by construction.
- A grid keeps its placement and tracks in one field of its box; a kept grid costs nothing, and a changed one refits
  its tracks from its children's kept fits.
- `LayoutStyle` is one field short of `Diffable`'s 32-field limit; the next layout property needs wider masks.
- Text gives a fraction column no minimum width, so a narrow window wraps it rather than overflowing; a column that
  must not cut its text says so with a fit track or a minimum.
- The widgets that fake columns with fixed widths can move onto grids one at a time.
