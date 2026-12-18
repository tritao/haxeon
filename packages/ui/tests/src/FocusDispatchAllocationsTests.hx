import haxeon.ui.Rect;
import haxeon.ui.ResolvedLayoutItem;
import haxeon.ui.Transform2D;
import haxeon.ui.core.EventDispatcher;
import haxeon.ui.core.FocusManager;
import haxeon.ui.core.NodeId;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.UiEvent;
import std.test.Expect;

/** Event construction and listener setup precede the measured dispatch interval. */
@:access(haxeon.ui.core.EventDispatcher) class FocusDispatchCensus {
	final dispatcher:EventDispatcher;
	final target:RenderNode;
	final focused:UiEvent;
	final blurred:UiEvent;
	var deliveries = 0;

	public function new() {
		var root = new RenderNode(new NodeId(1)), wrapper = new RenderNode(new NodeId(2));
		var target = new RenderNode(new NodeId(3));
		this.target = target;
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
	}

	public function perform(count:Int):Int {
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
	var census = new FocusDispatchCensus();
	Expect.equal(census.perform(8), 48);
	var deliveries = 0;
	Expect.noAllocations("focus-dispatch", () -> deliveries = census.perform(1024));
	Expect.equal(deliveries, 6144);
}
