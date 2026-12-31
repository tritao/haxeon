import compiler.Compiler;
import compiler.backend.BackendTarget;
import compiler.backend.BackendTargets;
import compiler.backend.wasm.WasmBackend;
import platform.HostFiles;
import runtime.SystemRandom;
import std.process.Environment;

/**
 * A release Wasm build returns `Null<Int>`, `Null<Float>` and `Null<Bool>` as two values, also from the clone made for a call
 * that passes a fresh object (`IrFreshArgumentClones`), so calls whose results are only tested and read allocate nothing.
 * Each probe builds its own objects and runs its calls in a loop, so it allocates the same whatever the count.
 */
class WasmNullableReturnAbiMain {
	static final SOURCE = "class Box { public var hits:Int; public var base:Int; "
		+ "public function new(base:Int) { this.base = base; this.hits = 0; } " // Null, zero, and another value of each scalar: a flag apart from the payload.
		+ "public function int(k:Int):Null<Int> { if (k % 3 == 0) return null; hits = hits + 1; return k % 3 == 1 ? 0 : base + k; } "
		+ "public function float(k:Int):Null<Float> { if (k % 3 == 0) return null; hits = hits + 1; return k % 3 == 1 ? -0.0 : 1.5 * k; } "
		+ "public function bool(k:Int):Null<Bool> { if (k % 3 == 0) return null; hits = hits + 1; return k % 3 != 1; } "
		+ "public function down(k:Int):Null<Int> { if (k == 0) return null; if (k == 1) return base; return down(k - 2); } "
		+ "public function fail(k:Int):Null<Int> { if (k == 5) throw 'five'; return k == 0 ? null : base; } } " // A struct receiver that writes itself: the clone for the fresh argument must still hand the write back.
		+ "struct Tally { public var count:Int; public function new(count:Int) { this.count = count; } "
		+ "public function add(box:Box, k:Int):Null<Int> { if (k <= 0) { count = count + 1; return null; } "
		+ "if (k % 2 == 0) return add(box, k - 1); count = count + 1; return box.base + k; } } "
		+ "class Probe { "
		+ "static function check(ok:Bool, step:Int):Void { if (!ok) throw 'check ' + step; } "
		+ "@:expose public static function ints(n:Int):Int { var box = new Box(10); var sum = 0; var nulls = 0; "
		+ "for (k in 0...n) { var v = box.int(k); if (v == null) nulls = nulls + 1; else sum = sum + v; } "
		+ "return sum + nulls * 1000 + box.hits * 100000; } "
		+ "@:expose public static function floats(n:Int):Int { var box = new Box(10); var sum = 0.0; var nulls = 0; var negative = 0; "
		+ "for (k in 0...n) { var v = box.float(k); if (v == null) nulls = nulls + 1; "
		+ "else if (v == 0.0) { if (1.0 / v < 0.0) negative = negative + 1; } else sum = sum + v; } "
		+ "return Math.trunc(sum) + nulls * 1000 + negative * 100000; } "
		+ "@:expose public static function bools(n:Int):Int { var box = new Box(10); var yes = 0; var no = 0; var nulls = 0; "
		+ "for (k in 0...n) { var v = box.bool(k); if (v == null) nulls = nulls + 1; else if (v) yes = yes + 1; else no = no + 1; } "
		+ "return yes + no * 1000 + nulls * 100000; } "
		+ "@:expose public static function recursive(n:Int):Int { var box = new Box(7); var sum = 0; "
		+ "for (k in 0...n) { var v = box.down(k % 8); if (v != null) sum = sum + v; } return sum; } "
		+ "@:expose public static function structs(n:Int):Int { var box = new Box(1); var tally = new Tally(0); var sum = 0; "
		+ "for (k in 0...n) { var v = tally.add(box, k); if (v != null) sum = sum + v; } return sum * 1000 + tally.count; } " // Boundaries that need the box: a closure, a Dynamic, a nullable field and a throw.
		+ "static function escapes():Void { var box = new Box(10); "
		+ "var f:Int -> Null<Int> = box.int; check(f(0) == null, 1); check(f(1) == 0, 2); check(f(2) == 12, 3); "
		+ "var zero:Dynamic = box.int(1); var none:Dynamic = box.int(0); check(zero != null && none == null, 4); "
		+ "var minus:Dynamic = box.float(1); var no:Dynamic = box.bool(1); check(minus != null && no != null && no == false, 5); "
		+ "var kept:Array<Null<Int>> = [box.int(0), box.int(1), box.int(2)]; check(kept[0] == null && kept[1] == 0 && kept[2] == 12, 6); "
		+ "check(box.fail(0) == null && box.fail(1) == 10, 7); "
		+ "var caught = false; try { box.fail(5); } catch (e:Dynamic) { caught = true; } check(caught, 8); } " // The host's export keeps the boxed result: null, and a zero that is not null.
		+ "@:expose public static function maybe(k:Int):Null<Int> { var box = new Box(10); return box.int(k); } "
		+ "public static function run():Int { escapes(); check(ints(9) == 603045, 10); check(floats(9) == 303022, 11); "
		+ "check(bools(9) == 303003, 12); check(recursive(16) == 56, 13); check(structs(6) == 18006, 14); return 42; } } "
		+ "function main():Int return Probe.run();";

	static function main():Void {
		for (target in [Wasm32, WasmGc])
			check(target);
		println("WasmNullableReturnAbiMain: OK");
	}

	static function check(target:BackendTarget):Void {
		var name = target == WasmGc ? "wasm-gc" : "wasm32",
			compiler = new Compiler("stdlib");
		compiler.livePatching = false;
		compiler.developmentMetadata = false;
		compiler.configure("nullable-return-abi", "nullable-return-abi", BackendTargets.defines(name));
		compiler.update("Main.hx", SOURCE);
		var built = compiler.compile("Main"),
			bytes = new WasmBackend().compile(built.ir, {
				target: target,
				debugNames: false,
				developmentMetadata: false,
				wasmGcAllocationCount: target == WasmGc,
				wasmMemoryStats: target == Wasm32
			}).bytes;
		var root = Environment.variable("TMPDIR");
		if (root == null || root == "")
			root = "/tmp";
		var path = root + "/nullable-return-abi-" + SystemRandom.next(0x7fffffff) + ".wasm";
		HostFiles.writeBytes(path, bytes);
		var js =
			'const fs=require("fs");require("vm").runInThisContext(fs.readFileSync("stdlib/runtime/wasm/haxeon-host.js","utf8"));'
			+ '(async()=>{const module=new WebAssembly.Module(fs.readFileSync(process.argv[1]));'
			+ 'const e=(await HaxeonWasmHost.instantiate(module,{print:console.log})).exports;'
			+ 'const count=e.__allocation_count||e["haxeon.memory.allocation_count"];'
			+ 'try{if(e.main()!==42)throw Error("result");}catch(x){throw Error(HaxeonWasmHost.uncaughtText(e,x)??x.stack);}'
			+ 'const maybe=e["Probe.maybe"];if(maybe(0)||!maybe(1)||!maybe(2))throw Error("exported nullable result");'
			+ 'for(const probe of ["ints","floats","bools","recursive","structs"]){const f=e["Probe."+probe];'
			+ 'const made=n=>{const before=Number(count());f(n);return Number(count())-before;};'
			+ 'const few=made(8),many=made(1024);'
			+ 'if(few!==many)throw Error(probe+" allocated "+few+" for 8 calls and "+many+" for 1024");}'
			+ '})().catch(x=>{console.error(x.message);process.exitCode=1;});';
		var child = new TestProcess("node", ["-e", js, path]);
		var error = child.stderr.text(), code = child.exitCode();
		child.close();
		HostFiles.deleteFile(path);
		if (code != 0)
			throw 'WasmNullableReturnAbiMain: $name failed with $code: $error';
		println('PASS: $name nullable scalar returns allocate nothing per call');
	}
}
