import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutFrame;
import haxeon.ui.LayoutStyle;
import haxeon.ui.component.TrackedScope;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.UiContext;
import haxeon.ui.core.View;
import haxeon.ui.host.UiApplication;
import haxeon.ui.host.UiHost;
import haxeon.ui.host.UiHostContext;
import haxeon.ui.host.UiHostOptions;
import haxeon.ui.theme.Theme;
import haxeon.ui.widgets.KeyedView;
import haxeon.ui.widgets.controls.Button;
import haxeon.ui.widgets.layout.Column;
import haxeon.ui.widgets.text.Text;
import std.memory.Collector;

/** The app: a text and a button under one kept root, as the app template builds them. */
class IdleApp implements UiApplication {
	final ui:UiContext;
	final root:View;

	public function new(host:UiHostContext) {
		var theme = Theme.light();
		ui = new UiContext(null, host.fonts, theme);
		root = new TrackedScope("app", () -> {
			var style = new LayoutStyle();
			style.width = LayoutAxis.grow();
			style.height = LayoutAxis.grow();
			style.background = theme.tokens.surface;
			new Column("root", [
				new KeyedView("label", new Text("Nothing changes here")),
				new KeyedView("button", new Button("Press", null, () -> {}))
			], style);
		});
	}

	public function context():UiContext
		return ui;

	public function submit(frame:LayoutFrame):RenderNode
		return ui.submit(root, frame);

	public function dispose():Void {}
}

/**
 * Runs the host through frames in which nothing changes (`--frames=N` presents them anyway) and fails when the median one,
 * counted from one presented frame to the next, allocates more than `BUDGET`: the whole loop, with event polling,
 * presenting and the frame callback. It runs without a capture, whose recorder allocates for itself.
 */
class HostIdleFrames {
	/** The allocations an idle loop iteration may make, until native calls stop allocating their results (ADR 0017). */
	static inline final BUDGET = 32;

	/** Frames left out at the start, while the window settles and caches fill. */
	static inline final WARM_UP = 60;

	static function main():Int {
		var counts:Array<Float> = [for (_ in 0...4096) 0.0];
		var frames = 0;
		var options = new UiHostOptions();
		options.title = "Host idle frames";
		options.width = 320;
		options.height = 160;
		options.onFrameRendered = () -> {
			if (frames < counts.length) counts[frames] = haxe.Int64.toFloat(Collector.allocations());
			frames++;
		};
		UiHost.run(host -> new IdleApp(host), options);
		var deltas = [for (i in WARM_UP + 1...frames.min(counts.length)) counts[i] - counts[i - 1]];
		if (deltas.length < 60) {
			println('host-idle: FAIL only ${frames} frames were presented; run it with --frames=N');
			return 1;
		}
		deltas.sort((a, b) -> a < b ? -1 : a > b ? 1 : 0);
		var median = deltas[deltas.length >> 1];
		println('host-idle: ${deltas.length} idle frames, allocations per frame: median $median, '
			+ 'min ${deltas[0]}, max ${deltas[deltas.length - 1]} (budget $BUDGET)');
		if (median > BUDGET) {
			println("host-idle: FAIL an idle frame allocates more than its budget");
			return 1;
		}
		println("host-idle: PASS");
		return 0;
	}
}
