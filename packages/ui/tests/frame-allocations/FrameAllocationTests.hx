import haxeon.platform.Runtime;
import haxeon.ui.FontCollection;
import haxeon.ui.LayoutFrame;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.UiContext;
import haxeon.ui.core.View;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.widgets.KeyedView;
import haxeon.ui.widgets.layout.Column;
import haxeon.ui.widgets.layout.Row;
import haxeon.ui.widgets.text.Text;
import std.process.Environment;
import std.reactive.Signal;

/** A row of a page, a component of its own: a change to its value rebuilds it and nothing else. */
class ValueRow implements View {
	final key:String;
	final label:String;
	final value:Signal<String>;

	public function new(key:String, label:String, value:Signal<String>) {
		this.key = key;
		this.label = label;
		this.value = value;
	}

	public function scopeKey():Null<String>
		return key;

	public function inputsEqual(previous:View):Bool
		return previous is ValueRow && (cast previous:ValueRow).value == value;

	public function body(context:BuildContext):ViewRoot
		return new Row(key, [new KeyedView("label", new Text(label)), new KeyedView("value", new Text(value.value))])
			.build(context);
}

/**
 * What a frame allocates. With nothing changed, nothing: an idle frame is reused whole. With one row of a page changed, at
 * most `ActiveFrameBytes`, and no more on a page four times the size: the frame rebuilds, lays out and renders what
 * changed, not the page. `--census=PATH` writes the active frames' allocations by type and call stack to PATH, for
 * `scripts/alloc-sites.py`.
 */
class FrameAllocationTests {
	/** What a frame that changes one row may allocate, in bytes. */
	static inline var ActiveFrameBytes = 16384.0;
	/** How much more a frame may allocate on the larger page, in bytes: what grows with a tree's depth or a map's size. */
	static inline var PageSizeSlackBytes = 1024.0;

	static function check(value:Bool, message:String):Void {
		if (!value)
			throw message;
	}

	static function idleFrames(fonts:FontCollection):Void {
		var ui = new UiContext(null, fonts), frame = new LayoutFrame(300, 80);
		ui.verifyRetentionEvery = 1;
		var source = new Signal<String>("one");
		var root:View = new KeyedRoot("idle", () -> new Text(source.value));
		ui.submit(root, frame);
		var first = ui.frameMetrics;
		if (first == null)
			throw "a submitted frame has metrics";
		var firstNumber = first.frameNumber;
		ui.submit(root, frame);
		var before = hl.Gc.totalAllocated();
		ui.submit(root, frame);
		var allocated = hl.Gc.totalAllocated() - before;
		check(allocated == 0, 'an unchanged frame allocated $allocated bytes');
		var idle = ui.frameMetrics;
		if (idle == null)
			throw "a reused frame has metrics";
		check(idle.reusedSubmission && !idle.nativeLayoutSubmitted && idle.nativeLayoutReused
			&& idle.frameNumber == firstNumber + 2 && idle.nodeCount == first.nodeCount,
			"an unchanged frame is reused whole");
		check(first.frameNumber == firstNumber, "metrics read earlier stay as they were");
		source.value = "two";
		ui.submit(root, frame);
		var current = ui.frameMetrics;
		check(current != null && !current.reusedSubmission, "a changed frame is not reused");
		check(first.frameNumber == firstNumber, "metrics read earlier stay as they were");
		ui.dispose();
	}

	/** Bytes a frame allocates on a page of `rows` rows when one row's value changes, averaged over every row twice. */
	static function activeFrameBytes(fonts:FontCollection, rows:Int, census:Null<String>):Float {
		var ui = new UiContext(null, fonts), frame = new LayoutFrame(600, 20 * rows + 40);
		var values = [for (_ in 0...rows) new Signal<String>("one")];
		var labels = [for (row in 0...rows) 'Row $row'];
		var keys = [for (row in 0...rows) 'row$row'];
		var root:View = new KeyedRoot("page", () -> new Column("rows",
			[for (row in 0...rows) new KeyedView(keys[row], new ValueRow(keys[row], labels[row], values[row]))]));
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
		if (census != null)
			hl.Gc.censusStart(1024);
		var before = hl.Gc.totalAllocated();
		pass();
		var allocated = hl.Gc.totalAllocated() - before;
		if (census != null) {
			hl.Gc.censusStop();
			hl.Gc.censusDump(census);
		}
		ui.dispose();
		return allocated / (2 * rows);
	}

	public static function main():Int {
		var census:Null<String> = null;
		for (argument in Environment.arguments())
			if (argument.startsWith("--census="))
				census = argument.removePrefix("--census=");
		var runtime = Runtime.start();
		var fonts = FontCollection.create();
		fonts.addDefaultFonts();
		idleFrames(fonts);
		var small = activeFrameBytes(fonts, 16, null);
		var large = activeFrameBytes(fonts, 64, census);
		println('Frame allocations: one row changed: ${Math.round(small)} bytes a frame on 16 rows, ${Math.round(large)} on 64');
		check(small <= ActiveFrameBytes && large <= ActiveFrameBytes,
			'a frame that changes one row allocates more than $ActiveFrameBytes bytes');
		check(large <= small + PageSizeSlackBytes, "a frame that changes one row allocates more on a larger page");
		fonts.dispose();
		runtime.dispose();
		return 0;
	}
}
