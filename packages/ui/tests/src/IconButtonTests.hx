import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Component;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.RootModifier;
import haxeon.ui.core.StateStore;
import haxeon.ui.core.View;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.icons.IconName;
import haxeon.ui.semantics.Semantics;
import haxeon.ui.style.StyleState;
import haxeon.ui.style.StyleType;
import haxeon.ui.theme.Theme;
import haxeon.ui.widgets.controls.IconButton;
import std.test.Expect;

/** A caller's modifier stays on a native control's root across interaction reruns. */
@:test function iconButtons():Void @:privateAccess {
	var store = new StateStore();
	var context = new BuildContext(store, null, null, null, Theme.light());
	context.beginFrame();
	var modifier = new RootModifier();
	var overlay = new RenderNode(context.id("caller-overlay"), LayoutVisualKind.Box);
	modifier.add(overlay);
	modifier.zIndex = 3;
	var root = context.build(new IconButton(IconName.Search, "Search"), modifier).node();
	store.endFrame();
	if (root.children.length != 2 || root.children[1] != overlay
		|| root.style.zIndex != 3) return Expect.fail("check 1");
	var button = root;
	if (button.semantics == null || button.semantics.role != AccessibilityRole.Button
		|| button.semantics.label != "Search" || !button.semantics.actions.contains(AccessibilityAction.Activate)
		|| !button.focusable || !button.enabled) return Expect.fail("check 2");
	var scopeOwner = context.componentScopeAt(button);
	if (scopeOwner == null || scopeOwner.root != root) return Expect.fail("check 3");
	context.interactionStates.set(button.id, StyleState.Pressed);
	// The state write wakes the body that styled itself from it.
	if (!scopeOwner.pending) return Expect.fail("check 31");
	context.flushComponentScopes(root);
	root = context.currentRoot(root);
	var pressed = root;
	if (pressed == button
		|| !pressed.id.equals(button.id) || !pressed.states.contains(StyleState.Pressed)
		|| root.children.length != 2
		|| root.children[1] != overlay || overlay.parent != root
		|| root.style.zIndex != 3) return Expect.fail("check 4");
	context.beginFrame();
	var disabled = new IconButton(IconName.Close, "Close", null, null, false).build(context).node();
	store.endFrame();
	if (disabled.enabled || disabled.focusable
		|| disabled.semantics == null || !disabled.semantics.states.contains(AccessibilityState.Disabled)
		|| !disabled.states.contains(StyleState.Disabled)) return Expect.fail("check 5");
	// Equal inputs retain the mounted control. A new model with the same visible key gives it a new callback.
	var owner = new HistoryOwner();
	context.beginFrame();
	var first = new HistoryRow(owner).build(context).node();
	store.endFrame();
	var action:IconButton = cast HistoryRow.button;
	var click = action.onClick;
	if (click == null) return Expect.fail("check 6 callback");
	click();
	context.beginFrame();
	var same = new HistoryRow(owner).build(context).node();
	store.endFrame();
	if (same != first || HistoryRow.builds != 1 || owner.calls != 1) return Expect.fail("check 6");
	var replacement = new HistoryOwner();
	context.beginFrame();
	var changed = new HistoryRow(replacement).build(context).node();
	store.endFrame();
	action = cast HistoryRow.button;
	click = action.onClick;
	if (click == null) return Expect.fail("check 7 callback");
	click();
	// The new model rebuilds the child; the button's inputs are equal apart from its callback, so its body is kept.
	if (changed != same || HistoryRow.builds != 2 || owner.calls != 1
		|| replacement.calls != 1) return Expect.fail("check 7");
	context.dispose();
}

@:access(haxeon.ui.core.ViewRoot) private class HistoryOwner {
	public var calls = 0;
	public function new() {}
}

/** A component whose only input is the model its undo button calls. */
@:access(haxeon.ui.core.ViewRoot) private class HistoryRow implements Component {
	public static final Kind = new StyleType("history");

	public static var builds = 0;
	public static var button:Null<IconButton>;
	final owner:HistoryOwner;

	public function new(owner:HistoryOwner) this.owner = owner;

	public function kind():StyleType
		return Kind;

	public function inputsEqual(previous:View):Bool {
		return (previous is HistoryRow) && (cast previous:HistoryRow).owner == owner;
	}


	public function body(context:BuildContext):ViewRoot {
		builds++;
		var model = owner;
		var undo = new IconButton(IconName.Undo, "Undo", () -> model.calls++);
		button = undo;
		return undo.build(context).node();
	}
}
