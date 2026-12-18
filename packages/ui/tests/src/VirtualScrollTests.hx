import haxeon.platform.Runtime;
import haxeon.ui.FontCollection;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutFrame;
import haxeon.ui.LayoutStyle;
import haxeon.ui.component.TrackedScope;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.UiContext;
import haxeon.ui.core.View;
import haxeon.ui.semantics.Semantics;
import haxeon.ui.widgets.collections.TreeView;
import haxeon.ui.widgets.collections.VirtualGrid;
import haxeon.ui.widgets.collections.VirtualList;
import haxeon.ui.widgets.layout.Spacer;
import haxeon.ui.widgets.scroll.ScrollController;
import haxeon.ui.widgets.scroll.ScrollView;
import haxeon.ui.widgets.text.Text;
import std.reactive.Signal;

private class ScrollItems implements TreeViewModel {
	public function new() {}
	public function rootCount():Int return 10000;
	public function rootRange(start:Int, count:Int):Array<TreeRootMetadata>
		return [for (i in start...start + count) new TreeRootMetadata("item-" + i, false)];
	public function childCount(key:String):Int return 0;
	public function childKeyAt(key:String, index:Int):String return "";
	public function initiallyExpanded(key:String):Bool return false;
	public function estimatedExtent():Float return 24;
	public function extentIsUniform():Bool return true;
	public function extentAt(key:String):Float return 24;
	public function revision():Int return 1;
	public function buildItem(key:String):View return new Text(key);
}

class VirtualScrollTests {
	static function check(value:Bool, message:String):Void if (!value) throw message;

	/**
	 * The rows a list, tree or grid built, read from the semantics of the rows in `root`: the first one's index, or the
	 * index after the last one's with `after`. A list's rows are its collection items, a tree's its items (all roots
	 * here) and a grid's its rows.
	 */
	static function builtRow(root:RenderNode, role:AccessibilityRole, after:Bool):Int {
		var first = -1, last = -1;
		root.walk(node -> {
			var semantics:Null<Semantics> = node.semantics;
			if (semantics == null || semantics.role != role) return;
			var index = role == AccessibilityRole.Row ? semantics.rowIndex : semantics.positionInSet - 1;
			if (first < 0 || index < first) first = index;
			if (index + 1 > last) last = index + 1;
		});
		return after ? last : first;
	}
	/**
	 * Scrolls the collection `make` makes, at a viewport height, through jumps, wheel and animated scrolls and a resize; `first`
	 * and `last` read the rows the latest one materialized, from it or from the tree it built. The resize builds it again with a growing viewport, as a
	 * rebuild does, on the same `controller`.
	 */
	static function exercise<T:View>(fonts:FontCollection, name:String, make:LayoutAxis->T, controller:ScrollController,
			first:(T, RenderNode) -> Int, last:(T, RenderNode) -> Int):Void {
		var ui = new UiContext(null, fonts);
		ui.buildContext.environment.reducedMotion = true;
		var builds = 0;
		var view = make(LayoutAxis.fixed(240));
		function pane():TrackedScope
			return new TrackedScope("pane", () -> {
				builds++;
				return view;
			});
		var retained = pane();
		var frame = new LayoutFrame(240, 240);
		var submit = () -> ui.submit(new KeyedRoot(name, () -> retained), frame);
		var root = submit();
		function covered():Void {
			var top = (controller.offsetY / 24).floor().toInt();
			var bottom = ((controller.offsetY + controller.viewportHeight) / 24).ceil().toInt();
			check(first(view, root) <= top && last(view, root) >= bottom,
				name + " left a blank visible range: offset=" + controller.offsetY + " rows=" + first(view, root) + ".."
				+ last(view, root));
			check(last(view, root) - first(view, root) < 40, name + " materialized the entire collection");
			var rowIndex = top + 1;
			var columnIndex = (controller.offsetX / 120).floor().toInt() + 1;
			var expected = name == "grid" ? rowIndex + ":" + columnIndex : "item-" + rowIndex;
			var painted = false;
			root.walk(node -> {
				if (node.text == expected && node.resolved != null) {
					var bounds = node.resolved.clippedViewportBounds();
					if (bounds.width > 0 && bounds.height > 0) painted = true;
				}
			});
			check(painted, name + " did not expose the expected on-screen row content: " + expected);
		}
		covered();
		controller.jumpTo(0, 2400);
		root = submit();
		println(name + " after jump: offset=" + controller.offsetY + " rows=" + first(view, root) + ".." + last(view,
			root)
			+ " builds="
			+ builds);
		covered();
		ui.scroll(80, 80, 0, 720);
		root = submit();
		covered();
		controller.configureAnimation(true);
		controller.scrollBy(0, 960);
		frame.deltaSeconds = 1 / 60;
		for (_ in 0...15) {
			root = submit();
			covered();
		}
		controller.jumpTo(0, 0);
		root = submit();
		covered();
		check(first(view, root) == 0, name + " did not restore its first rows without a click");
		view = make(LayoutAxis.grow());
		retained = pane();
		frame.height = 480;
		root = submit();
		covered();
		frame.height = 240;
		root = submit();
		covered();
		if (name == "grid") {
			controller.jumpTo(480, 2400);
			root = submit();
			covered();
			var found = false;
			root.walk(node -> {
				if (node.text == "100:4") found = true;
			});
			check(found, "horizontal grid scrolling kept the old column window");
		}
		ui.dispose();
	}
	public static function checkVirtualScroll():Void {
		scoped var runtime = Runtime.start();
		var fonts = FontCollection.create();
		fonts.addDefaultFonts();
		function viewport(height:LayoutAxis):LayoutStyle {
			var style = new LayoutStyle {width = LayoutAxis.fixed(240), height = height};
			return style;
		}
		var treeController = new ScrollController();
		exercise(fonts, "tree", height -> new TreeView("tree", new ScrollItems(), viewport(height), treeController),
			treeController, (_, root) -> builtRow(root, AccessibilityRole.TreeItem, false),
			(_, root) -> builtRow(root, AccessibilityRole.TreeItem, true));
		var listController = new ScrollController();
		exercise(fonts, "list",
			height -> new VirtualList("list", 10000, 24, i -> new Text("item-" + i), viewport(height), null,
			listController),
			listController, (_, root) -> builtRow(root, AccessibilityRole.CollectionItem, false),
			(_, root) -> builtRow(root, AccessibilityRole.CollectionItem, true));
		var gridController = new ScrollController();
		exercise(fonts, "grid",
			height -> new VirtualGrid("grid", 10000, 10, 24, 120, (r, c) -> new Text(r + ":" + c), viewport(height),
			null,
			gridController),
			gridController, (_, root) -> builtRow(root, AccessibilityRole.Row, false),
			(_, root) -> builtRow(root, AccessibilityRole.Row, true));
		var style = viewport(LayoutAxis.fixed(240));
		// Fully materialized content continues scrolling by moving its retained nodes.
		var ui = new UiContext(null, fonts);
		ui.buildContext.environment.reducedMotion = true;
		var plainController = new ScrollController();
		var plain = new ScrollView("plain", new Spacer("document", LayoutAxis.fixed(200), LayoutAxis.fixed(10000)),
			style, controller: plainController);
		var builds = 0;
		var retained = new TrackedScope("plain-pane", () -> {
			builds++;
			return plain;
		});
		var frame = new LayoutFrame(240, 240);
		ui.submit(new KeyedRoot("plain", () -> retained), frame);
		plainController.jumpTo(0, 2400);
		ui.submit(new KeyedRoot("plain", () -> retained), frame);
		check(builds == 1, "ordinary scrolling rebuilt fully materialized content");
		check(plainController.offsetY == 2400, "ordinary scroll fixture did not actually move");
		ui.dispose();
		// Shrinking data clamps the offset during layout; the same frame must rebuild the visible window.
		var shrinkingUi = new UiContext(null, fonts);
		shrinkingUi.buildContext.environment.reducedMotion = true;
		var count = new Signal(10000);
		var controller = new ScrollController();
		var shrinking = new TrackedScope("shrinking-pane", () -> new VirtualList("shrinking", count.value, 24,
			i -> new Text("item-" + i), style, null, controller));
		shrinkingUi.submit(new KeyedRoot("shrinking", () -> shrinking), frame);
		controller.jumpTo(0, 2400);
		shrinkingUi.submit(new KeyedRoot("shrinking", () -> shrinking), frame);
		count.value = 5;
		var clamped = shrinkingUi.submit(new KeyedRoot("shrinking", () -> shrinking), frame);
		check(controller.offsetY == 0 && builtRow(clamped, AccessibilityRole.CollectionItem, false) == 0
			&& builtRow(clamped, AccessibilityRole.CollectionItem, true) == 5,
			"data shrink painted stale rows after clamping the offset");
		shrinkingUi.dispose();
		fonts.dispose();
		runtime.dispose();
	}
}

// Starts a NativeKit runtime; a Wasm test run has no native libraries.
#if !wasm
@:test function virtualScroll():Void
	VirtualScrollTests.checkVirtualScroll();
#end
