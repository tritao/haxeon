import haxeon.platform.app.Runtime;
import haxeon.ui.FontCollection;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutFrame;
import haxeon.ui.LayoutStyle;
import haxeon.ui.ResolvedLayoutItem;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.RenderNode.LayoutVisualKind;
import haxeon.ui.core.UiContext;
import haxeon.ui.core.UiEvent;
import haxeon.ui.core.UiKey;
import haxeon.ui.core.View;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.style.StyleProperty;
import haxeon.ui.style.StyleState;
import haxeon.ui.widgets.Keyed;
import haxeon.ui.widgets.collections.ListView;
import haxeon.ui.widgets.controls.Button;
import haxeon.ui.widgets.layout.Column;
import haxeon.ui.widgets.overlays.Menu;
import haxeon.ui.widgets.text.Text;
import std.reactive.Signal;

/** Root factory dependencies must survive the focus feedback of a modal menu. */
class FocusFeedbackTests {
	static function check(value:Bool, message:String):Void {
		if (!value)
			throw message;
	}

	static function menuCount(root:RenderNode):Int {
		var count = 0;
		root.walk(node -> {
			if (node.semantics != null && node.semantics.label == "Menu")
				count++;
		});
		return count;
	}

	/**
	 * A focusable node a widget makes itself, whose build does not read its states, carries the focus routing gave it on a
	 * fresh build too, so the node a frame keeps and the one a fresh build makes agree.
	 */
	public static function checkFocusedCustomNodeMatchesFreshBuild():Void {
		scoped var runtime = Runtime.start();
		var fonts = FontCollection.create();
		fonts.addDefaultFonts();
		var ui = new UiContext(null, fonts), frame = new LayoutFrame(200, 100);
		function submit():RenderNode
			return ui.submit(new KeyedRoot("custom", () -> new FocusableSquare()), frame);
		var square = submit();
		check(ui.focusWidget(square.id), "the custom node takes focus");
		square = submit();
		check(square.states.contains(StyleState.Focused), "the kept node is focused");
		var difference = ui.verifyRetention(frame);
		check(difference == null, "a focused custom node matches a fresh build: " + difference);
		ui.dispose();
		fonts.dispose();
	}

	public static function checkFocusFeedback():Void {
		scoped var runtime = Runtime.start();
		var fonts = FontCollection.create();
		fonts.addDefaultFonts();
		var ui = new UiContext(null, fonts), open = new Signal(false);
		var frame = new LayoutFrame(400, 300);
		var build = function():View {
			if (!open.value)
				return new Button("Add", null, () -> open.value = true);
			return new Menu([new MenuItem("item", "Item", () -> {})], 30, 40, () -> open.value = false);
		};
		function submit():RenderNode
			return ui.submit(new KeyedRoot("stable", build), frame);
		check(menuCount(submit()) == 0, "menu starts closed");
		for (cycle in 0...12) {
			open.value = true;
			check(menuCount(submit()) == 1, "opening must show the menu: " + cycle);
			check(ui.focus.focusedId != null, "menu owns keyboard focus");
			ui.key(UiEventKind.KeyDown, UiKey.Escape);
			check(!open.value, "Escape changes the visibility model");
			check(menuCount(submit()) == 0, "focus feedback must retain the visibility dependency: " + cycle);
			// An idle cached submission must preserve tracking for the next open.
			check(menuCount(submit()) == 0, "idle cached frame stays closed");
		}
		ui.dispose();
		fonts.dispose();
		runtime.dispose();
	}

	/** Pointer focus suppresses FocusVisible; keyboard navigation enables it and pointer input clears it again. */
	public static function checkFocusVisibleModality():Void {
		scoped var runtime = Runtime.start();
		var fonts = FontCollection.create();
		fonts.addDefaultFonts();
		var ui = new UiContext(null, fonts), frame = new LayoutFrame(300, 200);
		function submit():RenderNode
			return ui.submit(new KeyedRoot("fv", () -> new Column([
				Keyed("first", new Button("First", null, () -> {}, variant: ButtonVariant.Navigation)),
				Keyed("second", new Button("Second", null, () -> {}, variant: ButtonVariant.Navigation))
			], LayoutStyle {childGap = 8.0})), frame);
		function findButtons(tree:RenderNode):Array<RenderNode> {
			var found:Array<RenderNode> = [];
			tree.walk(node -> if (node.focusable) found.push(node));
			return found;
		}
		var root = submit();
		var buttons = findButtons(root);
		check(buttons.length == 2, "two focusable buttons");
		var first = buttons[0], second = buttons[1];
		var fg:ResolvedLayoutItem = cast first.resolved;
		var sg:ResolvedLayoutItem = cast second.resolved;
		var fx = fg.x + fg.width * 0.5, fy = fg.y + fg.height * 0.5;
		var sx = sg.x + sg.width * 0.5, sy = sg.y + sg.height * 0.5;
		function borderWidth(node:RenderNode):Float {
			var cs = node.computedStyle;
			return cs == null ? 0.0 : cs.getNumber(StyleProperty.BorderWidth);
		}
		// Clicking a button focuses it without FocusVisible (no keyboard focus ring).
		ui.pointerDown(fx, fy, 0);
		ui.pointerUp(fx, fy, 0);
		buttons = findButtons(submit());
		first = buttons[0];
		second = buttons[1];
		check(first.states.contains(StyleState.Focused), "pointer click sets Focused");
		check(!first.states.contains(StyleState.FocusVisible), "pointer click does not set FocusVisible");
		check(borderWidth(first) == 0.0, "pointer-focused navigation button has no focus ring");
		// Bare modifier keys must not turn on FocusVisible.
		ui.key(UiEventKind.KeyDown, UiKey.LeftShift);
		buttons = findButtons(submit());
		first = buttons[0];
		check(!first.states.contains(StyleState.FocusVisible), "bare Shift does not set FocusVisible");
		// Keyboard Tab moves focus and activates FocusVisible + focus ring.
		ui.key(UiEventKind.KeyDown, UiKey.Tab);
		buttons = findButtons(submit());
		second = buttons[1];
		check(second.states.contains(StyleState.Focused), "Tab sets Focused on second button");
		check(second.states.contains(StyleState.FocusVisible), "Tab sets FocusVisible on second button");
		check(borderWidth(second) > 0.0, "keyboard-focused navigation button shows focus ring");
		// Clicking again clears FocusVisible.
		ui.pointerDown(sx, sy, 0);
		ui.pointerUp(sx, sy, 0);
		buttons = findButtons(submit());
		second = buttons[1];
		check(second.states.contains(StyleState.Focused), "re-clicking keeps Focused");
		check(!second.states.contains(StyleState.FocusVisible), "re-clicking clears FocusVisible");
		check(borderWidth(second) == 0.0, "re-clicked navigation button hides focus ring");
		ui.dispose();
		fonts.dispose();
	}

	/** Collection rows show their focus ring only under keyboard FocusVisible, not pointer clicks. */
	public static function checkCollectionFocusVisibleModality():Void {
		scoped var runtime = Runtime.start();
		var fonts = FontCollection.create();
		fonts.addDefaultFonts();
		var ui = new UiContext(null, fonts), frame = new LayoutFrame(300, 200);
		var model = new FocusListModel();
		var viewport = new LayoutStyle {width = LayoutAxis.fixed(220), height = LayoutAxis.fixed(160)};
		function submit():RenderNode
			return ui.submit(new KeyedRoot("cfv", () -> new ListView(model, viewport, null, 160)), frame);
		function findRows(tree:RenderNode):Array<RenderNode> {
			var found:Array<RenderNode> = [];
			tree.walk(node -> if (node.styleType == ListView.RowType) found.push(node));
			return found;
		}
		function borderWidth(node:RenderNode):Float {
			var cs = node.computedStyle;
			return cs == null ? 0.0 : cs.getNumber(StyleProperty.BorderWidth);
		}
		var rows = findRows(submit());
		check(rows.length >= 2, "at least two list rows rendered");
		var first = rows[0];
		var fg:ResolvedLayoutItem = cast first.resolved;
		var fx = fg.x + fg.width * 0.5, fy = fg.y + fg.height * 0.5;
		// Clicking row 0 focuses it without FocusVisible (no keyboard focus ring).
		ui.pointerDown(fx, fy, 0);
		ui.pointerUp(fx, fy, 0);
		rows = findRows(submit());
		first = rows[0];
		check(first.states.contains(StyleState.Focused), "pointer click sets Focused on list row");
		check(!first.states.contains(StyleState.FocusVisible), "pointer click does not set FocusVisible on list row");
		check(borderWidth(first) == 0.0, "pointer-focused list row has no focus ring");
		// ArrowDown moves focus via keyboard and activates FocusVisible + focus ring on row 1.
		ui.key(UiEventKind.KeyDown, UiKey.Down);
		rows = findRows(submit());
		var second = rows[1];
		check(second.states.contains(StyleState.Focused), "Down sets Focused on second list row");
		check(second.states.contains(StyleState.FocusVisible), "Down sets FocusVisible on second list row");
		check(borderWidth(second) > 0.0, "keyboard-focused list row shows focus ring");
		// Clicking row 0 again clears FocusVisible.
		ui.pointerDown(fx, fy, 0);
		ui.pointerUp(fx, fy, 0);
		rows = findRows(submit());
		first = rows[0];
		check(first.states.contains(StyleState.Focused), "re-clicking row 0 keeps Focused");
		check(!first.states.contains(StyleState.FocusVisible), "re-clicking row 0 clears FocusVisible");
		check(borderWidth(first) == 0.0, "re-clicked list row hides focus ring");
		ui.dispose();
		fonts.dispose();
	}
}

// Starts a NativeKit runtime; a Wasm test run has no native libraries.
#if !wasm
@:test function focusFeedback():Void
	FocusFeedbackTests.checkFocusFeedback();

@:test function focusedCustomNodeMatchesFreshBuild():Void
	FocusFeedbackTests.checkFocusedCustomNodeMatchesFreshBuild();

@:test function focusVisibleModality():Void
	FocusFeedbackTests.checkFocusVisibleModality();

@:test function collectionFocusVisibleModality():Void
	FocusFeedbackTests.checkCollectionFocusVisibleModality();
#end

private class FocusListModel implements ListViewModel {
	public function new() {}

	public function count():Int
		return 3;

	public function keyAt(index:Int):String
		return 'row-$index';

	public function estimatedExtent():Float
		return 32.0;

	public function extentIsUniform():Bool
		return true;

	public function extentAt(index:Int):Float
		return 32.0;

	public function totalExtent():Null<Float>
		return 96.0;

	public function buildItem(index:Int):View
		return new Text('Row $index');
}

/** A focusable square with no style rules and no state-dependent look. */
private class FocusableSquare implements View {
	public function new() {}

	public function build(context:BuildContext):ViewRoot {
		var style = new LayoutStyle();
		style.width = LayoutAxis.fixed(40);
		style.height = LayoutAxis.fixed(40);
		var node = context.createNode(context.rootId("square"), LayoutVisualKind.Custom, style);
		node.focusable = true;
		return node;
	}
}
