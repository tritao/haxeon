import haxeon.platform.Runtime;
import haxeon.ui.FontCollection;
import haxeon.ui.LayoutFrame;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Component;
import haxeon.ui.core.UiContext;
import haxeon.ui.core.View;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.style.StyleType;
import haxeon.ui.widgets.KeyedView;
import haxeon.ui.widgets.layout.Column;
import haxeon.ui.widgets.layout.Row;
import haxeon.ui.widgets.text.Text;
import std.memory.Collector;
import std.reactive.Signal;
import std.test.Expect;

/** A row of a page, a component of its own: a change to its value rebuilds it and nothing else. */
class ValueRow implements Component {
	public static final Kind = new StyleType("value-row");

	final key:String;
	final label:String;
	final value:Signal<String>;

	public function new(key:String, label:String, value:Signal<String>) {
		this.key = key;
		this.label = label;
		this.value = value;
	}

	public function kind():StyleType
		return Kind;

	public function inputsEqual(previous:View):Bool
		return previous is ValueRow && (cast previous:ValueRow).value == value;

	public function body(context:BuildContext):ViewRoot
		return new Row([new KeyedView("label", new Text(label)), new KeyedView("value", new Text(value.value))])
			.build(context);
}

// Reads the collector's count and starts a NativeKit runtime; a Wasm test run has neither.
#if !wasm
/**
 * What a frame allocates. With nothing changed, nothing: an idle frame is reused whole. With one row of a page changed, at
 * most `ActiveFrameBytes`, and no more on a page four times the size: the frame rebuilds, lays out and renders what
 * changed, not the page.
 */
class FrameAllocations {
	/** What a frame that changes one row may allocate, in bytes. */
	public static inline var ActiveFrameBytes = 16384.0;
	/** How much more a frame may allocate on the larger page, in bytes: what grows with a tree's depth or a map's size. */
	public static inline var PageSizeSlackBytes = 1024.0;

	/** The census of the larger page's active frames, by type and call stack, for `haxeon heap allocations`. */
	public static inline var CensusPath = "build/frame-allocations-census.json";

	public static function idleFrames(fonts:FontCollection):Void {
		var ui = new UiContext(null, fonts), frame = new LayoutFrame(300, 80);
		ui.verifyRetentionEvery = 1;
		var source = new Signal<String>("one");
		var root:View = new KeyedRoot("idle", () -> new Text(source.value));
		ui.submit(root, frame);
		var first = ui.frameMetrics;
		if (first == null) {
			Expect.fail("a submitted frame has metrics");
			return;
		}
		var firstNumber = first.frameNumber;
		ui.submit(root, frame);
		Expect.noAllocations("idle-frame", () -> ui.submit(root, frame));
		var idle = ui.frameMetrics;
		Expect.that(idle != null && idle.reusedSubmission && !idle.nativeLayoutSubmitted && idle.nativeLayoutReused
			&& idle.frameNumber == firstNumber + 2 && idle.nodeCount == first.nodeCount,
			"an unchanged frame is reused whole");
		Expect.that(first.frameNumber == firstNumber, "metrics read earlier stay as they were");
		source.value = "two";
		ui.submit(root, frame);
		var current = ui.frameMetrics;
		Expect.that(current != null && !current.reusedSubmission, "a changed frame is not reused");
		Expect.that(first.frameNumber == firstNumber, "metrics read earlier stay as they were");
		ui.dispose();
	}

	/**
	 * Bytes a frame allocates on a page of `rows` rows when one row's value changes, averaged over every row twice. With
	 * `census`, the measured frames' allocations are recorded, and dumped by `dumpCensus`.
	 */
	public static function activeFrameBytes(fonts:FontCollection, rows:Int, census:Bool):Float {
		var ui = new UiContext(null, fonts), frame = new LayoutFrame(600, 20 * rows + 40);
		var values = [for (_ in 0...rows) new Signal<String>("one")];
		var labels = [for (row in 0...rows) 'Row $row'];
		var keys = [for (row in 0...rows) 'row$row'];
		var root:View = new KeyedRoot("page", () -> new Column([for (row in 0...rows) new KeyedView(keys[row],
			new ValueRow(keys[row], labels[row], values[row]))]));
		ui.submit(root, frame);
		// Each row's value goes from "one" to "two" and back: the first pass settles every cache that sees both.
		function pass():Void {
			for (round in 0...2)
				for (row in 0...rows) {
					values[row].value = round == 0 ? "two" : "one";
					ui.submit(root, frame);
				}
		}
		pass();
		if (census)
			Collector.startCensus(1024);
		var before = Collector.allocatedBytes();
		pass();
		var allocated = Collector.allocatedBytes() - before;
		if (census)
			Collector.stopCensus();
		ui.dispose();
		return allocated.toFloat() / (2 * rows);
	}

	public static function dumpCensus():Void {
		Collector.writeCensus(CensusPath);
		Collector.resetCensus();
	}
}

/** An unchanged frame allocates nothing, and a frame changing one row stays under a budget whatever the page size. */
@:test function frameAllocations():Void {
	scoped var runtime = Runtime.start();
	var fonts = FontCollection.create();
	fonts.addDefaultFonts();
	FrameAllocations.idleFrames(fonts);
	var small = FrameAllocations.activeFrameBytes(fonts, 16, false);
	var large = FrameAllocations.activeFrameBytes(fonts, 64, true);
	fonts.dispose();
	var withinBudget = small <= FrameAllocations.ActiveFrameBytes && large <= FrameAllocations.ActiveFrameBytes;
	var flat = large <= small + FrameAllocations.PageSizeSlackBytes;
	if (withinBudget && flat) {
		Collector.resetCensus();
		return;
	}
	FrameAllocations.dumpCensus();
	var measured =
		'${Math.round(small)} bytes a frame on 16 rows, ${Math.round(large)} on 64; the census of the 64-row frames is in ${FrameAllocations.CensusPath}';
	Expect.that(withinBudget,
		'a frame that changes one row allocates more than ${FrameAllocations.ActiveFrameBytes} bytes: $measured');
	Expect.that(flat, 'a frame that changes one row allocates more on a larger page: $measured');
}
#end
