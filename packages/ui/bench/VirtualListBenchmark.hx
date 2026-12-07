import haxeon.platform.PlatformClock;
import haxeon.ui.FontCollection;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutFrame;
import haxeon.ui.LayoutSession;
import haxeon.ui.LayoutStyle;
import haxeon.ui.core.UiContext;
import haxeon.ui.core.UiFrameMetrics;
import haxeon.ui.core.View;
import haxeon.ui.widgets.collections.ListView;
import haxeon.ui.widgets.collections.TreeView;
import haxeon.ui.widgets.collections.VirtualList;
import haxeon.ui.widgets.scroll.ScrollController;
import haxeon.ui.widgets.text.Text;
import std.process.Environment;
import std.reactive.Signal;
import std.text.Numbers;
import std.time.Instant;

/** Measures the Haxe virtual-list boundary without materializing the dataset. */
class VirtualListBenchmark {
	static inline var viewportWidth:Float = 256.0;
	static inline var viewportHeight:Float = 350.0;
	static inline var itemHeight:Float = 32.0;
	static inline var samples:Int = 32;

	static function main():Int {
		var fontPath = Environment.variable("NKUI_TEST_FONT_PATH");
		if (fontPath == null) {
			println("virtual-list: NKUI_TEST_FONT_PATH is required");
			return 2;
		}

		var fonts = FontCollection.create();
		fonts.add(fontPath);
		var valid = run(fonts, 10000) && run(fonts, 100000) && runModel(fonts, 10000) && runModel(fonts, 100000)
			&& runTree(fonts, 100000) && runSubmitComparison(fonts, 10000) && runSubmitComparison(fonts, 100000);
		fonts.dispose();
		return valid ? 0 : 1;
	}

	/** Compares rebuilding the same virtual tree with retained submission reuse. */
	static function runSubmitComparison(fonts:FontCollection, itemCount:Int):Bool {
		var frame = new LayoutFrame(viewportWidth, viewportHeight);
		var fullController = new ScrollController();
		var fullStyle = new LayoutStyle();
		fullStyle.width = LayoutAxis.fixed(viewportWidth);
		fullStyle.height = LayoutAxis.fixed(viewportHeight);
		var fullRows:Array<Int> = [];
		var fullContext = new UiContext(LayoutSession.create(), fonts);
		// A new key and a new list with a new item builder each submit, so the whole list is built again where an
		// equal root or list would be kept.
		var fullSubmissions = 0;
		function fullRoot():View
			return new KeyedRoot('submit-full:${fullSubmissions++}',
				() -> new VirtualList('submit-full-$itemCount', itemCount, itemHeight,
				index -> {
					fullRows.push(index);
					return new Text('Row $index');
				}, fullStyle, null, fullController, viewportHeight));
		fullContext.submit(fullRoot(), frame);
		var fullSeconds = 0.0;
		var fullNodes = 0;
		for (_ in 0...samples) {
			fullRows.truncate(0);
			var root = fullRoot();
			var started = PlatformClock.now();
			fullContext.submit(root, frame);
			fullSeconds += PlatformClock.now() - started;
			var metrics:Null<UiFrameMetrics> = fullContext.frameMetrics;
			if (metrics == null || metrics.reusedSubmission || metrics.nodeCount <= 0 || fullRows.length == 0)
				return false;
			fullNodes += metrics.nodeCount;
		}
		fullContext.dispose();

		var retainedController = new ScrollController();
		var retainedStyle = new LayoutStyle();
		retainedStyle.width = LayoutAxis.fixed(viewportWidth);
		retainedStyle.height = LayoutAxis.fixed(viewportHeight);
		var retainedRows:Array<Int> = [];
		var retainedContext = new UiContext(LayoutSession.create(), fonts);
		var retainedList = new VirtualList('submit-retained-$itemCount', itemCount, itemHeight,
			index -> {
				retainedRows.push(index);
				return new Text('Row $index');
			}, retainedStyle, null, retainedController, viewportHeight);
		retainedContext.submit(new KeyedRoot('submit-retained-$itemCount', () -> retainedList), frame);
		var retainedSeconds = 0.0;
		var retainedNodes = 0;
		var retainedFrames = 0;
		for (_ in 0...samples) {
			retainedRows.truncate(0);
			var started = Instant.now();
			retainedContext.submit(new KeyedRoot('submit-retained-$itemCount', () -> retainedList), frame);
			retainedSeconds += started.elapsed();
			var metrics:Null<UiFrameMetrics> = retainedContext.frameMetrics;
			if (metrics == null || !metrics.reusedSubmission || !metrics.nativeLayoutReused || metrics.nodeCount <= 0
				|| retainedRows.length != 0)
				return false;
			retainedNodes += metrics.nodeCount;
			retainedFrames++;
		}
		retainedContext.dispose();

		var fullMicros = fullSeconds * 1000000.0 / samples;
		var retainedMicros = retainedSeconds * 1000000.0 / samples;
		var speedup = retainedMicros <= 0.0 ? 0.0 : fullMicros / retainedMicros;
		println('submit_compare items=$itemCount full_us=$fullMicros retained_us=$retainedMicros '
			+ 'speedup=$speedup full_nodes=${fullNodes / samples} retained_nodes=${retainedNodes / samples} '
			+ 'retained_frames=$retainedFrames');
		return retainedFrames == samples;
	}

	static function run(fonts:FontCollection, itemCount:Int):Bool {
		var controller = new ScrollController();
		var style = new LayoutStyle();
		style.width = LayoutAxis.fixed(viewportWidth);
		style.height = LayoutAxis.fixed(viewportHeight);
		var builtRows:Array<Int> = [];
		var context = new UiContext(LayoutSession.create(), fonts);
		var list = new VirtualList('benchmark-$itemCount', itemCount, itemHeight,
			index -> {
				builtRows.push(index);
				return new Text('Row $index');
			}, style, null, controller, viewportHeight);
		var frame = new LayoutFrame(viewportWidth, viewportHeight);
		var maxExpectedRows = (viewportHeight / itemHeight).ceil().toInt() + 4;
		var firstStart = PlatformClock.now();
		context.submit(list, frame);
		var firstSeconds = PlatformClock.now() - firstStart;
		var firstRows = builtRows.length;
		var valid = firstRows > 0 && firstRows <= maxExpectedRows;
		// Settled at the far end, the first sample scrolls like the rest instead of reusing the frame.
		controller.jumpTo(0.0, controller.maxScrollY);
		context.submit(list, frame);

		var totalSeconds = 0.0;
		var totalRows = 0;
		var totalNodes = 0;
		var maxRows = 0;
		var maxNodes = 0;
		var maxScroll = controller.maxScrollY;
		for (sample in 0...samples) {
			var fraction = samples <= 1 ? 0.0 : sample / (samples - 1);
			controller.jumpTo(0.0, maxScroll * fraction);
			builtRows.truncate(0);
			var start = PlatformClock.now();
			context.submit(list, frame);
			var elapsed = PlatformClock.now() - start;
			var rowCount = builtRows.length;
			var frameMetrics = context.frameMetrics;
			var nodeCount = frameMetrics == null ? 0 : frameMetrics.nodeCount;
			if (rowCount == 0 || rowCount > maxExpectedRows || nodeCount <= 0)
				valid = false;
			if (fraction == 0.0 && (builtRows.length == 0 || builtRows[0] != 0))
				valid = false;
			if (fraction == 1.0 && (builtRows.length == 0 || builtRows[builtRows.length - 1] != itemCount - 1))
				valid = false;
			totalSeconds += elapsed;
			totalRows += rowCount;
			totalNodes += nodeCount;
			if (rowCount > maxRows)
				maxRows = rowCount;
			if (nodeCount > maxNodes)
				maxNodes = nodeCount;
		}

		var averageRows = totalRows / samples;
		var averageNodes = totalNodes / samples;
		var averageMicros = totalSeconds * 1000000.0 / samples;
		println('items=$itemCount first_rows=$firstRows ' + 'avg_rows=$averageRows max_rows=$maxRows '
			+ 'avg_nodes=$averageNodes max_nodes=$maxNodes '
			+ 'first_us=${firstSeconds * 1000000.0} avg_us=$averageMicros');

		context.dispose();
		return valid;
	}

	static function runModel(fonts:FontCollection, itemCount:Int):Bool {
		var controller = new ScrollController();
		var style = new LayoutStyle();
		style.width = LayoutAxis.fixed(viewportWidth);
		style.height = LayoutAxis.fixed(viewportHeight);
		var builtRows:Array<Int> = [];
		var model = new BenchmarkListModel(itemCount, builtRows);
		var context = new UiContext(LayoutSession.create(), fonts);
		var list = new ListView('model-list-$itemCount', model, style, controller,
			viewportHeight);
		var frame = new LayoutFrame(viewportWidth, viewportHeight);
		var firstStart = PlatformClock.now();
		context.submit(list, frame);
		var firstSeconds = PlatformClock.now() - firstStart;
		var firstRows = builtRows.length;
		var maxExpectedRows = (viewportHeight / 20.0).ceil().toInt() + 4;
		var valid = firstRows > 0 && firstRows <= maxExpectedRows && model.extentCalls > 0
			&& model.extentCalls < itemCount;
		var extentCallsBeforeUpdate = model.extentCalls;
		model.bumpExtent((itemCount / 2).toInt());
		builtRows.truncate(0);
		context.submit(list, frame);
		if (model.extentCalls != extentCallsBeforeUpdate)
			valid = false;
		controller.jumpTo(0.0, controller.maxScrollY);
		context.submit(list, frame);

		var totalSeconds = 0.0;
		var totalRows = 0;
		var totalNodes = 0;
		var maxRows = 0;
		var maxNodes = 0;
		var maxScroll = controller.maxScrollY;
		for (sample in 0...samples) {
			var fraction = samples <= 1 ? 0.0 : sample / (samples - 1);
			controller.jumpTo(0.0, maxScroll * fraction);
			builtRows.truncate(0);
			var start = PlatformClock.now();
			context.submit(list, frame);
			var elapsed = PlatformClock.now() - start;
			var rowCount = builtRows.length;
			var frameMetrics = context.frameMetrics;
			var nodeCount = frameMetrics == null ? 0 : frameMetrics.nodeCount;
			if (rowCount == 0 || rowCount > maxExpectedRows || nodeCount <= 0)
				valid = false;
			if (fraction == 0.0 && (builtRows.length == 0 || builtRows[0] != 0))
				valid = false;
			if (fraction == 1.0 && (builtRows.length == 0 || builtRows[builtRows.length - 1] != itemCount - 1))
				valid = false;
			totalSeconds += elapsed;
			totalRows += rowCount;
			totalNodes += nodeCount;
			if (rowCount > maxRows)
				maxRows = rowCount;
			if (nodeCount > maxNodes)
				maxNodes = nodeCount;
		}

		var averageRows = totalRows / samples;
		var averageNodes = totalNodes / samples;
		var averageMicros = totalSeconds * 1000000.0 / samples;
		println('model_items=$itemCount first_rows=$firstRows ' + 'avg_rows=$averageRows max_rows=$maxRows '
			+ 'avg_nodes=$averageNodes max_nodes=$maxNodes '
			+ 'extent_calls=${model.extentCalls} extent_reuses=${list.extentReuses} '
			+ 'first_us=${firstSeconds * 1000000.0} ' + 'avg_us=$averageMicros');

		context.dispose();
		return valid && model.extentCalls < itemCount;
	}

	static function runTree(fonts:FontCollection, itemCount:Int):Bool {
		var controller = new ScrollController();
		var style = new LayoutStyle();
		style.width = LayoutAxis.fixed(viewportWidth);
		style.height = LayoutAxis.fixed(viewportHeight);
		var builtKeys:Array<String> = [];
		var model = new BenchmarkTreeModel(itemCount, builtKeys);
		var context = new UiContext(LayoutSession.create(), fonts);
		var tree = new TreeView('tree-$itemCount', model, style, controller, viewportHeight);
		var frame = new LayoutFrame(viewportWidth, viewportHeight);
		var firstStart = Instant.now();
		context.submit(tree, frame);
		var firstSeconds = firstStart.elapsed();
		var firstRows = builtKeys.length;
		var maxExpectedRows = (viewportHeight / 24.0).ceil().toInt() + 4;
		var valid = firstRows > 0 && firstRows <= maxExpectedRows && model.extentCalls > 0
			&& model.extentCalls < itemCount && model.childCalls > 0 && model.childCalls < itemCount;
		controller.jumpTo(0.0, controller.maxScrollY);
		context.submit(tree, frame);

		var totalSeconds = 0.0;
		var totalRows = 0;
		var totalNodes = 0;
		var maxRows = 0;
		var maxNodes = 0;
		var maxScroll = controller.maxScrollY;
		for (sample in 0...samples) {
			var fraction = samples <= 1 ? 0.0 : sample / (samples - 1);
			controller.jumpTo(0.0, maxScroll * fraction);
			builtKeys.truncate(0);
			var start = PlatformClock.now();
			context.submit(tree, frame);
			var elapsed = PlatformClock.now() - start;
			var rowCount = builtKeys.length;
			var frameMetrics = context.frameMetrics;
			var nodeCount = frameMetrics == null ? 0 : frameMetrics.nodeCount;
			if (rowCount == 0 || rowCount > maxExpectedRows || nodeCount <= 0)
				valid = false;
			if (fraction == 0.0 && (builtKeys.length == 0 || builtKeys[0] != "root:0"))
				valid = false;
			if (fraction == 1.0
				&& (builtKeys.length == 0 || builtKeys[builtKeys.length - 1] != 'root:${itemCount - 1}'))
				valid = false;
			totalSeconds += elapsed;
			totalRows += rowCount;
			totalNodes += nodeCount;
			if (rowCount > maxRows)
				maxRows = rowCount;
			if (nodeCount > maxNodes)
				maxNodes = nodeCount;
		}

		var averageRows = totalRows / samples;
		var averageNodes = totalNodes / samples;
		var averageMicros = totalSeconds * 1000000.0 / samples;
		println('tree_items=$itemCount first_rows=$firstRows ' + 'avg_rows=$averageRows max_rows=$maxRows '
			+ 'avg_nodes=$averageNodes max_nodes=$maxNodes '
			+ 'extent_calls=${model.extentCalls} child_calls=${model.childCalls} '
			+ 'first_us=${firstSeconds * 1000000.0} avg_us=$averageMicros');

		context.dispose();
		return valid && model.extentCalls < itemCount && model.childCalls < itemCount;
	}
}

private class BenchmarkListModel implements ListViewModel {
	final itemCount:Int;
	final builtRows:Array<Int>;
	public var extentCalls:Int;
	/** Extra extent per item, tracked per item, so a change measures only that item again. */
	final extraExtents:Map<Int, Signal<Float>> = [];

	public function new(itemCount:Int, builtRows:Array<Int>) {
		this.itemCount = itemCount;
		this.builtRows = builtRows;
		extentCalls = 0;
	}

	public function count():Int
		return itemCount;

	public function keyAt(index:Int):String
		return 'benchmark-item:$index';

	public function estimatedExtent():Float
		return 24.0;

	public function extentIsUniform():Bool
		return false;

	public function extentAt(index:Int):Float {
		extentCalls++;
		return 20.0 + (index % 3) * 4.0 + extraExtent(index).value;
	}

	public function totalExtent():Null<Float>
		return null;

	public function bumpExtent(index:Int):Void {
		extraExtent(index).value = 4.0;
	}

	function extraExtent(index:Int):Signal<Float> {
		var extra = extraExtents.get(index);
		if (extra == null) {
			extra = new Signal(0.0);
			extraExtents.set(index, extra);
		}
		return extra;
	}

	public function buildItem(index:Int):View {
		builtRows.push(index);
		return new Text('Row $index');
	}

}

private class BenchmarkTreeModel implements TreeViewModel {
	final itemCount:Int;
	final builtKeys:Array<String>;
	public var extentCalls:Int;
	public var childCalls:Int;

	public function new(itemCount:Int, builtKeys:Array<String>) {
		this.itemCount = itemCount;
		this.builtKeys = builtKeys;
		extentCalls = 0;
		childCalls = 0;
	}

	public function rootCount():Int
		return itemCount;

	public function rootRange(start:Int, count:Int):Array<TreeRootMetadata> {
		var result:Array<TreeRootMetadata> = [];
		for (index in start...(start + count))
			result.push(new TreeRootMetadata('root:$index', false));
		return result;
	}

	public function rootKeyAt(index:Int):String
		return 'root:$index';

	public function childCount(parentKey:String):Int {
		childCalls++;
		return 0;
	}

	public function childKeyAt(parentKey:String, index:Int):String
		return '$parentKey:child:$index';

	public function initiallyExpanded(key:String):Bool
		return false;

	public function estimatedExtent():Float
		return 28.0;

	public function extentIsUniform():Bool
		return false;

	public function extentAt(key:String):Float {
		extentCalls++;
		var index = Numbers.parseInt(key.removePrefix("root:")).unwrap();
		return 24.0 + (index % 2) * 8.0;
	}

	public function buildItem(key:String):View {
		builtKeys.push(key);
		return new Text(key);
	}

	public function revision():Int
		return 1;
}
