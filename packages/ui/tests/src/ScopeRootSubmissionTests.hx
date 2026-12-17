import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutFrame;
import haxeon.ui.LayoutNode;
import haxeon.ui.LayoutSession;
import haxeon.ui.LayoutStyle;
import haxeon.ui.component.TrackedScope;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.RootModifier;
import haxeon.ui.core.UiContext;
import haxeon.ui.core.UiEvent;
import haxeon.ui.core.View;
import haxeon.ui.core.ViewRoot;
import std.reactive.Signal;
import std.test.Expect;

// Lays out through NativeKit UI's layout session; a Wasm test run has no native libraries.
#if !wasm
/** A cached submission follows a replaced top-level body, with fresh verification on every changed frame. */
@:test function cachedSubmissionKeepsTheBodyRoot():Void {
	var session = LayoutSession.create(), ui = new UiContext(session);
	ui.verifyRetentionEvery = 1;
	var width = new Signal<Int>(80), view = new ScopeSubmissionView(width);
	var frame = new LayoutFrame(200, 80);
	var build = () -> view;
	var first = ui.submit(new KeyedRoot("scope-root", build), frame);
	if (!ui.focusWidget(first.id) || view.focuses != 1) return Expect.fail("check 1");
	var builds = view.builds;
	width.value = 120;
	var next = ui.submit(new KeyedRoot("scope-root", build), frame);
	if (next == first || !next.id.equals(first.id) || next.layout.style.width.value != 120
		|| next.layout.style.zIndex != 7 || next.children.length != 1 || view.builds != builds + 1
		|| view.focuses != 1 || ui.focus.focusedId == null
		|| !ui.focus.focusedId.equals(next.id)) return Expect.fail("check 2");
	ui.dispose();
	session.dispose();
}
#end

private class ScopeSubmissionView implements View {
	final scope:TrackedScope;
	public var builds = 0;
	public var focuses = 0;
	public function new(width:Signal<Int>) scope = new TrackedScope("width", () -> new SubmissionBox(width.value));
	public function build(context:BuildContext):ViewRoot {
		builds++;
		var modifier = new RootModifier();
		modifier.zIndex = 7;
		modifier.on(UiEventKind.Focus, _ -> focuses++, UiEventPhase.Capture);
		modifier.add(context.createNode(context.id("overlay")));
		return context.build(scope, modifier);
	}
}

private class SubmissionBox implements View {
	final width:Int;
	public function new(width:Int) this.width = width;
	public function build(context:BuildContext):ViewRoot {
		var id = context.rootId("body"), style = new LayoutStyle();
		style.width = LayoutAxis.fixed(width);
		style.height = LayoutAxis.fixed(24);
		var root = context.createNode(id, LayoutVisualKind.Box, style);
		root.focusable = true;
		root.states = context.interactionStates.get(id);
		return root;
	}
}
