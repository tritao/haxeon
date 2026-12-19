import haxeon.platform.app.Runtime;
import haxeon.ui.FontCollection;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutFrame;
import haxeon.ui.LayoutStyle;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.RenderNode.LayoutVisualKind;
import haxeon.ui.core.UiContext;
import haxeon.ui.core.UiEvent;
import haxeon.ui.core.UiKey;
import haxeon.ui.core.View;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.style.StyleState;
import haxeon.ui.widgets.controls.Button;
import haxeon.ui.widgets.overlays.Menu;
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
}

// Starts a NativeKit runtime; a Wasm test run has no native libraries.
#if !wasm
@:test function focusFeedback():Void
	FocusFeedbackTests.checkFocusFeedback();

@:test function focusedCustomNodeMatchesFreshBuild():Void
	FocusFeedbackTests.checkFocusedCustomNodeMatchesFreshBuild();
#end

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
