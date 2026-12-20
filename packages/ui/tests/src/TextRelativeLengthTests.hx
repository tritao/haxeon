import haxeon.ui.CornerRadii;
import haxeon.ui.FontCollection;
import haxeon.ui.Insets;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutFrame;
import haxeon.ui.LayoutSession;
import haxeon.ui.LayoutStyle;
import haxeon.ui.LengthUnit;
import haxeon.ui.animation.AnimationController.Easing;
import haxeon.ui.animation.AnimationScheduler;
import haxeon.ui.core.RenderNode;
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
import haxeon.ui.widgets.Keyed;
import haxeon.ui.widgets.layout.Column;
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
#end
