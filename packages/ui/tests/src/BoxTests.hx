import haxeon.ui.Color;
import haxeon.ui.CornerRadii;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutFrame;
import haxeon.ui.LayoutSession;
import haxeon.ui.LayoutStyle.LayoutPositioning;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.UiContext;
import haxeon.ui.core.View;
import haxeon.ui.widgets.Keyed;
import haxeon.ui.widgets.layout.Box;
import haxeon.ui.widgets.layout.Column;
import std.test.Expect;

final BOX_RED = Color.rgba(1.0, 0.0, 0.0, 1.0);

function boxOf(size:Float, ?child:View, ?options:BoxOptions, radius:Float = 0.0):Box
	return new Box(LayoutAxis.fixed(size), LayoutAxis.fixed(size), BOX_RED, radius, child, options);

@:test function aBoxIsItsSizeAndFill():Void {
	var harness = new ScopeHarness();
	var node = harness.show(new Box(LayoutAxis.fixed(8.0), LayoutAxis.grow(), BOX_RED, 4.0, styleId: "dot"));
	Expect.that(node.style.width == LayoutAxis.fixed(8.0) && node.style.height == LayoutAxis.grow());
	Expect.that(node.style.background == BOX_RED && node.style.radius == CornerRadii.all(4.0));
	Expect.that(node.styleType == Box.Kind && node.styleId == "dot");
	Expect.that(node.style.positioning == LayoutPositioning.Flow && node.hitTestSelf);
	Expect.equal(node.children.length, 0);
	harness.context.dispose();
}

@:test function aBoxHoldsOneChild():Void {
	var harness = new ScopeHarness();
	var node = harness.show(boxOf(20.0, boxOf(5.0), {hitTest: false}));
	Expect.equal(node.children.length, 1);
	Expect.that(node.children[0].style.width == LayoutAxis.fixed(5.0));
	Expect.that(!node.hitTestSelf && node.children[0].hitTestSelf, "its child takes input either way");
	Expect.that(node.style.background == BOX_RED && node.styleType == Box.Kind);
	harness.context.dispose();
}

@:test function eitherCoordinatePlacesABox():Void {
	for (options in [({x: 12.0}:BoxOptions), {y: 7.0}, {x: 12.0, y: 7.0, zIndex: 3}]) {
		var style = boxOf(4.0, options:).style;
		Expect.that(style.positioning == LayoutPositioning.Absolute);
		Expect.near(style.positionX, options.x ?? 0.0);
		Expect.near(style.positionY, options.y ?? 0.0);
		Expect.equal(style.zIndex, options.zIndex ?? 0);
	}
	Expect.that(boxOf(4.0, options: {zIndex: 2}).style.positioning == LayoutPositioning.Flow);
}

@:test function equalBoxesAreKept():Void {
	Expect.that(boxOf(4.0, boxOf(2.0), {x: 1.0}) == boxOf(4.0, boxOf(2.0), {x: 1.0}));
	Expect.that(boxOf(4.0) != boxOf(5.0));
	Expect.that(boxOf(4.0) != boxOf(4.0, options: {hitTest: false}));
	Expect.that(boxOf(4.0, boxOf(2.0)) != boxOf(4.0, boxOf(3.0)));
}

#if !wasm
@:test function aPlacedBoxLeavesTheFlow():Void {
	var ui = new UiContext(LayoutSession.create());
	ui.verifyRetentionEvery = 1;
	var root = ui.submit(new Column([
		new Keyed("placed", boxOf(30.0, options: {x: 40.0, y: 50.0})),
		new Keyed("flow", boxOf(10.0))
	]),
		new LayoutFrame(200.0, 200.0));
	var boxes:Array<RenderNode> = [];
	root.walk(node -> if (node.styleType == Box.Kind) boxes.push(node));
	var placed = boxes[0].resolved ?? throw new Exception("The placed box has no layout");
	var inFlow = boxes[1].resolved ?? throw new Exception("The other box has no layout");
	Expect.that(placed.x == 40.0 && placed.y == 50.0 && placed.width == 30.0, 'placed at ${placed.x}, ${placed.y}');
	Expect.that(inFlow.x == 0.0 && inFlow.y == 0.0, "the placed box took room in the column");
	ui.dispose();
}
#end
