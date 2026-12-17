import haxeon.ui.Color;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutFrame;
import haxeon.ui.LayoutSession;
import haxeon.ui.LayoutStyle;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.UiContext;
import haxeon.ui.core.View;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.semantics.AccessibilityRequest;
import haxeon.ui.semantics.AccessibilityRequest.AccessibilityRequestAction;
import haxeon.ui.semantics.Semantics;
import haxeon.ui.style.StyleProperty;
import haxeon.ui.style.StyleSheet.StyleSelector;
import haxeon.ui.style.StyleState;
import haxeon.ui.style.StyleValue;
import haxeon.ui.widgets.controls.BinaryControl;
import haxeon.ui.widgets.controls.Checkbox;
import haxeon.ui.widgets.controls.Slider;
import std.test.Expect;

/**
 * A caller that keeps the slider's level in a plain field, which the slider's own scope shows at once, and the
 * checkbox's flag in a tracked field, which its build branches on.
 */
private class PlainPanel implements View implements Observable {
	@:unobservable public var level = 0.5;
	public var advanced = false;
	@:unobservable public var builds = 0;

	public function new() {}

	public function build(context:BuildContext):ViewRoot {
		builds++;
		var style = new LayoutStyle {
			width = LayoutAxis.fixed(300),
			height = LayoutAxis.fixed(200),
			direction = LayoutDirection.TopToBottom
		};
		var root = context.createNode(context.rootId("panel"), LayoutVisualKind.Box, style);
		root.add(new Slider("level", "", level, 0.0, 1.0, 0.1, next -> level = next).build(context));
		root.add(new Checkbox("advanced", "", advanced, next -> advanced = next).build(context));
		if (advanced) {
			var marker = context.createNode(context.rootId("advanced-section"), LayoutVisualKind.Box,
				new LayoutStyle());
			marker.styleType = "advanced-section";
			root.add(marker);
		}
		return root;
	}
}

/** Value controls are caller-owned scopes: an edit shows at once, and the caller's value wins when it changes. */
class ControlScopesMain {
	static function find(root:Null<RenderNode>, type:String):Null<RenderNode> {
		var found:Null<RenderNode> = null;
		if (root != null) root.walk(node -> if (found == null && node.styleType == type) found = node);
		return found;
	}

	static function sliderValue(ui:UiContext):Float {
		var slider = find(ui.root, "slider");
		var semantics:Null<Semantics> = slider == null ? null : cast slider.semantics;
		return semantics == null ? -1.0 : semantics.numericValue;
	}


	public static function callerOwnedControlScopes():Void {
		var ui = new UiContext(LayoutSession.create());
		ui.verifyRetentionEvery = 1;
		var frame = new LayoutFrame(300, 200);
		var panel = new PlainPanel();
		function build():View return panel;
		ui.submit(new KeyedRoot("panel", build), frame);
		if (sliderValue(ui) != 0.5) return Expect.fail("check 1");
		var slider = find(ui.root, "slider");
		if (slider == null
			|| !ui.accessibilityAction(slider.id.value, AccessibilityRequestAction.Increment, null, -1, -1, 1))
			return Expect.fail("check 2");
		if ((panel.level - 0.6).abs() > 1e-9) return Expect.fail("check 3");
		var before = panel.builds;
		ui.submit(new KeyedRoot("panel", build), frame);
		// The edit reruns only the slider; the caller's plain field is not read again.
		if ((sliderValue(ui) - 0.6).abs() > 1e-9) return Expect.fail("check 4");
		if (panel.builds - before > 1) return Expect.fail("check 5");

		var checkbox = find(ui.root, "checkbox");
		if (checkbox == null
			|| !ui.accessibilityAction(checkbox.id.value, AccessibilityRequestAction.Activate, null, -1, -1, 1))
			return Expect.fail("check 6");
		if (!panel.advanced) return Expect.fail("check 7");
		ui.submit(new KeyedRoot("panel", build), frame);
		// The caller's tracked flag reruns its build, which shows the checkbox on and the section.
		if (find(ui.root, "advanced-section") == null) return Expect.fail("check 8");

		panel.level = 0.2;
		ui.submit(new KeyedRoot("panel-reset", build), frame);
		if ((sliderValue(ui) - 0.2).abs() > 1e-9) return Expect.fail("check 9");
		ui.dispose();
	}

	/**
	 * A control's part records the control's states that its rules select on, and is built again when they change: a
	 * kept check box's indicator follows focus as a fresh build does (verified every frame), and only while a rule asks.
	 */
	public static function partsFollowRoutedStates():Void {
		var ui = new UiContext(LayoutSession.create());
		ui.verifyRetentionEvery = 1;
		var ring = Color.rgba(1.0, 0.0, 0.0, 1.0);
		ui.buildContext.styleSheet.rule(StyleSelector.widget(BinaryControl.CheckboxIndicatorType)
			.state(StyleState.Focused), [StyleValue.color(StyleProperty.Background, ring)]);
		var frame = new LayoutFrame(300, 200);
		var panel = new PlainPanel();
		function build():View return panel;
		ui.submit(new KeyedRoot("parts", build), frame);
		var checkbox = find(ui.root, "checkbox");
		if (checkbox == null || !ui.focusWidget(checkbox.id)) return Expect.fail("the check box takes no focus");
		ui.submit(new KeyedRoot("parts", build), frame);
		var indicator = find(ui.root, "checkbox-indicator");
		if (indicator == null) return Expect.fail("the check box has no indicator");
		if (!indicator.states.contains(StyleState.Focused) || !haxeon.Equality.equals(indicator.style.background, ring))
			return Expect.fail('the focused check box\'s indicator has states ${indicator.states.rawValue}');
		ui.clearFocus();
		ui.submit(new KeyedRoot("parts", build), frame);
		indicator = find(ui.root, "checkbox-indicator");
		if (indicator == null || indicator.states.contains(StyleState.Focused))
			return Expect.fail("the indicator kept the focus its check box lost");
		ui.dispose();
	}
}

// Lays out through NativeKit UI's layout session; a Wasm test run has no native libraries.
#if !wasm
@:test function partsFollowRoutedStates():Void
	ControlScopesMain.partsFollowRoutedStates();

@:test function callerOwnedControlScopes():Void
	ControlScopesMain.callerOwnedControlScopes();
#end
