import compiler.CompileOptions;
import compiler.Compiler;
import compiler.backend.BackendTargets;
import compiler.query.QueryStore.StoredQueries;
import std.bytes.Bytes;

using compiler.compilation.BackendArtifact.BackendArtifacts;

/**
 * A release Wasm GC build takes unchanged functions from the unit cache while `WasmGcHeaderElision` still drops the headers
 * nobody reads. An edit that makes a class need its class id, or every class its identity hash, changes the layout of
 * objects that unchanged functions use, and the module is still the one a fresh build makes. So is one whose edit moves the
 * ids of the string literals unchanged functions pass, which are reused all the same.
 *
 * Wasm32 packs the literals' data in linear memory, so it must reuse those functions too when an edit changes how much
 * data there is.
 */
class WasmGcReleaseUnitCacheMain {
	static inline final IDENTITY = "wasm-gc-release-unit-cache";

	static final SOURCES:Map<String, String> = [
		"Point.hx"
			=> "class Point { public var x:Float; public var y:Float; public var z:Float; public var next:Null<Point>; "
			+ "public function new(x:Float, y:Float, z:Float, next:Null<Point>) { this.x = x; this.y = y; this.z = z; "
			+ "this.next = next; } }",
		"Geometry.hx" => "class Geometry { "
			+ "public static function make(n:Int):Point { var head = new Point(0, 0, 0, null); "
			+ "for (i in 1...n) head = new Point(i, i * 2, i * 3, head); return head; } "
			+ "public static function sum(head:Point):Float { var total = 0.0; var p:Null<Point> = head; "
			+ "while (p != null) { total += p.x + p.y + p.z; p = p.next; } return total; } }",
		"Other.hx" => "class Other { public function new() {} }",
		"Probe.hx" => "class Probe { public static function probe(head:Point):Int { "
			+ "var kept:Array<Point> = []; return kept.length; } }",
		"Main.hx" => "function main():Int { var head = Geometry.make(5); "
			+ "Labels.first(1); Labels.second(1); Labels.third(1); return Math.trunc(Geometry.sum(head)) + Probe.probe(head); }",
		"Labels.hx" => "class Labels { "
			+ "public static function first(n:Int):String { return n > 0 ? 'one' : 'two'; } "
			+ "public static function second(n:Int):String { return n > 1 ? 'three' : 'one'; } "
			+ "public static function third(n:Int):String { return n > 1 ? 'two' : 'four'; } }"
	];

	static final BODY_EDIT = "class Probe { public static function probe(head:Point):Int { "
		+ "var kept:Array<Point> = []; return kept.length + 1; } }";

	/** Element storage takes a `Point` as a general reference, so its class id stays; no type is new to the module. */
	static final STORED = "class Probe { public static function probe(head:Point):Int { "
		+ "var kept:Array<Point> = [head]; return kept.length; } }";

	static final TYPE_TEST = "class Probe { public static function probe(head:Point):Int { "
		+ "var value:Dynamic = head; return value is Point ? 1 : 0; } }";

	static final IDENTITY_KEY = "class Probe { public static function probe(head:Point):Int { "
		+ "var seen = new Map<Point, Int>(); seen.set(head, 1); return seen.get(head) ?? 0; } }";

	/** A literal met before every other in `Labels`, which moves the ids the two functions after it pass. */
	static final NEW_LITERAL = "class Labels { "
		+ "public static function first(n:Int):String { return n > 0 ? 'zero' : 'two'; } "
		+ "public static function second(n:Int):String { return n > 1 ? 'three' : 'one'; } "
		+ "public static function third(n:Int):String { return n > 1 ? 'two' : 'four'; } }";

	/**
	 * `NEW_LITERAL` with a literal of the replaced one's length, so the functions after it keep their source positions, which
	 * their Wasm32 stack traces name.
	 */
	static final MOVED_LITERAL = "class Labels { "
		+ "public static function first(n:Int):String { return n > 0 ? 'nil' : 'two'; } "
		+ "public static function second(n:Int):String { return n > 1 ? 'three' : 'one'; } "
		+ "public static function third(n:Int):String { return n > 1 ? 'two' : 'four'; } }";

	/** A longer literal in the last function, so the packed data and the arena strings are made in are larger. */
	static final LONG_LITERAL = "class Labels { "
		+ "public static function first(n:Int):String { return n > 0 ? 'one' : 'two'; } "
		+ "public static function second(n:Int):String { return n > 1 ? 'three' : 'one'; } "
		+ "public static function third(n:Int):String { return n > 1 ? 'two' : 'a literal long enough to move what "
		+ "follows the literals'; } }";

	/** How `Point`'s struct type starts: nothing, the class id, or the class id and identity hash before its fields. */
	static final HEADERLESS = 0;

	static final CLASS_ID = 1;
	static final FULL_HEADER = 2;

	static function main():Void {
		var cold = makeCompiler();
		var coldResult = build(cold, SOURCES);
		expectHeader(coldResult.bytes, HEADERLESS, "base");
		var store = cold.state.queries.save(IDENTITY, true).bytes();

		var edited = check(store, "body edit", BODY_EDIT, HEADERLESS, true);
		// `make` and `sum` are unchanged and reused, and lose the class id they were not the reason to keep.
		var stored = check(edited, "array store", STORED, CLASS_ID, true);
		check(stored, "array store dropped", BODY_EDIT, HEADERLESS, true);
		// A first type test or identity key adds types and ids to the module, which every unit is fingerprinted with.
		var tested = check(stored, "type test", TYPE_TEST, CLASS_ID, false);
		var hashed = check(tested, "identity key", IDENTITY_KEY, FULL_HEADER, false);
		check(hashed, "headers dropped again", BODY_EDIT, HEADERLESS, false);
		var relabelled = SOURCES.copy();
		relabelled.set("Labels.hx", NEW_LITERAL);
		var moved = compare(store, "literal ids moved", relabelled, HEADERLESS, true);
		// The units written for the moved ids, and those still written for the old ones, both serve the sources as they were.
		compare(moved, "literal ids moved back", SOURCES, HEADERLESS, true);
		checkLinear();
		println("WasmGcReleaseUnitCacheMain: OK");
	}

	static function checkLinear():Void {
		var cold = makeCompiler("wasm32");
		build(cold, SOURCES);
		var store = cold.state.queries.save(IDENTITY, true).bytes();
		var baseline = warmLinear(store, "wasm32 unchanged literals", SOURCES);
		for (edit in [
			{label: "wasm32 literal ids moved", labels: MOVED_LITERAL},
			{label: "wasm32 literal data grown", labels: LONG_LITERAL}
		]) {
			var sources = SOURCES.copy();
			sources.set("Labels.hx", edit.labels);
			var edited = warmLinear(store, edit.label, sources);
			// Only the edited function is lowered again.
			expect(edited.reused >= baseline.reused - 2,
				'${edit.label}: reused ${edited.reused} units of ${baseline.reused}');
			warmLinear(edited.store, '${edit.label} back', SOURCES);
		}
	}

	static function warmLinear(store:Bytes, label:String, sources:Map<String, String>):{store:Bytes, reused:Int} {
		var fresh = build(makeCompiler("wasm32"), sources);
		var warm = makeCompiler("wasm32", [store]);
		expect(warm.storeLoaded, '$label: the store failed to load');
		var result = build(warm, sources);
		expect(result.reused > 0, '$label: the warm build reused no units');
		expect(result.bytes.compare(fresh.bytes) == 0,
			'$label: warm output differs from a fresh build (${result.bytes.length} and ${fresh.bytes.length} bytes)');
		var checked = makeCompiler("wasm32", [store]);
		checked.options = new CompileOptions({checkReuse: true});
		expect(build(checked, sources).bytes.compare(fresh.bytes) == 0, '$label: --check-reuse output differs');
		println('$label: reused ${result.reused} units');
		return {store: warm.state.queries.save(IDENTITY, true).bytes(), reused: result.reused};
	}

	/** Builds `SOURCES` with `probe` from `store` and afresh, and returns the store after the warm build. */
	static function check(store:Bytes, label:String, probe:String, header:Int, reuses:Bool):Bytes {
		var sources = SOURCES.copy();
		sources.set("Probe.hx", probe);
		return compare(store, label, sources, header, reuses);
	}

	static function compare(store:Bytes, label:String, sources:Map<String, String>, header:Int, reuses:Bool):Bytes {
		var fresh = build(makeCompiler(), sources);
		var warm = makeCompiler("wasm-gc", [store]);
		expect(warm.storeLoaded, '$label: the store failed to load');
		var result = build(warm, sources);
		expect(!reuses || result.reused > 0, '$label: the warm build reused no units');
		expect(result.bytes.compare(fresh.bytes) == 0,
			'$label: warm output differs from a fresh build (${result.bytes.length} and ${fresh.bytes.length} bytes)');
		expectHeader(result.bytes, header, label);
		var checked = makeCompiler("wasm-gc", [store]);
		checked.options = new CompileOptions({checkReuse: true});
		expect(build(checked, sources).bytes.compare(fresh.bytes) == 0, '$label: --check-reuse output differs');
		println('$label: reused ${result.reused} units');
		return warm.state.queries.save(IDENTITY, true).bytes();
	}

	static function build(compiler:Compiler, sources:Map<String, String>):{bytes:Bytes, reused:Int} {
		var keys = [for (key in sources.keys()) key];
		std.Comparison.sort(keys);
		for (key in keys)
			compiler.update(key, sources.get(key) ?? "");
		var result = compiler.compile("Main");
		return {bytes: result.artifact.wasm().bytes, reused: result.metrics.linkedFunctions};
	}

	static function makeCompiler(target = "wasm-gc", ?segments:Array<Bytes>):Compiler {
		var stored = segments == null ? null : new StoredQueries(IDENTITY, segments);
		var result = new Compiler("stdlib", null, null, stored);
		result.livePatching = false;
		result.developmentMetadata = false;
		result.configure(IDENTITY, IDENTITY, BackendTargets.defines(target));
		return result;
	}

	/**
	 * Finds `Point`'s struct type, its three f64 fields and `next`, by the i32 header fields before them. Each is mutable or
	 * not as the module writes it (`WasmGcTypeSealing`).
	 */
	static function expectHeader(module:Bytes, header:Int, label:String):Void {
		var found:Array<Int> = [];
		for (fields in 0...3) {
			// -1 stands for a mutability byte.
			var pattern = [0x5f, 4 + fields];
			for (_ in 0...fields) {
				pattern.push(0x7f);
				pattern.push(-1);
			}
			for (_ in 0...3) {
				pattern.push(0x7c);
				pattern.push(-1);
			}
			for (start in 0...module.length - pattern.length + 1) {
				var matches = true;
				for (index in 0...pattern.length) {
					var byte = module.get(start + index);
					if (pattern[index] < 0 ? byte > 1 : byte != pattern[index]) {
						matches = false;
						break;
					}
				}
				if (matches)
					found.push(fields);
			}
		}
		expect(found.length == 1 && found[0] == header,
			'$label: expected $header header fields on Point, found ${found.join(", ")}');
	}

	static function expect(condition:Bool, message:String):Void {
		if (!condition)
			throw "WasmGcReleaseUnitCacheMain: " + message;
	}
}
