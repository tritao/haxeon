import haxeon.ui.Color;
import haxeon.ui.CornerRadii;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.core.RenderNode;
import haxeon.ui.style.StyleClass;
import haxeon.ui.style.StyleProperty;
import haxeon.ui.style.StyleSheet;
import haxeon.ui.style.StyleSheet.StyleSelector;
import haxeon.ui.style.StyleValue;
import haxeon.ui.widgets.Keyed;
import haxeon.ui.widgets.layout.Box;
import haxeon.ui.widgets.layout.Column;
import haxeon.ui.widgets.layout.Row;
import haxeon.ui.widgets.text.Text;
import std.test.Expect;

final CARD = StyleClass("layout-card");
final SELECTED = StyleClass("layout-card-selected");

final BASE_BG = Color.rgba(0.1, 0.2, 0.3, 1.0);
final BASE_BORDER = Color.rgba(0.4, 0.5, 0.6, 1.0);
final SELECTED_BG = Color.rgba(0.2, 0.4, 0.8, 1.0);
final SELECTED_BORDER = Color.rgba(0.9, 0.3, 0.2, 1.0);
final CLEAR = Color.rgba(0.0, 0.0, 0.0, 0.0);

function cardSheet():StyleSheet {
	var sheet = new StyleSheet("layout-classes-test");
	for (kind in [Column.Kind, Row.Kind, Box.Kind]) {
		sheet.rule(StyleSelector.widget(kind).className(CARD), [
			StyleValue.background(BASE_BG),
			StyleValue.borderColor(BASE_BORDER),
			StyleValue.borderWidth(1.0),
			StyleValue.radius(CornerRadii.all(6.0))
		]);
		sheet.rule(StyleSelector.widget(kind).className(CARD).className(SELECTED), [
			StyleValue.background(SELECTED_BG),
			StyleValue.borderColor(SELECTED_BORDER)
		]);
	}
	return sheet;
}

function checkBaseCard(node:RenderNode, label:String, checkBackground:Bool = true):Void {
	var style = node.computedStyle;
	Expect.that(style != null, '$label has computedStyle');
	if (style == null) return;
	if (checkBackground) Expect.that(style.getColor(StyleProperty.Background) == BASE_BG, '$label base background');
	Expect.that(style.getColor(StyleProperty.BorderColor) == BASE_BORDER, '$label base border color');
	Expect.near(style.getNumber(StyleProperty.BorderWidth), 1.0);
	Expect.that(node.style.radius == CornerRadii.all(6.0), '$label base radius');
}

function checkSelectedCard(node:RenderNode, label:String, checkBackground:Bool = true):Void {
	var style = node.computedStyle;
	Expect.that(style != null, '$label has computedStyle');
	if (style == null) return;
	if (checkBackground) {
		Expect.that(style.getColor(StyleProperty.Background) == SELECTED_BG, '$label selected background');
	}
	Expect.that(style.getColor(StyleProperty.BorderColor) == SELECTED_BORDER, '$label selected border color');
	Expect.near(style.getNumber(StyleProperty.BorderWidth), 1.0);
	Expect.that(node.style.radius == CornerRadii.all(6.0), '$label selected radius');
}

@:test function layoutContainersMatchSingleAndComposedClasses():Void {
	var harness = new ScopeHarness();
	harness.context.setStyleSheet(cardSheet());
	var children = [new Keyed("label", new Text("ok"))];

	checkBaseCard(harness.show(new Column(children, classes: [CARD])), "Column");
	checkSelectedCard(harness.show(new Column(children, classes: [CARD, SELECTED])), "Column selected");

	checkBaseCard(harness.show(new Row(children, classes: [CARD])), "Row");
	checkSelectedCard(harness.show(new Row(children, classes: [CARD, SELECTED])), "Row selected");

	checkBaseCard(harness.show(new Box(LayoutAxis.fixed(40.0), LayoutAxis.fixed(20.0),
		CLEAR, classes: [CARD])), "Box empty", false);
	checkSelectedCard(harness.show(new Box(LayoutAxis.fixed(40.0), LayoutAxis.fixed(20.0),
		CLEAR, classes: [CARD, SELECTED])), "Box empty selected", false);

	checkBaseCard(harness.show(new Box(LayoutAxis.fixed(40.0), LayoutAxis.fixed(20.0),
		CLEAR, child: new Text("ok"), classes: [CARD])), "Box child", false);
	checkSelectedCard(harness.show(new Box(LayoutAxis.fixed(40.0), LayoutAxis.fixed(20.0),
		CLEAR, child: new Text("ok"), classes: [CARD, SELECTED])), "Box child selected", false);

	harness.context.dispose();
}

@:test function layoutContainerClassesEqualityAndPositionalStyleId():Void {
	var children = [new Keyed("t", new Text("x"))];
	var style = LayoutStyle();
	var mutable = [CARD];
	var col = new Column(children, style, "col-id", mutable);
	mutable.push(SELECTED);

	Expect.that(col == new Column(children, style, "col-id", [CARD]));
	Expect.that(col != new Column(children, style, "col-id", [CARD, SELECTED]));
	Expect.that(new Column(children, style, "col-id") == new Column(children, style, "col-id", []));

	var row = new Row(children, style, "row-id", [CARD]);
	Expect.that(row == new Row(children, style, "row-id", [CARD]));
	Expect.that(row != new Row(children, style, "row-id", [SELECTED]));
	Expect.that(new Row(children, style, "row-id") == new Row(children, style, "row-id", []));

	var box = new Box(LayoutAxis.fixed(10.0), LayoutAxis.fixed(10.0), CLEAR, 0.0, null, null,
		"box-id", [CARD]);
	Expect.that(box == new Box(LayoutAxis.fixed(10.0), LayoutAxis.fixed(10.0), CLEAR, 0.0, null, null,
		"box-id", [CARD]));
	Expect.that(box != new Box(LayoutAxis.fixed(10.0), LayoutAxis.fixed(10.0), CLEAR, 0.0, null, null,
		"box-id", [CARD, SELECTED]));

	var harness = new ScopeHarness();
	var colNode = harness.show(col);
	Expect.that(colNode.styleType == Column.Kind && colNode.styleId == "col-id");
	var rowNode = harness.show(row);
	Expect.that(rowNode.styleType == Row.Kind && rowNode.styleId == "row-id");
	var boxNode = harness.show(box);
	Expect.that(boxNode.styleType == Box.Kind && boxNode.styleId == "box-id");
	harness.context.dispose();
}
