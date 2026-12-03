import haxeon.ui.Rect;
import haxeon.ui.ResolvedLayoutItem;
import haxeon.ui.Transform2D;
import haxeon.ui.core.EventDispatcher;
import haxeon.ui.core.FocusManager;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.UiEvent;
import haxeon.ui.core.WidgetId;
import std.test.Expect;

/** Event construction and listener setup precede the measured dispatch interval. */
@:access(haxeon.ui.core.EventDispatcher) class FocusDispatchCensus {
	static var dispatcher:EventDispatcher;
	static var target:RenderNode;
	static var focused:UiEvent;
	static var blurred:UiEvent;
	static var deliveries:Int;

	public static function prepare():Void {
		var root = new RenderNode(new WidgetId(1)), wrapper = new RenderNode(new WidgetId(2));
		target = new RenderNode(new WidgetId(3));
		root.add(wrapper);
		wrapper.add(target);
		for (node in [root, wrapper, target]) {
			var bounds = new Rect(0, 0, 100, 80);
			node.resolved = new ResolvedLayoutItem(node.id.value,
				1,
				3,
				4,
				100,
				80,
				bounds,
				bounds,
				new Transform2D(2, 0, 0, 2, 5, 6),
				0);
		}
		for (kind in [UiEventKind.Focus, UiEventKind.Blur]) {
			root.on(kind, _ -> deliveries++, UiEventPhase.Capture);
			wrapper.on(kind, _ -> deliveries++, UiEventPhase.Capture);
			target.on(kind, _ -> deliveries++);
		}
		focused = new UiEvent(UiEventKind.Focus, target.id);
		blurred = new UiEvent(UiEventKind.Blur, target.id);
		dispatcher = new EventDispatcher(new FocusManager());
		dispatcher.setRoot(root);
		deliveries = 0;
	}

	public static function perform(count:Int):Int {
		deliveries = 0;
		for (_ in 0...count) {
			dispatcher.dispatchPreparedDirect(target, focused);
			dispatcher.dispatchPreparedDirect(target, blurred);
		}
		return deliveries;
	}
}

/** Dispatching prepared focus and blur events through capture, target and bubble allocates nothing. */
@:test function focusDispatchAllocatesNothing():Void {
	FocusDispatchCensus.prepare();
	Expect.equal(FocusDispatchCensus.perform(8), 48);
	var deliveries = 0;
	Allocations.expectNone("focus-dispatch", () -> deliveries = FocusDispatchCensus.perform(1024));
	Expect.equal(deliveries, 6144);
}
