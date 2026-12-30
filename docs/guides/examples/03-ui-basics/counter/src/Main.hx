import haxeon.ui.Insets;
import haxeon.ui.LayoutStyle;
import haxeon.ui.host.UiHost;
import haxeon.ui.widgets.Keyed;
import haxeon.ui.widgets.controls.Button;
import haxeon.ui.widgets.layout.Column;
import haxeon.ui.widgets.text.Text;
import std.reactive.Signal;

function main():Void {
	final count = Signal(0);
	final style = LayoutStyle {
		padding = Insets(24, 24, 24, 24),
		childGap = 12
	};
	UiHost.runView("Counter", ui -> Column([
		Keyed("value", Text('You clicked ${count.value} times')),
		Keyed("add", Button("Add one", onClick: () -> count.value++))
	], style));
}
