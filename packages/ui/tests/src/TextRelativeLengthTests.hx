import haxeon.ui.CornerRadii;
import haxeon.ui.FontCollection;
import haxeon.ui.GridTemplate;
import haxeon.ui.GridTemplate.GridTrack;
import haxeon.ui.Insets;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutFrame;
import haxeon.ui.LayoutSession;
import haxeon.ui.LayoutStyle;
import haxeon.ui.Length;
import haxeon.ui.LengthUnit;
import haxeon.ui.StyledText;
import haxeon.ui.animation.AnimationController.Easing;
import haxeon.ui.animation.AnimationScheduler;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.RenderNode.LayoutVisualKind;
import haxeon.ui.core.TextStyleOverride;
import haxeon.ui.core.UiContext;
import haxeon.ui.core.View;
import haxeon.ui.style.ComputedStyle;
import haxeon.ui.style.StyleProperty;
import haxeon.ui.style.StyleResolver;
import haxeon.ui.style.StyleSheet;
import haxeon.ui.style.StyleSheet.StyleSelector;
import haxeon.ui.style.StyleState;
import haxeon.ui.style.StyleTarget;
import haxeon.ui.style.StyleValue;
import haxeon.ui.icons.IconName;
import haxeon.ui.widgets.Icon;
import haxeon.ui.widgets.Keyed;
import haxeon.ui.widgets.controls.Spinner;
import haxeon.ui.widgets.layout.Column;
import haxeon.ui.widgets.text.DefaultTextStyle;
import haxeon.ui.widgets.text.Text;

// Lays text out with NativeKit UI's fonts; a Wasm test run has no native libraries.
#if !wasm
private class Lengths {
	public final ui:UiContext;
	public var local:Null<LayoutStyle> = null;

	public function new(fonts:FontCollection) {
		ui = UiContext(LayoutSession.create(), fonts);
		var sheet = StyleSheet("Lengths");
		sheet.rule(StyleSelector.widget(Column.Kind), [
			StyleValue.fontSize(20.0),
			StyleValue.padding(Insets(0.5, 0.25, 0.5, 0.25), Em),
			StyleValue.length(StyleProperty.ChildGap, 1.0, Rem),
			StyleValue.width(LayoutAxis.fixed(10.0), Rem),
			StyleValue.height(LayoutAxis.percent(0.5), Rem),
			StyleValue.radius(CornerRadii.all(0.5), Em)
		]);
		sheet.rule(StyleSelector.widget(Text.Kind), [
			StyleValue.fontSize(1.5, Em),
			StyleValue.letterSpacing(0.1, Em)
		]);
		ui.buildContext.setStyleSheet(sheet);
	}

	public function submit():Void {
		var style = local;
		function build():View
			return Column([Keyed("label", Text("label"))], style);
		ui.submit(KeyedRoot("lengths", build), LayoutFrame(600, 400));
		if (ui.verifyRetention(LayoutFrame(600, 400)) != null)
			throw Exception("a retained frame differs from a full one");
	}

	public function column():ComputedStyle return styleOf(node -> node.styleType == Column.Kind.name);

	public function text():ComputedStyle return styleOf(node -> node.text == "label");

	function styleOf(matches:RenderNode->Bool):ComputedStyle {
		var root = ui.root;
		if (root == null) throw Exception("no root");
		var found:Null<ComputedStyle> = null;
		root.walk(node -> if (found == null && matches(node)) found = node.computedStyle);
		if (found == null) throw Exception("no node");
		return found;
	}
}

function near(actual:Float, expected:Float, what:String):Void
	if ((actual - expected).abs() > 0.001) throw Exception('$what: $actual, expected $expected');

function fonts():FontCollection {
	var fonts = FontCollection.create();
	fonts.add(TestFiles.TEXT_FONT);
	return fonts;
}

/** Ems count the node's own font size, a font size in ems its parent's, and rems the root size; pixels stay. */
@:test function lengthsResolveToPixels():Void {
	var fonts = fonts();
	defer fonts.dispose();
	var lengths = Lengths(fonts);
	lengths.submit();
	var column = lengths.column();
	near(column.getNumber(StyleProperty.FontSize), 20, "a font size in pixels");
	var padding = column.getInsets(StyleProperty.Padding);
	near(padding.left, 10, "padding in ems, left");
	near(padding.top, 5, "padding in ems, top");
	near(column.getNumber(StyleProperty.ChildGap), 16, "a gap in rems");
	near(column.getAxis(StyleProperty.Width).value, 160, "a fixed width in rems");
	near(column.getAxis(StyleProperty.Height).value, 0.5, "a percentage is no length");
	near(column.getRadii(StyleProperty.Radius).topLeft, 10, "radii in ems");
	var text = lengths.text();
	near(text.getNumber(StyleProperty.FontSize), 30, "a font size in ems counts the parent's");
	near(text.getNumber(StyleProperty.LetterSpacing), 3, "letter spacing in ems counts the node's own size");
	near(text.getNumber(StyleProperty.ChildGap), 0, "a length in rems is not inherited as a unit");
	// The inspector shows each resolved length with the one declared.
	var described = [for (entry in column.entries()) entry.name => entry.describe()];
	if (described.get("childGap") != "16 (1rem)") throw Exception('the gap describes as ${described.get("childGap")}');
	if (described.get("padding") != "10, 5, 10, 5 (0.5em 0.25em 0.5em 0.25em)")
		throw Exception('the padding describes as ${described.get("padding")}');
	if (described.get("fontSize") != "20") throw Exception('a pixel size describes as ${described.get("fontSize")}');
}

/** The user's text size scales rems and what follows them, never pixels; the root token sets the rem. */
@:test function textScaleMovesRems():Void {
	var fonts = fonts();
	defer fonts.dispose();
	var lengths = Lengths(fonts);
	lengths.submit();
	lengths.ui.buildContext.environment.textScale = 2.0;
	lengths.submit();
	var column = lengths.column();
	near(column.getNumber(StyleProperty.ChildGap), 32, "a gap in rems at text scale 2");
	near(column.getAxis(StyleProperty.Width).value, 320, "a width in rems at text scale 2");
	near(column.getNumber(StyleProperty.FontSize), 20, "a font size in pixels at text scale 2");
	near(column.getInsets(StyleProperty.Padding).left, 10, "padding in ems of a pixel font size at text scale 2");
	lengths.ui.buildContext.environment.textScale = 1.0;
	lengths.ui.buildContext.theme.tokens.rootFontSize = 10.0;
	lengths.submit();
	near(lengths.column().getNumber(StyleProperty.ChildGap), 10, "a gap in rems of a smaller root");
}

/* The grid the column lays its children out with. */
function columnGrid(lengths:Lengths):Null<GridTemplate> {
	var root = lengths.ui.root;
	if (root == null) throw Exception("no root");
	var found:Null<GridTemplate> = null;
	root.walk(node -> if (node.styleType == Column.Kind.name) found = node.style.grid);
	return found;
}

/**
 * A grid template in rems resolves to pixels and follows the text scale and the root size; a fraction keeps its weight,
 * and a template in ems from local style counts the node's own font size.
 */
@:test function gridTracksFollowTheTextScale():Void {
	var fonts = fonts();
	defer fonts.dispose();
	var lengths = Lengths(fonts);
	var sheet = StyleSheet("Grid lengths");
	sheet.rule(StyleSelector.widget(Column.Kind), [
		StyleValue.fontSize(20.0),
		StyleValue.grid(GridTemplate.of([GridTrack.fixed(10.0), GridTrack.fit(2.0, 20.0), GridTrack.fraction(2.0, 1.0)],
			[GridTrack.fixed(3.0)], GridTrack.fit(1.0), Rem))
	]);
	lengths.ui.buildContext.setStyleSheet(sheet);
	function check(rem:Float, label:String):Void {
		lengths.submit();
		var grid = columnGrid(lengths);
		if (grid == null || grid.unit != Px) throw Exception('$label: the computed grid is not in pixels');
		near(grid.columns[0].value, 10 * rem, '$label: a fixed column');
		near(grid.columns[1].min, 2 * rem, '$label: a fit column\'s minimum');
		near(grid.columns[1].max, 20 * rem, '$label: a fit column\'s maximum');
		near(grid.columns[2].value, 2, '$label: a fraction\'s weight');
		near(grid.columns[2].min, rem, '$label: a fraction\'s minimum');
		near(grid.rows[0].value, 3 * rem, '$label: an explicit row');
		near(grid.autoRows.min, rem, '$label: the auto rows\' minimum');
	}
	check(16, "at text scale 1");
	var described = [for (entry in lengths.column().entries()) entry.name => entry.describe()];
	var grid = described.get("grid") ?? "";
	if (!grid.endsWith(" (10rem 2rem 1rem)")) throw Exception('the grid describes as $grid');
	lengths.ui.buildContext.environment.textScale = 2.0;
	check(32, "at text scale 2");
	lengths.ui.buildContext.environment.textScale = 1.0;
	lengths.ui.buildContext.theme.tokens.rootFontSize = 10.0;
	check(10, "under a root of 10");
	var local = Lengths(fonts);
	local.ui.buildContext.setStyleSheet(sheet);
	local.local = LayoutStyle {grid = GridTemplate.fill(5.0, null, null, Em)};
	local.submit();
	var fill = columnGrid(local);
	if (fill == null) throw Exception("no local grid");
	near(fill.fillWidth, 100, "a fill grid's column width in ems of the node's font size");
	near(fill.columns[0].min, 100, "a fill grid's repeated column in ems");
}

/** A later declaration in pixels, or local style, replaces a length in ems. */
@:test function pixelsReplaceEms():Void {
	var fonts = fonts();
	defer fonts.dispose();
	var lengths = Lengths(fonts);
	lengths.local = LayoutStyle {padding = Insets(3.0, 3.0, 3.0, 3.0)};
	lengths.submit();
	near(lengths.column().getInsets(StyleProperty.Padding).left, 3, "local padding over a rule's ems");
	near(lengths.column().getRadii(StyleProperty.Radius).topLeft, 10, "the rule's other ems");
}

/** A transition of a length in ems runs between the pixels its ends resolve to, under each end's font size. */
@:test function emsTransitionInPixels():Void {
	var sheet = StyleSheet("Animated");
	sheet.rule(StyleSelector.widget(Column.Kind), [
		StyleValue.fontSize(20.0),
		StyleValue.radius(CornerRadii.all(0.5), Em)
	]);
	sheet.rule(StyleSelector.widget(Column.Kind).state(StyleState.Hovered), [StyleValue.fontSize(40.0)]);
	sheet.transition(StyleProperty.Radius, 0.1, Easing.Linear);
	var scheduler = AnimationScheduler();
	var resolver = StyleResolver(scheduler);
	var resting = resolver.resolve(StyleTarget(Column.Kind, "animated"), null, sheet);
	near(resting.getRadii(StyleProperty.Radius).topLeft, 10, "radius at rest");
	var hovered = StyleTarget(Column.Kind, "animated", null, StyleState.Hovered);
	resolver.resolve(hovered, null, sheet);
	scheduler.advance(0.05);
	var middle = resolver.resolve(hovered, null, sheet);
	near(middle.getNumber(StyleProperty.FontSize), 40, "the font size, which does not animate");
	near(middle.getRadii(StyleProperty.Radius).topLeft, 15, "radius halfway between the pixels of its ends");
	scheduler.advance(0.1);
	var settled = resolver.resolve(hovered, null, sheet);
	near(settled.getRadii(StyleProperty.Radius).topLeft, 20, "radius at the end");
}
/** Every way to give a font size, in rems or ems, follows the user's text size once; retained frames match full ones. */
@:test function fontSizesFollowTheTextScaleOnce():Void {
	var fonts = fonts();
	defer fonts.dispose();
	var ui = UiContext(LayoutSession.create(), fonts);
	function build():View
		return Column([
			Keyed("rem", Text("rem", null, null, TextStyleOverride.text(Length.rem(1.5)))),
			Keyed("em", Text("em", null, null, TextStyleOverride.text(Length.em(2.0), Length.em(0.25)))),
			Keyed("subtree", DefaultTextStyle(Text("subtree"), TextStyleOverride.text(Length.rem(0.75)))),
			Keyed("nested", DefaultTextStyle(Text("nested", null, null, TextStyleOverride.text(Length.em(2.0))),
				TextStyleOverride.text(Length.rem(0.5)))),
			Keyed("span", Text(StyledText.of("a ").styled("span", TextStyleOverride.text(Length.rem(2.0)))))
		]);
	var frame = LayoutFrame(600, 400);
	function check(scale:Float):Void {
		ui.buildContext.environment.textScale = scale;
		ui.submit(KeyedRoot("sizes", build), frame);
		if (ui.verifyRetention(frame) != null)
			throw Exception('a retained frame at text scale $scale differs from a full one');
		var root = ui.root;
		if (root == null) throw Exception("no root");
		var found:Map<String, RenderNode> = Map();
		root.walk(node -> if (node.text != "") found.set(node.text, node));
		function size(text:String):Float {
			var node = found.get(text);
			if (node == null) throw Exception('no $text');
			return node.textStyle.fontSize;
		}
		var rem = 16.0 * scale, bodySize = rem;
		near(size("rem"), 1.5 * rem, 'a size in rems at $scale');
		near(size("em"), 2.0 * bodySize, 'a size in ems of the body size at $scale');
		var em = found.get("em");
		near(em == null ? -1.0 : em.textStyle.letterSpacing, 0.5 * bodySize,
			'letter spacing in ems of the size it lands on at $scale');
		near(size("subtree"), 0.75 * rem, 'a subtree in rems at $scale');
		near(size("nested"), rem, 'ems inside a subtree in rems at $scale');
		var span = found.get("a span");
		var runs = span == null ? null : span.textRuns;
		if (runs == null || runs.shaping == null) throw Exception("no span runs");
		near(runs.shaping[runs.shaping.length - 1].style.fontSize, 2.0 * rem, 'a span in rems at $scale');
	}
	// The theme's body size is a rem, so ems under it follow the text scale as well.
	check(1.0);
	check(1.5);
	check(1.0);
}
/** Widget code sized from the context follows the text: an icon's default rem, an icon in ems, and a control's height. */
@:test function widgetSizesFollowTheTextScale():Void {
	var fonts = fonts();
	defer fonts.dispose();
	var ui = UiContext(LayoutSession.create(), fonts);
	function build():View
		return Column([
			Keyed("plain", Icon(IconName.Plus)),
			Keyed("em",
				DefaultTextStyle(Icon(IconName.Check, Length.em(2.0)), TextStyleOverride.text(Length.px(10.0)))),
			Keyed("px", Icon(IconName.Close, Length.px(12.0))),
			Keyed("spinner", Spinner())
		]);
	var frame = LayoutFrame(600, 400);
	for (scale in [1.0, 1.5, 1.0]) {
		ui.buildContext.environment.textScale = scale;
		ui.submit(KeyedRoot("widgets", build), frame);
		if (ui.verifyRetention(frame) != null)
			throw Exception('a retained frame at text scale $scale differs from a full one');
		var root = ui.root;
		if (root == null) throw Exception("no root");
		var widths:Array<Float> = [];
		root.walk(node -> if (node.visualKind == LayoutVisualKind.Custom) widths.push(node.style.width.value));
		if (widths.length < 4) throw Exception('found ${widths.length} drawn nodes');
		near(widths[0], 16.0 * scale, 'an icon\'s default size at $scale');
		near(widths[1], 20.0, 'an icon in ems of the pixels it is under at $scale');
		near(widths[2], 12.0, 'an icon in pixels at $scale');
		near(widths[3], 24.0 * scale, 'a spinner from its rem token at $scale');
	}
}
#end
