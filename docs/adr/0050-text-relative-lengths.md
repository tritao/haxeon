# 50. Text-relative lengths: em and rem, and the user's text size

Date: 2026-12-20

## Status

Accepted and implemented. The platforms whose setting is only checked by type (Windows, iOS, Android) have not been
run with a changed text size. Builds on [ADR 0043](0043-one-cascade-for-style.md), whose cascade resolves every
declaration in one place and whose rules refer to theme tokens, and on
[ADR 0048](0048-styled-text-in-one-paragraph.md), whose spans resolve under their paragraph's style.

## Context

Every length in the style system is a logical pixel: a box's width and height, padding, gaps, corner radii, borders,
shadows, and the text's own size, letter spacing and line height. Two things follow.

1. **Nothing can follow the text.** A button whose label a rule makes larger keeps the padding, height and icon size it
   had; a theme that wants its controls' spacing in proportion to its type scale writes each pixel value by hand. CSS
   solves this with `em` (the element's font size) and `rem` (the root's), resolved when values are computed.
2. **The user's text size does nothing.** `StyleEnvironment.textScale` exists and moves the environment's revision, but
   only environment conditions read it. No host sets it, and no size follows it, though every platform the UI runs on has
   a system text size (Dynamic Type, Android's font scale, Windows' text size, the browser's default font size).

Font sizes do not all come through the cascade. `Text` and spans lay a `TextStyleOverride` over the computed text style
after resolution (`TextStyleOverride.applyText`, `TextSpanRuns`), `DefaultTextStyle` applies declarations through
`ComputedStyle.edit()` rather than the resolver, a few widgets build a `TextStyle` directly (`SearchPicker`, the editors'
defaults), and the dock measures tab labels with a raw token while `Tabs` renders them through the cascade. Widget code
also reads size tokens into `LayoutStyle` literals (`tokens.controlHeight` in `ComboBox` and `Select`, the tab header
height in `Tabs`) and passes fixed icon sizes. `TextStyleOverride.lineHeight` is documented as a multiple of the font
size but is passed on as pixels.

## Decision

1. **A length can be in pixels, ems or rems.** `LengthUnit` is `Px`, `Em` or `Rem`. A declaration of a length takes
   its amount and a unit, `Px` when none is given, so every existing declaration keeps its meaning:
   `StyleValue.length(StyleProperty.ChildGap, 0.5, Em)`, `StyleValue.fontSize(0.875, Rem)`,
   `StyleValue.padding(Insets(0.25, 0.5, 0.25, 0.5), Em)`, `StyleValue.width(LayoutAxis.fixed(10.0), Rem)` (an axis's
   value when fixed, its minimum and maximum; not a percentage or a grow weight), `StyleValue.radius(radii, Em)`. A
   length that a value carries elsewhere is a `Length` (`Length.px(4)`, `Length.em(0.5)`, `Length.rem(1)`): a theme
   token, so a theme chooses the unit of each (`lengthToken(property, \ThemeTokens.x)`), and a text override
   (decision 5). A padding token is a `LengthInsets` (insets in one unit), which `insetsToken` reads in the token's own
unit, so a theme that sets a padding sets its unit with it; `radiusToken` names its unit at the rule, as radii stay
pixels in the theme. A length property
   of a number is a `StyleLengthProperty` (sizes, padding, gaps, positions, border width, shadow offsets, blur and
   spread, font size, letter spacing and line height); `StyleValue.length` and `lengthToken` take only those, so a
   unit on opacity, a transform origin or the aspect ratio is a compile error. Insets, axis and radii properties are all
   lengths; the typed values `Decorations` and `Effects` have no unit. A `GridTemplate` carries its own unit, for its
   tracks' sizes, minimums and maximums and a fill grid's column width (a fraction's weight has none), so a template
   from a rule or from local style resolves alike, and the computed style holds it in pixels.
2. **Units resolve in the builder, in a fixed order, as CSS computes them.** The builder applies declarations in cascade
   order as now; a declaration in `Em` or `Rem` stores its amount and marks the property's slot with its unit, and any
   later write of the property (a later declaration, inheritance, local style, a transition's value) clears the mark.
   The builder carries what resolution needs as it carries the tokens: the root size and the parent's computed font
   size. The resolver then runs: resolve the font size (`Em` against the parent's, `Rem` against the root size), apply
   a font size transition, resolve every other marked length against the node's font size so animated or not (`Em`) or
   the root size (`Rem`), then apply the other transitions, which interpolate pixels and write pixels. `build()`
   resolves any marks still present the same way, so a style made through `edit()` (as `DefaultTextStyle` does) gets
   units too. The computed style holds pixels only, so layout, paint, the native records and `NodeStyle` do not change,
   and a child inherits the pixels its parent computed, as CSS inherits a computed `em` length. A builder with no mark
   does no more than now. Fractional results are not rounded: layout already snaps geometry to device pixels.
3. **The root size is a token at the user's text size:** `rem = ThemeTokens.rootFontSize × environment.textScale`, with
   `rootFontSize` 16 by default. It does not depend on the tree, so a node resolves without its ancestors, and the
   resolver's cache stays correct: an environment change already drops it, and the build context's token watch reads
   `rootFontSize` always, not only when a rule names it. The default font size, with no rule, is `1rem`.
4. **Pixels stay pixels; the text scale reaches text through `rem`.** As in CSS, a length in pixels is never scaled. The
   theme's type tokens become `rem` lengths (`bodyFontSize` 1rem, `labelFontSize` 0.875rem, `headingFontSize` 1.5rem and
   so on: the same pixels at scale 1), so every text the framework styles grows with the user's text size, and an `em`
   under it follows. Nothing is scaled twice, because nothing is scaled except by the unit that says so.
5. **Every way to give a font size takes a `Length`.** `TextStyleOverride`'s `fontSize`, `letterSpacing` and
   `lineHeight` are `Length`s, resolved when the override is laid over the computed style (`applyText`,
   `applyParagraph`, the span runs): `Em` against the computed font size the override lands on, `Rem` against the root
   size. Its line height is a length like the property's, and its documentation says so; a line height in proportion
   to the font is `Length.em(1.4)` (computed to pixels on its node and inherited as pixels, so a much larger child
   under it should set its own). Widgets that build a `TextStyle` directly take their size from the computed style
   instead, and the dock measures tab labels with the size the tab header computes.
6. **Widget code gets `em` and `rem` as pixels from its context.** `LayoutStyle` stays in pixels: it is the explicit
   override layer, and units inside its value types would leave its bare scalar fields (gaps, positions) without them
   and make the structs a widget copies larger. A body that sizes a literal from the text calls `context.rem(amount)`
   (from the root size; reading it makes the body depend on the root token and the text scale, so it runs again when
   either changes) or `context.em(amount)` (from the font size the body inherits), and a `Length` token through
   `context.pixels(length)`. The sites that read size tokens into literals use these, and the scalar tokens they read
   become `rem` lengths. `Icon`'s size is an optional `Length`, resolved when it builds, defaulting to 1rem; `Button` and
   the other controls that pass 16 stop passing it, and the rest pass the same pixels in rems (14 is `Length.rem(0.875)`).
7. **The framework's spacing follows the text in `rem`,** chosen so that at text scale 1 every pixel is what it is now:
   control and tab padding and minimum heights, gaps between a control's icon and label, menu and list row padding,
   tooltip padding, and the default row extents of the virtual list and grid. `Density` stays a separate axis (target
   size, not text size): its touch sizes are `rem` lengths too, so both apply. A grid's tracks take the unit of their
   template (decision 1): the showcase's form and gallery grids count rems.
8. **Hosts report the system text size.** NativeKit's system appearance carries it (`text_scale`, 0 where a platform
   has none: GNOME's text scaling factor, Windows' text size, Dynamic Type, Android's font scale, and the browser's
   `font-size: medium`, which a page's own styles do not change; macOS has none). `haxeon.platform.system.Appearance`
   reads it, and a connected context's environment follows it, with the color scheme and high contrast, read when the
   binding connects and again when the window is activated or changes scale, since no platform reports a change of
   the setting. The user's text size belongs to the host: an application that offers its own text size scales the
   theme's root size, which composes with the user's instead of replacing it. The showcase's control does that, and a
   visual case shows it at 1.5.

A transition is keyed by a node's ID or else its widget type, so nodes of one type whose `em` lengths resolve
differently can restart each other's transition; that holds today across classes, and is not changed here. The
inspector shows a resolved length with what it came from (`12 (0.75em)`): a value resolved from ems or rems keeps the
length it was declared as on its `StyleSource` (`declared`), which the declaration makes once per source, so a computed
style stores nothing more.

## Steps

1. **`Length` and units in declarations, resolved in the builder** (decisions 1–3): the length properties, the
   declaration and token forms, the marks, the resolution order around transitions, `build()` for `edit()` styles, the
   root token's watch. Tests: each unit on each value kind, font size against the parent and other lengths against the
   node, local style replacing a rule's ems, a transition of a length in ems (the font size itself does not animate), a
   text scale change and a root token change on a retained tree against a full build, and the frame allocation budget.
   No rule uses a unit yet, so every golden is unchanged.
2. **Every font size takes a `Length`** (decision 5): `TextStyleOverride` and its callers, `DefaultTextStyle`, span
   overrides, the direct `TextStyle` sites and the dock's tab measurement. Test: each of those paths follows the text
   scale once.
3. **Widget code's sizes from its context** (decision 6): `context.em`/`rem`, the token-reading literals, `Icon`'s
   default and the controls' icon sizes.
4. **Type and spacing tokens in `rem`** (decisions 4 and 7). Checked by every web and native golden being
   pixel-identical at scale 1, then a showcase visual case at scale 1.5 with the showcase's text size control, and the
   inspector's source for a resolved length.
5. **Hosts report the system text size** (decision 8): NativeKit's appearance, the platform query and the binding.
   Checked on GTK by running the showcase under a text scaling factor of 1.5, and on the web by NativeKit's system
   test.
6. **Grid templates in `em`/`rem`** (decision 1): `GridTemplate`'s unit, its `pixels`, the builder's resolution and the
   inspector's declared sizes; the showcase's grids in rems. Test: a rule's template in rems under two text scales and
   a smaller root, and a local fill grid in ems of the node's font size. Every golden is unchanged.

Each step keeps retained frames equal to full ones (the framework test, the marks fuzz, the soak with every verifier)
and adds no allocation per frame.

## Consequences

- A rule can size anything in proportion to the text, of its node or of the root, with CSS's meaning for both.
- The user's system text size scales the interface's text and the framework's spacing, once hosts report it; an
  application's own pixel lengths stay fixed until it uses `rem`, as on the web.
- A theme's type and spacing tokens are `Length`s or rem amounts rather than pixels, which a custom theme follows.
- Widget code sizes a literal from the text through its context, and a body that does so runs again when the text
  scale changes.
