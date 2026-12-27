import haxeon.platform.app.Runtime;
import haxeon.ui.FontCollection;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutFrame;
import haxeon.ui.LayoutStyle;
import haxeon.ui.component.TrackedScope;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.UiContext;
import haxeon.ui.core.UiEvent;
import haxeon.ui.core.View;
import haxeon.ui.semantics.Semantics;
import haxeon.ui.widgets.collections.TreeView;
import haxeon.ui.widgets.text.Text;
import std.reactive.Signal;

private class SelectionItems implements TreeViewModel {
	public function new() {}
	public function rootCount():Int return 12;
	public function rootRange(start:Int, count:Int):Array<TreeRootMetadata>
		return [for (i in start...(start + count)) new TreeRootMetadata("item-" + i, false)];
	public function rootKeyAt(index:Int):String return "item-" + index;
	public function childCount(key:String):Int return 0;
	public function childKeyAt(key:String, index:Int):String return "";
	public function initiallyExpanded(key:String):Bool return false;
	public function estimatedExtent():Float return 24.0;
	public function extentIsUniform():Bool return true;
	public function extentAt(key:String):Float return 24.0;
	public function revision():Int return 1;
	public function buildItem(key:String):View return new Text(key);
}

/** Twenty collapsed groups of five leaves each, whose leaves are below the fold until a group opens. */
private class NestedItems implements TreeViewModel {
	public function new() {}
	public function rootCount():Int return 20;
	public function rootRange(start:Int, count:Int):Array<TreeRootMetadata>
		return [for (i in start...(start + count)) new TreeRootMetadata("group-" + i, false)];
	public function childCount(key:String):Int return (key.startsWith("group-")
		&& !key.contains("/")) ? 5 : 0;
	public function childKeyAt(key:String, index:Int):String return key + "/leaf-" + index;
	public function initiallyExpanded(key:String):Bool return false;
	public function estimatedExtent():Float return 24.0;
	public function extentIsUniform():Bool return true;
	public function extentAt(key:String):Float return 24.0;
	public function buildItem(key:String):View return new Text(key);
}

/** Shift and Control clicks build a multi-selection only when the tree opts in. */
class TreeSelectionTests {
	static function check(value:Bool, message:String):Void if (!value) throw message;

	static function rowY(root:RenderNode, key:String):Float {
		var y = -1.0;
		root.walk(node -> {
			if (node.semantics != null && node.semantics.role == AccessibilityRole.TreeItem
				&& node.semantics.label == key) {
				y = node.globalBounds().y + 12;
			}
		});
		if (y < 0) throw new Exception('Row $key is not visible');
		return y;
	}

	static function selectedRows(root:RenderNode):String {
		var keys:Array<String> = [];
		root.walk(node -> {
			if (node.semantics != null && node.semantics.role == AccessibilityRole.TreeItem
				&& node.semantics.states.contains(AccessibilityState.Selected)) {
				keys.push(node.semantics.label ?? "");
			}
		});
		return keys.join(",");
	}

	public static function checkTreeSelection():Void {
		scoped var runtime = Runtime.start();
		var fonts = FontCollection.create();
		fonts.addDefaultFonts();
		var ui = new UiContext(null, fonts);
		ui.diagnose(Verified.everyFrame());
		ui.buildContext.environment.reducedMotion = true;
		var style = new LayoutStyle {width = LayoutAxis.fixed(240.0), height = LayoutAxis.fixed(320.0)};
		var opened:Array<String> = [];
		var menus:Array<String> = [];
		var items = new SelectionItems();
		var selected = new TreeController();
		function itemsTree(multiSelect:Bool):TreeView
			return new TreeView(items, style, onItemClicked: (key, _) -> opened.push(key),
				onItemContextMenu: (key, _) -> menus.push(key), multiSelect:, treeController: selected);
		var tree = itemsTree(true);
		var frame = new LayoutFrame(240.0, 320.0);
		var build = function():View return tree;
		var root = ui.submit(build(), frame);
		function click(key:String, modifiers:UiModifier = UiModifier.empty(), button:Int = 0):Void {
			var y = rowY(root, key);
			ui.pointerDown(60, y, button, modifiers);
			ui.pointerUp(60, y, button, modifiers);
			root = ui.submit(build(), frame);
		}
		function selection():String return selected.selectedKeys().join(",");

		click("item-2");
		check(selection() == "item-2" && opened.join(",") == "item-2", "Plain click did not select and report one row");
		click("item-5", UiModifier.Shift);
		check(selection() == "item-2,item-3,item-4,item-5", "Shift-click did not select the range: " + selection());
		check(selected.selectedKey == "item-5" && opened.length == 1,
			"Shift-click moved focus wrongly or reported a plain click");
		check(selectedRows(root) == "item-2,item-3,item-4,item-5",
			"Rows did not paint the range: " + selectedRows(root));
		click("item-3", UiModifier.Control);
		check(selection() == "item-2,item-4,item-5", "Control-click did not remove a row: " + selection());
		click("item-8", UiModifier.Control);
		check(selection() == "item-2,item-4,item-5,item-8", "Control-click did not add a row: " + selection());
		click("item-10", UiModifier.Shift);
		check(selection() == "item-8,item-9,item-10",
			"Shift-click after Control-click did not range from the toggled row: " + selection());
		var y = rowY(root, "item-9");
		ui.pointerDown(60, y, 1);
		ui.pointerUp(60, y, 1);
		root = ui.submit(build(), frame);
		check(menus.join(",") == "item-9" && selection() == "item-8,item-9,item-10",
			"A menu on a selected row changed the selection");
		y = rowY(root, "item-0");
		ui.pointerDown(60, y, 1);
		ui.pointerUp(60, y, 1);
		root = ui.submit(build(), frame);
		check(selection() == "item-0", "A menu on an unselected row kept the old selection: " + selection());
		click("item-4", UiModifier.Shift);
		click("item-1");
		check(selection() == "item-1" && opened.join(",") == "item-2,item-1",
			"Plain click did not collapse the selection: " + selection());

		// Trees that do not opt in keep single selection for modified clicks.
		tree = itemsTree(false);
		root = ui.submit(build(), frame);
		click("item-6", UiModifier.Shift);
		check(selection() == "item-6" && opened.join(",") == "item-2,item-1,item-6",
			"Single-select tree handled Shift-click as a range");
		click("item-7", UiModifier.Control);
		check(selection() == "item-7", "Single-select tree handled Control-click as a toggle");
		var controlled = new UiContext(null, fonts);
		controlled.diagnose(Verified.everyFrame());
		controlled.buildContext.environment.reducedMotion = true;
		var choice = new Signal<Null<String>>(null), notifications = 0;
		var controlledBuild = function():View return new TrackedScope("controlled-tree", () -> {
			return new TreeView(new SelectionItems(), style, selectedKey: choice.value,
				onSelectionChanged: key -> {
					choice.value = key;
					notifications++;
				});
		});
		// Build the parent each frame: a new body each time, so the scope runs again and follows the owner.
		for (desired in ["item-1", "item-8", null, "missing", "item-2"]) {
			choice.value = desired;
			var mounted = controlled.submit(controlledBuild(), frame);
			var expected = desired == null || desired == "missing" ? "" : desired;
			check(selectedRows(mounted) == expected, "Controlled selection did not follow its owner: expected "
				+ expected + " actual " + selectedRows(mounted));
			check(notifications == 0, "Synchronizing a controlled selection notified its owner");
			check(controlled.verifyRetention(frame) == null,
				"Controlled selection differs from a fresh tree");
		}
		var mounted = controlled.root;
		if (mounted == null) throw new Exception("Controlled tree was not mounted");
		var controlledY = rowY(mounted, "item-4");
		controlled.pointerDown(60, controlledY, 0);
		controlled.pointerUp(60, controlledY, 0);
		mounted = controlled.submit(controlledBuild(), frame);
		check(choice.value == "item-4" && notifications == 1 && selectedRows(mounted) == "item-4",
			"Controlled input did not update its owner");
		check(controlled.verifyRetention(frame) == null, "Controlled input differs from a fresh tree");
		controlled.dispose();

		// A selection given with its path opens the ancestors and scrolls the item into view, without telling the owner.
		var followed = new UiContext(null, fonts);
		followed.diagnose(Verified.everyFrame());
		followed.buildContext.environment.reducedMotion = true;
		var path = ["group-15", "group-15/leaf-3"], expansions = 0;
		var followedBuild = function():View return new TreeView(new NestedItems(), style,
			onExpandedChanged: (_, _) -> expansions++, selectedPath: path);
		var shown = followed.submit(followedBuild(), frame);
		shown = followed.submit(followedBuild(), frame);
		check(selectedRows(shown) == "group-15/leaf-3", "A given path did not select its item: " + selectedRows(shown));
		var leafY = rowY(shown, "group-15/leaf-3");
		check(leafY > 0 && leafY < 320, "A given path did not scroll its item into view: " + leafY);
		check(expansions == 0, "Opening a given path's ancestors notified the owner");
		path = ["group-2", "group-2/leaf-0"];
		shown = followed.submit(followedBuild(), frame);
		shown = followed.submit(followedBuild(), frame);
		check(selectedRows(shown) == "group-2/leaf-0", "A new path did not move the selection: " + selectedRows(shown));
		followed.dispose();
		ui.dispose();
		fonts.dispose();
		runtime.dispose();
	}
}

// Starts a NativeKit runtime; a Wasm test run has no native libraries.
#if !wasm
@:test function treeSelection():Void
	TreeSelectionTests.checkTreeSelection();
#end
