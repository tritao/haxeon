// Rejected with: E1002: Type mismatch for field "event.phase"
import haxeon.ui.core.NodeId;
import haxeon.ui.core.UiEvent;

function main():Int {
	var event = new UiEvent(UiEventKind.Click, new NodeId(1));
	event.phase = "capture";
	return 42;
}
