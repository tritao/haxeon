import haxeon.ui.Color;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutFrame;
import haxeon.ui.LayoutNode.LayoutVisualKind;
import haxeon.ui.LayoutStyle;
import haxeon.ui.component.TrackedScope;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.UiContext;
import haxeon.ui.core.View;
import haxeon.ui.core.ViewRoot;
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
import std.reactive.Signal;

/** A box whose background follows `shade` through a style binding: a change restyles it and runs no body. */
@:access(haxeon.ui.core.ViewRoot) class ShadedBox implements View {
	final shade:Signal<Float>;

	public function new(shade:Signal<Float>)
		this.shade = shade;

	public function body(context:BuildContext):ViewRoot {
		var style = new LayoutStyle();
		style.width = LayoutAxis.fixed(40.0);
		style.height = LayoutAxis.fixed(20.0);
		var node = context.createNode(context.rootId("shaded"), LayoutVisualKind.Box, style);
		context.bindStyle(node, bound -> bound.value.background = Color.rgba(shade.value, 0.3, 0.3, 1.0));
		return node;
	}
}

/**
 * The app: a text, a button and a shaded box under one kept root, as the app template builds them. From frame
 * `HostIdleFrames.CHANGING_FROM` it changes the box's shade on every frame, the smallest change a frame can show.
 */
class IdleApp implements UiApplication {
	final ui:UiContext;
	final root:View;
	final shade = new Signal(0.2);
	var submitted = 0;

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
				new KeyedView("button", new Button("Press", null, () -> {})),
				new KeyedView("shaded", new ShadedBox(shade))
			], style);
		});
	}

	public function context():UiContext
		return ui;

	public function submit(frame:LayoutFrame):RenderNode {
		if (++submitted >= HostIdleFrames.CHANGING_FROM)
			shade.value = submitted % 2 == 0 ? 0.2 : 0.8;
		return ui.submit(root, frame);
	}

	public function dispose():Void {}
}

/**
 * Runs the host through frames in which nothing changes (`--frames=N` presents them anyway), then through frames that
 * each change one style binding, and fails when the median frame of either, counted from one presented frame to the
 * next, allocates more than its budget: the whole loop, with event polling, presenting and the frame callback. It runs
 * without a capture, whose recorder allocates for itself.
 */
class HostIdleFrames {
	/** The allocations an idle loop iteration may make, until native calls stop allocating their results (ADR 0017). */
	static inline final BUDGET = 9;

	/**
	 * The allocations a frame that changes one binding may make: the cost every changing frame pays, whatever it builds,
	 * which each cut lowers.
	 */
	static inline final CHANGING_BUDGET = 25;

	/** Frames left out at the start, while the window settles and caches fill. */
	static inline final WARM_UP = 60;

	/** The frame from which the app changes its binding on every frame. */
	public static inline final CHANGING_FROM = 240;

	/** Frames left out after the change starts, while what changing frames use fills. */
	static inline final CHANGING_WARM_UP = 20;

	/** The median of `counts`' differences between neighbours from `from` to `until`, or -1 when there are too few. */
	static function medianDelta(counts:Array<Float>, from:Int, until:Int):Float {
		var deltas = [for (i in from + 1...until) counts[i] - counts[i - 1]];
		if (deltas.length < 60)
			return -1;
		deltas.sort((a, b) -> a < b ? -1 : a > b ? 1 : 0);
		return deltas[deltas.length >> 1];
	}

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
		var presented = frames.min(counts.length);
		// A frame is counted from the callback before it, so the first changing frame's count is at CHANGING_FROM.
		var idle = medianDelta(counts, WARM_UP, CHANGING_FROM - 1),
			changing = medianDelta(counts, CHANGING_FROM + CHANGING_WARM_UP, presented);
		if (idle < 0 || changing < 0) {
			println('host-idle: FAIL only ${frames} frames were presented; run it with --frames=N');
			return 1;
		}
		println('host-idle: allocations per frame, median: idle $idle (budget $BUDGET), one binding changing $changing'
			+ ' (budget $CHANGING_BUDGET)');
		if (idle > BUDGET || changing > CHANGING_BUDGET) {
			println("host-idle: FAIL a frame allocates more than its budget");
			return 1;
		}
		println("host-idle: PASS");
		return 0;
	}
}
