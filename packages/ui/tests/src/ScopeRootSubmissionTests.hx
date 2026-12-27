import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutFrame;
import haxeon.ui.LayoutSession;
import haxeon.ui.LayoutStyle;
import haxeon.ui.component.TrackedScope;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Component;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.RootModifier;
import haxeon.ui.core.UiContext;
import haxeon.ui.core.UiEvent;
import haxeon.ui.core.View;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.style.StyleType;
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
	if (next == first || !next.id.equals(first.id) || next.style.width.value != 120
		|| next.style.zIndex != 7 || next.children.length != 1 || view.builds != builds + 1
		|| view.focuses != 1 || ui.focus.focusedId == null
		|| !ui.focus.focusedId.equals(next.id)) {
		return Expect.fail("check 2");
	}
	ui.dispose();
	session.dispose();
}

/** A tracked scope submitted again as the root is kept: a change below it runs its own body, not the frame's root. */
@:test
@:access(haxeon.ui.core.UiContext)
@:access(haxeon.ui.core.BuildContext)
function trackedRootIsKept():Void {
	var session = LayoutSession.create(), ui = new UiContext(session);
	ui.verifyRetentionEvery = 1;
	var width = new Signal<Int>(80), frame = new LayoutFrame(200, 80), runs = 0;
	var root = new TrackedScope("app", () -> {
		runs++;
		return new SubmissionBox(width.value);
	});
	ui.submit(root, frame);
	Expect.that(ui.buildContext.frameRootRan, "the first frame builds the root");
	var before = runs;
	ui.submit(root, frame);
	Expect.equal(runs, before);
	ui.verifyRetentionEvery = 0;
	width.value = 120;
	var next = ui.submit(root, frame);
	Expect.that(!ui.buildContext.frameRootRan, "an equal root is not built again");
	Expect.equal(runs, before + 1);
	Expect.equal(next.style.width.value, 120.0);
	Expect.that(ui.verifyRetention(frame) == null, "the kept frame is what a fresh build gives");
	ui.dispose();
	session.dispose();
}

/** A plain view that cannot be compared may have changed, so the same one is built again; a component says when it has. */
@:test function sameRootSubmittedAgain():Void {
	var session = LayoutSession.create(), ui = new UiContext(session), frame = new LayoutFrame(200, 80);
	var view = new ScopeSubmissionView(new Signal<Int>(80));
	ui.submit(view, frame);
	var builds = view.builds;
	ui.submit(view, frame);
	Expect.equal(view.builds, builds + 1);
	var component = new IdentityRoot();
	ui.submit(component, frame);
	builds = component.builds;
	ui.submit(component, frame);
	Expect.equal(component.builds, builds);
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

/** A component compared by identity. */
private class IdentityRoot implements Component {
	static final Kind = new StyleType("identity-root");
	public var builds = 0;
	public function new() {}
	public function kind():StyleType return Kind;
	public function body(context:BuildContext):ViewRoot {
		builds++;
		return new SubmissionBox(80).build(context);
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
