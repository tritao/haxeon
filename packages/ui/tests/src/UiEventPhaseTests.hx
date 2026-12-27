import haxeon.ui.core.NodeId;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.UiEvent;
import std.test.Expect;

/** Listener policy never leaks extra phases into routed or direct event delivery. */
@:test function eventPhases():Void @:privateAccess {
	var node = new RenderNode(new NodeId(1));
	var target = new RenderNode(new NodeId(2));
	var seen:Array<String> = [];
	var event = new UiEvent(UiEventKind.Click, node.id);
	if (event.phase != UiEventPhase.Target) return Expect.fail("check 1");
	node.on(UiEventKind.Click, _ -> seen.push("capture"), UiEventPhase.Capture);
	node.on(UiEventKind.Click, _ -> seen.push("target"), UiEventPhase.Target);
	node.on(UiEventKind.Click, _ -> seen.push("bubble"));
	node.onTargetBubble(UiEventKind.Click, _ -> seen.push("target-bubble"));
	event.phase = UiEventPhase.Capture;
	node.invoke(event);
	if (seen.join(",") != "capture") return Expect.fail("check 2");
	seen.truncate(0);
	event.phase = UiEventPhase.Target;
	node.invoke(event);
	if (seen.join(",") != "target,bubble,target-bubble"
		|| event.phase != UiEventPhase.Target) {
		return Expect.fail("check 3");
	}
	seen.truncate(0);
	var descendant = new UiEvent(UiEventKind.Click, target.id);
	descendant.phase = UiEventPhase.Bubble;
	node.invoke(descendant);
	if (seen.join(",") != "bubble") return Expect.fail("check 4");
	var outside = 0;
	node.onPointerDownOutside(delivery -> {
		var current = delivery.currentTarget;
		if (delivery.phase != UiEventPhase.Target || current == null || !current.equals(node.id)
			|| !delivery.target.equals(target.id)) {
			throw new Exception("Invalid outside notification delivery");
		}
		outside++;
	});
	node.invokePointerDownOutside(new UiEvent(UiEventKind.PointerDown, target.id));
	if (outside != 1 || seen.join(",") != "bubble") return Expect.fail("check 5");
}
