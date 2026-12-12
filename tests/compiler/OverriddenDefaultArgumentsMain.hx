import compiler.CompileOptions;
import compiler.Compiler;
import compiler.backend.BackendTargets;
import compiler.ir.model.Ir;
import compiler.ir.model.IrFunction;
import compiler.ir.model.IrOpcode;
import compiler.ir.passes.nullability.IrNullableScalarFlow;
import compiler.ir.passes.objects.IrInterfaceDispatch;
import sys.io.File;

/**
 * A call of an overridden method that takes or returns a nullable scalar (a value default's dispatch entry, or `Null<T>`) goes
 * through its class's entry, whose specialization takes each argument as a flag and a payload and calls each override's own
 * (IrInterfaceDispatch, IrNullableScalarFlow): explicit arguments, omitted defaults and an explicit null pass no box on HashLink,
 * wasm32 or wasm-gc, each runs the receiver's method with its own defaults, a boxed argument and a method value still work, and an
 * override added by a later edit joins the entry.
 */
class OverriddenDefaultArgumentsMain {
	static final FIXTURE = "tests/fixtures/overridden-default-arguments/Main.hx";

	/** The functions whose calls pass every nullable scalar unboxed: explicit arguments, omitted ones and explicit nulls. */
	static final UNBOXED = ["Census.perform", "Main.steps", "Main.lookups"];

	static function main():Void {
		var source = File.getContent(FIXTURE);
		for (target in ["hl", "wasm32", "wasm-gc"])
			for (inlining in [false, true]) check(source, target, inlining, false);
		// A live HashLink build keeps the method table for these calls: its entries call a foreign object's method boxed.
		check(source, "hl", true, true);
		for (live in [false, true]) checkIncremental(source, live);
		Sys.println("PASS: calls of overridden methods with value defaults pass their arguments unboxed");
	}

	/** Compiles the fixture for `target` as a plain build, as `haxeon build` does, or a `live` one, and runs it. */
	static function check(source:String, target:String, inlining:Bool, live:Bool):Void {
		var session = new Compiler("stdlib");
		session.configure("overridden-defaults-" + target + inlining, "overridden-defaults",
			BackendTargets.defines(target));
		session.options = new CompileOptions({inlining: inlining});
		session.livePatching = live;
		session.update("Main.hx", source);
		var program = session.compile("Main").ir;
		compiler.ir.verify.IrVerifier.verify(program);
		if (!live)
			checkIr(program, target + " inline=" + inlining, inlining);
		var temp = Sys.getEnv("TMPDIR");
		if (temp == null) temp = "out";
		var path = temp + "/overridden-defaults-" + target + "-" + inlining + "-" + Std.random(0x7fffffff)
			+ (target == "hl" ? ".hl" : ".wasm");
		var bytes = target == "hl"
			? new compiler.backend.hl.HlBackend().compile(program, {
				target: HashLink,
				debugNames: true,
				sources: session.sourceAnchors()
			})
			.bytes
			: new compiler.backend.wasm.WasmBackend().compile(program, {
				target: target == "wasm32" ? Wasm32 : WasmGc,
				debugNames: true,
				wasmMemoryStats: target == "wasm32",
				wasmGcAllocationCount: target == "wasm-gc",
				exports: ["Census.prepare", "Census.perform"]
			}).bytes;
		File.saveBytes(path, bytes);
		try {
			// The census loop calls overridden, abstract and interface methods and takes a nullable result: none allocates.
			var js =
				'const e=new WebAssembly.Instance(new WebAssembly.Module(require("fs").readFileSync(process.argv[1]))).exports;'
				+ 'const status=e.main();if(status!==42)throw Error("semantics: "+status);'
				+ 'const c=e.__allocation_count||e["haxeon.memory.allocation_count"];'
				+ 'for(const n of [8,1024]){e["Census.prepare"]();const before=c(),result=e["Census.perform"](n),count=c()-before;'
				+ 'if(result!==172*n||count!==0)throw Error("n="+n+", result="+result+", allocations="+count);}';
			var child = new sys.io.Process(target == "hl" ? TestHashLink.vm() : "node", target == "hl" ? [path] : [
				"-e",
				js,
				path
			]);
			var output = child.stdout.readAll().toString(),
				error = child.stderr.readAll().toString(),
				status = child.exitCode();
			child.close();
			if (status != (target == "hl" ? 42 : 0))
				throw target + " inline=" + inlining + ": exit " + status + " " + output + " " + error;
		} catch (error:Dynamic) {
			if (sys.FileSystem.exists(path)) sys.FileSystem.deleteFile(path);
			throw error;
		}
		if (sys.FileSystem.exists(path)) sys.FileSystem.deleteFile(path);
	}

	/**
	 * The lowered program: no function of `UNBOXED` boxes a scalar into a nullable one, and without inlining each calls the split
	 * specializations of the class entries rather than a method table or the boxed entry.
	 */
	static function checkIr(program:IrProgram, label:String, inlining:Bool):Void {
		var byName = [for (fn in program.functions) fn.name => fn];
		for (name in UNBOXED) {
			var fn = byName.get(name);
			if (fn == null)
				throw '$label: no function $name';
			var body = fn.encodedBody();
			for (block in 0...body.blockCount()) {
				var row = body.firstRow(block);
				while (row >= 0) {
					var opcode = body.opcode(row);
					if (opcode == IrOpcode.ToDyn
						&& IrNullableScalarFlow.inner(body.valueType(body.output(row))) != null)
						throw '$label: $name boxes a nullable scalar:\n' + compiler.ir.text.IrText.printBody(body);
					if (!inlining) {
						var symbol = opcode == IrOpcode.Call
							|| opcode == IrOpcode.MethodCall ? body.symbol(row).name : "";
						if (opcode == IrOpcode.MethodCall && ["step", "maybe", "grow", "lookup"].indexOf(symbol) >= 0)
							throw '$label: $name calls $symbol through the method table';
						if (IrInterfaceDispatch.isEntry(symbol))
							throw '$label: $name calls the boxed entry $symbol';
					}
					row = body.nextRow(row);
				}
			}
		}
		if (!inlining) {
			var entry = IrInterfaceDispatch.classEntryName("Base", "step");
			if (!Lambda.exists(program.functions,
				fn -> StringTools.endsWith(fn.name, IrNullableScalarFlow.SPLIT_PREFIX + entry)))
				throw '$label: no split specialization of $entry';
		}
	}

	/** An override added by a later edit joins the class entry, checked against a full compile at each step. */
	static function checkIncremental(source:String, live:Bool):Void {
		var overridden = StringTools.replace(StringTools.replace(source, "/*OVERRIDE*/",
			"class Biggest extends Deeper {\n\toverride public function maybe(value:Null<Int>):Int\n"
			+ "\t\treturn value == null ? -3 : value * 1000;\n}"),
			"/*OVERRIDE-USE*/", "Census.base = new Biggest();\n\t\tif (Census.perform(1) != 5241) return 12;");
		var incremental = new Compiler("stdlib");
		incremental.options = new CompileOptions({checkReuse: true});
		incremental.livePatching = live;
		for (step in [source, overridden, source]) {
			incremental.update("Main.hx", step);
			var status = GeneratedProgramRunner.exitCode(incremental.compile("Main"));
			if (status != 42) throw "after an incremental edit the live=" + live + " program returned " + status;
		}
	}
}
