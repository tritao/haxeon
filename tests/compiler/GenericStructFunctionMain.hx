using compiler.compilation.BackendArtifact.BackendArtifacts;
import compiler.CompileOptions;
import compiler.Compiler;
import compiler.Frontend;
import compiler.backend.BackendTargets;
import compiler.backend.wasm.WasmBackend;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir;
import platform.HostFiles;
import platform.ProcessStatus;
import runtime.SystemRandom;
import std.fs.Files;

/** Managed values need their own generic ABI while ordinary references continue to share one. */
class GenericStructFunctionMain {
	static function main():Void {
		var source = HostFiles.readText("tests/programs/generic-struct-functions.hx");
		var program = Frontend.compile(source);
		var point = false, other = false, reference = false, constrained = false;
		for (fn in program.functions) {
			// A layout's reflection helpers (`__reflect_set_field.ManagedPoint`, IrObjectReflection) take and give fields as
			// Dynamic by design: no generic call goes through them.
			if (!fn.name.startsWith("__reflect_")
				&& IrRows.has(fn, compiler.ir.IrOpcode.ToDyn, (body, row) -> {
					var type = body.valueType(body.operand(row, 0));
					runtime.EnumOf.enumEq(type, Obj(SymbolTable.intern("ManagedPoint")))
						|| runtime.EnumOf.enumEq(type, Obj(SymbolTable.intern("ManagedOther")));
				}))
					throw 'a generic struct call crossed an erased Dynamic ABI in ${fn.name}';
			if (fn.name.startsWith("$generic:" + Frontend.functionName("identity") + "[layout]")) {
				if (fn.arguments.length != 1 || !runtime.EnumOf.enumEq(fn.arguments[0].type, fn.result))
					throw "generic value identity lost its concrete ABI";
				switch fn.result {
					case Obj(sym) if (sym.name() == "ManagedPoint"): point = true;
					case Obj(sym) if (sym.name() == "ManagedOther"): other = true;
					default: throw "unexpected layout-specialized identity: " + fn.name;
				}
			} else if (fn.name.startsWith("$generic:" + Frontend.functionName("identity") + "[shape]")) {
				if (!runtime.EnumOf.enumEq(fn.arguments[0].type, Dyn) || !runtime.EnumOf.enumEq(fn.result, Dyn))
					throw "ordinary reference identity should retain the shared ABI";
				reference = true;
			} else if (fn.name.startsWith("$generic:" + Frontend.functionName("measure") + "[constrained]")) {
				constrained = runtime.EnumOf.enumEq(fn.arguments[0].type, Obj(SymbolTable.intern("ManagedPoint")));
			}
		}
		if (!point || !other || !reference || !constrained)
			throw 'missing specialization: point=$point other=$other reference=$reference constrained=$constrained';
		if (new compiler.ir.inspect.IrInterpreter(program).run("Main.main") != 42)
			throw "generic struct value semantics failed";
		var incremental = new compiler.Compiler("stdlib");
		for (expected in [42, 41, 42]) {
			incremental.update("Main.hx",
				expected == 41 ? source.replace("? 42 : 1", "? 41 : 1") : source);
			if (GeneratedProgramRunner.exitCode(incremental.compile("Main")) != expected)
				throw "generic struct specialization failed after an incremental edit";
		}
		checkAllocations();
		println("PASS: generic functions retain distinct managed value representations");
	}

	/**
	 * A struct a generic function takes, and gives to a closure, allocates nothing per call. Compiled as a build compiles it,
	 * for each target, so what is measured is what a program gets. Census's statics are set by `prepare`, which `main` calls
	 * first: they have no initial value, outside null safety, which stores them as nullable. The closure is then read through a
	 * receiver check, which must leave it the scalar callable ABI on Wasm (`WasmScalarAbi.safeClosureUse`).
	 */
	static function checkAllocations():Void {
		var source = 'class Owner { public function new() {} } '
			+ 'struct Value { public var number:Int; public var owner:Owner; public function new(number:Int, owner:Owner) '
			+ '{ this.number=number; this.owner=owner; } } function identity<T>(value:T):T return value; '
			+ 'function apply<T>(value:T, operation:T->Int):Int return operation(value); '
			+ '@:nullSafety(Off) class Census { public static var owner:Owner; public static var operation:Value->Int; '
			+ 'static function number(value:Value):Int return value.number; '
			+ 'public static function prepare():Void { owner=new Owner(); operation=number; } '
			+ '@:expose public static function perform(n:Int):Int { var sum=0; for(i in 0...n) { var value=identity(new Value(i,owner)); '
			+ 'if(value.owner!=owner) return -1; sum+=apply(value,operation); } return sum; } } '
			+ 'function main():Int { Census.prepare(); if (Census.perform(8) != 28) return 1; '
			+ '#if !wasm for (count in [8, 1024]) { std.memory.Collector.startCensus(0); '
			+ 'var before = std.memory.Collector.allocatedBytes(); var result = Census.perform(count); '
			+ 'var allocated = std.memory.Collector.allocatedBytes() - before; std.memory.Collector.stopCensus(); '
			+ 'if (result != (count * (count - 1) >> 1) || allocated != 0) return 2; } #end return 42; }';
		for (target in ["hl", "wasm32", "wasm-gc"])
			for (inlining in [false, true]) {
				var compiler = new Compiler("stdlib");
				compiler.configure("generic-struct-census-" + target + inlining, "generic-struct-census",
					BackendTargets.defines(target));
				compiler.options = new CompileOptions({inlining: inlining});
				// A plain build, as `haxeon build` makes: a live one keeps reflection, which can box.
				compiler.livePatching = false;
				compiler.update("Main.hx", source);
				var compiled = compiler.compile("Main");
				var directory = Files.workingDirectory().toString() + "/out/test-tools";
				if (!HostFiles.exists(directory)) HostFiles.createDirectory(directory);
				var path = directory + "/generic-struct-census-" + target + "-" + inlining + "-"
					+ SystemRandom.next(0x7fffffff)
					+ (target == "hl" ? ".hl" : ".wasm");
				HostFiles.writeBytes(path, target == "hl"
					? compiled.artifact.hashLink().hashLinkBytes().toBytes()
					: new WasmBackend().compile(compiled.ir, {
						target: target == "wasm32" ? Wasm32 : WasmGc,
						debugNames: true,
						wasmMemoryStats: target == "wasm32",
						wasmGcAllocationCount: target == "wasm-gc"
					}).bytes);
				var script =
					'const e=new WebAssembly.Instance(new WebAssembly.Module(require("fs").readFileSync(process.argv[1]))).exports;'
					+ 'if(e.main()!==42)throw Error("result");const c=e.__allocation_count||e["haxeon.memory.allocation_count"];'
					+ 'for(const n of [8,1024]){const before=c(),result=e["Census.perform"](n),count=c()-before;'
					+ 'if(result!==n*(n-1)/2||count!==0)throw Error("n="+n+", result="+result+", allocations="+count);}';
				var status = ProcessStatus.run(target == "hl" ? TestHashLink.vm() : "node", target == "hl" ? [path] : [
					"-e",
					script,
					path
				]);
				HostFiles.deleteFile(path);
				if (status != (target == "hl" ? 42 : 0))
					throw 'Generic value allocation census failed on $target inline=$inlining ($status)';
			}
	}
}
