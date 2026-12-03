// Rejected with: E1002: Type mismatch for field "event.phase"
import haxeon.ui.core.UiEvent;
import haxeon.ui.core.WidgetId;

function main():Int {
	var event = new UiEvent(UiEventKind.Click, new WidgetId(1));
	event.phase = "capture";
	return 42;
}
