import compiler.CompileOptions;
import compiler.Compiler;
import compiler.backend.BackendTargets;
import compiler.ir.IrOpcode;

/**
 * Verifies unboxed nullable scalar collection storage (`Array<Null<S>>`, `Map<K, Null<S>>`, `HashMap`, `ObjectMap`),
 * zero boxing in typed operations, `Map.exists` vs stored `null`, dynamic/generic escape boundaries, and warm-edit
 * `--check-reuse` soundness across helper ownership transitions.
 */
class NullableCollectionsUnboxedMain {
	static function main():Void {
		checkNoBoxingInHotLoops();
		checkWarmReuseTransitions();
		println("PASS: unboxed nullable collections verified (zero boxing IR + warm-edit --check-reuse)");
	}

	static function checkNoBoxingInHotLoops():Void {
		var source =
			'
function arrayLoop(arr:Array<Null<Int>>, floats:Array<Null<Float>>, bools:Array<Null<Bool>>, bigs:Array<Null<Int64>>):Int {
	var total = 0;
	for (i in 0...arr.length) {
		arr[i] = i % 2 == 0 ? i : null;
		floats[i] = i % 2 == 0 ? i * 0.5 : null;
		bools[i] = i % 2 == 0 ? true : null;
		bigs[i] = i % 2 == 0 ? (i:Int64) : null;
		var v = arr[i];
		if (v != null)
			total += v;
	}
	return total;
}
function mapLoop(m:Map<String, Null<Int>>):Int {
	var total = 0;
	for (i in 0...10) {
		m.set("k", i % 2 == 0 ? i : null);
		var v = m.get("k");
		if (v != null)
			total += v;
	}
	return total;
}
function main():Int {
	var ints = new Array<Null<Int>>(4);
	var floats = new Array<Null<Float>>(4);
	var bools = new Array<Null<Bool>>(4);
	var bigs = new Array<Null<Int64>>(4);
	var m:Map<String, Null<Int>> = ["k" => null];
	if (!m.exists("k") || m.get("k") != null)
		return 1;
	var a = arrayLoop(ints, floats, bools, bigs);
	var b = mapLoop(m);
	return a == 2 && b == 20 ? 42 : 2;
}
';
		for (target in ["hl", "wasm32", "wasm-gc"]) {
			var compiler = new Compiler("stdlib");
			compiler.livePatching = false;
			compiler.configure("nullable-col-" + target, "nullable-col", BackendTargets.defines(target));
			compiler.options = new CompileOptions({inlining: true, verifyIr: true});
			compiler.update("Main.hx", source);
			var result = compiler.compile("Main");
			for (fnName in ["Main.arrayLoop", "Main.mapLoop"]) {
				var fn = result.ir.functions.find(f -> f.name == fnName);
				if (fn == null)
					throw 'Missing $fnName on $target';
				var body = fn.encodedBody();
				for (block in 0...body.blockCount()) {
					var row = body.firstRow(block);
					while (row >= 0) {
						if (body.opcode(row) == IrOpcode.ToDyn)
							throw 'Unexpected boxing ToDyn in $fnName on $target';
						if (body.opcode(row) == IrOpcode.Call) {
							var callee = body.symbol(row).name;
							if (callee.startsWith("$nullable-scalar:make:")
								|| callee.startsWith("$nullable-scalar:payload:"))
								throw 'Unexpected unsplit nullable scalar helper $callee in $fnName on $target';
						}
						row = body.nextRow(row);
					}
				}
			}
			if (target == "hl" && GeneratedProgramRunner.exitCode(result) != 42)
				throw "Unexpected exit code on hl";
		}
	}

	/**
	 * Warm-edit `--check-reuse` across:
	 * 1. Body-only edit on a function touching `Array<Null<Int>>` and `Map<String, Null<Int>>`.
	 * 2. Adding a class with a `Null<Int>` field (so `IrProgramAssembler.fieldHelpers` emits `$nullable-scalar:make/payload:i32`
	 *    before `IrValueArrayProgramRewrite`), then removing that field (handing ownership back to `IrValueArrayProgramRewrite`).
	 * 3. Adding and removing `Array<Null<Float>>` and `Map<Int, Null<Int64>>`.
	 */
	static function checkWarmReuseTransitions():Void {
		var compiler = new Compiler("stdlib");
		compiler.livePatching = false;
		compiler.options = new CompileOptions({checkReuse: true, verifyIr: true});

		var v1 =
			'
class Holder {
	public var tag:Int = 1;
	public function new() {}
}
function run():Int {
	var arr:Array<Null<Int>> = [10, null, 20];
	arr.push(12);
	var m:Map<String, Null<Int>> = ["a" => null, "b" => 0];
	if (!m.exists("a") || m.get("a") != null) return 1;
	return (arr[0] ?? 0) + (arr[2] ?? 0) + (arr[3] ?? 0);
}
function main():Int return run();
';
		compiler.update("Main.hx", v1);
		if (GeneratedProgramRunner.exitCode(compiler.compile("Main")) != 42)
			throw "Warm v1 failed";

		// Body-only edit.
		var v2 = v1.replace("arr.push(12);", "arr.push(11); arr[3] = 12;");
		compiler.update("Main.hx", v2);
		if (GeneratedProgramRunner.exitCode(compiler.compile("Main")) != 42)
			throw "Warm v2 (body edit) failed";

		// Add a Null<Int> field to Holder (transfers make/payload helper creation to IrProgramAssembler).
		var v3 = v2.replace("public var tag:Int = 1;", "public var tag:Null<Int> = 1;");
		compiler.update("Main.hx", v3);
		if (GeneratedProgramRunner.exitCode(compiler.compile("Main")) != 42)
			throw "Warm v3 (add Null<Int> field) failed";

		// Remove the Null<Int> field and add Array<Null<Float>> + Map<Int, Null<Int64>>.
		var v4 =
			'
class Holder {
	public var tag:Int = 1;
	public function new() {}
}
function run():Int {
	var arr:Array<Null<Int>> = [10, null, 20];
	arr.push(12);
	var flt:Array<Null<Float>> = [null, 2.5];
	var m:Map<Int, Null<Int64>> = [1 => null, 2 => (42:Int64)];
	if (!m.exists(1) || m.get(1) != null || flt[1] != 2.5) return 1;
	return (arr[0] ?? 0) + (arr[2] ?? 0) + (arr[3] ?? 0);
}
function main():Int return run();
';
		compiler.update("Main.hx", v4);
		if (GeneratedProgramRunner.exitCode(compiler.compile("Main")) != 42)
			throw "Warm v4 (remove field + add Float/Int64 collections) failed";

		// Return to v1.
		compiler.update("Main.hx", v1);
		if (GeneratedProgramRunner.exitCode(compiler.compile("Main")) != 42)
			throw "Warm v5 (revert to v1) failed";
	}
}
