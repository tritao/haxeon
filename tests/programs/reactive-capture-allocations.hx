import std.reactive.ObservableSource;
import std.reactive.ReactiveDependencySet;

class ReactiveCaptureCensus {
	static var capture:ReactiveDependencySet = new ReactiveDependencySet(true);
	static var source:ObservableSource = new ObservableSource(2);
	public static function prepare():Void {
		capture = new ReactiveDependencySet(true);
		source = new ObservableSource(2);
		capture.trackField(source, 0);
		capture.trackField(source, 1);
		capture.clearPending();
	}
	public static function perform(n:Int):Int {
		var total = 0;
		for (i in 0...n) {
			capture.trackField(source, 0);
			capture.trackField(source, 1);
			capture.trackField(source, 0);
			total += capture.pendingCount();
			capture.clearPending();
		}
		return total;
	}
}
function main():Int {
	ReactiveCaptureCensus.prepare();
	#if !wasm
	var before = std.memory.Collector.allocatedBytes();
	#end
	var total = ReactiveCaptureCensus.perform(1024);
	#if !wasm
	if (std.memory.Collector.allocatedBytes() != before) return 1;
	#end
	return total == 2048 ? 42 : 2;
}
