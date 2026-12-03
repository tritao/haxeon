import haxeon.ui.core.EventDispatcher;
import haxeon.ui.core.FocusManager;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.WidgetId;
import std.test.Expect;

/** Replacing the root snapshots pointer IDs, then skips pointers an earlier callback cancelled. */
@:test function rootReplacementHonoursCancellation():Void {
	var dispatcher = new EventDispatcher(new FocusManager());
	var root = new RenderNode(new WidgetId(1));
	var calls:Array<Float> = [];
	var cancel = false;
	dispatcher.setHitTestProvider(function(x:Float, y:Float):Array<RenderNode> {
		if (cancel) {
			calls.push(x);
			if (x == 10.0) dispatcher.pointerCancel(7, 20.0, 20.0);
		}
		return [];
	});
	dispatcher.setRoot(root);
	dispatcher.pointerMove(10.0, 10.0, haxeon.ui.core.UiEvent.UiModifier.empty(), 3);
	dispatcher.pointerMove(20.0, 20.0, haxeon.ui.core.UiEvent.UiModifier.empty(), 7);
	cancel = true;
	dispatcher.setRoot(root);
	Expect.equal(calls.length, 1);
	Expect.equal(calls[0], 10.0);
}
