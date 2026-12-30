import compiler.Compiler;
import compiler.compilation.BackendArtifact.BackendArtifacts;
import runtime.NumberText;
import runtime.ValueText;
import std.code.LoadedModule;
import std.memory.Collector;
import std.process.Environment;
import std.time.Clock;

/**
	Allocation-heavy loop with a realistic live set, run once as ordinary program code (unowned allocations) and once
	as a patchable module (every allocation is owned by the module). Prints GC pauses and allocation throughput.

	usage: hl GcOwnerBenchMain.hl [iterations] [liveNodes]
 **/
class GcOwnerBenchMain {
	// Keep in step with `moduleSource`: the same loop, compiled by the Haxe compiler instead of Haxeon.
	static function bench(iterations:Int, liveNodes:Int):Int {
		var live = new Array<Node>();
		for (i in 0...liveNodes) {
			var node = new Node(i);
			node.payload = [i, i + 1];
			live.push(node);
		}
		var sum = 0;
		for (i in 0...iterations) {
			var slot = ((i & 0x3FFFFF) * 31) % liveNodes;
			var temp = new Node(i);
			var older = live[slot];
			temp.next = older;
			sum += older.value & 1;
			if (i % 8 == 0) {
				var fresh = new Node(i);
				fresh.payload = [i, i + 1];
				live[slot] = fresh;
			}
		}
		return sum + live.length;
	}

	static final moduleSource =
		"class Node { public var next:Null<Node>; public var value:Int; public var tag:Int = 0; public var payload:Null<Array<Int>>; public function new(value:Int) { this.value = value; } }
function bench(iterations:Int, liveNodes:Int):Int {
	var live = new Array<Node>();
	for (i in 0...liveNodes) {
		var node = new Node(i);
		node.payload = [i, i + 1];
		live.push(node);
	}
	var sum = 0;
	for (i in 0...iterations) {
		var slot = ((i & 0x3FFFFF) * 31) % liveNodes;
		var temp = new Node(i);
		var older = live[slot];
		temp.next = older;
		sum += older.value & 1;
		if (i % 8 == 0) {
			var fresh = new Node(i);
			fresh.payload = [i, i + 1];
			live[slot] = fresh;
		}
	}
	return sum + live.length;
}
function iterations():Int { return ITER; }
function liveNodes():Int { return LIVE; }
@:keep function run():Int { return bench(ITER, LIVE); }
function main():Int { return 0; }";

	static function report(label:String, seconds:Float, iterations:Int, c0:Float, m0:Float, a0:Float) {
		var collections = Collector.collections().toFloat() - c0;
		var markMs = (Collector.markingSeconds() - m0) * 1000.0;
		var allocated = (Collector.allocatedBytes().toFloat() - a0) / (1024.0 * 1024.0);
		println(label
			+ ': ${Math.round(seconds * 1000)} ms, ${Math.round(iterations * 1.125 / seconds / 1e5) / 10} M allocs/s, ${Math.trunc(collections)} collections, '
			+ 'mean pause ${Math.round(markMs / Math.max(collections, 1) * 100) / 100} ms, max pause ${Math.round(Collector.longestPauseSeconds() * 100000) / 100} ms, '
			+ '${Math.round(allocated)} MB allocated');
	}

	static function main() {
		var args = Environment.arguments();
		var iterations = args.length > 0 ? NumberText.parseIntPrefix(args[0]) ?? 20000000 : 20000000;
		var liveNodes = args.length > 1 ? NumberText.parseIntPrefix(args[1]) ?? 300000 : 300000;
		var mode = args.length > 2 ? args[2] : "both";
		if (mode != "module") {
			var c0 = Collector.collections().toFloat(),
				m0 = Collector.markingSeconds(),
				a0 = Collector.allocatedBytes().toFloat();
			var t0 = Clock.unixTime();
			var result = bench(iterations, liveNodes);
			report("unowned (program code)", Clock.unixTime() - t0, iterations, c0, m0, a0);
			println('  result $result');
		}
		if (mode != "program") {
			var compiler = new Compiler("stdlib");
			compiler.update("Main.hx",
				moduleSource.replace("ITER", ValueText.of(iterations)).replace("LIVE", ValueText.of(liveNodes)));
			var compiled = compiler.compile("Main");
			var module = LoadedModule.load(BackendArtifacts.hashLink(compiled.artifact).sections.toBytes(),
				BackendArtifacts.hashLink(compiled.artifact).runtimeIdentity).unwrap();
			var run = module.requireFunctionId("Main.run");
			var c0 = Collector.collections().toFloat(),
				m0 = Collector.markingSeconds(),
				a0 = Collector.allocatedBytes().toFloat();
			var t0 = Clock.unixTime();
			var result = module.callInt(run);
			report("owned (patchable module)", Clock.unixTime() - t0, iterations, c0, m0, a0);
			println('  result $result');
			module.dispose();
		}
	}
}

class Node {
	public var next:Null<Node>;
	public var value:Int;
	public var tag:Int = 0;
	public var payload:Null<Array<Int>>;

	public function new(value:Int) {
		this.value = value;
	}
}
