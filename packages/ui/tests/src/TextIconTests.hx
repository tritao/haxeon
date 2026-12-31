import haxeon.ui.Color;
import haxeon.ui.Length;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Key;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.StateStore;
import haxeon.ui.core.TextStyleOverride;
#if !wasm
import haxeon.ui.icons.IconData;
#end
import haxeon.ui.icons.IconName;
import haxeon.ui.semantics.Semantics;
import haxeon.ui.style.StyleSheet;
import haxeon.ui.style.StyleValue;
import haxeon.ui.theme.Theme;
import haxeon.ui.widgets.Icon;
import haxeon.ui.widgets.text.Text;
import std.test.Expect;

/** Native leaves preserve inherited, authored and local typography on every target. */
@:test function textIcons():Void @:privateAccess {
	var store = new StateStore();
	var context = new BuildContext(store, null, null, null, Theme.light());
	context.beginFrame();
	var inherited = context.rootStyle().textStyle();
	var plain = context.buildKeyed(new Key("plain"), new Text("plain")).node();
	if (plain.text != "plain" || plain.semantics == null || plain.semantics.label != "plain"
		|| plain.textStyle.fontSize != inherited.fontSize
		|| plain.textStyle.letterSpacing != inherited.letterSpacing) {
		return Expect.fail("check 1");
	}

	var sheet = new StyleSheet("leaf-typography");
	sheet.rule(StyleSelector.widget(Text.Kind), [
		StyleValue.fontSize(31.0),
		StyleValue.letterSpacing(0.0),
		StyleValue.textColor(Color.fromBytes(0, 0, 0, 0))
	]);
	context.setStyleSheet(sheet);
	var authored = context.buildKeyed(new Key("authored"), new Text("authored")).node();
	if (authored.textStyle.fontSize != 31.0 || authored.textStyle.letterSpacing != 0.0
		|| authored.textColor.alpha != 0.0) {
		return Expect.fail("check 2");
	}

	var blue = Color.fromBytes(0, 0, 255);
	var local = context.buildKeyed(new Key("local"), new Text("local", null, blue,
		TextStyleOverride.text(Length.px(18.0), Length.px(2.0), Color.fromBytes(255, 0, 0)))).node();
	if (local.textStyle.fontSize != 18.0 || local.textStyle.letterSpacing != 2.0
		|| local.textColor.blue != 1.0 || local.textColor.red != 0.0) {
		return Expect.fail("check 3");
	}

	var icon = context.buildKeyed(new Key("search"), new Icon(IconName.Search, Length.px(20.0), blue, "Search")).node();
	if (icon.visualKind != LayoutVisualKind.Custom || icon.hitTestSelf
		|| icon.style.width.value != 20.0 || icon.style.height.value != 20.0
		|| icon.semantics == null || icon.semantics.role != AccessibilityRole.Image
		|| icon.semantics.label != "Search") {
		return Expect.fail("check 4");
	}
	var decorative = context.buildKeyed(new Key("decoration"), new Icon(IconName.Search)).node();
	if (decorative.semantics != null || decorative.hitTestSelf) return Expect.fail("check 5");
	store.endFrame();
	context.dispose();
}

#if !wasm
@:test function cadSketchIconsBuild():Void {
	var cadIcons:Array<IconName> = [
		Select, Line, Rectangle, Circle, Arc, Ellipse, Slot, Polygon, Spline, Conic, Point, Guide, Project,
		Move, RemoveContour, Trim, Extend, Split, Fillet, Chamfer, Mirror, Offset, Pattern, CircularPattern,
		Blend, Dimension, Coincident, Horizontal, Vertical, AutoConstrain, Parallel, Perpendicular, Tangent,
		Equal, Collinear, Concentric, Midpoint, Symmetric, Fix, Construction, Slice, Extrude, Pocket, Hole,
		Plane, Revolve, Boolean, Sweep, Loft, Shell, Draft, Edit, Eye, EyeOff, Paste, Drawing, SheetMetal, Export
	];
	for (name in cadIcons) {
		var path = IconData.build(name);
		if (path == null) return Expect.fail("missing icon path");
	}
}
#end
