import haxeon.ui.FontCollection;
import haxeon.ui.LayoutFrame;
import haxeon.ui.core.UiContext;
import haxeon.ui.core.View;
import haxeon.ui.widgets.text.Text;
import std.process.Environment;
import std.reactive.Signal;

/** An unobserved idle frame allocates nothing; observed metrics stay independent snapshots. */
class IdleMetricsMain {
	static function main():Int {
		var fontPath = Environment.variable("NKUI_TEST_FONT_PATH");
		if (fontPath == null || Environment.arguments().length != 1) return 1;
		var fonts = FontCollection.create();
		fonts.add(fontPath);
		var ui = new UiContext(null, fonts), frame = new LayoutFrame(300, 80);
		ui.verifyRetentionEvery = 1;
		var source = new Signal<String>("one");
		function build():View return new Text(source.value);
		// Built once, as an application keeps its root: an idle submit allocates nothing.
		var root:View = new KeyedRoot("test", build);
		ui.submit(root, frame);
		var first = ui.frameMetrics;
		if (first == null) return 2;
		var firstNumber = first.frameNumber;
		ui.submit(root, frame);
		hl.Gc.censusStart(0);
		var result = ui.submit(root, frame);
		hl.Gc.censusStop();
		hl.Gc.censusDump(Environment.arguments()[0]);
		if (result.layout.text != "one") return 3;
		var idle = ui.frameMetrics;
		if (idle == null || !idle.reusedSubmission || idle.nativeLayoutSubmitted || !idle.nativeLayoutReused
			|| idle.frameNumber != firstNumber + 2 || idle.nodeCount != first.nodeCount
			|| first.frameNumber != firstNumber) return 4;
		source.value = "two";
		var changed = ui.submit(root, frame);
		var current = ui.frameMetrics;
		if (changed.layout.text != "two" || current == null || current.reusedSubmission
			|| first.frameNumber != firstNumber) return 5;
		ui.dispose();
		fonts.dispose();
		return 42;
	}
}
