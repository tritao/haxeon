import compiler.CompileOptions;
import compiler.Compiler;
import compiler.backend.BackendTargets;
import platform.HostFiles;
import runtime.SystemRandom;
import std.process.Environment;

/**
 * A method with value defaults is reached through its dispatch entry, which takes them nullable. A call whose receiver's
 * class and subclasses run one method calls it directly with its arguments unboxed (IrNullableScalarFlow): no allocation
 * on wasm32 or wasm-gc, the receiver still checked, a method with an override still dispatched, and an override added by
 * a later edit dispatches again.
 */
class DispatchDefaultArgumentsMain {
	static final FIXTURE = "tests/fixtures/dispatch-default-arguments/Main.hx";

	/** The same census of nullable scalars and structs, through loops, calls, defaults and a struct's own methods. */
	static final NULLABLES = "tests/fixtures/unboxed-null-defaults/Main.hx";

	/** The census of generic and nested structs, crossing calls that are not inlined. */
	static final STRUCTS = "tests/programs/struct-generic-nested-zero-alloc.hx";

	static function main():Void {
		var source = HostFiles.readText(FIXTURE),
			nullables = HostFiles.readText(NULLABLES),
			// The programs run here have no host to print to.
			structs = HostFiles.readText(STRUCTS).replace("	println(", "	var unprinted = (");
		for (target in ["hl", "wasm32", "wasm-gc"])
			for (inlining in [false, true]) {
				check(source, target, inlining);
				check(nullables, target, inlining);
				// HashLink's own count is the program's, which `--no-inline` makes a box in (docs/design/NO_GC_ISLANDS.md).
				if (target != "hl" || inlining)
					check(structs, target, inlining);
			}
		checkIncremental(source);
		println("PASS: calls of a method with value defaults pass explicit arguments unboxed, and dispatch again once overridden");
	}

	static function compile(session:Compiler, target:String, inlining:Bool,
			source:String):compiler.ir.Ir.IrProgram {
		session.options = new CompileOptions({inlining: inlining});
		session.update("Main.hx", source);
		return session.compile("Main").ir;
	}

	static function session(target:String, inlining:Bool):Compiler {
		var made = new Compiler("stdlib");
		made.configure("dispatch-defaults-" + target + inlining, "dispatch-defaults",
			BackendTargets.defines(target));
		return made;
	}

	static function check(source:String, target:String, inlining:Bool):Void {
		var made = session(target, inlining), program = compile(made, target, inlining, source);
		compiler.ir.IrVerifier.verify(program);
		var temp = Environment.variable("TMPDIR");
		if (temp == null) temp = "out";
		var path = temp + "/dispatch-defaults-" + target + "-" + inlining + "-" + SystemRandom.next(0x7fffffff)
			+ (target == "hl" ? ".hl" : ".wasm");
		var bytes = target == "hl"
			? new compiler.backend.hl.HlBackend().compile(program, {
				target: HashLink,
				debugNames: true,
				sources: made.sourceAnchors()
			})
			.bytes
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
			if (HostFiles.exists(path)) HostFiles.deleteFile(path);
			throw error;
		}
		if (HostFiles.exists(path)) HostFiles.deleteFile(path);
	}

	/** A later edit that overrides the method a call was resolved to must make that call dispatch again. */
	static function checkIncremental(source:String):Void {
		var overridden = (source.replace("/*OVERRIDE*/",
			"class Doubled extends Counter {\n\toverride public function add(amount:Int, twice:Bool = false, scale:Float = 1.0):Int {\n"
			+ "\t\ttotal += 1000;\n\t\treturn super.add(amount, twice, scale);\n\t}\n}")).replace("/*OVERRIDE-USE*/",
			"Census.counter = new Doubled();\n\t\tif (Census.perform(1) != 1004) return 5;");
		var incremental = new Compiler("stdlib");
		for (step in [source, overridden, source]) {
			incremental.update("Main.hx", step);
			var status = GeneratedProgramRunner.exitCode(incremental.compile("Main"));
			if (status != 42) throw "after an incremental edit the program returned " + status;
		}
	}
}
