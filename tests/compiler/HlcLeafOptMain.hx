import compiler.CompileOptions;
import compiler.Compiler;
import compiler.backend.BackendTargets;
import compiler.backend.c.HlcFile;
import compiler.query.QueryStore.StoredQueries;

using compiler.compilation.BackendArtifacts;

/**
 * Verifies AOT C (`CFunctionLower` / `CModule`) leaf-call inlining, branch hints, `noreturn` on
 * `hl_jit_null_field_access`, precise `volatile` scoping in `try`/`catch` functions, and `CUnitCache`
 * `--check-reuse` soundness. The runtime primitives it checks (`__string_starts_with`, `__string_is_space`, `__int64_make`, ...)
 * are what `String`'s methods and `Int64` call, and `__string_is_space`, which the program declares itself.
 */
class HlcLeafOptMain {
	static final SOURCE =
		'
@:hlNative("haxeon_runtime", "__string_is_space")
extern function isSpace(s:String, pos:Int):Bool;

class Box {
	public var value:Int;

	public function new(value:Int) {
		this.value = value;
	}
}

interface Resizer {
	function grow(a:Array<Int>):Void;
}

class PushResizer implements Resizer {
	public function new() {}

	public function grow(a:Array<Int>):Void {
		for (i in 0...64)
			a.push(i);
	}
}

class Main {
	static function mayThrow(x:Int):Int {
		if (x < 0) throw "neg";
		return x + 1;
	}

	static function tryWithLoop(n:Int):Int {
		try {
			var sum = 0;
			var i = 0;
			while (i < n) {
				sum += i;
				i++;
			}
			return mayThrow(sum);
		} catch (e:Dynamic) {
			return -1;
		}
	}

	static function tryWithCatchPhi(n:Int):Int {
		try {
			return mayThrow(n);
		} catch (e:Dynamic) {
			var acc = 0;
			var i = 0;
			while (i < n) {
				acc += i;
				i++;
			}
			return acc;
		}
	}

	static function stringOps(a:String, b:String, i:Int):Int {
		var score = 0;
		if (a == b) score += 1;
		if (a.startsWith("hx")) score += 2;
		if (b.endsWith("on")) score += 4;
		if (isSpace(a, i)) score += 8;
		return score + a.utf8Bytes().get(i);
	}

	static function mathAndInt64(x:Float, y:Float, hi:Int, lo:Int):Int {
		var m = Math.abs(x) + Math.sqrt(y) + Math.min(x, y) + Math.max(x, y);
		var k = Math.floor(m) + Math.ceil(m) + Math.round(m) + Math.trunc(m);
		if (Math.isNaN(m) || !Math.isFinite(m)) return -1;
		var v = std.Int64.make(hi, lo);
		return k + v.low;
	}

	static function arrayOps(a:Array<Int>):Int {
		a.push(7);
		var popped = a.pop();
		a.resize(0);
		return popped ?? 0;
	}

	static function arrayReadAfterClosureResize(a:Array<Int>, grow:() -> Void):Int {
		var before = a.length;
		grow();
		return before + a.length + a[a.length - 1];
	}

	static function arrayReadAfterMethodResize(a:Array<Int>, resizer:Resizer):Int {
		var before = a.length;
		resizer.grow(a);
		return before + a.length + a[a.length - 1];
	}

	static function pureArrayLoop(a:Array<Float>):Float {
		var sum = 0.0;
		var i = 0;
		while (i < a.length) {
			sum += a[i] * a[i];
			i++;
		}
		return sum;
	}

	static function coldAllocation(x:Int):Int {
		if (x < 0) {
			var box = new Box(x);
			kept = box;
			return box.value;
		}
		return x;
	}

	static function twoAllocations(x:Int):Int {
		var first = new Box(x), second = new Box(x + 1);
		kept = first;
		kept = second;
		return first.value + second.value;
	}

	static function loopAllocation(n:Int):Int {
		var i = 0;
		while (i < n) {
			kept = new Box(i);
			i++;
		}
		return i;
	}

	static var kept:Null<Box> = null;
	static var escapedTable:Array<Float> = [];

	static function makeTable(n:Int):Array<Float> {
		var out = new Array<Float>();
		var i = 0;
		while (i < n) {
			out.push(i + 1.0);
			i++;
		}
		return out;
	}

	static function useFreshTable(n:Int, grow:() -> Void):Float {
		var table = makeTable(n);
		var sum = 0.0;
		var i = 0;
		while (i < table.length) {
			sum += table[i];
			grow();
			i++;
		}
		return sum;
	}

	static function makeEscapingTable(n:Int):Array<Float> {
		var out = new Array<Float>();
		var i = 0;
		while (i < n) {
			out.push(i + 1.0);
			i++;
		}
		escapedTable = out;
		return out;
	}

	static function useEscapingTable(n:Int, grow:() -> Void):Float {
		var table = makeEscapingTable(n);
		var sum = 0.0;
		var i = 0;
		while (i < table.length) {
			sum += table[i];
			grow();
			i++;
		}
		return sum;
	}

	static function main():Int {
		var arr = [1, 2, 3];
		var r:Resizer = new PushResizer();
		return tryWithLoop(5) + tryWithCatchPhi(3) + stringOps("haxeon", "haxeon", 0)
			+ mathAndInt64(2.5, 4.0, 0, 1) + arrayOps(arr)
			+ arrayReadAfterClosureResize(arr, () -> {
				for (i in 0...64) arr.push(i);
			})
			+ arrayReadAfterMethodResize(arr, r)
			+ pureArrayLoop([1.0, 4.0, 9.0]).toInt()
			+ useFreshTable(3, () -> {
				escapedTable.push(1.0);
			}).toInt()
			+ useEscapingTable(3, () -> {
				escapedTable.push(2.0);
			}).toInt()
			+ coldAllocation(1) + twoAllocations(2) + loopAllocation(3);
	}
}
';

	static function main():Void {
		var cold = makeCompiler();
		cold.update("Main.hx", SOURCE);
		var coldResult = cold.compile("Main");
		var files = coldResult.artifact.c().files;

		var header = requireFile(files, "hlc.h");
		expect(header.contains("#define HLC_LIKELY(x)"), "hlc.h should define HLC_LIKELY");
		expect(header.contains("void hl_jit_null_field_access( int fhash ) __attribute__((noreturn));"),
			"hlc.h should declare hl_jit_null_field_access noreturn under __GNUC__");

		var mainC = requireFile(files, "Main.c");
		var body = bodyAfterDeclarations(mainC);

		// String equality has inline fast path; other leaf string calls are completely inlined.
		// A String's bytes are UTF-8 (ADR 0012): the fast path compares the first bytes, not UTF-16 units.
		expect(body.contains("->bytes)[0] != ((const vbyte*)sr"),
			"Main.c should emit inline __string_equal fast path");
		expectNoCall(body, "hlc_native_haxeon_runtime___string_starts_with");
		expectNoCall(body, "hlc_native_haxeon_runtime___string_ends_with");
		// isSpace stays a call.
		expect(body.contains("__string_is_space("), "Main.c should call the runtime for __string_is_space");

		// Leaf math, Std.int, and Int64.make are completely inlined.
		expectNoCall(body, "hlc_native_haxeon_runtime___math_abs");
		expectNoCall(body, "hlc_native_haxeon_runtime___math_sqrt");
		expectNoCall(body, "hlc_native_haxeon_runtime___math_min");
		expectNoCall(body, "hlc_native_haxeon_runtime___math_max");
		expectNoCall(body, "hlc_native_haxeon_runtime___math_floor");
		expectNoCall(body, "hlc_native_haxeon_runtime___math_ceil");
		expectNoCall(body, "hlc_native_haxeon_runtime___math_round");
		expectNoCall(body, "hlc_native_haxeon_runtime___math_is_nan");
		expectNoCall(body, "hlc_native_haxeon_runtime___math_is_finite");
		expectNoCall(body, "hlc_native_haxeon_runtime___std_int_f64");
		expectNoCall(body, "hlc_native_haxeon_runtime___int64_make");

		// Scalar array resize/pop emit inline HLC_LIKELY fast paths.
		expect(body.contains("HLC_LIKELY("), "Main.c should emit HLC_LIKELY branch hints");

		// Precise volatile scoping: loop phis `i` and `sum` inside `tryWithLoop` are never read on catch paths, so
		// neither is volatile; a phi merged from `try` and `catch` (`tryWithCatchPhi`) remains volatile.
		var tryFn = extractFunction(mainC, "tryWithLoop");
		var volatileCount = countOccurrences(tryFn, " volatile ");
		expect(volatileCount == 0, 'tryWithLoop should have 0 volatile locals, got $volatileCount:\n$tryFn');
		var mergeFn = extractFunction(mainC, "tryWithCatchPhi");
		var mergeVolatile = countOccurrences(mergeFn, " volatile ");
		expect(mergeVolatile >= 1,
			'tryWithCatchPhi should keep catch-reachable phi volatile, got $mergeVolatile:\n$mergeFn');

		checkThreadHoisting();
		checkArrayHeaderHoisting();

		// Verify CUnitCache restart + --check-reuse produces byte-identical C.
		var store = cold.state.queries.save("hlc-leaf-opt", true).bytes();
		var restarted = makeCompiler([store]);
		restarted.options = new CompileOptions({checkReuse: true});
		restarted.update("Main.hx", SOURCE);
		var restartedResult = restarted.compile("Main");
		expect(restartedResult.metrics.linkedFunctions > 0, "restarted build should reuse cached HLC units");
		var restartedFiles = restartedResult.artifact.c().files;
		expect(files.length == restartedFiles.length, "restarted build should emit same number of C files");
		for (index in 0...files.length) {
			expect(files[index].path == restartedFiles[index].path, 'file path mismatch at $index');
			expect(files[index].content == restartedFiles[index].content,
				'file content mismatch for ${files[index].path}');
		}

		println("HlcLeafOptMain: OK");
	}

	/** Closures and interface/virtual calls must inhibit caching of parameter arrays, while pure scalar loops hoist. */
	static function checkArrayHeaderHoisting():Void {
		var compiler = makeCompiler();
		compiler.options = new CompileOptions({inlining: false});
		compiler.update("Main.hx", SOURCE);
		var mainC = requireFile(compiler.compile("Main").artifact.c().files, "Main.c");

		var closureResizeFn = extractFunction(mainC, "arrayReadAfterClosureResize");
		expect(!closureResizeFn.contains("ad0") && !closureResizeFn.contains("as0"),
			'arrayReadAfterClosureResize should not hoist array data/size across closure call:\n$closureResizeFn');
		var methodResizeFn = extractFunction(mainC, "arrayReadAfterMethodResize");
		expect(!methodResizeFn.contains("ad0") && !methodResizeFn.contains("as0"),
			'arrayReadAfterMethodResize should not hoist array data/size across interface/method call:\n$methodResizeFn');
		var pureLoopFn = extractFunction(mainC, "pureArrayLoop");
		expect(pureLoopFn.contains("ad0 = hl_aptr("),
			'pureArrayLoop should hoist array data pointer:\n$pureLoopFn');
		var freshFn = extractFunction(mainC, "useFreshTable");
		expect(freshFn.contains("ad2 = hl_aptr(") && freshFn.contains("as2 = v2->size;"),
			'useFreshTable should hoist fresh-returned array data/size across closure call:\n$freshFn');
		var escapingFn = extractFunction(mainC, "useEscapingTable");
		expect(!escapingFn.contains("ad2") && !escapingFn.contains("as2"),
			'useEscapingTable must not hoist escaping-returned array across closure call:\n$escapingFn');
	}

	/** The thread info is fetched in the prologue only when two allocations or a loop can share it. */
	static function checkThreadHoisting():Void {
		var compiler = makeCompiler();
		compiler.options = new CompileOptions({inlineAllocation: true, inlining: false});
		compiler.update("Main.hx", SOURCE);
		var mainC = requireFile(compiler.compile("Main").artifact.c().files, "Main.c");
		var hoist = "_hl_t = hl_inline_hoisted_thread()";

		var cold = extractFunction(mainC, "coldAllocation");
		expect(!cold.contains("_hl_t"), 'a single allocation outside loops should not hoist the thread info:\n$cold');
		expect(cold.contains("hlc_new_sized(") || cold.contains("hlc_new_prefix("),
			'coldAllocation should allocate inline:\n$cold');

		for (name in ["twoAllocations", "loopAllocation"]) {
			var fn = extractFunction(mainC, name);
			expect(fn.contains(hoist), '$name should hoist the thread info:\n$fn');
			expect(fn.contains("hlc_new_sized_t(_hl_t,") || fn.contains("hlc_new_prefix_t(_hl_t,"),
				'$name should pass the hoisted thread info:\n$fn');
		}
	}

	static function makeCompiler(?segments:Array<std.bytes.Bytes>):Compiler {
		var stored = segments == null ? null : new StoredQueries("hlc-leaf-opt", segments);
		var result = new Compiler("stdlib", null, null, stored);
		result.livePatching = false;
		result.developmentMetadata = false;
		result.configure("hlc-leaf-opt", "hlc-leaf-opt", BackendTargets.defines("hlc"));
		return result;
	}

	static function requireFile(files:Array<HlcFile>, path:String):String {
		for (file in files)
			if (file.path == path)
				return file.content;
		throw 'HlcLeafOptMain: missing generated file $path';
	}

	static function bodyAfterDeclarations(text:String):String {
		var index = text.find("HLC_FUNCTION ");
		while (index != null) {
			var rest = text.slice(index), split = rest.splitOnce("\n");
			var line = split == null ? rest : split.before;
			if (line.contains("{"))
				return rest;
			index = text.find("HLC_FUNCTION ", text.indexAfter(index));
		}
		return text;
	}

	static function extractFunction(text:String, namePart:String):String {
		var marker = namePart + "(";
		var index = text.find(marker);
		while (index != null) {
			var lineBreak = text.findLast("\n", index);
			var lineStart = lineBreak == null ? text.startIndex() : text.indexAfter(lineBreak);
			var headerLine = text.slice(lineStart, text.find("\n", index));
			if (headerLine.contains("HLC_FUNCTION ") && headerLine.contains("{")) {
				var end = text.find("\n}\n", index);
				return end == null ? text.slice(lineStart) : text.slice(lineStart,
					text.indexAfter(text.indexAfter(text.indexAfter(end))));
			}
			index = text.find(marker, text.indexAfter(index));
		}
		throw 'HlcLeafOptMain: could not find function matching $namePart';
	}

	static function countOccurrences(text:String, needle:String):Int
		return text.split(needle).length - 1;

	static function expectNoCall(body:String, symbol:String):Void
		expect(!body.contains(symbol + "("), 'expected $symbol to be inlined, but found call in generated C');

	static function expect(condition:Bool, message:String):Void
		if (!condition)
			throw 'HlcLeafOptMain: $message';
}
