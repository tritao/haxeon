import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.NodeId;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.ScopeRootBoundary;
import haxeon.ui.core.StateStore;
import haxeon.ui.core.Stateful;
import haxeon.ui.core.UiEvent;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.style.StyleType;
import std.test.Expect;

private class RemountState {
	public var label:String;
	public var updates:Int = 0;

	public function new(label:String) this.label = label;
}

private struct RemountableWidget implements Stateful<RemountState> implements Equatable {
	public static final Kind = new StyleType("remountable-widget");

	final label:String;
	final fail:Bool;

	public function new(label:String, fail:Bool = false) {
		this.label = label;
		this.fail = fail;
	}

	public function kind():StyleType return Kind;

	public function createState(context:BuildContext):RemountState return new RemountState(label);

	public function updateState(state:RemountState):Void {
		state.label = label;
		state.updates++;
	}

	public function body(context:BuildContext, state:RemountState):ViewRoot {
		if (fail) throw new Exception("remount failure");
		var node = context.createNode(context.rootId("root"), LayoutVisualKind.Text);
		node.text = state.label;
		return node;
	}
}

/** The boundary records what a body built on its root and reports any change a caller made by hand. */
@:test function scopeRootBoundary():Void {
	var first = new RenderNode(new NodeId(1));
	var firstStyle = first.style;
	firstStyle.width = LayoutAxis.fixed(10);
	first.style = firstStyle;
	var body = first.add(new RenderNode(new NodeId(2)));
	first.on(UiEventKind.Focus, _ -> {});
	var boundary = new ScopeRootBoundary(first);
	if (boundary.callerChanges(first) != null || !boundary.owns(body)) return Expect.fail("check 1");
	var firstStyle = first.style;
	firstStyle.width = LayoutAxis.fixed(100);
	first.style = firstStyle;
	if (boundary.callerChanges(first) == null) return Expect.fail("check 2");
	var firstStyle = first.style;
	firstStyle.width = LayoutAxis.fixed(10);
	first.style = firstStyle;
	var overlay = first.add(new RenderNode(new NodeId(3)));
	if (boundary.callerChanges(first) != "children" || boundary.owns(overlay)) return Expect.fail("check 3");
	overlay.detach();
	first.on(UiEventKind.Blur, _ -> {});
	if (boundary.callerChanges(first) != "listeners") return Expect.fail("check 4");
	var next = new RenderNode(first.id);
	var nextStyle = next.style;
	nextStyle.width = LayoutAxis.fixed(40);
	next.style = nextStyle;
	var nextBody = next.add(new RenderNode(new NodeId(4)));
	boundary.reset(next);
	if (boundary.callerChanges(next) != null || !boundary.owns(nextBody)
		|| boundary.owns(body)) {
		return Expect.fail("check 5");
	}
	next.focusable = !next.focusable;
	if (boundary.callerChanges(next) != "node fields") return Expect.fail("check 6");
}

/** In-place component remount updates state, reuses the scope, rolls back on error, and interns equal NodeStyles. */
@:test
@:access(haxeon.ui.core.BuildContext)
@:access(haxeon.ui.core.RenderNode)
function inPlaceRemountAndStyleInterning():Void {
	var store = new StateStore();
	var context = new BuildContext(store);
	context.beginFrame();
	var first = context.build(new RemountableWidget("one")).node();
	var firstOwner = first.scopeOwner();
	Expect.that(firstOwner != null, "mounted component owns its root");
	Expect.equal(first.text, "one");
	store.endFrame();

	context.beginFrame();
	var second = context.build(new RemountableWidget("two")).node();
	Expect.that(second != first && second.scopeOwner() == firstOwner, "input change remounts the scope in place");
	Expect.equal(second.text, "two");
	var state = context.mountStateOf(second, RemountState);
	Expect.that(state != null && state.updates == 1 && state.label == "two", "in-place remount calls updateState");
	store.endFrame();

	context.beginFrame();
	var threw = false;
	try context.build(new RemountableWidget("broken", true)) catch (_:Exception) threw = true;
	Expect.that(threw, "throwing remount propagates");
	store.endFrame();
	Expect.that(firstOwner != null && !firstOwner.disposed && firstOwner.root == second,
		"failed remount preserves the prior mounted scope");

	var style = new LayoutStyle {width = LayoutAxis.fixed(120), height = LayoutAxis.fixed(32)};
	context.beginFrame();
	var a = context.createNode(context.id("styled-a"), LayoutVisualKind.Box, style);
	var b = context.createNode(context.id("styled-b"), LayoutVisualKind.Box, style);
	Expect.that(a.styleBox == b.styleBox, "equal node styles share one interned NodeStyleBox");
	store.endFrame();

	context.releaseRetained();
	context.dispose();
	store.dispose();
}
