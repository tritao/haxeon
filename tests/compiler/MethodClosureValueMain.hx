import compiler.core.Symbol.SymbolTable;
import platform.HostFiles;
import platform.ProcessStatus;
import std.process.Environment;
using compiler.compilation.BackendArtifacts;
import compiler.CompileOptions;
import compiler.Compiler;
import compiler.backend.BackendTargets;
import compiler.backend.wasm.WasmBackend;

class MethodClosureValueMain {
	static function checkMismatchedOverride(program:compiler.ir.Ir.IrProgram):Void {
		var keyId = compiler.core.Symbol.SymbolTable.intern(compiler.ir.IrTypeIdentity
			.text(compiler.ir.Ir.IrType.Function([compiler.ir.Ir.IrType.Obj(SymbolTable.intern("CallbackRecord"))],
			compiler.ir.Ir.IrType.I32)));
		var before = new compiler.backend.wasm.runtime.WasmScalarAbi(program, [], true);
		if (!before.scalarClosures.exists(keyId))
			throw "Typed callback argument was not scalar";
		var altered = new compiler.ir.Ir.IrProgram(program.entryPoint);
		altered.objects = program.objects;
		altered.interfaces = program.interfaces;
		altered.enums = program.enums;
		altered.natives = program.natives;
		altered.cNatives = program.cNatives;
		altered.staticFields = program.staticFields;
		var changed = false;
		altered.functions = [for (fn in program.functions) {
			if (fn.name == "OverridingRelay.records") {
				// The override takes its callback as `Dynamic -> Int`, which the base method's callers do not pass.
				var body = compiler.ir.IrBodyEdit.acquireBody(fn.encodedBody(), null, false, true);
				body.setValueType(body.argument(1),
					body.typeId(compiler.ir.Ir.IrType.Function([compiler.ir.Ir.IrType.Dyn],
					compiler.ir.Ir.IrType.I32)));
				changed = true;
				compiler.ir.IrFunction.ofOwnedBody(body);
			} else fn;
		}];
		if (!changed)
			throw "Missing override fixture";
		if (new compiler.backend.wasm.runtime.WasmScalarAbi(altered, [], true).scalarClosures.exists(keyId))
			throw "An incompatible override admitted a scalar callback";
	}

	static function main() {
		for (target in ["hl", "wasm32", "wasm-gc"])
			for (inlining in [false, true]) {
				var c = new Compiler("stdlib");
				c.configure("method-" + target + inlining, "method",
					BackendTargets.defines(target));
				c.options = new CompileOptions({inlining: inlining});
				// A plain build: a live one reflects whenever `Reflect` is loaded, as it is in every program with a stdlib, and boxes.
				c.livePatching = false;
				c.update("Main.hx", HostFiles.readText("tests/programs/closure-method-value-arguments.hx"));
				var result = c.compile("Main");
				if (target == "wasm32" && !inlining)
					checkMismatchedOverride(result.ir);
				for (e in result.ir.enums)
					if (e.name == "CallbackValue" && e.inlineStorage == null)
						throw "Enum callback unexpectedly boxed";
				var temp = Environment.variable("TMPDIR");
				if (temp == null)
					temp = "out";
				var path = temp + "/method-" + target + inlining + (target == "hl" ? ".hl" : ".wasm");
				var bytes = target == "hl"
					? result.artifact.hashLink().hashLinkBytes().toBytes()
					: new WasmBackend().compile(result.ir, {
						target: target == "wasm32" ? Wasm32 : WasmGc,
						debugNames: true,
						wasmMemoryStats: target == "wasm32",
						wasmGcAllocationCount: target == "wasm-gc"
					}).bytes;
				HostFiles.writeBytes(path, bytes);
				var js =
					'const e=new WebAssembly.Instance(new WebAssembly.Module(require("fs").readFileSync(process.argv[1]))).exports;if(e.main()!==42)throw Error("result");const c=e.__allocation_count||e["haxeon.memory.allocation_count"];for(const name of ["enums","records","concrete"])for(const n of [8,1024]){const before=c();if(e["CallbackMethodCensus."+name](n)!==84*n)throw Error(name);if(c()!==before)throw Error(name+" allocated "+(c()-before));}';
				var status = ProcessStatus.run(target == "hl" ? TestHashLink.vm() : "node", target == "hl" ? [path] : [
					"-e",
					js,
					path
				]);
				if (status != (target == "hl" ? 42 : 0))
					throw target + " inline=" + inlining + " failed " + status;
				HostFiles.deleteFile(path);
				println("PASS " + target + " inline=" + inlining);
			}
	}
}
