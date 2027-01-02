import haxeon.ui.style.StyleType;
import haxeon.gpu.SurfaceOptions as GpuSurfaceOptions;
import haxeon.platform.app.Runtime;
import haxeon.platform.window.WindowOptions;
import haxeon.ui.FontCollection;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutFrame;
import haxeon.ui.core.RenderNode;
import haxeon.ui.Insets;
import haxeon.ui.LayoutStyle;
import haxeon.ui.LayoutStyle.LayoutPositioning;
import haxeon.ui.Transform2D;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.UiContext;
import haxeon.ui.core.UiEvent.UiEventKind;
import haxeon.ui.core.UiKey;
import haxeon.ui.core.Component;
import haxeon.ui.core.View;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.semantics.AccessibilityBridge.AccessibilitySnapshotNode;
import haxeon.ui.semantics.AccessibilityProjection;
import haxeon.ui.semantics.Semantics;
import haxeon.ui.semantics.Semantics.AccessibilityRole;
import haxeon.ui.widgets.scroll.ScrollController;
import haxeon.ui.widgets.scroll.ScrollView;
import haxeon.ui.widgets.scroll.ScrollView.ScrollAxis;
import nativekit.ffi.NativeKitTypes;
import nativekit.ffi.NativeKitWindowConstants;
import nativekit.ffi.NativeKitWindowTypes;
import std.reactive.Signal;

/** Rows taller together than the viewport scrolling them. */
class Rows implements View {
	public function new() {}

	public function build(context:BuildContext):ViewRoot {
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

	public function build(context:BuildContext):ViewRoot {
		var column = AccessibilityUpdateTests.node(context, "counted", 180, 0, AccessibilityRole.List, "Counted");
		for (index in 0...count.value) column.add(AccessibilityUpdateTests.item(context, "counted " + index));
		return column;
	}
}

/** As many rows as `count` holds, in a column without semantics: a scroll projects it as a group of its own. */
class PlainRows implements View {
	final count:Signal<Int>;

	public function new(count:Signal<Int>) {
		this.count = count;
	}

	public function build(context:BuildContext):ViewRoot {
		var column = AccessibilityUpdateTests.node(context, "plain", 180, 0, null, null);
		for (index in 0...count.value) column.add(AccessibilityUpdateTests.item(context, "plain " + index));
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
	public final scroller:ScrollController = new ScrollController();
	public final counted = new Signal<Int>(12);
	public final plain = new Signal<Int>(3);

	public function new() {}

	public function build(context:BuildContext):ViewRoot {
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
		root.add(context.buildKeyed(new haxeon.ui.core.Key("scroll"),
			new ScrollView(new Rows(), viewport, ScrollAxis.Vertical, scroller, null,
			false)));
		// Its scrollbar's placer hides the bar when there is nothing left to scroll.
		root.add(context.buildKeyed(new haxeon.ui.core.Key("bars"),
			new ScrollView(new CountedRows(counted), AccessibilityUpdateTests.columnStyle(200, 60),
			ScrollAxis.Vertical)));
		root.add(context.buildKeyed(new haxeon.ui.core.Key("plain-scroll"),
			new ScrollView(new PlainRows(plain), AccessibilityUpdateTests.columnStyle(200, 60),
			ScrollAxis.Vertical)));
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

/** A live-region component that patches independently so `patchOnly` reaches `canDefer`. */
struct LiveRegion implements Component implements Equatable {
	public static final Kind = new StyleType("live-region");

	final key:String;
	final role:AccessibilityRole;
	final label:Signal<String>;

	public function new(key:String, role:AccessibilityRole, label:Signal<String>) {
		this.key = key;
		this.role = role;
		this.label = label;
	}

	public function kind():StyleType
		return Kind;

	/** Whether `other` describes the same LiveRegion. */
	public function equals(other:LiveRegion):Bool {
		return key == other.key && role == other.role && label == other.label;
	}

	public function body(context:BuildContext):ViewRoot {
		var item = context.createNode(context.rootId(key), LayoutVisualKind.Box,
			AccessibilityUpdateTests.columnStyle(160, 20));
		item.semantics = new Semantics(role, label.value);
		return item;
	}
}

/** A scene with a scroll view, a focusable control, and Status/Alert live regions for coalescing checks. */
struct CoalesceScene implements Component implements Equatable {
	public static final Kind = new StyleType("coalesce-scene");

	public final scroller:ScrollController;
	public final status:Signal<String>;
	public final alert:Signal<String>;

	public function new() {
		scroller = new ScrollController();
		status = new Signal<String>("Ready");
		alert = new Signal<String>("None");
	}

	public function kind():StyleType
		return Kind;

	public function equals(other:CoalesceScene):Bool
		return scroller == other.scroller && status == other.status && alert == other.alert;

	public function body(context:BuildContext):ViewRoot {
		var root = context.createNode(context.rootId("coalesce-root"), LayoutVisualKind.Box,
			AccessibilityUpdateTests.columnStyle(400, 0));
		var button = AccessibilityUpdateTests.node(context, "focus-target", 120, 24, AccessibilityRole.Button,
			"Action");
		button.focusable = true;
		root.add(button);
		root.add(context.buildKeyed(new haxeon.ui.core.Key("status-region"),
			new LiveRegion("status-region", AccessibilityRole.Status, status)));
		root.add(context.buildKeyed(new haxeon.ui.core.Key("alert-region"),
			new LiveRegion("alert-region", AccessibilityRole.Alert, alert)));
		var viewport = AccessibilityUpdateTests.columnStyle(200, 60);
		root.add(context.buildKeyed(new haxeon.ui.core.Key("coalesce-scroll"),
			new ScrollView(new Rows(), viewport, ScrollAxis.Vertical, scroller, null,
			false)));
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
		var style = new LayoutStyle {
			direction = LayoutDirection.TopToBottom,
			width = LayoutAxis.fixed(width),
			height = height > 0 ? LayoutAxis.fixed(height) : LayoutAxis.fit()
		};
		return style;
	}

	public static function node(context:BuildContext, key:String, width:Float, height:Float,
			role:Null<AccessibilityRole>, label:Null<String>):RenderNode {
		var result = new RenderNode(context.id(key), LayoutVisualKind.Box, columnStyle(width, height));
		if (role != null) result.semantics = new Semantics(role, label);
		return result;
	}

	public static function item(context:BuildContext, label:String):RenderNode {
		var style = new LayoutStyle {width = LayoutAxis.fixed(160), height = LayoutAxis.fixed(20)};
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
		var ui = new UiContext(null, fonts) {
			verifyRetentionEvery = 1,
			onRetentionMismatch = difference -> throw difference
		};
		var frame = new LayoutFrame(640.0, 480.0);
		var scene = new Scene();
		function step(name:String, change:() -> Void):Void {
			change();
			try {
				ui.submit(scene, frame);
			} catch (error:Exception) {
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
		// A search that matches nothing empties a scroll's content, a column without semantics.
		step("a scroll's plain content emptied", () -> scene.plain.value = 0);
		step("that content filled again", () -> scene.plain.value = 3);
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

	/**
	 * Panels floating clipped to containers that clip nothing themselves: layout clips each panel and its content at its
	 * container's bounds, and so must the records, whether or not the container has one.
	 */
	/**
	 * Panels floating clipped to containers that clip nothing themselves: layout clips each panel and its content at its
	 * container's bounds, and so must the records, whether or not the container has one.
	 */
	public static function checkFloatingClipToParent():Void {
		scoped var runtime = Runtime.start();
		var fonts = FontCollection.create();
		fonts.addDefaultFonts();
		var ui = new UiContext(null, fonts) {
			verifyRetentionEvery = 1,
			onRetentionMismatch = difference -> throw difference
		};
		var scene = new FloatingClipScene();
		function step(name:String, width:Float, change:() -> Void):Void {
			change();
			try {
				ui.submit(scene, new LayoutFrame(width, 480.0));
			} catch (error:Exception) {
				throw name + ": " + error;
			}
		}
		// The containers are 200 narrower than the frame, the panels 270 into them.
		step("content overflowing the containers", 430.0, () -> {});
		// Nothing is built again and the panels keep their boxes: only the containers' bounds, which clip them, change.
		step("the containers narrowed", 400.0, () -> {});
		step("the containers moved", 400.0, () -> scene.offset.value = 40.0);
		step("the content fitting", 600.0, () -> {});
	}

	/**
	 * A focus trap (like an open Select or ComboBox without semantics of its own) inside a clipping ancestor must
	 * inherit that ancestor's clip on its relative descendants while leaving escaping (`!clipToParent`) popups
	 * unclipped, and must update that clip when the clipping ancestor resizes without moving the descendant.
	 */
	public static function checkClippedFocusTrapAndResizedAncestor():Void {
		scoped var runtime = Runtime.start();
		var fonts = FontCollection.create();
		defer fonts.dispose();
		fonts.addDefaultFonts();
		var ui = new UiContext(null, fonts) {
			verifyRetentionEvery = 1,
			onRetentionMismatch = difference -> throw new Exception(difference)
		};
		defer ui.dispose();
		var scene = new ClippedTrapScene();
		function step(name:String, width:Float, change:() -> Void):Void {
			change();
			try {
				ui.submit(scene, new LayoutFrame(width, 480.0));
			} catch (error:Exception) {
				throw new Exception('$name: $error');
			}
		}
		// Initial frame: clipping ancestor is 92px wide, matching the 92x40 trigger button.
		step("trap closed at 92px", 400.0, () -> {});
		// Open the focus trap while the clipping ancestor shrinks from 92px to 85px.
		step("trap opened and ancestor clipped to 85px", 400.0, () -> {
			scene.clipWidth.value = 85.0;
			scene.trapOpen.value = true;
		});
		// Resize the clipping ancestor further (85px -> 72px) while the trap stays open and the trigger does not move.
		step("ancestor narrowed to 72px while trap stays open", 400.0, () -> {
			scene.clipWidth.value = 72.0;
		});
		// Widen back to 120px while the trap stays open.
		step("ancestor widened to 120px while trap stays open", 400.0, () -> {
			scene.clipWidth.value = 120.0;
		});
		// Close the trap and shrink the clipping ancestor again (non-trapped path, 120 -> 85).
		step("trap closed and ancestor narrowed to 85px", 400.0, () -> {
			scene.trapOpen.value = false;
			scene.clipWidth.value = 85.0;
		});
		trace("clipped focus trap and resized ancestor: all checks passed");
	}

	public static function checkScrollAccessibilityCoalescing():Void {
		scoped var runtime = Runtime.start();
		var fonts = FontCollection.create();
		fonts.addDefaultFonts();
		var ui = new UiContext(null, fonts) {
			verifyRetentionEvery = 1,
			onRetentionMismatch = difference -> throw difference
		};
		var frame = new LayoutFrame(640.0, 480.0);
		var scene = new CoalesceScene();
		// Initial frame creates and verifies the projection synchronously.
		ui.submit(scene, frame);
		check(ui.nextAccessibilityFlushAt() < 0.0, "initial frame should not defer accessibility");
		ui.verifyRetentionEvery = 0;
		ui.coalesceScrollAccessibility = true;

		// Off-focus patchOnly scroll frames defer projection updates until settle time.
		scene.scroller.jumpTo(0.0, 30.0);
		ui.submit(scene, frame);
		var firstFlushAt = ui.nextAccessibilityFlushAt();
		check(firstFlushAt >= 0.0, "off-focus scroll should defer accessibility");
		check(changed(ui) == 0, "deferred scroll frame should report 0 accessibility changes, got " + changed(ui));

		// Flushing before the deadline keeps the update deferred.
		ui.flushDeferredAccessibility(firstFlushAt - 0.01);
		check(ui.nextAccessibilityFlushAt() >= 0.0, "flush before deadline should remain deferred");

		// A second scroll frame coalesces into the same deferred update.
		scene.scroller.jumpTo(0.0, 60.0);
		ui.submit(scene, frame);
		var settledFlushAt = ui.nextAccessibilityFlushAt();
		check(settledFlushAt >= 0.0, "second off-focus scroll should remain deferred");
		check(changed(ui) == 0, "coalesced scroll frame should report 0 accessibility changes");

		// Flushing at or after the deadline updates the exact settled tree.
		ui.flushDeferredAccessibility(settledFlushAt);
		check(ui.nextAccessibilityFlushAt() < 0.0, "flush at deadline should clear deferred state");
		var projection = @:privateAccess ui.submitted.accessibility;
		if (projection == null) throw new Exception("expected accessibility projection");
		check(projection.changedCount() == 2,
			"settled scroll flush should update content and transformed row, got " + projection.changedCount());
		var diff = projection.differenceFromFull();
		check(diff == null, "settled scroll flush differs from full projection: " + diff);
		var layoutDiff = projection.differenceFromLayout(@:privateAccess ui.submitted.nodesById, frame.width,
			frame.height);
		check(layoutDiff == null, "settled scroll flush differs from layout: " + layoutDiff);

		// A focus change flushes immediately without waiting for the scroll settle deadline.
		scene.scroller.jumpTo(0.0, 90.0);
		ui.submit(scene, frame);
		check(ui.nextAccessibilityFlushAt() >= 0.0, "scroll before focus change should defer");
		ui.key(UiEventKind.KeyDown, UiKey.Tab);
		ui.submit(scene, frame);
		check(ui.nextAccessibilityFlushAt() < 0.0, "focus change should flush deferred accessibility immediately");
		diff = projection.differenceFromFull();
		check(diff == null, "focus change flush differs from full projection: " + diff);

		// A Status live-region patch flushes immediately without waiting.
		scene.scroller.jumpTo(0.0, 110.0);
		ui.submit(scene, frame);
		check(ui.nextAccessibilityFlushAt() >= 0.0, "scroll before status update should defer");
		scene.status.value = "Saved";
		ui.submit(scene, frame);
		check(ui.nextAccessibilityFlushAt() < 0.0, "Status live-region change should flush immediately");
		diff = projection.differenceFromFull();
		check(diff == null, "Status live-region flush differs from full projection: " + diff);

		// An Alert live-region patch flushes immediately without waiting.
		scene.scroller.jumpTo(0.0, 130.0);
		ui.submit(scene, frame);
		check(ui.nextAccessibilityFlushAt() >= 0.0, "scroll before alert update should defer");
		scene.alert.value = "Connection lost";
		ui.submit(scene, frame);
		check(ui.nextAccessibilityFlushAt() < 0.0, "Alert live-region change should flush immediately");
		diff = projection.differenceFromFull();
		check(diff == null, "Alert live-region flush differs from full projection: " + diff);

		ui.dispose();
		fonts.dispose();
		trace("scroll accessibility coalescing: all checks passed");
	}

	/**
	 * Collapsing a split pane reparents the surviving keyed panel out of the removed split container while its
	 * intermediate child stays unchanged relative to the panel and a deeper grandchild changes. NativeKit removes the
	 * split container's old subtree first, so the moved panel's entire surviving subtree must be re-sent.
	 */
	public static function checkSplitCollapseReparentDelta():Void {
		scoped var runtime = Runtime.start();
		var windowOptions = new WindowOptions(640, 480) {title = "Accessibility Delta Test",
			flags = WindowFlags.Hidden};
		var window = runtime.createWindow(windowOptions);
		var surface = window.createSurface(GpuSurfaceOptions.forGpu(640, 480, SurfaceFlags.Hidden));
		var fonts = FontCollection.create();
		defer fonts.dispose();
		fonts.addDefaultFonts();
		var ui = new UiContext(null, fonts);
		defer ui.dispose();
		@:privateAccess ui.submitted.accessibility = new AccessibilityProjection();
		var frame = new LayoutFrame(640.0, 480.0);
		var scene = new SplitCollapseScene();
		var mirror = new NativeAccessibilityMirror();
		var first = true;
		function step(name:String, change:() -> Void, checkMirror:Bool = true):Void {
			change();
			ui.submit(scene, frame);
			if (first) ui.updateAccessibility(surface);
			var projection = @:privateAccess ui.submitted.accessibility;
			if (projection == null) throw new Exception('$name: expected accessibility projection');
			if (checkMirror) mirror.applyDelta(projection, first, name);
			var diff = projection.differenceFromFull();
			if (diff != null) throw new Exception('$name: projection differs from full: $diff');
			first = false;
		}
		step("split open", () -> {});
		step("split collapsed with grandchild updated", () -> {
			scene.split.value = false;
			scene.rowLabel.value = "Updated after split close";
		});
		step("split reopened with panel reparented back", () -> {
			scene.split.value = true;
			scene.rowLabel.value = "Inside split again";
		});
		step("nested removal: ancestor hidden while grandchild unmounted", () -> {
			scene.hideContainer.value = true;
			scene.showLeaf.value = false;
		});
		step("nested removal restored", () -> {
			scene.hideContainer.value = false;
			scene.showLeaf.value = true;
		});
		step("synthesized clip loses old child while getting new child", () -> {
			scene.moveOutOfClip.value = true;
			scene.addReplacementInClip.value = true;
		});
		step("synthesized clip emptied while placed", () -> {
			scene.addReplacementInClip.value = false;
			scene.clipOffset.value = 12.0;
		});
		step("synthesized clip disabled while its last child hides (projectBelow)", () -> {
			scene.addReplacementInClip.value = true;
		});
		step("synthesized clip disabled + child hidden together", () -> {
			scene.clipDisabled.value = true;
			scene.addReplacementInClip.value = false;
		});
		// Exercise `projectAll()` directly (as `deferredFullResync` does) while reparenting a surviving subtree out of
		// a removed split container on the same frame.
		step("projectAll split collapse reparent", () -> {
			var projection = @:privateAccess ui.submitted.accessibility;
			if (projection != null) @:privateAccess projection.everything = true;
			scene.split.value = false;
			scene.rowLabel.value = "Collapsed via projectAll";
		});
		// Also verify live NativeKit bridge across a 2-pass focus trap opening and closing.
		step("split reopened before focus trap", () -> {
			scene.split.value = true;
			scene.rowLabel.value = "Before trap";
		});
		step("focus trap opened", () -> {
			scene.modal.value = true;
		}, false);
		step("focus trap closed while collapsing split", () -> {
			scene.modal.value = false;
			scene.split.value = false;
			scene.rowLabel.value = "After trap and split close";
		}, false);
		trace("split collapse reparent delta: all checks passed");
	}
}

/** Mirrors NativeKit's `nk::core::AccessibilityTree` check/apply semantics to validate incremental deltas. */
private class NativeAccessibilityMirror {
	final nodes = new Map<Int, AccessibilitySnapshotNode>();
	final children = new Map<Int, Array<Int>>();

	public function new() {}

	public function applyDelta(projection:AccessibilityProjection, first:Bool, stepName:String):Void {
		var sent:Array<AccessibilitySnapshotNode> = [];
		projection.parentFirst(first, sent);
		var removed = first ? [] : projection.removed;
		var removedSet = new Map<Int, Bool>();
		for (id in removed) {
			if (id == NativeKitWindowConstants.NK_ACCESSIBILITY_ROOT || !nodes.exists(id) || removedSet.exists(id))
				throw new Exception('$stepName: NativeKit rejected removal of unknown/duplicate node $id');
			var pending = [id];
			while (pending.length > 0) {
				var next = pending.pop();
				if (next == null || removedSet.exists(next)) continue;
				removedSet.set(next, true);
				var kids = children.get(next);
				if (kids != null) {
					for (kid in kids) pending.push(kid);
				}
			}
		}
		var setParents = new Map<Int, Int>();
		function existsNow(id:Int):Bool
			return setParents.exists(id) || (nodes.exists(id) && !removedSet.exists(id));
		function parentOfNow(id:Int):Int {
			var updated = setParents.get(id);
			if (updated != null) return updated;
			if (removedSet.exists(id)) return -1;
			var kept = nodes.get(id);
			return kept == null ? -1 : kept.parentId;
		}
		for (node in sent) {
			if (node.parentId != NativeKitWindowConstants.NK_ACCESSIBILITY_ROOT) {
				if (!existsNow(node.parentId))
					throw new Exception('$stepName: invalid parent chain for node ${node.id} -> missing parent ${node.parentId}');
				var ancestor = node.parentId;
				var steps = 0;
				while (ancestor != NativeKitWindowConstants.NK_ACCESSIBILITY_ROOT) {
					if (ancestor == node.id || steps++ > 10000)
						throw new Exception('$stepName: invalid parent chain (cycle) for node ${node.id} -> parent ${node.parentId}');
					ancestor = parentOfNow(ancestor);
					if (ancestor < 0) break;
				}
			}
			setParents.set(node.id, node.parentId);
		}
		for (id in removedSet.keys()) {
			var old = nodes.get(id);
			if (old != null && !removedSet.exists(old.parentId)) {
				var siblings = children.get(old.parentId);
				siblings?.remove(id);
			}
			nodes.remove(id);
			children.remove(id);
		}
		for (node in sent) {
			var old = nodes.get(node.id);
			if (old != null && old.parentId != node.parentId) {
				var oldSiblings = children.get(old.parentId);
				oldSiblings?.remove(node.id);
			}
			if (old == null || old.parentId != node.parentId) {
				var list = children.get(node.parentId);
				if (list == null) {
					list = [];
					children.set(node.parentId, list);
				}
				list.push(node.id);
			}
			nodes.set(node.id, node);
		}
		var expectedCount = 0;
		projection.records.forEach((id, record) -> {
			expectedCount++;
			var actual = nodes.get(id);
			if (actual == null)
				throw new Exception('$stepName: NativeKit mirror lost node $id (parent ${record.parentId})');
			if (!actual.sameAs(record))
				throw new Exception('$stepName: NativeKit mirror diverged on node $id: ${actual.describe()} vs ${record.describe()}');
		});
		var mirrorCount = 0;
		for (_ in nodes.keys()) mirrorCount++;
		if (mirrorCount != expectedCount)
			throw new Exception('$stepName: NativeKit mirror has $mirrorCount nodes, projection has $expectedCount');
	}
}

/** Mimics DockWorkspace collapsing a SplitView while keeping the leading panel's global scope key. */
/**
 * Lists in panels floating clipped to containers without clips of their own: one without semantics, so not projected,
 * and one projected, whose record a resize changes but not the panel's box.
 */
class FloatingClipScene implements View {
	public final offset = new Signal<Float>(1.0);

	public function new() {}

	public function build(context:BuildContext):ViewRoot {
		var root = new RenderNode(context.id("root"), LayoutVisualKind.Box,
			new LayoutStyle {
				direction = LayoutDirection.TopToBottom,
				width = LayoutAxis.grow(),
				height = LayoutAxis.fit(),
				// Short of the surface's edges, which clip every record, so that only the containers clip the panels.
				padding = new Insets(100.0, 100.0, 100.0, 100.0)
			});
		root.add(AccessibilityUpdateTests.node(context, "offset", 10, offset.value, null, null));
		root.add(container(context, "plain", null));
		root.add(container(context, "named", AccessibilityRole.Group));
		return root;
	}

	/** A container as wide as the frame's padded width, with a panel floating clipped to it, wider than it at first. */
	function container(context:BuildContext, key:String, role:Null<AccessibilityRole>):RenderNode {
		var result = new RenderNode(context.id(key), LayoutVisualKind.Box,
			new LayoutStyle {
				direction = LayoutDirection.TopToBottom,
				width = LayoutAxis.grow(),
				height = LayoutAxis.fixed(100)
			});
		if (role != null) result.semantics = new Semantics(role, "Container");
		var panelStyle = AccessibilityUpdateTests.columnStyle(260, 60);
		panelStyle.positioning = LayoutPositioning.Absolute;
		panelStyle.positionX = 10.0;
		panelStyle.positionY = 20.0;
		panelStyle.clipToParent = true;
		var panel = new RenderNode(context.id(key + " panel"), LayoutVisualKind.Box, panelStyle);
		var list = AccessibilityUpdateTests.node(context, key + " list", 260, 0, AccessibilityRole.List, "Lines");
		list.add(AccessibilityUpdateTests.node(context, key + " line", 250, 20, AccessibilityRole.ListItem, "A line"));
		panel.add(list);
		result.add(panel);
		return result;
	}
}

class SplitCollapseScene implements View {
	public final split = new Signal<Bool>(true);
	public final rowLabel = new Signal<String>("Initial row");
	public final hideContainer = new Signal<Bool>(false);
	public final showLeaf = new Signal<Bool>(true);
	public final moveOutOfClip = new Signal<Bool>(false);
	public final addReplacementInClip = new Signal<Bool>(false);
	public final clipOffset = new Signal<Float>(0.0);
	public final clipDisabled = new Signal<Bool>(false);
	public final modal = new Signal<Bool>(false);

	public function new() {}

	function buildPanel(context:BuildContext):RenderNode {
		return @:privateAccess context.withSlot(new haxeon.ui.core.Key("global-panel"), () -> {
			var panel = AccessibilityUpdateTests.node(context, "panel", 300, 200, AccessibilityRole.Group, "Editor");
			// Unchanged intermediate child relative to `panel`.
			var content = AccessibilityUpdateTests.node(context, "content", 280, 160, AccessibilityRole.List, "Lines");
			// Grandchild whose label changes on the same frame the split collapses.
			var row = AccessibilityUpdateTests.node(context, "row", 260, 24, AccessibilityRole.ListItem,
				rowLabel.value);
			content.add(row);
			panel.add(content);
			return panel;
		});
	}

	public function build(context:BuildContext):ViewRoot {
		var root = AccessibilityUpdateTests.node(context, "root", 640, 480, null, null);
		if (split.value) {
			var splitBox = AccessibilityUpdateTests.node(context, "split-root", 640, 240, null, null);
			// Synthesized clipping wrapper like SplitView's leadingPane.
			var leadingStyle = AccessibilityUpdateTests.columnStyle(320, 240);
			leadingStyle.clipHorizontal = true;
			leadingStyle.clipVertical = true;
			var leadingPane = new RenderNode(context.id("leading-pane"), LayoutVisualKind.Box, leadingStyle);
			leadingPane.add(buildPanel(context));
			splitBox.add(leadingPane);
			var preview = AccessibilityUpdateTests.node(context, "preview-pane", 320, 240, AccessibilityRole.Group,
				"Markdown Preview");
			splitBox.add(preview);
			root.add(splitBox);
		} else {
			root.add(buildPanel(context));
		}

		// Nested removal fixture: A (container) -> B (inner list) -> C (leaf).
		var outerStyle = AccessibilityUpdateTests.columnStyle(200, 80);
		outerStyle.visible = !hideContainer.value;
		var outer = new RenderNode(context.id("nested-outer"), LayoutVisualKind.Box, outerStyle);
		outer.semantics = new Semantics(AccessibilityRole.Group, "Outer");
		var inner = AccessibilityUpdateTests.node(context, "nested-inner", 180, 60, AccessibilityRole.List, "Inner");
		if (showLeaf.value) {
			inner.add(AccessibilityUpdateTests.node(context, "nested-leaf", 160, 20, AccessibilityRole.ListItem,
				"Leaf"));
		}
		outer.add(inner);
		root.add(outer);

		// Spacer pushes `clip` downward so `clip` gets PlacementChanged on the same frame it empties.
		var spacer = new RenderNode(context.id("clip-spacer"), LayoutVisualKind.Box,
			AccessibilityUpdateTests.columnStyle(200, clipOffset.value > 0.0 ? clipOffset.value : 1.0));
		root.add(spacer);

		// Synthesized clip whose child moves out while optionally gaining a replacement or moving.
		var clipStyle = AccessibilityUpdateTests.columnStyle(200, 40);
		clipStyle.clipHorizontal = true;
		var clip = new RenderNode(context.id("synth-clip"), LayoutVisualKind.Box, clipStyle);
		clip.enabled = !clipDisabled.value;
		if (!moveOutOfClip.value) {
			clip.add(@:privateAccess context.withSlot(new haxeon.ui.core.Key("movable-item"),
				() -> AccessibilityUpdateTests.node(context, "movable", 160, 20, AccessibilityRole.Button, "Movable")));
		}
		if (addReplacementInClip.value) {
			clip.add(AccessibilityUpdateTests.node(context, "replacement", 160, 20, AccessibilityRole.Button,
				"Replacement"));
		}
		root.add(clip);
		if (moveOutOfClip.value) {
			root.add(@:privateAccess context.withSlot(new haxeon.ui.core.Key("movable-item"),
				() -> AccessibilityUpdateTests.node(context, "movable", 160, 20, AccessibilityRole.Button, "Movable")));
		}
		if (modal.value) {
			var dialog = AccessibilityUpdateTests.node(context, "modal-dialog", 240, 120, AccessibilityRole.Dialog,
				"Modal");
			dialog.focusTrap = true;
			var ok = AccessibilityUpdateTests.node(context, "modal-ok", 80, 24, AccessibilityRole.Button, "OK");
			ok.focusable = true;
			dialog.add(ok);
			root.add(dialog);
		}
		return root;
	}
}

/**
 * A focus-trap container (without semantics of its own, like Select/ComboBox) nested inside a clipping ancestor whose
 * width shrinks while the trap's 92x40 trigger stays put and an escaping popup floats outside the clip.
 */
class ClippedTrapScene implements View {
	public final clipWidth = new Signal<Float>(92.0);
	public final trapOpen = new Signal<Bool>(false);

	public function new() {}

	public function build(context:BuildContext):ViewRoot {
		var root = AccessibilityUpdateTests.node(context, "clip-trap-root", 400, 480, null, null);
		var clipperStyle = AccessibilityUpdateTests.columnStyle(clipWidth.value, 120);
		clipperStyle.clipHorizontal = true;
		clipperStyle.clipVertical = true;
		var clipper = new RenderNode(context.id("clipper"), LayoutVisualKind.Box, clipperStyle);

		var trap = AccessibilityUpdateTests.node(context, "trap-host", 92, 40, null, null);
		trap.focusTrap = trapOpen.value;

		var triggerStyle = new LayoutStyle {width = LayoutAxis.fixed(92), height = LayoutAxis.fixed(40)};
		var trigger = new RenderNode(context.id("trap-trigger"), LayoutVisualKind.Box, triggerStyle);
		trigger.semantics = new Semantics(AccessibilityRole.Button, "Choose");
		trigger.focusable = true;
		trap.add(trigger);

		if (trapOpen.value) {
			var popupStyle = AccessibilityUpdateTests.columnStyle(180, 60);
			popupStyle.positioning = LayoutPositioning.Absolute;
			popupStyle.positionX = 0.0;
			popupStyle.positionY = 44.0;
			popupStyle.clipToParent = false;
			var popup = new RenderNode(context.id("trap-popup"), LayoutVisualKind.Box, popupStyle);
			popup.semantics = new Semantics(AccessibilityRole.List, "Options");
			var opt = AccessibilityUpdateTests.node(context, "trap-option", 160, 24, AccessibilityRole.ListItem,
				"Option A");
			opt.focusable = true;
			popup.add(opt);
			trap.add(popup);
		}

		clipper.add(trap);
		root.add(clipper);
		return root;
	}
}

// Starts a NativeKit runtime; a Wasm test run has no native libraries.
#if !wasm
@:test function accessibilityUpdates():Void
	AccessibilityUpdateTests.checkAccessibilityUpdates();

@:test function scrollAccessibilityCoalescing():Void
	AccessibilityUpdateTests.checkScrollAccessibilityCoalescing();

@:test function splitCollapseReparentDelta():Void
	AccessibilityUpdateTests.checkSplitCollapseReparentDelta();

@:test function floatingClipToParent():Void
	AccessibilityUpdateTests.checkFloatingClipToParent();

@:test function clippedFocusTrapAndResizedAncestor():Void
	AccessibilityUpdateTests.checkClippedFocusTrapAndResizedAncestor();
#end

/**
 * In-place sibling `childIndex` assignment applies only to uncommitted records; previously committed
 * `AccessibilitySnapshotNode`s remain immutable when renumbered, and `SemanticsBox` / `AccessibilitySnapshotClip`
 * sharing preserves exact equality and `sameExceptChildIndex`.
 */
@:test function snapshotImmutabilityAcrossRenumberingAndInterning():Void {
	var projection = new AccessibilityProjection();
	var rootId = new haxeon.ui.core.NodeId(1);
	var rootStyle = new LayoutStyle {width = LayoutAxis.fixed(200), height = LayoutAxis.fixed(200)};
	rootStyle.clipHorizontal = true;
	var root = new RenderNode(rootId, LayoutVisualKind.Box, rootStyle);
	root.semantics = new Semantics(AccessibilityRole.List, "Items");
	var first = new RenderNode(new haxeon.ui.core.NodeId(2), LayoutVisualKind.Box, rootStyle);
	first.semantics = new Semantics(AccessibilityRole.ListItem, "Same");
	var second = new RenderNode(new haxeon.ui.core.NodeId(3), LayoutVisualKind.Box, rootStyle);
	second.semantics = new Semantics(AccessibilityRole.ListItem, "Same");
	root.add(first);
	root.add(second);
	var bounds = new haxeon.ui.Rect(0, 0, 200, 40);
	for (node in [root, first, second]) {
		node.resolved = new haxeon.ui.ResolvedLayoutItem(node.id.value, 1, 0, 0, 200, 40, bounds, bounds,
			Transform2D.identity(), 0);
	}
	var nodes = new haxeon.ui.IntNodeMap<RenderNode>(8);
	nodes.set(1, root);
	nodes.set(2, first);
	nodes.set(3, second);
	projection.update(root, null, null, nodes);
	var snap1:Array<AccessibilitySnapshotNode> = [];
	projection.parentFirst(true, snap1);
	if (snap1.length != 3) throw new Exception('expected 3 projected nodes, got ${snap1.length}');
	var keptFirst = projection.records.get(2);
	var keptSecond = projection.records.get(3);
	if (keptFirst == null || keptSecond == null) throw new Exception("missing projected items");
	if (@:privateAccess keptFirst.semanticsBox != @:privateAccess keptSecond.semanticsBox)
		throw new Exception("identical Semantics should share one interned SemanticsBox");
	if (@:privateAccess keptFirst.extras == null
		|| @:privateAccess keptFirst.extras != @:privateAccess keptSecond.extras) {
		throw new Exception("identical clipped rects should share one interned AccessibilitySnapshotClip");
	}
	if (keptFirst.childIndex >= keptSecond.childIndex)
		throw new Exception("initial sibling keys must be strictly ordered");
	var savedFirstKey = keptFirst.childIndex;
	var savedSecondKey = keptSecond.childIndex;
	// Reverse children so existing committed records must be renumbered without mutating the old snapshot objects.
	root.remove(first);
	root.remove(second);
	root.add(second);
	root.add(first);
	projection.noteMarks(root);
	projection.update(root, null, null, nodes);
	if (keptFirst.childIndex != savedFirstKey || keptSecond.childIndex != savedSecondKey)
		throw new Exception("previously committed AccessibilitySnapshotNode was mutated on reorder");
	var updatedFirst = projection.records.get(2);
	var updatedSecond = projection.records.get(3);
	if (updatedFirst == null || updatedSecond == null) throw new Exception("missing reordered items");
	if (updatedSecond.childIndex >= updatedFirst.childIndex)
		throw new Exception("reordered sibling keys must reflect new order");
	if (!@:privateAccess keptFirst.sameExceptChildIndex(updatedFirst))
		throw new Exception("sameExceptChildIndex must match identical records with different childIndex");
}
