import haxeon.platform.Runtime;
import haxeon.ui.FontCollection;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutFrame;
import haxeon.ui.LayoutNode;
import haxeon.ui.LayoutStyle;
import haxeon.ui.Transform2D;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.UiContext;
import haxeon.ui.core.View;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.semantics.Semantics;
import haxeon.ui.semantics.Semantics.AccessibilityRole;
import haxeon.ui.widgets.scroll.ScrollController;
import haxeon.ui.widgets.scroll.ScrollView;
import haxeon.ui.widgets.scroll.ScrollView.ScrollAxis;
import std.reactive.Signal;

/** Rows taller together than the viewport scrolling them. */
class Rows implements View {
	public function new() {}

	public function body(context:BuildContext):ViewRoot {
		var column = AccessibilityUpdateTests.node(context, "rows", 180, 0, AccessibilityRole.List, "Rows");
		for (index in 0...12) column.add(AccessibilityUpdateTests.item(context, "row " + index));
		// A row under a transform has surface-local bounds, which a scroll above it moves.
		var turnedStyle = AccessibilityUpdateTests.columnStyle(180, 0);
		turnedStyle.transform = new Transform2D(1.5, 0.0, 0.0, 1.5, 0.0, 0.0);
		var turned = new RenderNode(context.id("turned"), LayoutVisualKind.Box, turnedStyle);
		turned.add(AccessibilityUpdateTests.item(context, "row under a transform"));
		column.add(turned);
		return column;
	}
}

/** As many rows as `count` holds. */
class CountedRows implements View {
	final count:Signal<Int>;

	public function new(count:Signal<Int>) {
		this.count = count;
	}

	public function body(context:BuildContext):ViewRoot {
		var column = AccessibilityUpdateTests.node(context, "counted", 180, 0, AccessibilityRole.List, "Counted");
		for (index in 0...count.value) column.add(AccessibilityUpdateTests.item(context, "counted " + index));
		return column;
	}
}

/** A scene each of whose parts one signal changes. */
class Scene implements View {
	public final first = new Signal<Array<String>>(["a", "b", "c", "d"]);
	public final second = new Signal<Array<String>>(["x", "y"]);
	public final wrapped = new Signal<Array<String>>(["w1", "w2"]);
	public final enabled = new Signal<Bool>(true);
	public final shown = new Signal<Bool>(true);
	public final scaled = new Signal<Bool>(false);
	public final modal = new Signal<Bool>(false);
	public final scroller = new ScrollController();
	public final counted = new Signal<Int>(12);

	public function new() {}

	public function body(context:BuildContext):ViewRoot {
		var root = AccessibilityUpdateTests.node(context, "root", 600, 0, null, null);
		// A fixed height, so an item coming at the end moves nothing else.
		var first = AccessibilityUpdateTests.node(context, "first", 200, 240, AccessibilityRole.List, "First");
		first.enabled = enabled.value;
		// Items under a container without semantics are the list's children all the same.
		var wrapper = AccessibilityUpdateTests.node(context, "wrapper", 200, 0, null, null);
		for (label in wrapped.value) wrapper.add(AccessibilityUpdateTests.item(context, label));
		first.add(wrapper);
		for (label in this.first.value) first.add(AccessibilityUpdateTests.item(context, label));
		root.add(first);
		var secondStyle = AccessibilityUpdateTests.columnStyle(200, 0);
		secondStyle.visible = shown.value;
		var second = new RenderNode(context.id("second"), LayoutVisualKind.Box, secondStyle);
		second.semantics = new Semantics(AccessibilityRole.List, "Second");
		for (label in this.second.value) second.add(AccessibilityUpdateTests.item(context, label));
		root.add(second);
		var scaledStyle = AccessibilityUpdateTests.columnStyle(200, 0);
		if (scaled.value) scaledStyle.transform = new Transform2D(2.0, 0.0, 0.0, 2.0, 0.0, 0.0);
		var scaledBox = new RenderNode(context.id("scaled"), LayoutVisualKind.Box, scaledStyle);
		scaledBox.add(AccessibilityUpdateTests.item(context, "inside a transform"));
		root.add(scaledBox);
		var viewport = AccessibilityUpdateTests.columnStyle(200, 60);
		root.add(new ScrollView("scroll", new Rows(), viewport, ScrollAxis.Vertical, scroller, null,
			false).build(context));
		// Its scrollbar's placer hides the bar when there is nothing left to scroll.
		root.add(new ScrollView("bars", new CountedRows(counted), AccessibilityUpdateTests.columnStyle(200, 60),
			ScrollAxis.Vertical).build(context));
		if (modal.value) {
			var dialog = AccessibilityUpdateTests.node(context, "dialog", 200, 0, AccessibilityRole.Dialog, "Dialog");
			dialog.focusTrap = true;
			var confirm = AccessibilityUpdateTests.item(context, "confirm");
			confirm.focusable = true;
			dialog.add(confirm);
			root.add(dialog);
		}
		return root;
	}
}

/**
 * Accessibility updates change what each kind of change reaches, and agree with projecting everything afresh: retention
 * verification compares the two after every frame, and a mismatch fails the test. Each step is one kind of change: a
 * child removed from a projected parent, children added, a node moved between parents, children of a container without
 * semantics, a subtree disabled and hidden, a transform, a scroll, and a focus trap.
 */
class AccessibilityUpdateTests {
	static function check(ok:Bool, message:String):Void {
		if (!ok) throw message;
	}

	public static function columnStyle(width:Float, height:Float):LayoutStyle {
		var style = new LayoutStyle();
		style.direction = LayoutDirection.TopToBottom;
		style.width = LayoutAxis.fixed(width);
		style.height = height > 0 ? LayoutAxis.fixed(height) : LayoutAxis.fit();
		return style;
	}

	public static function node(context:BuildContext, key:String, width:Float, height:Float,
			role:Null<AccessibilityRole>, label:Null<String>):RenderNode {
		var result = new RenderNode(context.id(key), LayoutVisualKind.Box, columnStyle(width, height));
		if (role != null) result.semantics = new Semantics(role, label);
		return result;
	}

	public static function item(context:BuildContext, label:String):RenderNode {
		var style = new LayoutStyle();
		style.width = LayoutAxis.fixed(160);
		style.height = LayoutAxis.fixed(20);
		var result = new RenderNode(context.id("item " + label), LayoutVisualKind.Box, style);
		result.semantics = new Semantics(AccessibilityRole.ListItem, label);
		return result;
	}

	/** The accessibility records the last frame changed. */
	static function changed(ui:UiContext):Int {
		var metrics = ui.frameMetrics;
		return metrics == null ? -1 : metrics.accessibilityRecordsChanged;
	}

	/** The accessibility subtrees the last frame removed. */
	static function removedCount(ui:UiContext):Int {
		var metrics = ui.frameMetrics;
		return metrics == null ? -1 : metrics.accessibilityRecordsRemoved;
	}

	public static function checkAccessibilityUpdates():Void {
		scoped var runtime = Runtime.start();
		var fonts = FontCollection.create();
		fonts.addDefaultFonts();
		var ui = new UiContext(null, fonts);
		ui.verifyRetentionEvery = 1;
		ui.onRetentionMismatch = difference -> throw difference;
		var frame = new LayoutFrame(640.0, 480.0);
		var scene = new Scene();
		function step(name:String, change:Void->Void):Void {
			change();
			try {
				ui.submit(scene, frame);
			} catch (error:Dynamic) {
				throw name + ": " + error;
			}
		}
		step("first frame", () -> {});
		step("an item removed from a list", () -> scene.first.value = ["a", "c", "d"]);
		step("an item added at the start", () -> scene.first.value = ["z", "a", "c", "d"]);
		step("an item added in the middle", () -> scene.first.value = ["z", "a", "m", "c", "d"]);
		step("an item moved to the other list", () -> {
			scene.first.value = ["z", "a", "m", "c"];
			scene.second.value = ["x", "d", "y"];
		});
		step("an item added under a container without semantics", () -> scene.wrapped.value = ["w1", "w3", "w2"]);
		step("that container emptied", () -> scene.wrapped.value = []);
		step("that container filled again", () -> scene.wrapped.value = ["w4"]);
		step("a list disabled", () -> scene.enabled.value = false);
		step("a list enabled", () -> scene.enabled.value = true);
		step("a list hidden", () -> scene.shown.value = false);
		step("a list shown", () -> scene.shown.value = true);
		step("a transform", () -> scene.scaled.value = true);
		// Bounds below a transform are surface-local, so moving the transformed box moves them.
		step("the transformed box moved", () -> scene.second.value = ["x", "d", "y", "v"]);
		step("no transform", () -> scene.scaled.value = false);
		step("a scrollbar hidden by its placer", () -> scene.counted.value = 1);
		step("that scrollbar shown again", () -> scene.counted.value = 12);
		step("a dialog trapping focus", () -> scene.modal.value = true);
		step("the dialog closed", () -> scene.modal.value = false);
		step("settled", () -> {});
		// What a frame changes, read from frames verification does not build again (its rebuild changes nothing).
		ui.verifyRetentionEvery = 0;
		step("nothing", () -> {});
		check(changed(ui) == 0, "a frame that changed nothing changed " + changed(ui) + " records");
		// A scroll moves the scrolled content, its rows keeping their records relative to it, and the row whose bounds a
		// transform made surface-local.
		step("a scroll", () -> scene.scroller.jumpTo(0.0, 30.0));
		check(changed(ui) == 2, "a scroll changed " + changed(ui) + " records, not the content's and the turned row's");
		step("a scroll back", () -> scene.scroller.jumpTo(0.0, 0.0));
		check(changed(ui) == 2, "a scroll back changed " + changed(ui) + " records");
		// An item coming at the end of a list sends it alone, and one going sends its removal alone.
		step("an item added at the end", () -> scene.first.value = ["z", "a", "m", "c", "e"]);
		check(changed(ui) == 1, "an item added at the end changed " + changed(ui) + " records");
		step("that item removed", () -> scene.first.value = ["z", "a", "m", "c"]);
		check(changed(ui) == 0 && removedCount(ui) == 1, "removing the last item changed " + changed(ui)
			+ " records and removed " + removedCount(ui));
		ui.verifyRetentionEvery = 1;
		step("verified again", () -> scene.second.value = ["x"]);
		trace("accessibility updates: all checks passed");
	}
}

// Starts a NativeKit runtime; a Wasm test run has no native libraries.
#if !wasm
@:test function accessibilityUpdates():Void
	AccessibilityUpdateTests.checkAccessibilityUpdates();
#end
