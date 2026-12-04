import haxeon.ui.FontCollection;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutFrame;
import haxeon.ui.LayoutStyle;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.UiContext;
import haxeon.ui.core.UiFrameMetrics;
import haxeon.ui.core.View;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.widgets.Keyed;
import haxeon.ui.widgets.controls.Button;
import haxeon.ui.widgets.layout.Column;
import haxeon.ui.widgets.text.Text;
import std.text.Numbers;

/**
 * What building one node costs, in bytes and time, for a bare node and for whole Text and Button widgets. Each frame
 * describes a column of new widgets under new keys, so every one is built afresh: the fixed cost each rebuilt node pays,
 * which is what a tree that rebuilds many nodes (an application switching a panel) spends most of its build on.
 * The time is the build and style phases'; the bytes are the whole submit's (layout and paint included), counted where
 * the runtime has an allocation counter (HashLink) and 0 elsewhere.
 */
class NodeCostBenchmark {
	static inline var widgets:Int = 400;
	static inline var warmFrames:Int = 20;
	static inline var frames:Int = 60;

	static function main():Int {
		var fonts = FontCollection.create();
		fonts.addDefaultFonts();
		println("kind      bytes/node   ns/node   (" + widgets + " per frame, " + frames + " frames)");
		measure(fonts, "node", index -> new Square(index));
		measure(fonts, "text", index -> new Text("Row " + index));
		measure(fonts, "button", index -> new Button("Action " + index, null, () -> {}));
		fonts.dispose();
		return 0;
	}

	static inline function allocatedBytes():Float {
		#if wasm
		return 0.0;
		#else
		return std.memory.Collector.allocatedBytes().toFloat();
		#end
	}

	static function measure(fonts:FontCollection, kind:String, make:Int->View):Void {
		var context = new UiContext(null, fonts), frame = new LayoutFrame(800, 600), bytes = 0.0, seconds = 0.0;
		context.measureFrameTimings = true;
		for (round in 0...(warmFrames + frames)) {
			var children = [for (index in 0...widgets) new Keyed('$round:$index', make(index))];
			var before = allocatedBytes();
			context.submit(new Column(children), frame);
			var after = allocatedBytes();
			var metrics:Null<UiFrameMetrics> = context.frameMetrics;
			if (metrics == null) throw "No frame metrics";
			if (round < warmFrames) continue;
			bytes += after - before;
			seconds += metrics.viewSeconds + metrics.treeAndStyleSeconds;
		}
		context.dispose();
		var built = widgets * frames;
		println(StringTools.rpad(kind, " ", 10) + StringTools.lpad(Numbers.fixed(bytes / built, 0), " ", 11)
			+ StringTools.lpad(Numbers.fixed(seconds * 1e9 / built, 0), " ", 10));
	}
}

/** One bare node of fixed size: what every widget's root costs before its own work. */
private class Square implements View {
	final index:Int;

	public function new(index:Int)
		this.index = index;

	public function build(context:BuildContext):ViewRoot {
		var style = new LayoutStyle();
		style.width = LayoutAxis.fixed(4);
		style.height = LayoutAxis.fixed(4);
		return context.createNode(context.rootId("square"), haxeon.ui.core.RenderNode.LayoutVisualKind.Box, style);
	}
}
