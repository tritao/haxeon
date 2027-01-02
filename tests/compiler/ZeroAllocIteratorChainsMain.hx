import compiler.CompileOptions;
import compiler.Compiler;
import compiler.backend.BackendTargets;
import compiler.ir.Ir;
import compiler.ir.IrBody;
import compiler.ir.IrOpcode;
import compiler.ir.IrVerifier;
import platform.HostFiles;
import runtime.SystemRandom;
import std.process.Environment;

/**
 * Verifies allocation-free iterator chains (docs/design/LANGUAGE_ROADMAP.md):
 * 1. Fused IR contains zero `IteratorNew`/`IteratorHasNext`/`IteratorNext`, zero closures, zero `NewObject`,
 *    and zero intermediate `NewArray` allocations across arrays, flat struct arrays, and ranges.
 * 2. Runtime allocation censuses report 0 allocations on HashLink, Wasm32, and Wasm GC with inlining both off and on.
 * 3. Warm-edit reuse (`checkReuse: true`) produces verified, zero-alloc IR after editing a chain predicate.
 * 4. `@:noGc` still rejects allocating lambdas and `.toArray()` inside fused chains (`E1038`).
 */
class ZeroAllocIteratorChainsMain {
	static final PROGRAM = "tests/programs/zero-alloc-iterator-chains.hx";

	static final FUSED_FUNCTIONS = [
		"Main.intArrayChain",
		"Main.structArraySum",
		"Main.structArrayFindAndFold",
		"Main.rangeChains",
		"Main.forInChains",
		"Main.forEachAndNested",
		"Main.emptyCases",
		"Census.perform"
	];

	static function main():Void {
		var censusSource = HostFiles.readText(PROGRAM);

		checkIrAndWarmEdit(censusSource);
		for (target in ["hl", "wasm32", "wasm-gc"])
			for (inlining in [false, true])
				checkTargetCensus(censusSource, target, inlining);
		checkNoGcDiagnostics();

		println("PASS: allocation-free iterator chains (IR, HL/Wasm32/Wasm-GC censuses, warm-edit reuse, @:noGc diagnostics)");
	}

	static function checkIrAndWarmEdit(source:String):Void {
		// 1. Even with IR inlining disabled, every fused function has zero iterators, closures, objects, or arrays.
		var noInline = new Compiler("stdlib");
		noInline.configure("zero-alloc-iter-ir-noinline", "zero-alloc-iter-ir-noinline", BackendTargets.defines("hl"));
		noInline.options = new CompileOptions({inlining: false});
		noInline.livePatching = false;
		noInline.developmentMetadata = false;
		noInline.update("Main.hx", source);
		var noInlineProgram = noInline.compile("Main").ir;
		IrVerifier.verify(noInlineProgram);
		for (name in FUSED_FUNCTIONS)
			assertZeroAllocIr(noInlineProgram, name);

		// 2. With inlining + warm-edit reuse (`checkReuse: true`), `Census.perform` and any retained fused
		// functions have zero allocations both before and after editing a chain predicate.
		var session = new Compiler("stdlib");
		session.configure("zero-alloc-iter-ir", "zero-alloc-iter-ir", BackendTargets.defines("hl"));
		session.options = new CompileOptions({inlining: true, checkReuse: true});
		session.livePatching = false;
		session.developmentMetadata = false;
		session.update("Main.hx", source);
		var program = session.compile("Main").ir;
		IrVerifier.verify(program);
		assertZeroAllocIr(program, "Census.perform");
		for (name in FUSED_FUNCTIONS)
			if (hasFunction(program, name))
				assertZeroAllocIr(program, name);

		// Warm edit changing a filter predicate inside a fused chain.
		var edited = source.replace("return x > minValue;", "return x >= minValue;");
		session.update("Main.hx", edited);
		var warmed = session.compile("Main").ir;
		IrVerifier.verify(warmed);
		assertZeroAllocIr(warmed, "Census.perform");
		for (name in FUSED_FUNCTIONS)
			if (hasFunction(warmed, name))
				assertZeroAllocIr(warmed, name);
	}

	static function assertZeroAllocIr(program:IrProgram, name:String):Void {
		var body = findFunction(program, name);
		for (opcode in [
			IrOpcode.IteratorNew,
			IrOpcode.IteratorHasNext,
			IrOpcode.IteratorNext,
			IrOpcode.StaticClosure,
			IrOpcode.InstanceClosure,
			IrOpcode.CallClosure,
			IrOpcode.NewObject,
			IrOpcode.NewArray
		]) {
			var found = countOpcode(body, opcode);
			if (found != 0)
				throw 'Expected 0 $opcode in fused function $name, got $found';
		}
	}

	static function checkTargetCensus(source:String, target:String, inlining:Bool):Void {
		var made = new Compiler("stdlib");
		made.configure("zero-alloc-iter-" + target + "-" + inlining, "zero-alloc-iter",
			BackendTargets.defines(target));
		made.options = new CompileOptions({inlining: inlining});
		made.update("Main.hx", source);
		var program = made.compile("Main").ir;
		IrVerifier.verify(program);

		var temp = Environment.variable("TMPDIR");
		if (temp == null)
			temp = "out";
		var path = temp + "/zero-alloc-iter-" + target + "-" + inlining + "-" + SystemRandom.next(0x7fffffff)
			+ (target == "hl" ? ".hl" : ".wasm");
		var bytes = target == "hl"
			? new compiler.backend.hl.HlBackend().compile(program, {
				target: HashLink,
				debugNames: true,
				sources: made.sourceAnchors()
			}).bytes
			: new compiler.backend.wasm.WasmBackend().compile(program, {
				target: target == "wasm32" ? Wasm32 : WasmGc,
				debugNames: true,
				wasmMemoryStats: target == "wasm32",
				wasmGcAllocationCount: target == "wasm-gc",
				exports: ["Census.prepare", "Census.perform"]
			}).bytes;
		HostFiles.writeBytes(path, bytes);
		try {
			var js =
				'const e=new WebAssembly.Instance(new WebAssembly.Module(require("fs").readFileSync(process.argv[1]))).exports;'
				+ 'const status=e.main();if(status!==42)throw Error("semantics: "+status);'
				+ 'const c=e.__allocation_count||e["haxeon.memory.allocation_count"];'
				+ 'for(const n of [8,1024]){e["Census.prepare"]();const before=c(),result=e["Census.perform"](n),count=c()-before;'
				+ 'if(result!==4*n||count!==0)throw Error("n="+n+", result="+result+", allocations="+count);}';
			var child = new TestProcess(target == "hl" ? TestHashLink.vm() : "node", target == "hl" ? [path] : [
				"-e",
				js,
				path
			]);
			var output = child.stdout.text(),
				error = child.stderr.text(),
				status = child.exitCode();
			child.close();
			if (status != (target == "hl" ? 42 : 0))
				throw target + " inline=" + inlining + ": exit " + status + " " + output + " " + error;
		} catch (error:Dynamic) {
			if (HostFiles.exists(path))
				HostFiles.deleteFile(path);
			throw error;
		}
		if (HostFiles.exists(path))
			HostFiles.deleteFile(path);
	}

	static function checkNoGcDiagnostics():Void {
		// 1. Allocating an object inside a fused lambda must still fail `@:noGc` with E1038.
		expectNoGcError("class Box { public var v:Int; public function new(v:Int) this.v = v; }\n"
			+ "@:noGc function bad(items:Array<Int>):Int return items.iterator().map(x -> new Box(x)).count();\n"
			+ "function main():Int return bad([1, 2]);",
			"allocating lambda inside fused chain");
		// 2. `.toArray()` inside `@:noGc` must fail with E1038.
		expectNoGcError("@:noGc function bad(items:Array<Int>):Array<Int> return items.iterator().filter(x -> x > 0).toArray();\n"
			+ "function main():Int return bad([1, 2]).length;",
			"toArray() inside @:noGc");
	}

	static function expectNoGcError(source:String, label:String):Void {
		var session = new Compiler("stdlib");
		session.configure("zero-alloc-iter-nogc", "zero-alloc-iter-nogc", BackendTargets.defines("hl"));
		session.update("Main.hx", source);
		try {
			session.analyze("Main", null, {requireEntry: true, auditsNoGc: true});
		} catch (error:compiler.core.Diagnostic.CompileError) {
			if (error.diagnostic.code == compiler.core.DiagnosticCode.NO_GC_ALLOCATION)
				return;
			throw 'Expected E1038 for $label, got ${error.diagnostic.format()}';
		}
		throw 'Expected E1038 for $label, but compilation succeeded';
	}

	static function hasFunction(program:IrProgram, name:String):Bool {
		for (fn in program.functions)
			if (fn.name == name)
				return true;
		return false;
	}

	static function findFunction(program:IrProgram, name:String):IrBody {
		for (fn in program.functions)
			if (fn.name == name)
				return fn.encodedBody();
		throw 'Missing function $name';
	}

	static function countOpcode(body:IrBody, opcode:IrOpcode):Int {
		var found = 0;
		for (block in 0...body.blockCount()) {
			var row = body.firstRow(block);
			while (row >= 0) {
				if (body.opcode(row) == opcode)
					found++;
				row = body.nextRow(row);
			}
		}
		return found;
	}
}
