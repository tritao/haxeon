import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.component.TrackedScope;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.EventDispatcher;
import haxeon.ui.core.FocusManager;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.RootModifier;
import haxeon.ui.core.StateStore;
import haxeon.ui.core.UiEvent;
import haxeon.ui.core.View;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.icons.IconName;
import haxeon.ui.semantics.Semantics;
import haxeon.ui.style.StyleSheet;
import haxeon.ui.style.StyleState;
import haxeon.ui.style.StyleValue;
import haxeon.ui.theme.Theme;
import haxeon.ui.widgets.controls.Button;
import std.reactive.Signal;
import std.test.Expect;

/** A button with a leading and a trailing icon builds each in its own slot: two icons, two ids. */
@:test function buttonWithTwoIcons():Void @:privateAccess {
	var store = new StateStore();
	var context = new BuildContext(store, null, null, null, Theme.light());
	context.beginFrame();
	var root = context.build(new Button("Add", leadingIcon: IconName.Search,
		trailingIcon: IconName.ChevronDown)).node();
	store.endFrame();
	if (root.children.length != 3) return Expect.fail("icon, label and icon: " + root.children.length);
	var leading = root.children[0], trailing = root.children[2];
	if (leading.id.equals(trailing.id)) return Expect.fail("the icons share id " + leading.id);
	context.dispose();
}

/** Constructor composition and resolved outer layout survive native interaction reruns. */
@:test function buttons():Void @:privateAccess {
	var store = new StateStore();
	var context = new BuildContext(store, null, null, null, Theme.light());
	var sheet = new StyleSheet("button-layout");
	sheet.rule(StyleSelector.widget(Button.Kind),
		[
			StyleValue.width(LayoutAxis.fixed(120)),
			StyleValue.height(LayoutAxis.fixed(32)),
			StyleValue.positioning(LayoutPositioning.Absolute)
		]);
	sheet.rule(StyleSelector.widget(Button.Kind).state(StyleState.Hovered),
		[StyleValue.width(LayoutAxis.fixed(150))]);
	context.setStyleSheet(sheet);
	var semantics = new Semantics(AccessibilityRole.ComboBox, "Choose", "First",
		actions: AccessibilityAction.Expand | AccessibilityAction.SetValue);
	var decoration = new ButtonDecoration(), focuses = 0, blurs = 0;
	// What the caller adds goes through a modifier: listeners, a placement and an extra child.
	var modifier = new RootModifier();
	modifier.on(UiEventKind.Focus, _ -> focuses++, UiEventPhase.Capture);
	modifier.on(UiEventKind.Blur, _ -> blurs++, UiEventPhase.Capture);
	modifier.zIndex = 9;
	context.beginFrame();
	var extra = context.createNode(context.rootId("caller-extra"), LayoutVisualKind.Box);
	modifier.add(extra);
	var root = context.build(new Button("First",
		trailingView: decoration,
		semantics:), modifier).node();
	store.endFrame();
	var control = root;
	if (root.style.width.value != 120 || root.style.height.value != 32
		|| root.style.positioning != LayoutPositioning.Absolute || !root.hitTestSelf
		|| root.children.length != 3 || root.style.zIndex != 9
		|| !control.focusable || control.semantics != semantics
		|| decoration.builds != 1) {
		return Expect.fail("check 1");
	}
	var events = new EventDispatcher(new FocusManager(), context.interactionStates);
	events.setRoot(root);
	events.focusEvent(control.id, UiEventKind.Focus);
	events.focusEvent(control.id, UiEventKind.Blur);
	if (focuses != 1 || blurs != 1) return Expect.fail("check 6");
	var owner = context.componentScopeAt(control);
	if (owner == null || owner.root != root) return Expect.fail("check 2");
	if (context.componentScopeAt(extra) != null || owner.owns(extra)
		|| !owner.owns(root.children[0])) {
		return Expect.fail("check 13");
	}
	context.interactionStates.set(control.id, StyleState.Hovered);
	// The state write wakes the body that styled itself from it.
	if (!owner.pending) return Expect.fail("check 31");
	context.flushComponentScopes(root);
	root = context.currentRoot(root);
	var refreshed = root;
	var refreshedSemantics = refreshed.semantics;
	if (refreshedSemantics == null) return Expect.fail("check 5");
	if (refreshed == control
		|| !refreshed.id.equals(control.id) || refreshed.semantics != semantics
		|| refreshedSemantics.value != "First"
		|| refreshedSemantics.actions != semantics.actions || !refreshed.states.contains(StyleState.Hovered)
		|| decoration.builds != 2 || root.children.length != 3 || root.children[2] != extra
		|| extra.parent != root || root.style.width.value != 150
		|| root.style.zIndex != 9) {
		return Expect.fail("check 3");
	}
	events.setRoot(root);
	events.focusEvent(refreshed.id, UiEventKind.Focus);
	events.focusEvent(refreshed.id, UiEventKind.Blur);
	if (focuses != 2 || blurs != 2) return Expect.fail("check 7");
	context.beginFrame();
	var disabled = new Button("Disabled", enabled: false).build(context).node();
	store.endFrame();
	if (disabled.enabled || disabled.focusable
		|| !disabled.states.contains(StyleState.Disabled)) {
		return Expect.fail("check 4");
	}
	var parentBuilds = 0, parentEnabled = new Signal<Bool>(true);
	var parent = new TrackedScope("cached-button-parent", () -> {
		parentBuilds++;
		return new Button("Cached", enabled: parentEnabled.value);
	});
	context.beginFrame();
	var cachedRoot = context.trackReads(() -> parent.build(context).node());
	store.endFrame();
	var cachedControl = cachedRoot;
	var cachedOwner = context.componentScopeAt(cachedControl);
	if (cachedOwner == null) return Expect.fail("check 9");
	context.interactionStates.set(cachedControl.id, StyleState.Hovered);
	// The state write wakes the body that styled itself from it.
	if (!cachedOwner.pending) return Expect.fail("check 31");
	context.flushComponentScopes(cachedRoot);
	context.beginFrame();
	var reusedRoot = context.trackReads(() -> parent.build(context).node());
	store.endFrame();
	if (parentBuilds != 1 || reusedRoot != context.currentRoot(cachedRoot)
		|| !reusedRoot.states.contains(StyleState.Hovered)
		|| reusedRoot.style.width.value != 150) {
		return Expect.fail("check 8");
	}
	context.interactionStates.set(cachedControl.id, StyleState.Focused);
	// The state write wakes the body that styled itself from it.
	if (!cachedOwner.pending) return Expect.fail("check 31");
	context.flushComponentScopes(reusedRoot);
	context.beginFrame();
	reusedRoot = context.trackReads(() -> parent.build(context).node());
	store.endFrame();
	if (parentBuilds != 1 || reusedRoot != context.currentRoot(cachedRoot)
		|| !reusedRoot.states.contains(StyleState.Focused)
		|| reusedRoot.style.width.value != 120) {
		return Expect.fail("check 10");
	}
	parentEnabled.value = false;
	context.beginFrame();
	var changedRoot = context.trackReads(() -> parent.build(context).node());
	store.endFrame();
	// The parent runs again and describes the button with new inputs; the button's own scope builds them.
	if (parentBuilds != 2 || changedRoot.enabled || changedRoot.focusable) return Expect.fail("check 11");
	context.dispose();
}

@:access(haxeon.ui.core.ViewRoot) private class ButtonDecoration implements View {
	public var builds = 0;
	public function new() {}
	public function build(context:BuildContext):ViewRoot {
		if (context.inheritedStyle == null) throw new Exception("Button child did not inherit computed style");
		builds++;
		return context.createNode(context.rootId("decoration"), LayoutVisualKind.Box);
	}
}
