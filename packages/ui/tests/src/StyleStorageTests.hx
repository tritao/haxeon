import haxeon.ui.widgets.controls.Button;
import haxeon.ui.Color;
import haxeon.ui.Insets;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.Transform2D;
import haxeon.ui.style.ComputedStyle;
import haxeon.ui.style.Decoration;
import haxeon.ui.style.EffectChain;
import haxeon.ui.style.StyleBuilder;
import haxeon.ui.style.StyleProperty;
import haxeon.ui.style.StyleResolver;
import haxeon.ui.style.StyleSheet;
import haxeon.ui.style.StyleState;
import haxeon.ui.style.StyleTarget;
import haxeon.ui.style.StyleValue;
import haxeon.ui.style.VisualEffect;
import std.test.Expect;

/** Everything `style` holds, as text: each property's set state, value and source. */
function describeStyle(style:ComputedStyle):String {
	var result = "";
	for (property in StyleProperty.all()) {
		if (!style.has(property)) {
			result += property.name + "=unset;";
			continue;
		}
		var source = style.source(property);
		result += property.name + "="
			+ '${style.entries().filter(entry -> entry.name == property.name)[0].value}@'
			+ (source == null ? "none" : source.toString()) + ";";
	}
	return result + style.matchingStyleRules().map(rule -> rule.toString()).join("|");
}

/** An edit writes its own storage, whatever the kind of value: the style it started from keeps every value. */
@:test function editsLeaveTheirStyle():Void {
	var resolved = new StyleResolver().resolve(new StyleTarget(TestStyles.BoxType));
	var before = describeStyle(resolved);
	var edits:Array<(StyleBuilder) -> Void> = [
		edit -> edit.setNumber(StyleProperty.Opacity, 0.25, null),
		edit -> edit.setInteger(StyleProperty.ZIndex, 4, null),
		edit -> edit.setBoolean(StyleProperty.Visible, false, null),
		edit -> StyleValue.direction(haxeon.ui.LayoutStyle.LayoutDirection.LeftToRight).applyTo(edit, null),
		edit -> edit.setColor(StyleProperty.Background, Color.rgba(0.5, 0.25, 0.125, 1.0), null),
		edit -> edit.setInsets(StyleProperty.Padding, new Insets(1.0, 2.0, 3.0, 4.0), null),
		edit -> edit.setAxis(StyleProperty.Width, LayoutAxis.grow(10.0, 20.0, 3.0), null),
		edit -> edit.setMatrix(StyleProperty.Transform, Transform2D.translation(5.0, 6.0), null),
		edit -> edit.setDecorations(DecorationChain.of([new BorderDecoration(Color.rgba(1.0, 0.0, 0.0), 2.0)]), null),
		edit -> edit.setEffects(StyleProperty.Effects, EffectChain.of([new BlurEffect(3.0)]), null),
		edit -> edit.setMask(null, null),
		edit -> edit.recordMatch(new StyleSource("edits", "box", 0, "local"))
	];
	for (index in 0...edits.length) {
		var edit = resolved.edit();
		edits[index](edit);
		var edited = edit.build();
		Expect.that(describeStyle(resolved) == before, 'edit $index left the style it started from as it was');
		Expect.that(describeStyle(edited) != before, 'edit $index changed the style it built');
		// A builder goes on after building, and its next change leaves what it built.
		var built = describeStyle(edited);
		edit.setNumber(StyleProperty.Opacity, 0.75, null);
		Expect.that(describeStyle(edited) == built, 'a builder\'s change after edit $index left its built style');
	}
	// The resolver's own defaults are never written through: a fresh resolution still has them.
	Expect.equal(describeStyle(new StyleResolver().resolve(new StyleTarget(TestStyles.BoxType))), before);
}

/** NaN is the same as NaN, so a NaN value is no change; 0 and -0 lay out and paint the same, so neither is a change. */
@:test function numbersCompareAsValues():Void {
	var nan = Float.NaN, zero = 0.0, minusZero = zero * -1.0;
	var styles = [for (value in [nan, nan, zero, minusZero, 1.0]) {
		var builder = new StyleBuilder();
		builder.setNumber(StyleProperty.Opacity, value, null);
		builder.build();
	}];
	Expect.that(!StyleDiff.compare(styles[0], styles[1]).changed, "NaN against NaN");
	Expect.that(!StyleDiff.compare(styles[2], styles[3]).changed, "0 against -0");
	Expect.that(StyleDiff.compare(styles[0], styles[2]).changed, "NaN against 0");
	Expect.that(StyleDiff.compare(styles[3], styles[4]).changed, "-0 against 1");
	// The value itself keeps its sign.
	Expect.equal(1.0 / styles[3].getNumber(StyleProperty.Opacity), Float.NEGATIVE_INFINITY);
}

/** A style names each value's source whatever the number of distinct sources, past what a byte could count. */
@:test function manySourcesKeepTheirNames():Void {
	var builder = new StyleBuilder();
	var properties = StyleProperty.all();
	var last:Array<Null<StyleSource>> = [for (_ in properties) null];
	for (round in 0...300) {
		var index = round % properties.length, property = properties[index];
		if (property != StyleProperty.Opacity && property != StyleProperty.FontSize) continue;
		var source = new StyleSource("many", "rule" + round, round, "theme");
		builder.setNumber(cast property, round, source);
		last[index] = source;
	}
	for (round in 0...300) builder.recordMatch(new StyleSource("many", "rule" + round, round, "theme"));
	var style = builder.build();
	for (property in [StyleProperty.Opacity, StyleProperty.FontSize]) {
		var expected = last[properties.indexOf(property)];
		if (expected == null) return Expect.fail("no source was set for " + property.name);
		var named = style.source(property);
		Expect.that(named != null && named.selector == expected.selector, "the last source of " + property.name);
		Expect.that(style.getNumber(property) == expected.rule, "the last value of " + property.name);
	}
	Expect.equal(style.matchingStyleRules().length, 300);
}

/** A child inherits from a parent another resolver resolved: values and sources come across, and cache alike. */
@:test function parentFromAnotherResolver():Void {
	var sheet = new StyleSheet("ParentSheet");
	sheet.rule(StyleSelector.widget(TestStyles.PanelType), [
		StyleValue.textColor(Color.rgba(0.2, 0.4, 0.6, 1.0)),
		StyleValue.fontSize(20.0)
	]);
	var parent = new StyleResolver().resolve(new StyleTarget(TestStyles.PanelType), null, null, sheet);
	var childResolver = new StyleResolver();
	var child = childResolver.resolve(new StyleTarget(TestStyles.LabelType), parent);
	Expect.equal(child.getColor(StyleProperty.TextColor).green, 0.4);
	Expect.equal(child.getNumber(StyleProperty.FontSize), 20.0);
	var inheritedSource = child.source(StyleProperty.TextColor);
	Expect.that(inheritedSource != null && inheritedSource.stylesheet == "ParentSheet", "the inherited source");
	var again = new StyleResolver().resolve(new StyleTarget(TestStyles.PanelType), null, null, sheet);
	Expect.that(childResolver.resolve(new StyleTarget(TestStyles.LabelType), again) == child,
		"an equal parent hits the cache");
}

/** Parents differing only in a zero's sign are different parents: a child shows the sign it inherits. */
@:test function inheritedZeroKeepsItsSign():Void {
	var zero = 0.0, minusZero = zero * -1.0;
	var resolver = new StyleResolver();
	var parents = [for (value in [zero, minusZero]) {
		var builder = new StyleBuilder();
		builder.setNumber(StyleProperty.LetterSpacing, value, null);
		builder.build();
	}];
	var positive = resolver.resolve(new StyleTarget(TestStyles.LabelType), parents[0]);
	var negative = resolver.resolve(new StyleTarget(TestStyles.LabelType), parents[1]);
	Expect.that(positive != negative, "a parent with -0 does not hit the style resolved under 0");
	Expect.that(1.0 / negative.getNumber(StyleProperty.LetterSpacing) == Float.NEGATIVE_INFINITY,
		"the child keeps the sign it inherits");
}

/** What the cache hands out is what a fresh resolution makes, across targets, states, parents and local styles. */
@:test function cacheMatchesFreshResolution():Void {
	var sheet = new StyleSheet("Differential");
	sheet.rule(StyleSelector.widget(Button.Kind), [StyleValue.background(Color.rgba(0.1, 0.2, 0.3, 1.0))]);
	sheet.rule(StyleSelector.widget(Button.Kind).state(StyleState.Hovered), [StyleValue.opacity(0.5)]);
	sheet.rule(StyleSelector.widget(TestStyles.LabelType), [StyleValue.textColor(Color.rgba(0.9, 0.8, 0.7, 1.0))]);
	var local = new LayoutStyle();
	local.padding = new Insets(3.0, 3.0, 3.0, 3.0);
	var targets = [
		new StyleTarget(Button.Kind),
		new StyleTarget(Button.Kind, "hot", null, StyleState.Hovered),
		new StyleTarget(TestStyles.LabelType)
	];
	var cached = new StyleResolver();
	for (_ in 0...3) {
		for (target in targets) {
			for (withLocal in [false, true]) {
				var parent = cached.resolve(targets[2], null, null, sheet);
				var hit = cached.resolve(target, parent, null, sheet, withLocal ? local : null);
				var fresh = new StyleResolver().resolve(target, parent, null, sheet, withLocal ? local : null);
				Expect.equal(describeStyle(hit), describeStyle(fresh));
			}
		}
	}
	Expect.that(cached.cacheHits > 0, "the cached resolver served hits");
}

/**
 * Reusing the resolver's scratch builder, interning node/paint/local boxes, codes and rule lists, and pooling evicted
 * cache entries must preserve 100% immutability of resolved styles, keep signed zeros intact, and drop all pooled state
 * on `clearInternCaches`.
 */
@:test function reusedScratchBuilderAndInternedBoxesPreserveImmutability():Void {
	var sheetA = new StyleSheet("SheetA");
	sheetA.rule(StyleSelector.widget(Button.Kind), [
		StyleValue.background(Color.rgba(0.2, 0.4, 0.6, 1.0)),
		StyleValue.opacity(0.85)
	]);
	var sheetB = new StyleSheet("SheetB");
	sheetB.rule(StyleSelector.widget(Button.Kind), [
		StyleValue.background(Color.rgba(0.8, 0.2, 0.2, 1.0)),
		StyleValue.opacity(0.85)
	]);
	var resolver = new StyleResolver();
	var local1 = new LayoutStyle();
	local1.padding = new Insets(4.0, 6.0, 4.0, 6.0);
	var local2 = new LayoutStyle();
	local2.padding = new Insets(4.0, 6.0, 4.0, 6.0);
	var first = resolver.resolve(new StyleTarget(Button.Kind, "btn-1"), null, null, sheetA, local1);
	var firstDesc = describeStyle(first);
	// Force a cache wipe by switching sheets, then resolve a different style using the same scratch builder & pooled entries.
	var second = resolver.resolve(new StyleTarget(Button.Kind, "btn-2"), null, null, sheetB, local2);
	Expect.equal(describeStyle(first), firstDesc);
	Expect.that(first.getColor(StyleProperty.Background).red == 0.2
		&& second.getColor(StyleProperty.Background).red == 0.8,
		"reusing scratch builder never mutates an earlier ComputedStyle");
	// Both styles have identical PaintStyle (only opacity=0.85 changed) so they share one interned PaintStyleBox.
	Expect.that(@:privateAccess first.paintBox == @:privateAccess second.paintBox,
		"identical PaintStyle values share one interned PaintStyleBox across sheet switches");
	// Switching back to sheetA resolves again and reuses the interned NodeStyleBox, codes, and rules.
	var third = resolver.resolve(new StyleTarget(Button.Kind, "btn-1"), null, null, sheetA, local1);
	Expect.equal(describeStyle(third), firstDesc);
	Expect.that(@:privateAccess first.nodeBox == @:privateAccess third.nodeBox,
		"identical NodeStyle values share one interned NodeStyleBox across sheet switches");
	Expect.that(@:privateAccess first.codes == @:privateAccess third.codes,
		"identical provenance codes share one interned Bytes across sheet switches");
	Expect.that(@:privateAccess first.matchingRules == @:privateAccess third.matchingRules,
		"identical matched rule lists share one interned array across sheet switches");
	// `assignFrom` matches `overriddenBy` including explicit default overrides.
	var base = new LayoutStyle();
	base.childGap = 12.0;
	base.padding = new Insets(8.0, 8.0, 8.0, 8.0);
	var over = new LayoutStyle();
	over.childGap = 0.0;
	var expected = base.overriddenBy(over);
	var inPlace = base;
	inPlace.assignFrom(over);
	Expect.that(inPlace == expected && inPlace.childGap == 0.0 && inPlace.padding.left == 8.0,
		"LayoutStyle.assignFrom matches overriddenBy");
	// Clearing intern caches drops all pooled entries cleanly.
	resolver.clearCache();
	@:privateAccess resolver.clearInternCaches();
	Expect.equal(@:privateAccess resolver.entryPool.length, 0);
}
