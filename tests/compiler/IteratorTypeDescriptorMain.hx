import compiler.CompileOptions;
import compiler.backend.Backend.BackendTarget;
import compiler.backend.wasm.WasmBackend;
import compiler.ir.model.Ir;
import compiler.ir.model.IrBuilder;
import compiler.ir.model.IrFunction;
import compiler.ir.model.IrOpcode;
import compiler.ir.model.IrPosition;
import compiler.ir.model.SourceProvenance;
import compiler.ir.model.SourceProvenance.Located;
import compiler.ir.tools.IrInterpreter;
import compiler.ir.verify.IrVerifier;
import sys.io.File;

/** The Wasm iterator header retains its semantic element type without another allocation. */
class IteratorTypeDescriptorMain {
	static final scalarScratch = new compiler.ir.model.IrPassScratch();

	static function main():Void {
		var b = new IrBuilder(),
			ints = b.call("__array_alloc_i32", [b.constInt(1)], Array(I32)),
			strings = b.call("__array_alloc_bytes", [b.constInt(1)], Array(Bytes)),
			nested = b.call("__array_alloc_typed_ref", [b.constInt(1), b.typeValue(Array(I32))], Array(Array(I32))),
			intIterator = b.freshValue("intIterator", Iterator(I32)),
			stringIterator = b.freshValue("stringIterator", Iterator(Bytes)),
			nestedIterator = b.freshValue("nestedIterator", Iterator(Array(I32))),
			intValue = b.constInt(17),
			stringValue = b.constString("kept"),
			provenance = SourceProvenance.generated("iterator-type-test");
		b.rowsIn(b.currentBlock()).store(IrOpcode.ArraySet, [ints, b.constInt(0), intValue], 0,
			IrPosition.of(provenance));
		b.rowsIn(b.currentBlock()).store(IrOpcode.ArraySet, [strings, b.constInt(0), stringValue], 0,
			IrPosition.of(provenance));
		b.rowsIn(b.currentBlock()).unary(IrOpcode.IteratorNew, intIterator, ints, IrPosition.of(provenance));
		b.rowsIn(b.currentBlock()).unary(IrOpcode.IteratorNew, stringIterator, strings, IrPosition.of(provenance));
		b.rowsIn(b.currentBlock()).unary(IrOpcode.IteratorNew, nestedIterator, nested, IrPosition.of(provenance));
		var dynamicInt = b.toDyn(intIterator),
			dynamicString = b.toDyn(stringIterator),
			dynamicNested = b.toDyn(nestedIterator),
			intType = b.typeValue(Iterator(I32)),
			stringType = b.typeValue(Iterator(Bytes)),
			intMatches = b.call("__std_is_of_type", [dynamicInt, intType], Bool),
			intMismatch = b.call("__std_is_of_type", [dynamicInt, stringType], Bool),
			stringMatches = b.call("__std_is_of_type", [dynamicString, stringType], Bool),
			stringMismatch = b.call("__std_is_of_type", [dynamicString, intType], Bool),
			nestedMatches = b.call("__std_is_of_type", [dynamicNested, b.typeValue(Iterator(Array(I32)))], Bool),
			nestedMismatch = b.call("__std_is_of_type", [dynamicNested, b.typeValue(Iterator(Array(Bytes)))], Bool),
			checkIntMismatch = b.createBlock(),
			checkString = b.createBlock(),
			checkStringMismatch = b.createBlock(),
			checkNested = b.createBlock(),
			checkNestedMismatch = b.createBlock(),
			readValues = b.createBlock(),
			checkStringValue = b.createBlock(),
			pass = b.createBlock(),
			fail = b.createBlock();
		b.branch(intMatches, checkIntMismatch, fail);
		b.select(checkIntMismatch);
		b.branch(intMismatch, fail, checkString);
		b.select(checkString);
		b.branch(stringMatches, checkStringMismatch, fail);
		b.select(checkStringMismatch);
		b.branch(stringMismatch, fail, checkNested);
		b.select(checkNested);
		b.branch(nestedMatches, checkNestedMismatch, fail);
		b.select(checkNestedMismatch);
		b.branch(nestedMismatch, fail, readValues);
		b.select(readValues);
		var nextInt = b.freshValue("nextInt", I32), nextString = b.freshValue("nextString", Bytes);
		b.rowsIn(b.currentBlock()).unary(IrOpcode.IteratorNext, nextInt, intIterator, IrPosition.of(provenance));
		b.rowsIn(b.currentBlock()).unary(IrOpcode.IteratorNext, nextString, stringIterator, IrPosition.of(provenance));
		b.branch(b.equal(nextInt, intValue), checkStringValue, fail);
		b.select(checkStringValue);
		b.branch(b.equal(nextString, stringValue), pass, fail);
		b.select(pass);
		b.returnValue(b.constInt(42));
		b.select(fail);
		b.returnValue(b.constInt(1));
		var program = new IrProgram("main");
		program.natives = [
			{
				name: "__array_alloc_i32",
				library: "haxeon_runtime",
				symbol: "__array_alloc_i32",
				arguments: [I32],
				result: Array(I32)
			},
			{
				name: "__array_alloc_bytes",
				library: "haxeon_runtime",
				symbol: "__array_alloc_bytes",
				arguments: [I32],
				result: Array(Bytes)
			},
			{
				name: "__array_alloc_ref",
				library: "haxeon_runtime",
				symbol: "__array_alloc_ref",
				arguments: [I32],
				result: Array(Dyn)
			},
			{
				name: "__array_alloc_typed_ref",
				library: "haxeon_runtime",
				symbol: "__array_alloc_typed_ref",
				arguments: [I32, TypeRef],
				result: Array(Dyn)
			},
			{
				name: "__std_is_of_type",
				library: "haxeon_runtime",
				symbol: "__std_is_of_type",
				arguments: [Dyn, TypeRef],
				result: Bool
			},
			// The erased-owner accessors test exact classes first (IrGenericOwnerErasure); the assembler declares it in a build.
			{
				name: compiler.ir.analysis.IrExactTypeFacts.TEST,
				library: "haxeon_runtime",
				symbol: "__std_is_exact_type",
				arguments: [Dyn, TypeRef],
				result: Bool
			}
		];
		program.functions = [b.finish("main", I32, Ordinary)];
		program.objects.push({
			name: "Holder",
			isValue: false,
			base: null,
			interfaces: [],
			fields: [{name: "value", type: Iterator(I32)}],
			methods: []
		});
		var write = new IrBuilder(),
			holder = write.newObject("Holder"),
			receiver = write.toDyn(holder),
			goodArray = write.call("__array_alloc_i32", [write.constInt(1)], Array(I32)),
			badArray = write.call("__array_alloc_bytes", [write.constInt(1)], Array(Bytes)),
			good = write.freshValue("good", Iterator(I32)),
			bad = write.freshValue("bad", Iterator(Bytes));
		write.rowsIn(write.currentBlock()).unary(IrOpcode.IteratorNew, good, goodArray, IrPosition.of(provenance));
		write.rowsIn(write.currentBlock()).unary(IrOpcode.IteratorNew, bad, badArray, IrPosition.of(provenance));
		write.call("$generic-erased:Holder:set:value", [receiver, write.toDyn(good)], Void);
		var wrong = write.toDyn(bad),
			body = write.createBlock(),
			caught = write.createBlock(),
			after = write.createBlock(),
			unchanged = write.createBlock(),
			changed = write.createBlock();
		write.rowsIn(write.currentBlock()).beginTry(caught.id, after.id, false, IrPosition.of(provenance));
		write.jump(body);
		write.select(body);
		write.call("$generic-erased:Holder:set:value", [receiver, wrong], Void);
		write.rowsIn(body).endTry(caught.id, false, IrPosition.of(provenance));
		write.jump(after);
		write.select(caught);
		write.rowsIn(caught).plain(IrOpcode.Catch, write.freshValue("caught", Dyn), 0, IrPosition.of(provenance));
		write.branch(write.equal(write.fieldGet(holder, "value", Iterator(I32)), good), unchanged, changed);
		write.select(unchanged);
		write.returnValue(write.constInt(42));
		write.select(changed);
		write.returnValue(write.constInt(2));
		write.select(after);
		write.returnValue(write.constInt(1));
		program.functions.push(write.finish("erasedWrite", I32, Ordinary));
		compiler.ir.passes.objects.IrGenericOwnerErasure.generate(compiler.ir.pipeline.ProgramFacts.empty(),
			program.functions, compiler.ir.model.IrProgramIndex.of(program));
		IrVerifier.verify(program);
		if (new IrInterpreter(program).run() != 42) throw "interpreter lost an iterator element type";
		if (new IrInterpreter(program).run("erasedWrite") != 42)
			throw "interpreter accepted an invalid erased iterator write";
		for (target in [Wasm32, WasmGc]) {
			var wasm = new WasmBackend().compile(program, {
				target: target,
				debugNames: true,
				wasmGcStress: target == Wasm32,
				exports: ["erasedWrite"]
			}).bytes,
				directory = Sys.getEnv("TMPDIR");
			if (directory == null || directory == "") directory = Sys.getCwd() + "/out/test-tools";
			if (!sys.FileSystem.exists(directory)) sys.FileSystem.createDirectory(directory);
			var path = '$directory/haxeon-iterator-type-${Std.random(0x7fffffff)}.wasm';
			File.saveBytes(path, wasm);
			var script =
				'const fs=require("fs"), i=new WebAssembly.Instance(new WebAssembly.Module(fs.readFileSync(process.argv[1]))); '
				+ 'const result=i.exports.main(), write=i.exports.erasedWrite(); '
				+ 'if(result!==42 || write!==42) { console.error("result="+result+", write="+write); process.exit(1); }';
			var process = new sys.io.Process("node", ["-e", script, path]),
				error = process.stderr.readAll().toString(),
				status = process.exitCode();
			process.close();
			sys.FileSystem.deleteFile(path);
			if (status != 0) throw '$target iterator element descriptor failed: $error';
		}
		checkValueArrayIterators();
		checkAllocations();
		Sys.println("PASS: iterator descriptors distinguish element types and retain their arrays");
	}

	static function checkValueArrayIterators():Void {
		var source = 'struct LaneA { public var value:Int; } struct LaneB { public var value:Int; } '
			+ 'class LaneCensus { public static function first():Dynamic { var a:Array<LaneA>=[]; var it=a.iterator(); return it; } '
			+ 'public static function second():Dynamic { var b:Array<LaneB>=[]; var it=b.iterator(); return it; } } '
			+ 'function main():Int return 42;';
		for (inlineEnabled in [false, true]) for (target in [Wasm32, WasmGc]) {
			var program = compiler.Frontend.compile(source),
				check = new IrBuilder(),
				first = check.call("LaneCensus.first", [], Dyn),
				second = check.call("LaneCensus.second", [], Dyn),
				a = check.typeValue(Iterator(Obj("LaneA"))),
				b = check.typeValue(Iterator(Obj("LaneB"))),
				firstMatches = check.call("__std_is_of_type", [first, a], Bool),
				firstMismatch = check.call("__std_is_of_type", [first, b], Bool),
				secondMatches = check.call("__std_is_of_type", [second, b], Bool),
				secondMismatch = check.call("__std_is_of_type", [second, a], Bool),
				checkFirstMismatch = check.createBlock(),
				checkSecond = check.createBlock(),
				checkSecondMismatch = check.createBlock(),
				pass = check.createBlock(),
				fail = check.createBlock();
			check.branch(firstMatches, checkFirstMismatch, fail);
			check.select(checkFirstMismatch);
			check.branch(firstMismatch, fail, checkSecond);
			check.select(checkSecond);
			check.branch(secondMatches, checkSecondMismatch, fail);
			check.select(checkSecondMismatch);
			check.branch(secondMismatch, fail, pass);
			check.select(pass);
			check.returnValue(check.constInt(42));
			check.select(fail);
			check.returnValue(check.constInt(1));
			program.functions.push(check.finish("checkLanes", I32, Ordinary));
			if (![for (native in program.natives) native.name].contains("__std_is_of_type"))
				program.natives.push({
					name: "__std_is_of_type",
					library: "haxeon_runtime",
					symbol: "__std_is_of_type",
					arguments: [Dyn, TypeRef],
					result: Bool
				});
			compiler.ir.passes.arrays.IrValueArrayProgramRewrite.rewriteAll(program, 32,
				target == Wasm32 ? Wasm32 : WasmGc);
			compiler.ir.passes.values.IrValueConstructors.rewrite(program);
			compiler.ir.passes.values.IrValuePhiScalarization.rewrite(program);
			compiler.ir.passes.scalars.IrScalarArguments.rewrite(program, true);
			compiler.ir.passes.values.IrValuePhiScalarization.rewrite(program);
			var objects = compiler.ir.model.IrObjectTable.of([for (object in program.objects) object.name => object]);
			program.functions =
				[for (fn in program.functions) compiler.ir.passes.scalars.IrScalarReplacement.rewriteBody(fn, objects,
				scalarScratch,
				false, true)];
			compiler.ir.passes.nullability.IrNullableScalarFlow.rewrite(program);
			compiler.ir.passes.inlining.IrInliner.run(program,
				new compiler.ir.passes.inlining.IrInliner
				.IrInlineCache(),
				compiler.ir.pipeline.TargetProfile.wasm, new CompileOptions({inlining: inlineEnabled}));
			var wasm = new WasmBackend().compile(program, {
				target: target,
				debugNames: true,
				wasmGcStress: target == Wasm32,
				exports: ["checkLanes"]
			}).bytes,
				directory = Sys.getEnv("TMPDIR");
			if (directory == null || directory == "") directory = Sys.getCwd() + "/out/test-tools";
			if (!sys.FileSystem.exists(directory)) sys.FileSystem.createDirectory(directory);
			var path = '$directory/haxeon-value-iterator-type-${Std.random(0x7fffffff)}.wasm';
			File.saveBytes(path, wasm);
			var script =
				'const fs=require("fs"), i=new WebAssembly.Instance(new WebAssembly.Module(fs.readFileSync(process.argv[1]))); '
				+ 'const result=i.exports.checkLanes(); if(result!==42) throw Error("result="+result);';
			var process = new sys.io.Process("node", ["-e", script, path]),
				error = process.stderr.readAll().toString(),
				status = process.exitCode();
			process.close();
			sys.FileSystem.deleteFile(path);
			if (status != 0) throw '$target value-array iterator descriptor (inline=$inlineEnabled) failed: $error';
		}
	}

	static function checkAllocations():Void {
		var source = File.getContent("tests/programs/wasm-bytes-runtime-kinds.hx");
		for (inlineEnabled in [false, true]) for (target in [Wasm32, WasmGc]) {
			var runtime = new compiler.Compiler("stdlib");
			// Typed for the target it is built for, as its standard library differs there (haxe.CallStack's natives).
			var name = target == WasmGc ? "wasm-gc" : "wasm32";
			runtime.configure("bytes-census:" + name, "bytes-census:" + name,
				compiler.backend.BackendTargets.defines(name));
			runtime.update("Main.hx", source);
			// The census functions the module exports are what nothing in the program calls.
			runtime.setExportedFunctions([
				"BytesIteratorCensus.prepare",
				"BytesIteratorCensus.iterate",
				"BytesIteratorCensus.allocateBytes"
			]);
			var program = runtime.compile("Main").ir;
			compiler.ir.passes.inlining.IrInliner.run(program,
				new compiler.ir.passes.inlining.IrInliner
				.IrInlineCache(),
				compiler.ir.pipeline.TargetProfile.wasm, new CompileOptions({inlining: inlineEnabled}));
			var wasm = new WasmBackend().compile(program, {
				target: target,
				debugNames: true,
				wasmMemoryStats: target == Wasm32,
				wasmGcAllocationCount: target == WasmGc,
				exports: [
					"BytesIteratorCensus.prepare",
					"BytesIteratorCensus.iterate",
					"BytesIteratorCensus.allocateBytes"
				]
			}).bytes,
				directory = Sys.getEnv("TMPDIR");
			if (directory == null || directory == "") directory = Sys.getCwd() + "/out/test-tools";
			if (!sys.FileSystem.exists(directory)) sys.FileSystem.createDirectory(directory);
			var path = '$directory/haxeon-iterator-census-${Std.random(0x7fffffff)}.wasm';
			File.saveBytes(path, wasm);
			var script =
				'const fs=require("fs"), i=new WebAssembly.Instance(new WebAssembly.Module(fs.readFileSync(process.argv[1]))); '
				+ 'i.exports["BytesIteratorCensus.prepare"](); const counter=i.exports.__allocation_count||i.exports["haxeon.memory.allocation_count"]; '
				+ 'for(const [name,factor,objects] of [["iterate",7,1],["allocateBytes",4,'
				+ (target == Wasm32 ? '1' : '2') + ']]) '
				+ 'for(const n of [8,1024]) { const before=counter(), result=i.exports["BytesIteratorCensus."+name](n), count=counter()-before; '
				+ 'if(result!==n*factor || count>n*objects) throw Error(name+" n="+n+", result="+result+", allocations="+count); }';
			var process = new sys.io.Process("node", ["-e", script, path]),
				error = process.stderr.readAll().toString(),
				status = process.exitCode();
			process.close();
			sys.FileSystem.deleteFile(path);
			if (status != 0)
				throw '$target bytes and iterator allocation census (inline=$inlineEnabled) failed: $error';
		}
	}
}
