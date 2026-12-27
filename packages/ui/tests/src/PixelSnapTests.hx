import haxeon.platform.app.Runtime;
import haxeon.ui.FontCollection;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutFrame;
import haxeon.ui.LayoutStyle;
import haxeon.ui.Rect;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.UiContext;
import haxeon.ui.core.View;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.docking.DockNode;
import haxeon.ui.docking.DockNode.DockPanelDescriptor;
import haxeon.ui.docking.DockNode.DockSplitAxis;
import haxeon.ui.docking.DockWorkspace;
import haxeon.ui.docking.DockWorkspace.DockPanelContent;
import haxeon.ui.docking.DockWorkspaceModel;
import haxeon.ui.semantics.Semantics;
import haxeon.ui.semantics.Semantics.AccessibilityRole;
import haxeon.ui.widgets.layout.SplitView;
import haxeon.ui.widgets.overlays.Popup;
import haxeon.ui.widgets.scroll.ScrollController;
import haxeon.ui.widgets.scroll.ScrollView;
import haxeon.ui.widgets.text.Text;
import std.test.Expect;

/**
 * Layout puts every box's edges on the device pixel grid, wherever its position comes from: a fractional style, a dock
 * split's ratio, a dragged divider, a scroll offset or a pointer. Its borders and edges then cover whole pixels and render
 * crisp.
 */
class PixelSnap {
	/** Whether `value` layout units lands on a device pixel boundary at `scale`. */
	public static function onGrid(value:Float, scale:Float):Bool {
		var device = value * scale;
		return (device - device.round()).abs() < 0.001;
	}

	/** The first drawn node under `root` with an edge between device pixels at `scale`, described; null when none is. */
	public static function offGrid(root:RenderNode, scale:Float):Null<String> {
		var found:Null<String> = null;
		root.walk(node -> {
			var item = node.resolved;
			if (found != null || item == null || !item.visible) return;
			var b = item.viewportBounds();
			if (!onGrid(b.x, scale) || !onGrid(b.y, scale) || !onGrid(b.x + b.width, scale)
				|| !onGrid(b.y + b.height, scale)) {
				found = 'node ${node.id.value} at ${b.x},${b.y} ${b.width}x${b.height} (scale $scale)';
			}
		});
		return found;
	}

	public static function expectOnGrid(root:RenderNode, scale:Float, what:String):Void {
		var off = offGrid(root, scale);
		if (off != null) Expect.fail('$what: $off is off the device pixel grid');
	}

	public static function bounds(node:RenderNode):Rect {
		var item = node.resolved;
		if (item == null) throw new Exception("Node " + node.id.value + " was not laid out");
		return item.viewportBounds();
	}

	public static function find(root:RenderNode, test:(RenderNode) -> Bool):RenderNode {
		var found:Null<RenderNode> = null;
		root.walk(node -> if (found == null && test(node)) found = node);
		if (found == null) throw new Exception("No such node");
		return found;
	}

	public static function labelled(root:RenderNode, label:String):RenderNode
		return find(root, node -> node.semantics != null && node.semantics.label == label);

	/** The child of the nearest common ancestor of `a` and `b` that holds each, and that ancestor. */
	public static function commonAncestor(a:RenderNode, b:RenderNode):RenderNode {
		var path:Array<RenderNode> = [];
		var at:Null<RenderNode> = a;
		while (at != null) {
			path.push(at);
			at = at.parent;
		}
		at = b;
		while (at != null) {
			if (path.contains(at)) return at;
			at = at.parent;
		}
		throw new Exception("The nodes share no ancestor");
	}

	/** Checks that `parent`'s drawn children along `horizontal` meet edge to edge, with no gap or overlap. */
	public static function expectTiled(parent:RenderNode, horizontal:Bool, what:String):Void {
		var previous:Null<Rect> = null;
		var count = 0;
		for (child in parent.children) {
			var item = child.resolved;
			if (item == null || !item.visible || child.style.positioning == LayoutPositioning.Absolute)
				continue;
			var b = item.viewportBounds();
			if (previous != null) {
				var end = horizontal ? previous.x + previous.width : previous.y + previous.height;
				var start = horizontal ? b.x : b.y;
				// At 32 bits, as NativeKit holds them, a snapped edge is within a millionth of a unit.
				if ((end - start).abs() > 0.0001)
					Expect.fail('$what: a box ends at $end and the next starts at $start');
			}
			previous = b;
			count++;
		}
		if (count < 2) Expect.fail('$what: expected at least two boxes side by side, found $count');
	}

	public static function frame(width:Float, height:Float, scale:Float):LayoutFrame {
		var frame = new LayoutFrame(width, height);
		frame.pixelScale = scale;
		return frame;
	}
}

/** Boxes at fractional positions and sizes. */
private class FractionalBoxes implements View {
	public function new() {}

	public function build(context:BuildContext):ViewRoot {
		var root = context.createNode(context.id("root"), LayoutVisualKind.Box,
			new LayoutStyle {width = LayoutAxis.grow(), height = LayoutAxis.grow()});
		var floating = context.createNode(context.id("floating"), LayoutVisualKind.Box, new LayoutStyle {
			positioning = LayoutPositioning.Absolute,
			positionX = 10.3,
			positionY = 20.45,
			width = LayoutAxis.fixed(50.6),
			height = LayoutAxis.fixed(30.2),
			padding = new haxeon.ui.Insets(0.35, 0.35, 0.35, 0.35)
		});
		// Children placed from a fractional parent, of fractional widths that meet.
		var row = context.createNode(context.id("row"), LayoutVisualKind.Box, new LayoutStyle {
			direction = LayoutDirection.LeftToRight,
			width = LayoutAxis.grow(),
			height = LayoutAxis.grow()
		});
		for (index in 0...3) {
			row.add(context.createNode(context.id("cell-" + index), LayoutVisualKind.Box,
				new LayoutStyle {width = LayoutAxis.fixed(7.33 + index * 0.21), height = LayoutAxis.grow()}));
		}
		floating.add(row);
		root.add(floating);
		// A box narrower than a pixel keeps a pixel.
		root.add(context.createNode(context.id("sliver"), LayoutVisualKind.Box,
			new LayoutStyle {width = LayoutAxis.fixed(0.3), height = LayoutAxis.fixed(5)}));
		return root;
	}
}

private class Marker implements View {
	final label:String;

	public function new(label:String)
		this.label = label;

	public function build(context:BuildContext):ViewRoot {
		var node = context.createNode(context.rootId("marker"), LayoutVisualKind.Box,
			new LayoutStyle {width = LayoutAxis.grow(), height = LayoutAxis.grow()});
		node.semantics = new Semantics(AccessibilityRole.Group, label);
		return node;
	}
}

private class TallList implements View {
	public function new() {}

	public function build(context:BuildContext):ViewRoot {
		var column = context.createNode(context.id("column"), LayoutVisualKind.Box, new LayoutStyle {
			direction = LayoutDirection.TopToBottom,
			width = LayoutAxis.grow()
		});
		for (index in 0...40) {
			column.add(context.createNode(context.id("row-" + index), LayoutVisualKind.Box,
				new LayoutStyle {width = LayoutAxis.grow(), height = LayoutAxis.fixed(17.5)}));
		}
		return column;
	}
}

#if !wasm
@:test function fractionalBoxesEndOnDevicePixels():Void {
	scoped var runtime = Runtime.start();
	var ui = new UiContext(null);
	defer ui.dispose();
	for (scale in [1.0, 1.25]) {
		var root = ui.submit(new FractionalBoxes(), PixelSnap.frame(200.0, 100.0, scale));
		PixelSnap.expectOnGrid(root, scale, "fractional boxes");
		var row = PixelSnap.find(root, node -> node.children.length == 3);
		PixelSnap.expectTiled(row, true, "cells at scale " + scale);
		var sliver = PixelSnap.bounds(root.children[1]);
		Expect.that((sliver.width * scale - 1.0).abs() < 0.001,
			'a 0.3 wide box is ${sliver.width * scale} pixels wide');
		// Snapped to the grid, each edge is within half a pixel of where layout put it.
		var floating = PixelSnap.bounds(root.children[0]);
		Expect.that((floating.x - 10.3).abs() <= 0.5 / scale + 0.0001
			&& (floating.y - 20.45).abs() <= 0.5 / scale + 0.0001,
			'floating box at ${floating.x},${floating.y}');
		Expect.that((floating.x + floating.width - 60.9).abs() <= 0.5 / scale + 0.0001,
			'floating box ends at ${floating.x + floating.width}');
	}
}

@:test function dockSplitPanesMeetOnDevicePixels():Void {
	scoped var runtime = Runtime.start();
	var fonts = FontCollection.create();
	defer fonts.dispose();
	fonts.addDefaultFonts();
	var ui = new UiContext(null, fonts);
	defer ui.dispose();
	var model = new DockWorkspaceModel();
	model.register(new DockPanelDescriptor("a", "Panel A"));
	model.register(new DockPanelDescriptor("b", "Panel B"));
	// 0.3337 of 803 is 267.96..., between pixels.
	model.setDefaultLayout(DockNode.Split(DockSplitAxis.Horizontal, 0.3337, DockNode.Panel("a"), DockNode.Panel("b")));
	var contents = [
		new DockPanelContent("a", _ -> new Marker("content-a")),
		new DockPanelContent("b", _ -> new Marker("content-b"))
	];
	for (scale in [1.0, 1.25]) {
		var root = ui.submit(new DockWorkspace(model, contents, availableHeight: 600.0, availableWidth: 803.0),
			PixelSnap.frame(803.0, 600.0, scale));
		PixelSnap.expectOnGrid(root, scale, "dock workspace");
		var a = PixelSnap.labelled(root, "content-a"), b = PixelSnap.labelled(root, "content-b");
		PixelSnap.expectTiled(PixelSnap.commonAncestor(a, b), true, "dock panes at scale " + scale);
	}
}

@:test function draggedSplitViewDividerEndsOnDevicePixels():Void {
	scoped var runtime = Runtime.start();
	var ui = new UiContext(null);
	defer ui.dispose();
	var scale = 1.25;
	var frame = PixelSnap.frame(600.0, 300.0, scale);
	var view = new SplitView(new Marker("leading"), new Marker("trailing"), extent: 200.0);
	var root = ui.submit(view, frame);
	var divider = PixelSnap.find(root, node -> node.semantics != null
		&& node.semantics.role == AccessibilityRole.Separator);
	var at = PixelSnap.bounds(divider);
	var x = at.x + at.width / 2, y = at.y + at.height / 2;
	ui.pointerDown(x, y, 0);
	ui.pointerMove(x - 13.37, y);
	ui.pointerUp(x - 13.37, y, 0);
	root = ui.submit(view, frame);
	PixelSnap.expectOnGrid(root, scale, "dragged split view");
	var leading = PixelSnap.labelled(root, "leading"), trailing = PixelSnap.labelled(root, "trailing");
	PixelSnap.expectTiled(PixelSnap.commonAncestor(leading, trailing), true, "split view panes");
	var dragged = PixelSnap.bounds(leading);
	Expect.that(dragged.width != 200.0
		&& (dragged.x + dragged.width - (600.0 - 213.37 - 8.0)).abs() <= 0.5 / scale + 0.0001,
		'the trailing pane did not follow the drag: the leading pane ends at ${dragged.x + dragged.width}');
}

@:test function fractionalScrollOffsetDrawsOnDevicePixels():Void {
	scoped var runtime = Runtime.start();
	var ui = new UiContext(null);
	defer ui.dispose();
	var scale = 1.25;
	var frame = PixelSnap.frame(300.0, 200.0, scale);
	var controller = new ScrollController();
	var view = new ScrollView(new TallList(), new LayoutStyle {width = LayoutAxis.grow(), height = LayoutAxis.grow()},
		controller:);
	ui.submit(view, frame);
	controller.jumpTo(0.0, 123.456);
	var root = ui.submit(view, frame);
	Expect.equal(controller.offsetY, 123.456);
	PixelSnap.expectOnGrid(root, scale, "scrolled list");
}

@:test function popupAtAPointerEndsOnDevicePixels():Void {
	scoped var runtime = Runtime.start();
	var fonts = FontCollection.create();
	defer fonts.dispose();
	fonts.addDefaultFonts();
	var ui = new UiContext(null, fonts);
	defer ui.dispose();
	for (scale in [1.0, 1.25]) {
		var frame = PixelSnap.frame(400.0, 300.0, scale);
		var popup = new Popup(new Marker("menu"), 100.4, 60.6, menuSurface: true);
		var root = ui.submit(popup, frame);
		PixelSnap.expectOnGrid(root, scale, "popup at a pointer");
		var panel = PixelSnap.labelled(root, "menu").parent;
		if (panel == null) throw new Exception("The menu has no panel");
		var b = PixelSnap.bounds(panel);
		Expect.that((b.x - 100.4).abs() <= 0.5 / scale + 0.0001 && (b.y - 60.6).abs() <= 0.5 / scale + 0.0001,
			'panel at ${b.x},${b.y}, not near the pointer');
		var anchored = new Popup(new Marker("menu"), anchor: new Rect(10.3, 20.7, 5.5, 0.4));
		PixelSnap.expectOnGrid(ui.submit(anchored, frame), scale, "popup anchored at a pointer");
	}
}
#end
