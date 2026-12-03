import haxeon.platform.Runtime;
import haxeon.ui.FontCollection;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutFrame;
import haxeon.ui.LayoutStyle;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.UiContext;
import haxeon.ui.core.UiEvent;
import haxeon.ui.core.UiKey;
import haxeon.ui.core.View;
import haxeon.ui.icons.IconName;
import haxeon.ui.semantics.Semantics;
import haxeon.ui.style.StyleState;
import haxeon.ui.widgets.collections.VirtualGrid;
import haxeon.ui.widgets.controls.Button;
import haxeon.ui.widgets.controls.Checkbox;
import haxeon.ui.widgets.controls.IconButton;
import haxeon.ui.widgets.controls.Radio;
import haxeon.ui.widgets.text.Text;

class ActivationTests {
	static function check(value:Bool, message:String):Void if (!value) throw message;
	static function style():LayoutStyle {
		var result = new LayoutStyle();
		result.width = LayoutAxis.fixed(140);
		result.height = LayoutAxis.fixed(40);
		return result;
	}

	static function exercise(fonts:FontCollection,
			view:View, label:String, calls:Void->Int, disabled:Bool = false):Void {
		var ui = new UiContext(null, fonts);
		var root = ui.submit(view, new LayoutFrame(320, 160));
		var target:Null<RenderNode> = null;
		root.walk(node -> {
			if (target == null && node.semantics != null
				&& node.semantics.actions.contains(AccessibilityAction.Activate)
				&& (label == "" || node.semantics.label == label)) target = node;
		});
		if (target == null) throw "Missing activation target: " + label;
		var node:RenderNode = cast target;
		var bounds = node.globalBounds();
		var x = bounds.x + bounds.width / 2, y = bounds.y + bounds.height / 2;
		var rawClicks = 0;
		node.on(UiEventKind.Click, _ -> rawClicks++);
		for (button in [1, 2, 3, 4]) {
			ui.pointerDown(x, y, button);
			check(!ui.interactionStates.get(node.id).contains(StyleState.Pressed),
				label + ": auxiliary press showed primary pressed feedback");
			ui.pointerUp(x, y, button);
		}
		check(calls() == 0 && (disabled || rawClicks == 4), label + ": secondary clicks activated or stopped routing");
		for (buttons in [[1, 0], [0, 1]]) {
			ui.pointerDown(x, y, buttons[0]);
			ui.pointerUp(x, y, buttons[1]);
		}
		check(calls() == 0 && (disabled || rawClicks == 4), label + ": mismatched press/release emitted a click");
		ui.pointerDown(x, y, 0);
		ui.pointerCancel(0, x, y);
		ui.pointerUp(x, y, 0);
		ui.pointerDown(x, y, 0);
		ui.pointerUp(500, 500, 0);
		check(calls() == 0, label + ": cancelled or outside release activated");
		ui.pointerDown(x, y, 0, UiModifier.Control);
		check(disabled || ui.interactionStates.get(node.id).contains(StyleState.Pressed),
			label + ": primary press lost pressed feedback");
		ui.pointerUp(x, y, 0, UiModifier.Control);
		if (disabled) {
			check(calls() == 0 && !ui.focusWidget(node.id) && !ui.accessibilityAction(node.id.value,
				haxeon.ui.semantics.AccessibilityRequest.AccessibilityRequestAction.Activate,
				null,
				-1,
				-1,
				1),
				label + ": disabled control activated");
		} else {
			check(calls() == 1, label + ": primary click did not activate exactly once");
			check(ui.accessibilityAction(node.id.value,
				haxeon.ui.semantics.AccessibilityRequest.AccessibilityRequestAction.Activate, null, -1, -1,
				1),
				label + ": accessibility activation failed");
			check(ui.focusWidget(node.id), label + ": keyboard focus failed");
			ui.key(UiEventKind.KeyDown, UiKey.Enter);
			ui.key(UiEventKind.KeyDown, UiKey.Space);
			check(calls() == 4, label + ": keyboard/accessibility activation changed");
		}
		ui.dispose();
	}

	public static function checkActivation():Void {
		scoped var runtime = Runtime.start();
		var fonts = FontCollection.create();
		fonts.addDefaultFonts();
		var calls = 0;
		exercise(fonts, new Button("Button", style(), () -> calls++), "Button", () -> calls);
		calls = 0;
		var eventButton = new Button("Event button",
			style(), null, null, null, null, null, null, null, null, null, null, null, null, null, null,
			event -> {
				if (event.kind == UiEventKind.Click) check(event.button == 0
					&& event.modifiers.contains(UiModifier.Control),
					"Click event metadata changed");
				calls++;
			});
		exercise(fonts, eventButton, "Event button", () -> calls);
		calls = 0;
		exercise(fonts,
			new IconButton("icon", IconName.Settings, "Icon", () -> calls++, style()),
			"Icon",
			() -> calls);
		calls = 0;
		exercise(fonts,
			new Checkbox("check", "Checkbox", false, _ -> calls++, style()),
			"Checkbox",
			() -> calls);
		calls = 0;
		exercise(fonts,
			new Radio("radio", "Radio", "value", false, _ -> calls++, style()),
			"Radio",
			() -> calls);
		calls = 0;
		exercise(fonts,
			new VirtualGrid("grid",
			1,
			1,
			40,
			140,
			(_, _) -> new Text("Cell"),
			style(),
			null,
			null,
			140,
			40,
			(_, _) -> calls++),
			"",
			() -> calls);
		calls = 0;
		var disabled = new Button("Disabled", style(), () -> calls++, null, false);
		exercise(fonts, disabled, "Disabled", () -> calls, true);
		fonts.dispose();
		runtime.dispose();
	}
}

// Starts a NativeKit runtime; a Wasm test run has no native libraries.
#if !wasm
@:test function activation():Void
	ActivationTests.checkActivation();
#end
