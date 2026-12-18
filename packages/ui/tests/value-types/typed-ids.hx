import haxeon.ui.core.Key;
import haxeon.ui.core.NodeId;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.StateStore;
import haxeon.ui.core.UiEvent;

/** Each typed ID where its fixtures pass a raw value or another ID: keys, event phases, scope and widget IDs. */
function main():Int {
	var scope = Slot.root().child(new Key("typed"));
	var event = new UiEvent(UiEventKind.Click, new NodeId(1));
	event.phase = UiEventPhase.Capture;
	var node = new RenderNode(new NodeId(2));
	node.on(UiEventKind.Click, _ -> {}, UiEventPhase.Capture);
	var store = new StateStore(), id = store.beginScope();
	var owned = store.scopeOwner(id) == null && !store.contains(new NodeId(3));
	return scope != null && event.phase == UiEventPhase.Capture && owned ? 42 : 1;
}
