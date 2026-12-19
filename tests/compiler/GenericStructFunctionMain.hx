import compiler.CompileOptions;
import compiler.Frontend;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir;
import sys.io.File;

/** Managed values need their own generic ABI while ordinary references continue to share one. */
class GenericStructFunctionMain {
	static final scalarScratch = new compiler.ir.IrPassScratch();

	static function main():Void {
		var source = File.getContent("tests/programs/generic-struct-functions.hx");
		var program = Frontend.compile(source);
		var point = false, other = false, reference = false, constrained = false;
		for (fn in program.functions) {
			// A layout's reflection helpers (`__reflect_set_field.ManagedPoint`, IrObjectReflection) take and give fields as
			// Dynamic by design: no generic call goes through them.
			if (!StringTools.startsWith(fn.name, "__reflect_")
				&& IrRows.has(fn, compiler.ir.IrOpcode.ToDyn, (body, row) -> {
					var type = body.valueType(body.operand(row, 0));
					Type.enumEq(type, Obj(SymbolTable.intern("ManagedPoint")))
						|| Type.enumEq(type, Obj(SymbolTable.intern("ManagedOther")));
				}))
					throw 'a generic struct call crossed an erased Dynamic ABI in ${fn.name}';
			if (StringTools.startsWith(fn.name, "$generic:" + Frontend.functionName("identity") + "[layout]")) {
				if (fn.arguments.length != 1 || !Type.enumEq(fn.arguments[0].type, fn.result))
					throw "generic value identity lost its concrete ABI";
				switch fn.result {
					case Obj(sym) if (sym.name() == "ManagedPoint"): point = true;
					case Obj(sym) if (sym.name() == "ManagedOther"): other = true;
					default: throw "unexpected layout-specialized identity: " + fn.name;
				}
			} else if (StringTools.startsWith(fn.name, "$generic:" + Frontend.functionName("identity") + "[shape]")) {
				if (!Type.enumEq(fn.arguments[0].type, Dyn) || !Type.enumEq(fn.result, Dyn))
					throw "ordinary reference identity should retain the shared ABI";
				reference = true;
			} else if (StringTools.startsWith(fn.name,
				"$generic:" + Frontend.functionName("measure") + "[constrained]")) {
				constrained = Type.enumEq(fn.arguments[0].type, Obj(SymbolTable.intern("ManagedPoint")));
			}
		}
		if (!point || !other || !reference || !constrained)
			throw 'missing specialization: point=$point other=$other reference=$reference constrained=$constrained';
		if (new compiler.ir.inspect.IrInterpreter(program).run("Main.main") != 42)
			throw "generic struct value semantics failed";
		var incremental = new compiler.Compiler("stdlib");
		for (expected in [42, 41, 42]) {
			incremental.update("Main.hx",
				expected == 41 ? StringTools.replace(source, "? 42 : 1", "? 41 : 1") : source);
			if (GeneratedProgramRunner.exitCode(incremental.compile("Main")) != expected)
				throw "generic struct specialization failed after an incremental edit";
		}
		checkWasmGcAllocations();
		Sys.println("PASS: generic functions retain distinct managed value representations");
	}

	static function checkWasmGcAllocations():Void {
		// Census's statics are set by `prepare`, which the host calls first: they have no initial value, outside null safety.
		var source = 'class Owner { public function new() {} } '
			+ 'struct Value { public var number:Int; public var owner:Owner; public function new(number:Int, owner:Owner) '
			+ '{ this.number=number; this.owner=owner; } } function identity<T>(value:T):T return value; '
			+ 'function apply<T>(value:T, operation:T->Int):Int return operation(value); '
			+ '@:nullSafety(Off) class Census { public static var owner:Owner; public static var operation:Value->Int; '
			+ 'static function number(value:Value):Int return value.number; '
			+ 'public static function prepare():Void { owner=new Owner(); operation=number; } '
			+ 'public static function perform(n:Int):Int { var sum=0; for(i in 0...n) { var value=identity(new Value(i,owner)); '
			+ 'if(value.owner!=owner) return -1; sum+=apply(value,operation); } return sum; } } function main():Int return 42;';
		for (inlineEnabled in [false, true]) {
			// Typed for the target it lowers to: the standard library has a form for each (`std.thread.Mutex` has no natives on Wasm).
			var program = Frontend.compile(source, "wasm-gc");
			compiler.ir.passes.arrays.IrValueArrayProgramRewrite.rewriteAll(program, 32, WasmGc);
			compiler.ir.passes.values.IrValueConstructors.rewrite(program);
			compiler.ir.passes.values.IrValuePhiScalarization.rewrite(program);
			compiler.ir.passes.scalars.IrScalarArguments.rewrite(program, true);
			compiler.ir.passes.values.IrValuePhiScalarization.rewrite(program);
			var objects = compiler.ir.IrObjectTable.of([for (object in program.objects) object.name => object]);
			program.functions =
				[for (fn in program.functions) compiler.ir.passes.scalars.IrScalarReplacement.rewriteBody(fn, objects,
				scalarScratch,
				false, true)];
			compiler.ir.passes.nullability.IrNullableScalarFlow.rewrite(program);
			compiler.ir.passes.IrInliner.run(program,
				compiler.ir.pipeline.TargetProfile.wasm, new CompileOptions({inlining: inlineEnabled}));
			var bytes = new compiler.backend.wasm.WasmBackend().compile(program, {
				target: WasmGc,
				debugNames: true,
				wasmGcAllocationCount: true,
				exports: ["Census.prepare", "Census.perform"]
			}).bytes;
			var directory = Sys.getCwd() + "/out/test-tools";
			if (!sys.FileSystem.exists(directory)) sys.FileSystem.createDirectory(directory);
			var path = directory + "/generic-struct-function-census-" + Std.random(0x7fffffff) + ".wasm";
			File.saveBytes(path, bytes);
			var script =
				'const fs=require("fs"), i=new WebAssembly.Instance(new WebAssembly.Module(fs.readFileSync(process.argv[1]))); '
				+ 'i.exports.main(); i.exports["Census.prepare"](); for(const n of [8,1024]) { const before=i.exports.__allocation_count(); '
				+ 'const result=i.exports["Census.perform"](n), count=i.exports.__allocation_count()-before; '
				+ 'if(result!==n*(n-1)/2 || count!==0) throw Error("n="+n+", result="+result+", allocations="+count); }';
			var process = new sys.io.Process("node", ["-e", script, path]);
			var error = process.stderr.readAll().toString(), status = process.exitCode();
			process.close();
			sys.FileSystem.deleteFile(path);
			if (status != 0) throw 'Wasm GC generic value allocation census (inline=$inlineEnabled): $error';
		}
	}
}
