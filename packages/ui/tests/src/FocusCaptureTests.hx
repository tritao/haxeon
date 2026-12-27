import haxeon.ui.core.EventDispatcher;
import haxeon.ui.core.FocusManager;
import haxeon.ui.core.NodeId;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.UiEvent;
import std.test.Expect;

/** Non-bubbling focus events capture through stable component ancestors and keep their original path. */
@:test function focusCapture():Void {
	var root = new RenderNode(new NodeId(1)), wrapper = new RenderNode(new NodeId(2));
	var target = new RenderNode(new NodeId(3)), seen:Array<String> = [], bubbles = 0;
	var detach = false, stop = false;
	root.add(wrapper);
	wrapper.add(target);
	for (kind in [UiEventKind.Focus, UiEventKind.Blur]) {
		root.on(kind, event -> {
			var current = event.currentTarget;
			if (!event.target.equals(target.id) || event.phase != UiEventPhase.Capture
				|| current == null || !current.equals(root.id)) {
				throw new Exception("Invalid captured focus event");
			}
			seen.push("root");
			if (detach) wrapper.detach();
		}, UiEventPhase.Capture);
		wrapper.on(kind, event -> {
			seen.push("wrapper");
			if (stop) event.stopPropagation();
		}, UiEventPhase.Capture);
		target.on(kind, event -> {
			if (event.phase != UiEventPhase.Capture)
				throw new Exception("Target capture listener ran in the wrong phase");
			seen.push("target-capture");
		}, UiEventPhase.Capture);
		target.on(kind, event -> {
			if (event.phase != UiEventPhase.Target) throw new Exception("Target listener ran outside target delivery");
			seen.push("target");
		});
		root.on(kind, _ -> bubbles++);
		wrapper.on(kind, _ -> bubbles++);
	}
	var events = new EventDispatcher(new FocusManager());
	events.setRoot(root);
	events.focusEvent(target.id, UiEventKind.Focus);
	if (seen.join(",") != "root,wrapper,target-capture,target" || bubbles != 0) return Expect.fail("check 1");
	seen.truncate(0);
	events.focusEvent(target.id, UiEventKind.Blur);
	if (seen.join(",") != "root,wrapper,target-capture,target" || bubbles != 0) return Expect.fail("check 4");
	seen.truncate(0);
	stop = true;
	events.focusEvent(target.id, UiEventKind.Focus);
	if (seen.join(",") != "root,wrapper" || bubbles != 0) return Expect.fail("check 2");
	seen.truncate(0);
	stop = false;
	detach = true;
	events.focusEvent(target.id, UiEventKind.Focus);
	if (seen.join(",") != "root,wrapper,target-capture,target" || wrapper.parent != null
		|| bubbles != 0) {
		return Expect.fail("check 3");
	}
}
