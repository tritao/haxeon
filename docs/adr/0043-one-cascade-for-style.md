# 43. One cascade for style: declared once, tokens by reference, text included, typed identities, scoped sheets

Date: 2026-12-16

## Status

Accepted. Implemented in the steps below.

## Context

The style system is a typed cascade (framework, inherited, theme, application, state, local) over a closed set of 50
properties. Five things in its shape cost more than they should.

1. **The property set is written out four times.** `StyleSlot` numbers the properties; `StyleProperty` makes each with
   its slot, name, default, inheritance and impact; `StyleValues` maps slots to the fields of `NodeStyle` and
   `PaintStyle` in five switches (`color`, `number`, `boolean`, `axis`, `effectsOf`) and two more switches by kind
   (`declaration`, `ComputedStyle.inspectedValue`); `LayoutStyle` repeats `NodeStyle`'s fields, which must stay in the
   same order because a `Diff` bit is used to name the same field in both, and `NodeStyle.of` copies them one by one. A
   new property touches every list, and a list out of order is a silent bug.
2. **The theme copies its tokens into rules.** `Theme.refreshStyles` clears its sheet and builds about 100 rules again
   from the current values of `ThemeTokens`. A token edited without a call to `refreshStyles` changes nothing, and 105
   reads of `context.theme.tokens.*` in 35 widget and example files bypass the cascade altogether. The theme's sheet
   also holds the rules of application-level classes (`inspector-section-header`, `viewport-tool`, `tab-header`).
3. **Text is styled twice.** `FontSize`, `LetterSpacing` and `TextColor` are inherited cascade properties, while
   `BuildContext` keeps a separate stack of `ResolvedTextStyle` (`withTextStyle`, `resolveTextRole`), captured and
   restored per render scope, for the font, wrapping, alignment, line height, direction and tab width. The size a label
   gets has two sources and two inheritance paths.
4. **Style identities are strings.** Selectors name widget types and classes by string (`widget("button")`,
   `className("navigation")`; 46 type selectors in 8 files). A typo matches nothing and reports nothing.
5. **Styling by context threads classes down.** Selectors match the node alone (no combinators), which keeps matching
   cheap and the cache keyed simply; a subtree styled differently ("buttons inside this toolbar") has to pass a class to
   every widget in it.

## Decision

1. **A property names its field by key paths, once, in the registry.** A property whose value is a `Float`, `Bool`,
   `Int`, `Color`, `Insets`, `LayoutAxis` or `Transform2D` holds two key paths to its field: one rooted at the builder
   (`\StyleBuilder.values.node.childGap`), which writes it, and one rooted at the computed style
   (`\ComputedStyle.values.node.childGap`), which reads it; with the field's `Diff` bit. The paths are rooted at the
   classes because a path rooted at the record (`\StyleValues.node.childGap`) writes the whole record back on every set:
   measured on two million writes each of four kinds, 1511 ms against 109 ms for the switches it replaced, while
   class-rooted paths take 99 ms and allocate nothing. Those classes are not generic, so no value is boxed. A property
   holding an enum, a chain or the mask is the only one of its kind, so a switch by kind reads and writes its field.
   The slot is the order the properties are made in. `StyleSlot`, the setters' and getters' switches by slot, the
   tables from fields to properties and the list of defaults go. The registry is checked once, when it is first read:
   each property writes a probe value through its write path, the field that changed must be the one its bit names, and
   what it reads back, written again, must change that field too; every field of `NodeStyle` and `PaintStyle` has one
   property. `LayoutStyle` keeps its authoring API (447 call sites build one); its setters cannot be key-path targets,
   so the local-style overlay (`StyleResolver.applyLocal`, `NodeStyle.overriddenBy`) stays written out, field by field
   and by name, as the hottest paths of a resolution.
2. **Rules refer to tokens.** A token is a field of `ThemeTokens`, and a declaration may name one by its key path
   (`StyleValue.colorToken(StyleProperty.Background, \ThemeTokens.accent)`, with `numberToken` and `insetsToken`) in
   place of a value; the resolver reads the active theme's value when it resolves. `ThemeTokens` is an `Observable`
   class, so widget bodies keep reading `tokens.accent` and a body that reads a token runs again when it changes. The
   build context watches the tokens its sheets' rules name (a `Derived` over them): a change to one moves its style
   revision, which restyles through the existing `NeedsStyle` path and drops the resolver's cache, so rules are made
   once and `refreshStyles` goes. A token no rule names restyles nothing. Per-token restyling is not built until
   measured: a theme change is rare and already a full restyle.
   Widget rules live with their widget, in a `Rules` static over the tokens (`Button.Rules`), added to one shared sheet
   (`ThemeRules.sheet`) that every theme layers: a theme is its tokens, and the program holds the rules of the widgets
   it uses. Rules for application classes live with the application component that owns the class. The static
   initialisers run in dependency order, so the rules of a class on `Button` follow `Button`'s own, as the cascade's
   ties need. A rule colour derived from another token is a token of its own (`separator`), set by the palette.
3. **Text is part of the cascade.** The font, size, letter spacing, colour, wrapping, alignment, line height, direction
   and tab width are inherited style properties. What text inherits at the top is the style of a root type
   (`ThemeRules.RootType`), whose rules give the body colour and size from tokens. A text role is a style class of
   `Text` (`Text.HeadingClass` and its kin) whose rules set only what makes the role, its size from a token, wrapping or
   colour, and leave the rest inherited. `DefaultTextStyle` is a container that sets inherited text properties for its
   subtree; the text style stack, its per-scope capture and the theme's per-role text styles go. A control's label
   resolves under the control's own style (`BuildContext.resolveStyledUnder`), so a rule on the control, in any state,
   restyles its label; the special case that let only non-framework font sizes reach a label goes with it. Colour
   precedence is the text's own colour, then its override's, then the cascade's.
4. **Style identities are declared values.** A widget type (`StyleType`) and a class (`StyleClass`) are declared once, as
   statics of the widget or component that gives them (`Button.WidgetType`, `Button.SecondaryClass`,
   `Dialog.BackdropType`), and selectors, targets and identities take only those values: there is no conversion from
   `String`, so a misspelt name is a compile error. A widget's own type is `WidgetType`, not `Type`, which names the
   standard reflection class. Keys and IDs stay strings: they are data, not declarations. Tags go: no rule selected on
   one, and every tag a widget gave repeated its type or named its family, which a type or a class says as well; matching,
   hashing and the cache compare one list fewer. Naming any static of a class makes that class's static initialisers part
   of the program, so a theme that names a widget's class costs that widget's statics even in an app that never builds it;
   rules beside their widgets (decision 2) end that for the theme.
5. **A sheet may be scoped to a subtree.** `ScopedStyleSheet(sheet, child)` (or `BuildContext.withStyleSheet`) applies
   a sheet to what its child builds, layered after the application's sheet and before local style, nearer scopes later;
   its state rules come after the application's state rules, as the theme's and application's do. Selectors still match
   the node alone. The sheets in effect form a chain (`StyleScope`) made when the container builds: it holds each sheet
   with its revision and the values of the tokens its rules name, read then, so a token change builds the container
   again, while a change to the sheet itself shows when the subtree next builds, as any other input does. The resolver
   keys its cache by the chain, a kept component body is reused only under an equal chain, and state dependencies,
   key and ID rules and transitions of scoped sheets count as the theme's and application's do; the nearest sheet that
   animates a property gives its transition.

Smaller: `StyleValue.radiusAll` and `radiusAllToken` set all four corners; the theme's own helper is gone. Grid (track)
layout is a feature of its own and is not part of this decision.

## Steps

1. Key-path properties and the field lists (decision 1).
2. Typed style identities (decision 4), since steps 3 and 4 rewrite the rules that name them.
3. Tokens by reference and rules beside their widgets (decision 2), with the radius shorthand.
4. Text in the cascade (decision 3).
5. Scoped sheets (decision 5).

Each step keeps behaviour: retained frames equal full ones (the UI framework test, the marks fuzz), the soak's
retention check, and the native visual check. The soak's `build_per_frame` and the census bound what a step may add:
none of them should allocate more per frame or keep more live.

## Consequences

- A property is added in two places: its field in a storage struct and its registry entry, which names the field by
  checked paths that the registry's own check verifies.
- A theme is edited by setting tokens; nothing has to be called after.
- A label's text style has one answer, and the inspector shows where it came from.
- Renaming a style class is a compile error at every use rather than a silent mismatch.
- Subtree styling no longer needs classes threaded through every widget, and matching stays per node.
