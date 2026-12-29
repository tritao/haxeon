import compiler.CompileOptions;
import compiler.Compiler;
import compiler.backend.BackendTargets;
import compiler.backend.c.HlcFile;
import compiler.query.QueryStore.StoredQueries;

using compiler.compilation.BackendArtifact.BackendArtifacts;

/**
 * Verifies AOT C (`CFunctionLower` / `CModule`) leaf-call inlining, branch hints, `noreturn` on
 * `hl_jit_null_field_access`, precise `volatile` scoping in `try`/`catch` functions, and `CUnitCache`
 * `--check-reuse` soundness. The runtime primitives it checks (`__string_starts_with`, `__string_is_space`, `__int64_make`, ...)
 * are what Haxe's StringTools and Int64 call, so the program builds with Haxe compatibility.
 */
class HlcLeafOptMain {
	static final SOURCE =
		'
import haxe.Int64;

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
		if (StringTools.startsWith(a, "hx")) score += 2;
		if (StringTools.endsWith(b, "on")) score += 4;
		if (StringTools.isSpace(a, i)) score += 8;
		return score + (a.charCodeAt(i) ?? 0);
	}

	static function mathAndInt64(x:Float, y:Float, hi:Int, lo:Int):Int {
		var m = Math.abs(x) + Math.sqrt(y) + Math.min(x, y) + Math.max(x, y);
		var k = Math.floor(m) + Math.ceil(m) + Math.round(m) + Std.int(m);
		if (Math.isNaN(m) || !Math.isFinite(m)) return -1;
		var v = Int64.make(hi, lo);
		return k + v.low;
	}

	static function arrayOps(a:Array<Int>):Int {
		a.push(7);
		var popped = a.pop();
		a.resize(0);
		return popped ?? 0;
	}

	static function main():Int {
		var arr = [1, 2, 3];
		return tryWithLoop(5) + tryWithCatchPhi(3) + stringOps("haxeon", "haxeon", 0)
			+ mathAndInt64(2.5, 4.0, 0, 1) + arrayOps(arr);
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
		// charCodeAt stays a call: an index counts UTF-16 units, which UTF-8 bytes give directly only for ASCII, and out of range
		// it is null, not an Int (97a6cb274 removed its inline form).
		// isSpace stays a call for the same reason: its position counts UTF-16 units, and a String no longer stores the count
		// that told an ASCII one apart (760b0b8794), so no byte can be read at that position without a scan.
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

		// Verify CUnitCache restart + --check-reuse produces byte-identical C.
		var store = cold.state.queries.save("hlc-leaf-opt", true).bytes();
		var restarted = makeCompiler([store]);
		restarted.options = new CompileOptions({checkReuse: true, compatHaxe: true});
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

		Sys.println("HlcLeafOptMain: OK");
	}

	static function makeCompiler(?segments:Array<haxe.io.Bytes>):Compiler {
		var stored = segments == null ? null : new StoredQueries("hlc-leaf-opt", segments);
		var result = new Compiler("stdlib", null, null, stored);
		result.options = new CompileOptions({compatHaxe: true});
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
