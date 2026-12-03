import haxeon.ui.LayoutAxis;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.ScopeRootBoundary;
import haxeon.ui.core.UiEvent;
import haxeon.ui.core.WidgetId;
import std.test.Expect;

/** The boundary records what a body built on its root and reports any change a caller made by hand. */
@:test function scopeRootBoundary():Void {
	var first = new RenderNode(new WidgetId(1));
	var firstStyle = first.layout.style;
	firstStyle.width = LayoutAxis.fixed(10);
	first.layout.style = firstStyle;
	var body = first.add(new RenderNode(new WidgetId(2)));
	first.on(UiEventKind.Focus, _ -> {});
	var boundary = new ScopeRootBoundary(first);
	if (boundary.callerChanges(first) != null || !boundary.owns(body)) return Expect.fail("check 1");
	var firstStyle = first.layout.style;
	firstStyle.width = LayoutAxis.fixed(100);
	first.layout.style = firstStyle;
	if (boundary.callerChanges(first) == null) return Expect.fail("check 2");
	var firstStyle = first.layout.style;
	firstStyle.width = LayoutAxis.fixed(10);
	first.layout.style = firstStyle;
	var overlay = first.add(new RenderNode(new WidgetId(3)));
	if (boundary.callerChanges(first) != "children" || boundary.owns(overlay)) return Expect.fail("check 3");
	overlay.detach();
	first.on(UiEventKind.Blur, _ -> {});
	if (boundary.callerChanges(first) != "listeners") return Expect.fail("check 4");
	var next = new RenderNode(first.id);
	var nextStyle = next.layout.style;
	nextStyle.width = LayoutAxis.fixed(40);
	next.layout.style = nextStyle;
	var nextBody = next.add(new RenderNode(new WidgetId(4)));
	boundary.reset(next);
	if (boundary.callerChanges(next) != null || !boundary.owns(nextBody)
		|| boundary.owns(body)) return Expect.fail("check 5");
	next.focusable = !next.focusable;
	if (boundary.callerChanges(next) != "node fields") return Expect.fail("check 6");
}
