import compiler.Compiler;
import compiler.backend.BackendTarget;
import compiler.backend.wasm.WasmModule;
import compiler.backend.wasm.WasmTypes;
import compiler.backend.wasm.gc.WasmGcContext;
import compiler.backend.wasm.gc.WasmGcDynamicArrays;
import compiler.backend.wasm.gc.WasmGcRepresentation;
import compiler.backend.wasm.gc.WasmGcTypePlan;
import compiler.backend.wasm.lower.WasmBodyScratch;
import compiler.backend.wasm.lower.WasmLocalCoalescing;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir;
import compiler.ir.IrOpcode;
import compiler.ir.IrTypeIdentity;
import compiler.ir.inspect.IrInterpreter;

/**
 * Regression tests for demand-driven `$value-dynamic-equal`, table-driven Wasm GC `__std_string` and
 * `__haxeon_value_type_name`, and block-local coalescing above `WasmLocalCoalescing.MAX_LOCALS`.
 */
@:access(compiler.backend.wasm.gc.WasmGcDynamicArrays)
class DemandDynamicHelpersMain {
	static function expect(condition:Bool, message:String):Void {
		if (!condition)
			throw message;
	}

	static function main():Void {
		checkDemandValueDynamicEqual();
		checkInterfaceAndArrayEscape();
		checkDemandObjectReflection();
		checkEscapeSummarySkipsRewrite();
		checkWasmGcTableScaling();
		checkWasmGcDynamicArrayScaling();
		checkWasmGcDynamicArraySemantics();
		checkWasmGcClosureDispatchScaling();
		checkWasmGcClosureDispatchSemantics();
		checkWasmGcStdStringScalingAndSemantics();
		checkWasmGcStdStringNonClassIdScalingAndSemantics();
		checkWasmGcValueEqualScalingAndSemantics();
		checkWasmGcEnumAndDynamicEqualScaling();
		checkWasmGcDynamicEqualAndTypeNameEdgeCases();
		checkBlockLocalCoalescingAboveCap();
		Sys.println("PASS: demand-driven $value-dynamic-equal, Wasm GC name tables, dynamic array helpers, O(1) closure/string/value-equal/enum-equal/dynamic-equal dispatch, and large-function block-local coalescing");
	}

	/** Only structs that can escape into Dynamic get arms in `$value-dynamic-equal`. */
	static function checkDemandValueDynamicEqual():Void {
		var compiler = new Compiler("stdlib");
		compiler.livePatching = false;
		compiler.update("Main.hx", [
			"struct EscapedEq implements Equatable {",
			"\tpublic final v:Int;",
			"\tpublic function new(v:Int) this.v = v;",
			"}",
			"struct EscapedNonEq {",
			"\tpublic final v:Int;",
			"\tpublic function new(v:Int) this.v = v;",
			"}",
			"struct LocalOnlyEq implements Equatable {",
			"\tpublic final v:Int;",
			"\tpublic function new(v:Int) this.v = v;",
			"}",
			"struct LocalOnlyPlain {",
			"\tpublic final v:Int;",
			"\tpublic function new(v:Int) this.v = v;",
			"}",
			"function compare(a:Dynamic, b:Dynamic):Bool return a == b;",
			"function checkNonEq():Bool {",
			"\tvar x:Dynamic = new EscapedNonEq(1);",
			"\tvar y:Dynamic = new EscapedNonEq(1);",
			"\treturn compare(x, y);",
			"}",
			"function main():Int {",
			"\tvar l1 = new LocalOnlyEq(3);",
			"\tvar l2 = new LocalOnlyEq(3);",
			"\tvar p = new LocalOnlyPlain(5);",
			"\tif (l1 != l2 || p.v != 5) return 1;",
			"\tvar e1:Dynamic = new EscapedEq(7);",
			"\tvar e2:Dynamic = new EscapedEq(7);",
			"\tif (!compare(e1, e2)) return 2;",
			"\tvar rejected = false;",
			"\ttry { checkNonEq(); } catch (err:Dynamic) {",
			"\t\trejected = '$err' == \"Struct value does not conform to Equatable\";",
			"\t}",
			"\treturn rejected ? 42 : 3;",
			"}"
		].join("\n"));
		var result = compiler.compile("Main");
		var tested = valueEqualTestedTypes(result.ir);
		expect(tested.exists("EscapedEq"), "EscapedEq must be dispatched by $value-dynamic-equal");
		expect(tested.exists("EscapedNonEq"), "EscapedNonEq must be dispatched by $value-dynamic-equal");
		expect(!tested.exists("LocalOnlyEq"), "LocalOnlyEq never escapes to Dynamic and must be omitted");
		expect(!tested.exists("LocalOnlyPlain"), "LocalOnlyPlain never escapes to Dynamic and must be omitted");
		var value = new IrInterpreter(result.ir).run("Main.main");
		expect(value == 42, 'expected 42, got $value');

		// Incremental edit that boxes LocalOnlyEq into Dynamic must add it to $value-dynamic-equal.
		compiler.update("Main.hx", [
			"struct EscapedEq implements Equatable {",
			"\tpublic final v:Int;",
			"\tpublic function new(v:Int) this.v = v;",
			"}",
			"struct LocalOnlyEq implements Equatable {",
			"\tpublic final v:Int;",
			"\tpublic function new(v:Int) this.v = v;",
			"}",
			"function compare(a:Dynamic, b:Dynamic):Bool return a == b;",
			"function main():Int {",
			"\tvar a:Dynamic = new LocalOnlyEq(9);",
			"\tvar b:Dynamic = new LocalOnlyEq(9);",
			"\treturn compare(a, b) ? 42 : 1;",
			"}"
		].join("\n"));
		var updated = compiler.compile("Main");
		var updatedTested = valueEqualTestedTypes(updated.ir);
		expect(updatedTested.exists("LocalOnlyEq"),
			"incremental edit introducing ToDyn(LocalOnlyEq) must register LocalOnlyEq");
		expect(new IrInterpreter(updated.ir).run("Main.main") == 42, "updated Dynamic equality returns 42");
	}

	/** Structs escaping via an interface or Array<Dynamic> are still registered in `$value-dynamic-equal`. */
	static function checkInterfaceAndArrayEscape():Void {
		var compiler = new Compiler("stdlib");
		compiler.livePatching = false;
		compiler.update("Main.hx", [
			"interface Tag extends Equatable { function id():Int; }",
			"struct IfaceStruct implements Tag {",
			"\tpublic final n:Int;",
			"\tpublic function new(n:Int) this.n = n;",
			"\tpublic function id():Int return n;",
			"}",
			"struct UnusedStruct implements Equatable {",
			"\tpublic final n:Int;",
			"\tpublic function new(n:Int) this.n = n;",
			"}",
			"function eq(a:Dynamic, b:Dynamic):Bool return a == b;",
			"function main():Int {",
			"\tvar u = new UnusedStruct(1);",
			"\tif (u.n != 1) return 1;",
			"\tvar t:Tag = new IfaceStruct(4);",
			"\tvar d1:Dynamic = t;",
			"\tvar d2:Dynamic = new IfaceStruct(4);",
			"\treturn eq(d1, d2) ? 42 : 2;",
			"}"
		].join("\n"));
		var result = compiler.compile("Main");
		var tested = valueEqualTestedTypes(result.ir);
		expect(tested.exists("IfaceStruct"), "interface-escaped struct must be in $value-dynamic-equal");
		expect(!tested.exists("UnusedStruct"), "non-escaping struct must be omitted from $value-dynamic-equal");
		expect(new IrInterpreter(result.ir).run("Main.main") == 42, "interface equality returns 42");

		var arrayCompiler = new Compiler("stdlib");
		arrayCompiler.livePatching = false;
		arrayCompiler.update("Main.hx", [
			"struct ArrayStruct implements Equatable {",
			"\tpublic final n:Int;",
			"\tpublic function new(n:Int) this.n = n;",
			"}",
			"struct LocalStruct implements Equatable {",
			"\tpublic final n:Int;",
			"\tpublic function new(n:Int) this.n = n;",
			"}",
			"function eq(a:Dynamic, b:Dynamic):Bool return a == b;",
			"function main():Int {",
			"\tvar local = new LocalStruct(1);",
			"\tif (local.n != 1) return 1;",
			"\tvar arr:Array<ArrayStruct> = [new ArrayStruct(8), new ArrayStruct(8)];",
			"\tvar dynArr:Array<Dynamic> = cast arr;",
			"\treturn eq(dynArr[0], dynArr[1]) ? 42 : 2;",
			"}"
		].join("\n"));
		var arrayTested = valueEqualTestedTypes(arrayCompiler.compile("Main").ir);
		expect(arrayTested.exists("ArrayStruct"), "Array<Dynamic>-escaped struct must be in $value-dynamic-equal");
		expect(!arrayTested.exists("LocalStruct"), "non-escaping struct must be omitted from $value-dynamic-equal");
	}

	/**
	 * `IrObjectReflection` emits helpers only for created classes/structs and synthesized interface boxes,
	 * preserving inherited non-null write guards when a base class is uncreated and updating on incremental edits.
	 */
	static function checkDemandObjectReflection():Void {
		// 1. Wasm-GC object reflection omits uncreated classes/structs while keeping created subclasses & interface boxes.
		var wasmCompiler = new Compiler("stdlib");
		wasmCompiler.livePatching = false;
		wasmCompiler.configure("wasm-gc", "", ["target=wasm-gc"]);
		wasmCompiler.update("Main.hx", [
			"interface Boxable { function getX():Int; }",
			"class UncreatedBase {",
			"\tpublic var label:String;",
			"\tpublic function new(label:String) this.label = label;",
			"}",
			"class CreatedSub extends UncreatedBase {",
			"\tpublic var count:Int;",
			"\tpublic function new(label:String, count:Int) { super(label); this.count = count; }",
			"}",
			"class NeverCreated {",
			"\tpublic var secret:Int;",
			"\tpublic function new(secret:Int) this.secret = secret;",
			"}",
			"struct BoxedValue implements Boxable {",
			"\tpublic final x:Int;",
			"\tpublic function new(x:Int) this.x = x;",
			"\tpublic function getX():Int return x;",
			"}",
			"struct UncreatedValue implements Boxable {",
			"\tpublic final x:Int;",
			"\tpublic function new(x:Int) this.x = x;",
			"\tpublic function getX():Int return x;",
			"}",
			"function readCount(d:Dynamic):Dynamic return d.count;",
			"function readX(d:Dynamic):Dynamic return d.x;",
			"function readLabel(d:Dynamic):Dynamic return d.label;",
			"function main():Int {",
			"\tvar unusedRef:Null<NeverCreated> = null;",
			"\tvar unusedVal:Null<UncreatedValue> = null;",
			"\tif (unusedRef != null || unusedVal != null) return 1;",
			"\tvar sub = new CreatedSub(\"ok\", 40);",
			"\tvar boxed:Boxable = new BoxedValue(2);",
			"\tvar a:Int = cast readCount(sub);",
			"\tvar b:Int = cast readX(boxed);",
			"\tvar s:String = cast readLabel(sub);",
			"\treturn s == \"ok\" ? a + b : 2;",
			"}"
		].join("\n"));
		var wasmIr = wasmCompiler.compile("Main").ir;
		var wasmFns:Map<String, Bool> = [for (fn in wasmIr.functions) fn.name => true];
		expect(wasmFns.exists("runtime.DynamicAccess.objectField.CreatedSub"),
			"CreatedSub must have Wasm reflection helper");
		expect(wasmFns.exists("runtime.DynamicAccess.objectField.$value-interface-box:BoxedValue"),
			"BoxedValue interface box must have Wasm reflection helper");
		expect(!wasmFns.exists("runtime.DynamicAccess.objectField.NeverCreated"),
			"NeverCreated must not get Wasm reflection helper");
		expect(!wasmFns.exists("runtime.DynamicAccess.objectField.UncreatedValue"),
			"UncreatedValue must not get Wasm reflection helper");
		var wasmCompiled = new compiler.backend.wasm.WasmBackend().compile(wasmIr, {
			target: WasmGc,
			debugNames: true
		});
		var wasmPath = "out/demand-object-reflection-wasm-gc.wasm";
		sys.io.File.saveBytes(wasmPath, wasmCompiled.bytes);
		var nodeJs =
			'const fs=require("fs"),e=new WebAssembly.Instance(new WebAssembly.Module(fs.readFileSync(process.argv[1]))).exports;const r=e.main();if(r!==42)throw Error("expected 42, got "+r);';
		var nodeProc = new sys.io.Process("node", ["-e", nodeJs, wasmPath]);
		var nodeOut = nodeProc.stdout.readAll().toString(),
			nodeErr = nodeProc.stderr.readAll().toString(),
			nodeCode = nodeProc.exitCode();
		nodeProc.close();
		if (sys.FileSystem.exists(wasmPath))
			sys.FileSystem.deleteFile(wasmPath);
		expect(nodeCode == 0, 'Wasm GC demand reflection Node.js execution failed ($nodeCode): $nodeOut $nodeErr');

		// Incremental edit that constructs NeverCreated must add its reflection helper.
		wasmCompiler.update("Main.hx", [
			"class NeverCreated {",
			"\tpublic var secret:Int;",
			"\tpublic function new(secret:Int) this.secret = secret;",
			"}",
			"function main():Int {",
			"\tvar n:Dynamic = new NeverCreated(42);",
			"\treturn cast n.secret;",
			"}"
		].join("\n"));
		var wasmUpdated = wasmCompiler.compile("Main").ir;
		var wasmUpdatedFns:Map<String, Bool> = [for (fn in wasmUpdated.functions) fn.name => true];
		expect(wasmUpdatedFns.exists("runtime.DynamicAccess.objectField.NeverCreated"),
			"incremental edit constructing NeverCreated must add its Wasm reflection helper");

		// 2. HashLink guard-only setField reflection preserves inherited non-null guards from an uncreated base class.
		var hlCompiler = new Compiler("stdlib");
		hlCompiler.livePatching = false;
		hlCompiler.update("Main.hx", [
			"class UncreatedBase {",
			"\tpublic var requiredName:String;",
			"\tpublic function new(requiredName:String) this.requiredName = requiredName;",
			"}",
			"class CreatedSub extends UncreatedBase {",
			"\tpublic var extra:Int;",
			"\tpublic var tag:String;",
			"\tpublic function new(requiredName:String, extra:Int, tag:String) { super(requiredName); this.extra = extra; this.tag = tag; }",
			"}",
			"class NeverCreated {",
			"\tpublic var nonNullField:String;",
			"\tpublic function new(nonNullField:String) this.nonNullField = nonNullField;",
			"}",
			"function main():Int {",
			"\tvar unused:Null<NeverCreated> = null;",
			"\tif (unused != null) return 1;",
			"\tvar sub = new CreatedSub(\"hello\", 7, \"t\");",
			"\tvar dyn:Dynamic = sub;",
			"\tdyn.extra = 9;",
			"\tvar rejectedBase = false;",
			"\ttry {",
			"\t\tdyn.requiredName = null;",
			"\t} catch (err:Dynamic) {",
			"\t\trejectedBase = '$err'.indexOf(\"Cannot set null\") >= 0;",
			"\t}",
			"\tvar rejectedOwn = false;",
			"\ttry {",
			"\t\tdyn.tag = null;",
			"\t} catch (err:Dynamic) {",
			"\t\trejectedOwn = '$err'.indexOf(\"Cannot set null\") >= 0;",
			"\t}",
			"\treturn rejectedBase && rejectedOwn && sub.extra == 9 && sub.requiredName == \"hello\" && sub.tag == \"t\" ? 42 : 2;",
			"}"
		].join("\n"));
		var hlIr = hlCompiler.compile("Main").ir;
		var hlFns:Map<String, Bool> = [for (fn in hlIr.functions) fn.name => true];
		expect(hlFns.exists("__reflect_set_field.CreatedSub"), "CreatedSub must have HL setField guard");
		expect(!hlFns.exists("__reflect_set_field.NeverCreated"),
			"NeverCreated must not get HL setField guard");
		var hlCompiled = new compiler.backend.hl.HlBackend().compile(hlIr, {target: HashLink, debugNames: true});
		var hlPath = "out/demand-object-reflection-hl.hl";
		sys.io.File.saveBytes(hlPath, hlCompiled.bytes);
		var hlProc = new sys.io.Process(TestHashLink.vm(), [hlPath]);
		var hlOut = hlProc.stdout.readAll().toString(),
			hlErr = hlProc.stderr.readAll().toString(),
			hlCode = hlProc.exitCode();
		hlProc.close();
		if (sys.FileSystem.exists(hlPath))
			sys.FileSystem.deleteFile(hlPath);
		expect(hlCode == 42, 'expected HL inherited non-null guard test to exit 42, got $hlCode: $hlOut $hlErr');
	}

	/**
	 * A function whose summary only records Dynamic escape (`HAS_VALUE_ESCAPE`) without calling `__dynamic_equal`
	 * must not run `IrValueDynamicDispatch.transform` or add a stage rewrite, while still detecting new struct
	 * escapes across warm edits with `escapeSigs` caching.
	 */
	static function checkEscapeSummarySkipsRewrite():Void {
		var prog = new IrProgram("main");
		var box = new compiler.ir.IrBuilder();
		var arg = box.argument("x", Obj(SymbolTable.intern("Box")));
		box.returnValue(box.toDyn(arg));
		var boxFn = box.finish("boxOnly", Dyn, Ordinary);
		boxFn.encodedBody().freeze(false);
		var mainB = new compiler.ir.IrBuilder();
		mainB.returnValue(mainB.constInt(0));
		var mainFn = mainB.finish("main", I32, Ordinary);
		mainFn.encodedBody().freeze(false);
		prog.functions = [boxFn, mainFn];
		var database = new compiler.query.QueryDatabase();
		var memos = new compiler.ir.reuse.IrStageMemos(database,
			database.register(new compiler.query.ComputedQueryKind<compiler.ir.IrFunction>("ir-generation",
			compiler.ir.codec.IrFunctionStateEquality.same)),
			database.registerTable(new compiler.ir.codec.IrFunctionTable()),
			compiler.ir.pipeline.IrPipeline.memoDeclarations());
		memos.startBuild(prog.functions, false);
		var pass = new compiler.ir.passes.values.IrValueDynamicDispatch(compiler.ir.IrProgramIndex.of(prog), null, null,
			null, null, memos, null);
		var summary = pass.summarize(boxFn);
		expect(summary != 0, "ToDyn(Obj) must produce a non-zero escape summary");
		expect(pass.skipsSummary(summary), "escape-only summary without __dynamic_equal must be skipped");
		compiler.ir.pipeline.IrFunctionStages.run(compiler.ir.passes.values.IrValueDynamicDispatch.STAGE, pass,
			prog.functions, memos);
		expect(memos.rewrites == 0,
			'IrValueDynamicDispatch must not count rewrites for escape-only functions, got ${memos.rewrites}');

		// Warm edit that starts escaping a previously local-only struct must invalidate escapeSigs and register it.
		var compiler = new Compiler("stdlib");
		compiler.livePatching = false;
		var base = [
			"struct First implements Equatable { public final v:Int; public function new(v:Int) this.v = v; }",
			"struct Second implements Equatable { public final v:Int; public function new(v:Int) this.v = v; }",
			"function eq(a:Dynamic, b:Dynamic):Bool return a == b;",
			"function boxIt(flag:Bool):Dynamic return flag ? (new First(1):Dynamic) : null;",
			"function main():Int {",
			"\tvar s = new Second(2);",
			"\tvar d = boxIt(true);",
			"\treturn eq(d, new First(1)) && s.v == 2 ? 42 : 1;",
			"}"
		].join("\n");
		compiler.update("Main.hx", base);
		var first = compiler.compile("Main");
		expect(!valueEqualTestedTypes(first.ir).exists("Second"), "Second starts local-only");
		compiler.update("Main.hx",
			StringTools.replace(base, "return flag ? (new First(1):Dynamic) : null;",
			"return flag ? (new First(1):Dynamic) : (new Second(2):Dynamic);"));
		var second = compiler.compile("Main");
		expect(valueEqualTestedTypes(second.ir).exists("Second"),
			"warm edit introducing ToDyn(Second) in a cached HAS_VALUE_ESCAPE function must register Second");
		expect(new IrInterpreter(second.ir).run("Main.main") == 42, "updated program still returns 42");
	}

	static function valueEqualTestedTypes(program:IrProgram):Map<String, Bool> {
		var found:Map<String, Bool> = [];
		for (fn in program.functions)
			if (fn.name == "$value-dynamic-equal") {
				var body = fn.encodedBody();
				for (row in body.rows())
					if (body.opcode(row) == IrOpcode.TypeValue)
						switch body.typeOperand(row) {
							case Obj(sym): found.set(sym.name(), true);
							default:
						}
			}
		return found;
	}

	/**
	 * Adding plain classes and subclasses inheriting the same `toString` must keep Wasm GC `__std_string` and
	 * `__haxeon_value_type_name` instruction counts O(1) via the shared passive class-name table.
	 */
	static function checkWasmGcTableScaling():Void {
		function measure(extraClasses:Int):{stdString:Int, valueTypeName:Int} {
			var program = new IrProgram("main");
			var objects:Array<IrObject> = [
				{
					name: "Base",
					isValue: false,
					base: null,
					interfaces: [],
					fields: [],
					methods: [{name: "__string", functionName: compiler.ir.IrSymbol.of("Base.toString")}]
				}
			];
			var classIds:Map<String, Int> = ["Base" => 0];
			var nextId = 1;
			for (i in 0...extraClasses) {
				var sub = 'Sub$i';
				objects.push({
					name: sub,
					isValue: false,
					base: "Base",
					interfaces: [],
					fields: [],
					methods: [{name: "__string", functionName: compiler.ir.IrSymbol.of("Base.toString")}]
				});
				classIds.set(sub, nextId++);
				var plain = 'Plain$i';
				objects.push({
					name: plain,
					isValue: false,
					base: null,
					interfaces: [],
					fields: [],
					methods: []
				});
				classIds.set(plain, nextId++);
			}
			program.objects = objects;
			program.classIds = {
				ids: classIds,
				next: nextId,
				ofProgram: true,
				parents: null,
				subtrees: null
			};
			var toStringBuilder = new compiler.ir.IrBuilder();
			toStringBuilder.argument("this", Obj(SymbolTable.intern("Base")));
			toStringBuilder.returnValue(toStringBuilder.constString("base"));
			var mainBuilder = new compiler.ir.IrBuilder();
			mainBuilder.newObject("Base");
			for (i in 0...extraClasses) {
				mainBuilder.newObject('Sub$i');
				mainBuilder.newObject('Plain$i');
			}
			mainBuilder.returnValue(mainBuilder.constInt(0));
			program.functions = [
				toStringBuilder.finish("Base.toString", Bytes, Ordinary),
				mainBuilder.finish("main", I32, Ordinary)
			];
			var plan = new WasmGcTypePlan(program),
				module = new WasmModule();
			plan.addTo(module);
			var functions:Map<String, Int> = [
				"Base.toString" => module.addFunction(new WasmFunction("Base.toString",
					plan.wasmFunctionType([Obj(SymbolTable.intern("Base"))], Bytes))),
				"main" => module.addFunction(new WasmFunction("main", plan.wasmFunctionType([], I32))),
				"__std_string" => module.addFunction(new WasmFunction("__std_string",
					plan.wasmFunctionType([Dyn], Bytes)))
			];
			var context = new WasmGcContext(module, plan, functions, [], []);
			var sharedRep = new WasmGcRepresentation(context);
			var next = 2;
			var stdBody = sharedRep.forFunction({
				allocateLocal: _ -> next++,
				exceptionTag: null,
				body: null
			}).stdStringBody(0, 1);
			var helper = new WasmGcDynamicArrays(module, plan, program, sharedRep, 1, functions);
			helper.inlineValueTypeName(0);
			return {stdString: stdBody.length, valueTypeName: helper.body.length};
		}
		var small = measure(2), large = measure(40);
		expect(small.valueTypeName == large.valueTypeName,
			'__haxeon_value_type_name grew with class count: small=${small.valueTypeName}, large=${large.valueTypeName}');
		expect(small.stdString == large.stdString,
			'__std_string instruction count grew with plain/inherited classes: small=${small.stdString}, large=${large.stdString}');
	}

	/** Reads encoded body byte sizes by debug name from a Wasm binary's Code and custom `name` sections. */
	static function wasmFunctionSizes(bytes:haxe.io.Bytes):Map<String, Int> {
		var pos = 8, len = bytes.length, importFuncs = 0;
		function uleb():Int {
			var result = 0, shift = 0;
			while (true) {
				var b = bytes.get(pos++);
				result |= (b & 0x7F) << shift;
				if ((b & 0x80) == 0)
					return result;
				shift += 7;
			}
		}
		var sizesByIndex:Map<Int, Int> = [], namesByIndex:Map<Int, String> = [];
		while (pos < len) {
			var sectionId = bytes.get(pos++), sectionLen = uleb(), sectionEnd = pos + sectionLen;
			if (sectionId == 0) {
				var nameLen = uleb(), sectionName = bytes.getString(pos, nameLen);
				pos += nameLen;
				if (sectionName == "name") {
					while (pos < sectionEnd) {
						var subId = bytes.get(pos++), subLen = uleb(), subEnd = pos + subLen;
						if (subId == 1) {
							var count = uleb();
							for (_ in 0...count) {
								var idx = uleb(), fnNameLen = uleb();
								namesByIndex.set(idx, bytes.getString(pos, fnNameLen));
								pos += fnNameLen;
							}
						}
						pos = subEnd;
					}
				}
			} else if (sectionId == 2) {
				var count = uleb();
				for (_ in 0...count) {
					pos += uleb();
					pos += uleb();
					var kind = bytes.get(pos++);
					if (kind == 0) {
						uleb();
						importFuncs++;
					} else if (kind == 1) {
						pos++;
						var flags = bytes.get(pos++);
						uleb();
						if ((flags & 1) != 0) uleb();
					} else if (kind == 2) {
						var flags = bytes.get(pos++);
						uleb();
						if ((flags & 1) != 0) uleb();
					} else if (kind == 3) {
						pos += 2;
					} else if (kind == 4) {
						pos++;
						uleb();
					}
				}
			} else if (sectionId == 10) {
				var count = uleb();
				for (i in 0...count) {
					var bodyLen = uleb();
					sizesByIndex.set(importFuncs + i, bodyLen);
					pos += bodyLen;
				}
			}
			pos = sectionEnd;
		}
		var byName:Map<String, Int> = [];
		for (index => size in sizesByIndex) {
			var name = namesByIndex.get(index);
			if (name != null)
				byName.set(name, size);
		}
		return byName;
	}

	/**
	 * Scaling classes with `Array<C>` must keep Wasm GC dynamic-array dispatchers and per-operation helper counts O(1)
	 * via shared `anyref` reference storage and O(1) dense class-id subtree checks.
	 */
	static function checkWasmGcDynamicArrayScaling():Void {
		function measure(extraClasses:Int):{
			helpers:Int,
			ops:Map<String, Int>
		} {
			var lines:Array<String> = [
				"class Base { public final id:Int; public function new(id:Int) this.id = id; }",
				"class Unref { public final z:Int; public function new(z:Int) this.z = z; }",
				"class Keep<T> {",
				"\tpublic final items:Array<T>;",
				"\tpublic function new(items:Array<T>) this.items = items;",
				"\tpublic function add(v:T):Void items.push(v);",
				"\tpublic function setAt(i:Int, v:T):Void items[i] = v;",
				"\tpublic function make():Array<T> return [for (x in items) x];",
				"}"
			];
			for (i in 0...extraClasses) {
				lines.push('class Sub$i extends Base { public function new(id:Int) super(id); }');
				lines.push('class Plain$i { public final v:Int; public function new(v:Int) this.v = v; }');
			}
			lines.push("function main():Int {");
			lines.push("\tvar unref:Null<Array<Unref>> = null;");
			lines.push("\tvar total = unref == null ? 0 : unref.length;");
			lines.push("\tvar baseArr:Array<Base> = [new Base(1)];");
			lines.push("\tvar k = new Keep(baseArr);");
			lines.push("\tk.add(new Sub0(2));");
			lines.push("\tk.setAt(0, new Sub1(3));");
			lines.push("\tvar dyn:Array<Dynamic> = [new Sub0(4)];");
			lines.push("\tvar typed:Array<Base> = cast dyn;");
			lines.push("\tdyn.resize(1);");
			lines.push("\ttotal += k.make().length + typed.length;");
			for (i in 0...extraClasses) {
				lines.push('\tvar s$i:Array<Sub$i> = [new Sub$i($i)];');
				lines.push('\tvar p$i:Array<Plain$i> = [new Plain$i($i)];');
				lines.push('\ttotal += s$i.length + p$i.length;');
			}
			lines.push("\treturn total;");
			lines.push("}");
			var compiler = new Compiler("stdlib");
			compiler.livePatching = false;
			compiler.configure("wasm-gc", "", ["target=wasm-gc"]);
			compiler.update("Main.hx", lines.join("\n"));
			var ir = compiler.compile("Main").ir;
			var compiled = new compiler.backend.wasm.WasmBackend().compile(ir, {
				target: WasmGc,
				debugNames: true
			});
			var sizes = wasmFunctionSizes(compiled.bytes);
			var ops:Map<String, Int> = [];
			var helpers = 0;
			for (name => size in sizes) {
				if (StringTools.startsWith(name, "__array_"))
					ops.set(name, size);
				else if (StringTools.startsWith(name, "__haxeon_array_")) {
					helpers++;
					if (name == "__haxeon_array_accepts_ref" || name == "__haxeon_array_retype_ref"
						|| name == "__haxeon_array_type_name")
						ops.set(name, size);
				}
			}
			return {helpers: helpers, ops: ops};
		}
		var small = measure(2), large = measure(40);
		expect(small.helpers == large.helpers,
			'__haxeon_array_* helper count grew with classes: small=${small.helpers}, large=${large.helpers}');
		for (name in [
			"__array_alloc_typed_ref",
			"__array_check_cast",
			"__array_push_any",
			"__array_set_any",
			"__array_get_any",
			"__array_resize_any",
			"__haxeon_array_accepts_ref",
			"__haxeon_array_retype_ref",
			"__haxeon_array_type_name"
		]) {
			var s = small.ops.get(name), l = large.ops.get(name);
			if (s == null || l == null)
				throw 'expected Wasm GC helper $name to be emitted';
			var sv:Int = s, lv:Int = l;
			// Allow tiny LEB128 index-width growth (<= 32 bytes) as module function/type indices cross 128.
			var diff = lv > sv ? lv - sv : sv - lv;
			expect(diff <= 32, '$name size grew with classes: small=${sv}B, large=${lv}B');
		}
	}

	/**
	 * Executes Wasm GC dynamic array alloc, checked cast (pass/fail), push/set via `Array<Dynamic>`,
	 * subclass/interface/enum/nested-array checks, and unreferenced classes under Node.js.
	 */
	static function checkWasmGcDynamicArraySemantics():Void {
		var source = [
			"interface Named { function label():String; }",
			"class Animal implements Named {",
			"\tpublic final name:String;",
			"\tpublic function new(name:String) this.name = name;",
			"\tpublic function label():String return name;",
			"}",
			"class Dog extends Animal { public function new(name:String) super(name); }",
			"class Puppy extends Dog { public function new(name:String) super(name); }",
			"class Cat extends Animal { public function new(name:String) super(name); }",
			"class Stone { public final kg:Int; public function new(kg:Int) this.kg = kg; }",
			"class Ghost { public final id:Int; public function new(id:Int) this.id = id; }",
			"enum Shape { Circle(r:Int); Square; }",
			"class Keep<T> {",
			"\tpublic final values:Array<T>;",
			"\tpublic function new(values:Array<T>) this.values = values;",
			"\tpublic function add(v:T):Void values.push(v);",
			"\tpublic function put(i:Int, v:T):Void values[i] = v;",
			"\tpublic function cloneTyped():Array<T> return [for (v in values) v];",
			"}",
			"function fails(action:() -> Void, fragment:String):Bool {",
			"\ttry action() catch (err:Dynamic) return '$err'.indexOf(fragment) >= 0;",
			"\treturn false;",
			"}",
			"function main():Int {",
			"\tvar ghostArr:Null<Array<Ghost>> = null;",
			"\tif (ghostArr != null) return 1;",
			"\t// Generic typed ref alloc, push, set with subclass elements.",
			"\tvar dogs:Array<Dog> = [new Dog(\"a\")];",
			"\tvar dogKeep = new Keep(dogs);",
			"\tdogKeep.add(new Puppy(\"b\"));",
			"\tdogKeep.put(0, new Puppy(\"c\"));",
			"\tvar clonedDogs = dogKeep.cloneTyped();",
			"\tif (clonedDogs.length != 2 || clonedDogs[0].name != \"c\" || clonedDogs[1].name != \"b\") return 2;",
			"\t// Dynamic view push & set on Array<Dog>: accepts subclass/null, rejects Cat/String.",
			"\tvar dogView:Array<Dynamic> = cast dogs;",
			"\tdogView.push(new Puppy(\"d\"));",
			"\tdogView[1] = null;",
			"\tif (dogs.length != 3 || dogs[1] != null || dogs[2].name != \"d\") return 3;",
			"\tif (!fails(() -> dogView.push(new Cat(\"x\")), \"Can't cast Cat to Dog\") || dogs.length != 3) return 4;",
			"\tif (!fails(() -> dogView[0] = new Stone(5), \"Can't cast Stone to Dog\") || dogs[0].name != \"c\") return 5;",
			"\t// Checked cast passing (subclasses -> Animal) and failing (Cat -> Dog).",
			"\tvar mixed:Array<Dynamic> = [new Puppy(\"p\"), new Cat(\"m\")];",
			"\tvar animals:Array<Animal> = cast mixed;",
			"\tif (animals.length != 2 || animals[0].name != \"p\" || animals[1].name != \"m\") return 6;",
			"\tvar badDogs:Array<Dynamic> = [new Dog(\"ok\"), new Cat(\"bad\")];",
			"\tif (!fails(() -> { var d:Array<Dog> = cast badDogs; d.push(new Dog(\"z\")); }, \"element 1 is Cat\")) return 7;",
			"\t// Interface element array: accepts implementors & null, rejects non-implementors.",
			"\tvar named:Array<Named> = [new Dog(\"n1\")];",
			"\tvar namedView:Array<Dynamic> = cast named;",
			"\tnamedView.push(new Cat(\"n2\"));",
			"\tnamedView.push(null);",
			"\tif (named.length != 3 || named[1].label() != \"n2\" || named[2] != null) return 8;",
			"\tif (!fails(() -> namedView.push(new Stone(1)), \"Can't cast Stone to Named\") || named.length != 3) return 9;",
			"\tif (!fails(() -> namedView[0] = \"nope\", \"Can't cast String to Named\")) return 10;",
			"\tvar dynNamedOk:Array<Dynamic> = [new Puppy(\"p2\"), new Cat(\"c2\")];",
			"\tvar asNamed:Array<Named> = cast dynNamedOk;",
			"\tif (asNamed[0].label() != \"p2\" || asNamed[1].label() != \"c2\") return 11;",
			"\tvar dynNamedBad:Array<Dynamic> = [new Dog(\"ok\"), new Stone(9)];",
			"\tif (!fails(() -> { var n:Array<Named> = cast dynNamedBad; n.push(new Dog(\"x\")); }, \"element 1 is Stone\")) return 12;",
			"\t// Enum and nested reference/primitive arrays.",
			"\tvar shapes:Array<Shape> = [Circle(3), Square];",
			"\tvar shapeView:Array<Dynamic> = cast shapes;",
			"\tshapeView.push(Circle(7));",
			"\tif (!fails(() -> shapeView.push(new Stone(2)), \"Can't cast Stone to Shape\")) return 13;",
			"\tvar animalGrid:Array<Dynamic> = [[new Puppy(\"g1\")]];",
			"\tvar typedGrid:Array<Array<Animal>> = cast animalGrid;",
			"\t(cast typedGrid[0]:Array<Dynamic>).push(new Cat(\"g2\"));",
			"\tif (typedGrid[0].length != 2 || typedGrid[0][1].name != \"g2\") return 14;",
			"\tif (!fails(() -> (cast typedGrid[0]:Array<Dynamic>).push(new Stone(3)), \"Can't cast Stone to Animal\")) return 15;",
			"\tvar intGrid:Array<Dynamic> = [[10, 20]];",
			"\tvar typedIntGrid:Array<Array<Int>> = cast intGrid;",
			"\tif (typedIntGrid[0][1] != 20) return 16;",
			"\treturn 42;",
			"}"
		].join("\n");
		var compiler = new Compiler("stdlib");
		compiler.livePatching = false;
		compiler.configure("wasm-gc", "", ["target=wasm-gc"]);
		compiler.update("Main.hx", source);
		var ir = compiler.compile("Main").ir;
		var compiled = new compiler.backend.wasm.WasmBackend().compile(ir, {
			target: WasmGc,
			debugNames: true
		});
		var path = "out/demand-dynamic-arrays-wasm-gc.wasm";
		sys.io.File.saveBytes(path, compiled.bytes);
		var js =
			'const fs=require("fs"),e=new WebAssembly.Instance(new WebAssembly.Module(fs.readFileSync(process.argv[1]))).exports;const r=e.main();if(r!==42)throw Error("expected 42, got "+r);';
		var child = new sys.io.Process("node", ["-e", js, path]);
		var output = child.stdout.readAll().toString(),
			error = child.stderr.readAll().toString(),
			code = child.exitCode();
		child.close();
		if (sys.FileSystem.exists(path))
			sys.FileSystem.deleteFile(path);
		expect(code == 0, 'Wasm GC dynamic array Node.js execution failed ($code): $output $error');
	}

	/**
	 * Scaling distinct closure signatures from 2 -> 40 across arities 0..3 must keep Wasm GC
	 * `__haxeon_closure_invoke_<arity>` and `__haxeon_closure_arity` sizes strictly O(1) via contiguous
	 * per-arity signature IDs and `call_indirect` table dispatch, and execute all 40 signatures cleanly under Node.js.
	 */
	static function checkWasmGcClosureDispatchScaling():Void {
		function measure(count:Int):{sizes:Map<String, Int>, bytes:haxe.io.Bytes} {
			var lines:Array<String> = [];
			for (i in 0...count)
				lines.push('class Box$i { public final v:Int; public function new(v:Int) this.v = v; }');
			lines.push("function invoke0(f:Dynamic):Dynamic { var g:() -> Dynamic = cast f; return g(); }");
			lines.push("function invoke1(f:Dynamic, a:Dynamic):Dynamic { var g:(Dynamic) -> Dynamic = cast f; return g(a); }");
			lines.push("function invoke2(f:Dynamic, a:Dynamic, b:Dynamic):Dynamic { var g:(Dynamic, Dynamic) -> Dynamic = cast f; return g(a, b); }");
			lines.push("function invoke3(f:Dynamic, a:Dynamic, b:Dynamic, c:Dynamic):Dynamic { var g:(Dynamic, Dynamic, Dynamic) -> Dynamic = cast f; return g(a, b, c); }");
			lines.push("function main():Int {");
			lines.push("\tvar sum = 0;");
			for (i in 0...count) {
				lines.push('\tvar f0_$i:() -> Box$i = () -> new Box$i(${i + 1});');
				lines.push('\tvar r0_$i:Box$i = cast invoke0(f0_$i);');
				lines.push('\tvar f1_$i:(Box$i) -> Box$i = (x:Box$i) -> new Box$i(x.v + 1);');
				lines.push('\tvar r1_$i:Box$i = cast invoke1(f1_$i, r0_$i);');
				lines.push('\tvar f2_$i:(Box$i, Int) -> Box$i = (x:Box$i, d:Int) -> new Box$i(x.v + d);');
				lines.push('\tvar r2_$i:Box$i = cast invoke2(f2_$i, r1_$i, 2);');
				lines.push('\tvar f3_$i:(Box$i, Int, Bool) -> Box$i = (x:Box$i, d:Int, b:Bool) -> new Box$i(x.v + (b ? d : 0));');
				lines.push('\tvar r3_$i:Box$i = cast invoke3(f3_$i, r2_$i, 3, true);');
				lines.push('\tsum += r3_$i.v;');
			}
			lines.push("\treturn sum;");
			lines.push("}");
			var compiler = new Compiler("stdlib");
			compiler.livePatching = false;
			compiler.configure("wasm-gc", "", ["target=wasm-gc"]);
			compiler.update("Main.hx", lines.join("\n"));
			var ir = compiler.compile("Main").ir;
			var compiled = new compiler.backend.wasm.WasmBackend().compile(ir, {
				target: WasmGc,
				debugNames: true
			});
			return {sizes: wasmFunctionSizes(compiled.bytes), bytes: compiled.bytes};
		}
		var small = measure(2), large = measure(40);
		for (name in [
			"__haxeon_closure_arity",
			"__haxeon_closure_invoke_0",
			"__haxeon_closure_invoke_1",
			"__haxeon_closure_invoke_2",
			"__haxeon_closure_invoke_3"
		]) {
			var s = small.sizes.get(name), l = large.sizes.get(name);
			if (s == null || l == null)
				throw 'expected Wasm GC closure helper $name to be emitted';
			var sv:Int = s, lv:Int = l;
			var diff = lv > sv ? lv - sv : sv - lv;
			expect(diff <= 16, '$name size grew with closure signatures: small=${sv}B, large=${lv}B');
			expect(lv <= 80, '$name exceeded O(1) budget at 40 signatures: ${lv}B');
		}
		// Execute the 40-signature module under Node.js: sum_{i=0..39} ((i + 1) + 1 + 2 + 3) = 40*7 + 40*39/2 = 1060.
		var path = "out/demand-closure-dispatch-scaling-wasm-gc.wasm";
		sys.io.File.saveBytes(path, large.bytes);
		var js =
			'const fs=require("fs"),b=fs.readFileSync(process.argv[1]);if(!WebAssembly.validate(b))throw Error("invalid wasm");const e=new WebAssembly.Instance(new WebAssembly.Module(b)).exports;const r=e.main();if(r!==1060)throw Error("expected 1060, got "+r);';
		var child = new sys.io.Process("node", ["-e", js, path]);
		var output = child.stdout.readAll().toString(),
			error = child.stderr.readAll().toString(),
			code = child.exitCode();
		child.close();
		if (sys.FileSystem.exists(path))
			sys.FileSystem.deleteFile(path);
		expect(code == 0, 'Wasm GC closure dispatch scaling Node.js execution failed ($code): $output $error');
	}

	/**
	 * Executes Wasm GC O(1) closure dispatch across arities 0, 1, 2, 3, void/primitive/object returns,
	 * instance closures, adapter unwrapping/identity, wrong-arity errors, and null closure handling under Node.js.
	 */
	static function checkWasmGcClosureDispatchSemantics():Void {
		var source = [
			"class Counter {",
			"\tpublic var total:Int;",
			"\tpublic function new(total:Int) this.total = total;",
			"\tpublic function read():Int return total;",
			"\tpublic function add(delta:Int):Void total += delta;",
			"}",
			"function fails(action:() -> Void):Bool {",
			"\ttry action() catch (_:Dynamic) return true;",
			"\treturn false;",
			"}",
			"function main():Int {",
			"\tvar c = new Counter(10);",
			"\t// Arity 0: primitive return, instance closure, void return.",
			"\tvar f0Int:() -> Int = () -> 7;",
			"\tvar d0Int:() -> Dynamic = cast (f0Int:Dynamic);",
			"\tif ((cast d0Int():Int) != 7) return 1;",
			"\tvar f0Float:() -> Float = cast (f0Int:Dynamic);",
			"\tif (f0Float() != 7.0) return 2;",
			"\tvar d0Method:() -> Dynamic = cast (c.read:Dynamic);",
			"\tif ((cast d0Method():Int) != 10) return 3;",
			"\tvar side0 = 0;",
			"\tvar f0Void:() -> Void = () -> side0 += 5;",
			"\tvar d0Void:() -> Dynamic = cast (f0Void:Dynamic);",
			"\tif (d0Void() != null || side0 != 5) return 4;",
			"\t// Arity 1: primitive return, bool->string, void instance closure, re-cast identity.",
			"\tvar f1Int:(Int) -> Int = x -> x * 3;",
			"\tvar d1Dyn:(Dynamic) -> Dynamic = cast (f1Int:Dynamic);",
			"\tif ((cast d1Dyn(4):Int) != 12) return 5;",
			"\tvar f1Recast:(Int) -> Float = cast (d1Dyn:Dynamic);",
			"\tif (f1Recast(5) != 15.0) return 6;",
			"\tif ((d1Dyn:Dynamic) != (f1Int:Dynamic)) return 7;",
			"\tvar f1Bool:(Bool) -> String = b -> b ? \"yes\" : \"no\";",
			"\tvar d1Bool:(Dynamic) -> Dynamic = cast (f1Bool:Dynamic);",
			"\tif ((cast d1Bool(true):String) != \"yes\" || (cast d1Bool(false):String) != \"no\") return 8;",
			"\tvar d1Void:(Dynamic) -> Dynamic = cast (c.add:Dynamic);",
			"\tif (d1Void(6) != null || c.total != 16) return 9;",
			"\t// Arity 2: mixed primitive/object args, primitive & void returns.",
			"\tvar f2Mix:(Counter, Float) -> Float = (ctr, scale) -> ctr.total * scale;",
			"\tvar d2Mix:(Dynamic, Dynamic) -> Dynamic = cast (f2Mix:Dynamic);",
			"\tif ((cast d2Mix(c, 2.5):Float) != 40.0) return 10;",
			"\tvar side2 = 0;",
			"\tvar f2Void:(Int, Int) -> Void = (a, b) -> side2 = a - b;",
			"\tvar d2Void:(Dynamic, Dynamic) -> Dynamic = cast (f2Void:Dynamic);",
			"\tif (d2Void(20, 7) != null || side2 != 13) return 11;",
			"\t// Arity 3: mixed args, primitive & void returns.",
			"\tvar f3:(Int, Bool, String) -> Int = (n, flag, s) -> (flag ? n : -n) + s.length;",
			"\tvar d3:(Dynamic, Dynamic, Dynamic) -> Dynamic = cast (f3:Dynamic);",
			"\tif ((cast d3(10, true, \"abc\"):Int) != 13 || (cast d3(10, false, \"hi\"):Int) != -8) return 12;",
			"\tvar side3 = 0;",
			"\tvar f3Void:(Int, Int, Int) -> Void = (a, b, k) -> side3 = a + b + k;",
			"\tvar d3Void:(Dynamic, Dynamic, Dynamic) -> Dynamic = cast (f3Void:Dynamic);",
			"\tif (d3Void(1, 2, 3) != null || side3 != 6) return 13;",
			"\t// Wrong-arity and non-closure casts must fail catchably.",
			"\tif (!fails(() -> { var bad:(Dynamic, Dynamic) -> Dynamic = cast (f1Int:Dynamic); bad(1, 2); })) return 14;",
			"\tif (!fails(() -> { var bad:() -> Dynamic = cast (f2Mix:Dynamic); bad(); })) return 15;",
			"\tif (!fails(() -> { var bad:(Dynamic) -> Dynamic = cast (\"not-a-fn\":Dynamic); bad(1); })) return 16;",
			"\t// Null closure casts to null without throwing, and calling a null closure fails catchably.",
			"\tvar nullDyn:Dynamic = null;",
			"\tvar nullFn:Null<(Dynamic) -> Dynamic> = cast nullDyn;",
			"\tif (nullFn != null) return 17;",
			"\tif (!fails(() -> { var nonNull:(Dynamic) -> Dynamic = cast nullDyn; nonNull(1); })) return 18;",
			"\treturn 42;",
			"}"
		].join("\n");
		var compiler = new Compiler("stdlib");
		compiler.livePatching = false;
		compiler.configure("wasm-gc", "", ["target=wasm-gc"]);
		compiler.update("Main.hx", source);
		var ir = compiler.compile("Main").ir;
		var compiled = new compiler.backend.wasm.WasmBackend().compile(ir, {
			target: WasmGc,
			debugNames: true
		});
		var path = "out/demand-closure-dispatch-semantics-wasm-gc.wasm";
		sys.io.File.saveBytes(path, compiled.bytes);
		var js = [
			'const fs=require("fs"),b=fs.readFileSync(process.argv[1]);',
			'if(!WebAssembly.validate(b))throw Error("invalid wasm");',
			'const e=new WebAssembly.Instance(new WebAssembly.Module(b)).exports;',
			'const r=e.main();if(r!==42)throw Error("expected 42, got "+r);'
		].join("");
		var child = new sys.io.Process("node", ["-e", js, path]);
		var output = child.stdout.readAll().toString(),
			error = child.stderr.readAll().toString(),
			code = child.exitCode();
		child.close();
		if (sys.FileSystem.exists(path))
			sys.FileSystem.deleteFile(path);
		expect(code == 0, 'Wasm GC closure dispatch semantics Node.js execution failed ($code): $output $error');
	}

	/**
	 * Scaling distinct `toString()` classes, value structs with `toString()`, and enums (unit + payload constructors)
	 * from 2 -> 40 must keep Wasm GC `__std_string` strictly O(1) in size (zero `br_table`), and produce exact
	 * formatting for every class, struct, enum, and primitive under Node.js.
	 */
	static function checkWasmGcStdStringScalingAndSemantics():Void {
		function measure(count:Int):{sizes:Map<String, Int>, bytes:haxe.io.Bytes} {
			var lines:Array<String> = [
				"class BaseStr {",
				"\tpublic final tag:Int;",
				"\tpublic function new(tag:Int) this.tag = tag;",
				"\tpublic function toString():String return \"Base(\" + tag + \")\";",
				"}",
				"class InheritedStr extends BaseStr { public function new(tag:Int) super(tag); }",
				"class PlainNoStr { public final x:Int; public function new(x:Int) this.x = x; }",
				"struct PlainVal { public final n:Int; public function new(n:Int) this.n = n; }"
			];
			for (i in 0...count) {
				lines.push('class StrCls$i { public final n:Int; public function new(n:Int) this.n = n; public function toString():String return "C$i:" + n; }');
				lines.push('struct ValStr$i { public final n:Int; public function new(n:Int) this.n = n; public function toString():String return "V$i:" + n; }');
				lines.push('enum En$i { Unit$i; Pay$i(a:Int, b:String); }');
			}
			lines.push("function fmt(x:Dynamic):String return '$x';");
			lines.push("function main():Int {");
			lines.push("\tif (fmt(null) != \"null\" || fmt(123) != \"123\" || fmt(true) != \"true\" || fmt(\"ok\") != \"ok\") return 1;");
			lines.push("\tif (fmt(new InheritedStr(7)) != \"Base(7)\") return 2;");
			lines.push("\tif (fmt(new PlainNoStr(1)) != \"PlainNoStr\") return 3;");
			lines.push("\tif (fmt(new PlainVal(5)) != \"PlainVal\") return 4;");
			for (i in 0...count) {
				lines.push('\tif (fmt(new StrCls$i($i)) != "C$i:$i") return ${10 + i};');
				lines.push('\tif (fmt(new ValStr$i(${i + 1})) != "V$i:${i + 1}") return ${100 + i};');
				lines.push('\tif (fmt(Unit$i) != "Unit$i") return ${200 + i};');
				lines.push('\tif (fmt(Pay$i($i, "x")) != "Pay$i($i,x)") return ${300 + i};');
			}
			lines.push("\treturn 42;");
			lines.push("}");
			var compiler = new Compiler("stdlib");
			compiler.livePatching = false;
			compiler.configure("wasm-gc", "", ["target=wasm-gc"]);
			compiler.update("Main.hx", lines.join("\n"));
			var ir = compiler.compile("Main").ir;
			var compiled = new compiler.backend.wasm.WasmBackend().compile(ir, {
				target: WasmGc,
				debugNames: true
			});
			return {sizes: wasmFunctionSizes(compiled.bytes), bytes: compiled.bytes};
		}
		var small = measure(2), medium = measure(20), large = measure(40);
		var s = small.sizes.get("__std_string"),
			m = medium.sizes.get("__std_string"),
			l = large.sizes.get("__std_string");
		if (s == null || m == null || l == null)
			throw "expected Wasm GC __std_string to be emitted";
		var sv:Int = s, mv:Int = m, lv:Int = l;
		var smallToLarge = lv > sv ? lv - sv : sv - lv;
		var medToLarge = lv > mv ? lv - mv : mv - lv;
		// Crossing 128 types/functions widens LEB128 immediates by ~1 B each; 20 -> 40 stays flat.
		expect(smallToLarge <= 80,
			'__std_string size grew with 2->40 toString classes/structs/enums: small=${sv}B, medium=${mv}B, large=${lv}B');
		expect(medToLarge <= 32,
			'__std_string size grew from 20->40 toString classes/structs/enums: medium=${mv}B, large=${lv}B');
		expect(lv <= 1000, '__std_string exceeded O(1) budget at 40 classes/structs/enums: ${lv}B');
		var path = "out/demand-std-string-scaling-wasm-gc.wasm";
		sys.io.File.saveBytes(path, large.bytes);
		var js = [
			'const fs=require("fs"),b=fs.readFileSync(process.argv[1]);',
			'if(!WebAssembly.validate(b))throw Error("invalid wasm");',
			'const e=new WebAssembly.Instance(new WebAssembly.Module(b)).exports;',
			'const r=e.main();if(r!==42)throw Error("expected 42, got "+r);'
		].join("");
		var child = new sys.io.Process("node", ["-e", js, path]);
		var output = child.stdout.readAll().toString(),
			error = child.stderr.readAll().toString(),
			code = child.exitCode();
		child.close();
		if (sys.FileSystem.exists(path))
			sys.FileSystem.deleteFile(path);
		expect(code == 0, 'Wasm GC __std_string scaling Node.js execution failed ($code): $output $error');
	}

	/**
	 * Scaling non-`classIds` non-value objects — both backend-synthesized scalar-closure environments
	 * (`$wasm:closure-escape:*` / `$wasm:closure-restored:*`), anonymous structures, and unindexed classes
	 * with own `toString()`, inherited `toString()`, and no `toString()` — from 2 -> 40 must keep Wasm GC
	 * `__std_string` and `__haxeon_value_type_name` strictly O(1) in size, and produce exact `Std.string(...)`
	 * output for every dense and non-`classIds` object under Node.js.
	 */
	static function checkWasmGcStdStringNonClassIdScalingAndSemantics():Void {
		// Part 1: Real end-to-end compilation with 2 -> 40 escaping/restored value-struct closures (generating
		// `$wasm:closure-escape:*` / `$wasm:closure-restored:*` non-classId objects) + anonymous records +
		// reflection-instantiated classes (`Type.createEmptyInstance`).
		function measureEndToEnd(count:Int):{sizes:Map<String, Int>, bytes:haxe.io.Bytes} {
			var lines:Array<String> = [
				"class DensePlain { public final v:Int; public function new(v:Int) this.v = v; }",
				"class DenseStr { public final v:Int; public function new(v:Int) this.v = v; public function toString():String return \"DS:\" + v; }",
				"class ReflBase { public function new() {} public function toString():String return \"ReflBase\"; }"
			];
			for (i in 0...count) {
				lines.push('struct BoxVal$i { public final a:Int; public final b:Int; public function new(a:Int, b:Int) { this.a = a; this.b = b; } }');
				lines.push('class ReflStr$i { public function new() {} public function toString():String return "RS$i"; }');
				lines.push('class ReflSub$i extends ReflBase { public function new() super(); }');
				lines.push('class ReflPlain$i { public final k:Int; public function new(k:Int) this.k = k; }');
			}
			lines.push("function fmt(x:Dynamic):String return '$x';");
			lines.push("function bounce(f:Dynamic):Dynamic return f;");
			lines.push("function main():Int {");
			lines.push("\tvar arr:Array<DensePlain> = [new DensePlain(1)];");
			lines.push("\tvar dynArr:Array<Dynamic> = cast arr;");
			lines.push("\tdynArr.push(new DensePlain(2));");
			lines.push("\tif (dynArr.length != 2) return 1;");
			lines.push("\tif (fmt(new DensePlain(3)) != \"DensePlain\" || fmt(new DenseStr(4)) != \"DS:4\") return 2;");
			lines.push("\tvar sum = 0;");
			for (i in 0...count) {
				lines.push('\tvar fn$i:(BoxVal$i) -> BoxVal$i = (v:BoxVal$i) -> new BoxVal$i(v.a + 1, v.b + 2);');
				lines.push('\tvar restored$i:(BoxVal$i) -> BoxVal$i = cast bounce(fn$i);');
				lines.push('\tvar out$i = restored$i(new BoxVal$i($i, ${i + 1}));');
				lines.push('\tsum += out$i.a;');
				lines.push('\tvar anon$i = {f$i: $i};');
				lines.push('\tif (fmt(anon$i) != "{f$i : $i}") return ${10 + i};');
				lines.push('\tvar rs$i = Type.createEmptyInstance(ReflStr$i);');
				lines.push('\tif (fmt(rs$i) != "RS$i") return ${100 + i};');
				lines.push('\tvar rsub$i = Type.createEmptyInstance(ReflSub$i);');
				lines.push('\tif (fmt(rsub$i) != "ReflBase") return ${200 + i};');
				lines.push('\tvar rp$i = Type.createEmptyInstance(ReflPlain$i);');
				lines.push('\tif (fmt(rp$i) != "ReflPlain$i") return ${300 + i};');
			}
			// sum_{i=0..count-1} (i + 1) = count * (count + 1) / 2.
			var expectedSum = Std.int(count * (count + 1) / 2);
			lines.push('\treturn sum == $expectedSum ? 42 : 99;');
			lines.push("}");
			var compiler = new Compiler("stdlib");
			compiler.livePatching = false;
			compiler.options = new compiler.CompileOptions({compatHaxe: true});
			compiler.configure("wasm-gc", "", ["target=wasm-gc"]);
			compiler.update("Main.hx", lines.join("\n"));
			var ir = compiler.compile("Main").ir;
			var compiled = new compiler.backend.wasm.WasmBackend().compile(ir, {
				target: WasmGc,
				debugNames: true
			});
			return {sizes: wasmFunctionSizes(compiled.bytes), bytes: compiled.bytes};
		}
		var e2eSmall = measureEndToEnd(2), e2eMed = measureEndToEnd(20), e2eLarge = measureEndToEnd(40);
		for (name in ["__std_string", "__haxeon_value_type_name"]) {
			var s = e2eSmall.sizes.get(name), m = e2eMed.sizes.get(name), l = e2eLarge.sizes.get(name);
			if (s == null || m == null || l == null)
				throw 'expected Wasm GC helper $name to be emitted';
			var sv:Int = s, mv:Int = m, lv:Int = l;
			var medToLarge = lv > mv ? lv - mv : mv - lv;
			expect(medToLarge <= 32,
				'$name grew from 20->40 non-classId closure-env/reflection/anon objects: small=${sv}B, medium=${mv}B, large=${lv}B');
			expect(lv <= 1050, '$name exceeded O(1) budget at 40 non-classId objects: ${lv}B');
		}
		var e2ePath = "out/demand-std-string-non-classid-e2e-wasm-gc.wasm";
		sys.io.File.saveBytes(e2ePath, e2eLarge.bytes);
		var js = [
			'const fs=require("fs"),b=fs.readFileSync(process.argv[1]);',
			'if(!WebAssembly.validate(b))throw Error("invalid wasm");',
			'const e=new WebAssembly.Instance(new WebAssembly.Module(b)).exports;',
			'const r=e.main();if(r!==42)throw Error("expected 42, got "+r);'
		].join("");
		var child = new sys.io.Process("node", ["-e", js, e2ePath]);
		var output = child.stdout.readAll().toString(),
			error = child.stderr.readAll().toString(),
			code = child.exitCode();
		child.close();
		if (sys.FileSystem.exists(e2ePath))
			sys.FileSystem.deleteFile(e2ePath);
		expect(code == 0, 'Wasm GC non-classId __std_string e2e Node.js execution failed ($code): $output $error');

		// Part 2: Explicitly strip dense `classIds` from 2 -> 40 live non-value classes (with own `toString()`,
		// inherited `toString()`, and plain class-name fallback) while keeping dense classes present, verifying
		// O(1) `__std_string` size and exact mixed dense + sparse non-value formatting under Node.js.
		function measureUnindexed(count:Int):{sizes:Map<String, Int>, bytes:haxe.io.Bytes} {
			var lines:Array<String> = [
				"class DenseKeep { public final v:Int; public function new(v:Int) this.v = v; public function toString():String return \"DK:\" + v; }",
				"class DensePlain { public final v:Int; public function new(v:Int) this.v = v; }",
				"class UnindexedBase { public final v:Int; public function new(v:Int) this.v = v; public function toString():String return \"UB:\" + v; }"
			];
			for (i in 0...count) {
				lines.push('class UnStr$i { public final n:Int; public function new(n:Int) this.n = n; public function toString():String return "US$i:" + n; }');
				lines.push('class UnSub$i extends UnindexedBase { public function new(v:Int) super(v); }');
				lines.push('class UnPlain$i { public final n:Int; public function new(n:Int) this.n = n; }');
			}
			lines.push("function fmt(x:Dynamic):String return '$x';");
			lines.push("function main():Int {");
			lines.push("\tif (fmt(new DenseKeep(7)) != \"DK:7\" || fmt(new DensePlain(9)) != \"DensePlain\") return 1;");
			lines.push("\tif (fmt(new UnindexedBase(3)) != \"UB:3\") return 2;");
			for (i in 0...count) {
				lines.push('\tif (fmt(new UnStr$i($i)) != "US$i:$i") return ${10 + i};');
				lines.push('\tif (fmt(new UnSub$i(${i + 5})) != "UB:${i + 5}") return ${100 + i};');
				lines.push('\tif (fmt(new UnPlain$i($i)) != "UnPlain$i") return ${200 + i};');
			}
			lines.push("\treturn 42;");
			lines.push("}");
			var compiler = new Compiler("stdlib");
			compiler.livePatching = false;
			compiler.configure("wasm-gc", "", ["target=wasm-gc"]);
			compiler.update("Main.hx", lines.join("\n"));
			var ir = compiler.compile("Main").ir;
			// Keep only DenseKeep/DensePlain (and stdlib classes) in `classIds`, forcing all UnStr/UnSub/UnPlain
			// non-value classes through the sparse non-classId dispatch path.
			var filteredIds:Map<String, Int> = [];
			var nextId = 0;
			var names = [for (name in ir.classIds.ids.keys()) name];
			names.sort(Reflect.compare);
			for (name in names) {
				if (name == "UnindexedBase" || StringTools.startsWith(name, "UnStr")
					|| StringTools.startsWith(name, "UnSub") || StringTools.startsWith(name, "UnPlain"))
					continue;
				filteredIds.set(name, nextId++);
			}
			ir.classIds = {
				ids: filteredIds,
				next: nextId,
				ofProgram: false,
				parents: null,
				subtrees: null
			};
			var compiled = new compiler.backend.wasm.WasmBackend().compile(ir, {
				target: WasmGc,
				debugNames: true
			});
			return {sizes: wasmFunctionSizes(compiled.bytes), bytes: compiled.bytes};
		}
		var unSmall = measureUnindexed(2), unMed = measureUnindexed(20), unLarge = measureUnindexed(40);
		var us = unSmall.sizes.get("__std_string"),
			um = unMed.sizes.get("__std_string"),
			ul = unLarge.sizes.get("__std_string");
		if (us == null || um == null || ul == null)
			throw "expected Wasm GC __std_string to be emitted";
		var usv:Int = us, umv:Int = um, ulv:Int = ul;
		var unMedToLarge = ulv > umv ? ulv - umv : umv - ulv;
		expect(unMedToLarge <= 32,
			'__std_string grew from 20->40 unindexed non-value classes: small=${usv}B, medium=${umv}B, large=${ulv}B');
		expect(ulv <= 1050, '__std_string exceeded O(1) budget at 40 unindexed non-value classes: ${ulv}B');
		var unPath = "out/demand-std-string-unindexed-wasm-gc.wasm";
		sys.io.File.saveBytes(unPath, unLarge.bytes);
		var unChild = new sys.io.Process("node", ["-e", js, unPath]);
		var unOut = unChild.stdout.readAll().toString(),
			unErr = unChild.stderr.readAll().toString(),
			unCode = unChild.exitCode();
		unChild.close();
		if (sys.FileSystem.exists(unPath))
			sys.FileSystem.deleteFile(unPath);
		expect(unCode == 0,
			'Wasm GC unindexed non-value __std_string Node.js execution failed ($unCode): $unOut $unErr');
	}

	/**
	 * Scaling Dynamic-escaped value structs (plain equatable, interface-boxed equatable, and non-equatable)
	 * from 2 -> 40 must keep Wasm GC `$value-dynamic-equal` and `__haxeon_value_eq_tag` strictly O(1) in size,
	 * and verify equality, inequality, cross-type, null, interface-box, and non-equatable throw semantics under Node.js.
	 */
	static function checkWasmGcValueEqualScalingAndSemantics():Void {
		function measure(count:Int):{sizes:Map<String, Int>, bytes:haxe.io.Bytes} {
			var lines:Array<String> = [
				"interface Tag extends Equatable { function getV():Int; }",
				"class PlainObj { public final id:Int; public function new(id:Int) this.id = id; }",
				"struct IfaceEq implements Tag {",
				"\tpublic final v:Int;",
				"\tpublic function new(v:Int) this.v = v;",
				"\tpublic function getV():Int return v;",
				"}"
			];
			for (i in 0...count) {
				lines.push('struct EqS$i implements Equatable { public final a:Int; public final b:Int; public function new(a:Int, b:Int) { this.a = a; this.b = b; } }');
				lines.push('struct NonEqS$i { public final a:Int; public function new(a:Int) this.a = a; }');
			}
			lines.push("function dynEq(x:Dynamic, y:Dynamic):Bool return x == y;");
			lines.push("function throwsNonEq(x:Dynamic, y:Dynamic):Bool {");
			lines.push("\ttry { dynEq(x, y); return false; } catch (err:Dynamic) { return '$err' == \"Struct value does not conform to Equatable\"; }");
			lines.push("}");
			lines.push("function main():Int {");
			lines.push("\tvar p1 = new PlainObj(1), p2 = new PlainObj(1);");
			lines.push("\tif (!dynEq(p1, p1) || dynEq(p1, p2) || !dynEq(null, null) || !dynEq(7, 7) || dynEq(7, 8)) return 1;");
			lines.push("\tif (!dynEq(\"abc\", \"abc\") || dynEq(\"abc\", \"xyz\")) return 2;");
			lines.push("\tvar t:Tag = new IfaceEq(99);");
			lines.push("\tvar dBox:Dynamic = t, dRaw:Dynamic = new IfaceEq(99), dDiff:Dynamic = new IfaceEq(100);");
			lines.push("\tif (!dynEq(dBox, dRaw) || !dynEq(dRaw, dBox) || dynEq(dBox, dDiff) || dynEq(dBox, null)) return 3;");
			for (i in 0...count) {
				lines.push('\tvar e1_$i:Dynamic = new EqS$i($i, ${i * 3});');
				lines.push('\tvar e2_$i:Dynamic = new EqS$i($i, ${i * 3});');
				lines.push('\tvar e3_$i:Dynamic = new EqS$i($i, ${i * 3 + 1});');
				lines.push('\tvar n1_$i:Dynamic = new NonEqS$i($i);');
				lines.push('\tvar n2_$i:Dynamic = new NonEqS$i($i);');
				lines.push('\tif (!dynEq(e1_$i, e2_$i) || dynEq(e1_$i, e3_$i) || dynEq(e1_$i, null) || dynEq(null, e1_$i)) return ${10 + i};');
				lines.push('\tif (dynEq(e1_$i, n1_$i) || dynEq(n1_$i, e1_$i) || dynEq(n1_$i, p1) || dynEq(p1, n1_$i)) return ${100 + i};');
				lines.push('\tif (!throwsNonEq(n1_$i, n2_$i)) return ${200 + i};');
			}
			lines.push("\tif (dynEq(e1_0, e1_1) || dynEq(n1_0, n1_1)) return 9;");
			lines.push("\treturn 42;");
			lines.push("}");
			var compiler = new Compiler("stdlib");
			compiler.livePatching = false;
			compiler.configure("wasm-gc", "", ["target=wasm-gc"]);
			compiler.update("Main.hx", lines.join("\n"));
			var ir = compiler.compile("Main").ir;
			var compiled = new compiler.backend.wasm.WasmBackend().compile(ir, {
				target: WasmGc,
				debugNames: true
			});
			return {sizes: wasmFunctionSizes(compiled.bytes), bytes: compiled.bytes};
		}
		var small = measure(2), large = measure(40);
		for (name in ["$value-dynamic-equal", "__haxeon_value_eq_tag"]) {
			var s = small.sizes.get(name), l = large.sizes.get(name);
			if (s == null || l == null)
				throw 'expected Wasm GC value equality helper $name to be emitted';
			var sv:Int = s, lv:Int = l;
			var diff = lv > sv ? lv - sv : sv - lv;
			expect(diff <= 16, '$name size grew with 2->40 value structs: small=${sv}B, large=${lv}B');
			expect(lv <= 160, '$name exceeded O(1) budget at 40 value structs: ${lv}B');
		}
		var path = "out/demand-value-equal-scaling-wasm-gc.wasm";
		sys.io.File.saveBytes(path, large.bytes);
		var js = [
			'const fs=require("fs"),b=fs.readFileSync(process.argv[1]);',
			'if(!WebAssembly.validate(b))throw Error("invalid wasm");',
			'const e=new WebAssembly.Instance(new WebAssembly.Module(b)).exports;',
			'const r=e.main();if(r!==42)throw Error("expected 42, got "+r);'
		].join("");
		var child = new sys.io.Process("node", ["-e", js, path]);
		var output = child.stdout.readAll().toString(),
			error = child.stderr.readAll().toString(),
			code = child.exitCode();
		child.close();
		if (sys.FileSystem.exists(path))
			sys.FileSystem.deleteFile(path);
		expect(code == 0, 'Wasm GC $$value-dynamic-equal scaling Node.js execution failed ($code): $output $error');
	}

	/**
	 * Scaling unit enums, equatable payload enums, non-equatable enums, classes, and value structs from 2 -> 20 -> 40
	 * must keep Wasm GC `__dynamic_equal`, `$enum-dynamic-equal`, `$enum-dynamic-reflect`, `__haxeon_value_type_name`,
	 * and `__std_is_exact_type` strictly O(1) in size (0 B growth from 20 -> 40), and pass full execution under Node.js.
	 */
	static function checkWasmGcEnumAndDynamicEqualScaling():Void {
		function measure(count:Int):{sizes:Map<String, Int>, bytes:haxe.io.Bytes} {
			var lines:Array<String> = [
				"class TargetCls { public final id:Int; public function new(id:Int) this.id = id; }"
			];
			for (i in 0...count) {
				lines.push('class Cls$i { public final v:Int; public function new(v:Int) this.v = v; }');
				lines.push('struct Val$i implements Equatable { public final v:Int; public function new(v:Int) this.v = v; }');
				lines.push('enum UnitE$i { U${i}_A; U${i}_B; }');
				lines.push('enum PayE$i implements Equatable { P${i}_None; P${i}_Some(a:Int, b:String); }');
				lines.push('enum NonEqE$i { N${i}_Box(x:Int); }');
			}
			lines.push("function dynEq(a:Dynamic, b:Dynamic):Bool return a == b;");
			lines.push("function reflEq(a:Dynamic, b:Dynamic):Bool return Type.enumEq(a, b);");
			lines.push("function failsNonEq(a:Dynamic, b:Dynamic):Bool {");
			lines.push("\ttry { dynEq(a, b); return false; } catch (err:Dynamic) { return '$err' == \"Enum value does not conform to Equatable\"; }");
			lines.push("}");
			lines.push("function castErr(arr:Array<Dynamic>, v:Dynamic):String {");
			lines.push("\ttry { arr.push(v); return \"\"; } catch (err:Dynamic) { return '$err'; }");
			lines.push("}");
			lines.push("function main():Int {");
			lines.push("\tvar typed:Array<TargetCls> = [new TargetCls(0)];");
			lines.push("\tvar view:Array<Dynamic> = cast typed;");
			lines.push("\tif (!dynEq(null, null) || dynEq(null, 0) || !dynEq(5, 5.0) || !dynEq(\"hi\", \"hi\")) return 1;");
			for (i in 0...count) {
				lines.push('\tvar c$i:Dynamic = new Cls$i($i);');
				lines.push('\tvar v1_$i:Dynamic = new Val$i($i), v2_$i:Dynamic = new Val$i($i);');
				lines.push('\tif (!dynEq(c$i, c$i) || !dynEq(v1_$i, v2_$i) || dynEq(c$i, v1_$i)) return ${10 + i};');
				lines.push('\tvar ua$i:Dynamic = U${i}_A, ub$i:Dynamic = U${i}_B;');
				lines.push('\tif (!dynEq(ua$i, U${i}_A) || dynEq(ua$i, ub$i) || !reflEq(ua$i, U${i}_A) || reflEq(ua$i, ub$i)) return ${100 + i};');
				lines.push('\tvar p1_$i:Dynamic = P${i}_Some($i, "k"), p2_$i:Dynamic = P${i}_Some($i, "k"), p3_$i:Dynamic = P${i}_Some(${i + 1}, "k");');
				lines.push('\tif (!dynEq(p1_$i, p2_$i) || dynEq(p1_$i, p3_$i) || !dynEq(P${i}_None, P${i}_None) || dynEq(P${i}_None, p1_$i)) return ${200 + i};');
				lines.push('\tif (!reflEq(p1_$i, p2_$i) || reflEq(p1_$i, p3_$i)) return ${300 + i};');
				lines.push('\tvar n1_$i:Dynamic = N${i}_Box($i), n2_$i:Dynamic = N${i}_Box($i);');
				lines.push('\tif (!failsNonEq(n1_$i, n2_$i) || dynEq(n1_$i, ua$i) || dynEq(n1_$i, null)) return ${400 + i};');
				lines.push('\tif (!reflEq(n1_$i, n2_$i) || reflEq(n1_$i, N${i}_Box(${i + 1}))) return ${500 + i};');
			}
			lines.push("\tif (dynEq(U0_A, U1_A) || dynEq(P0_None, P1_None) || dynEq(N0_Box(0), N1_Box(0))) return 7;");
			lines.push('\tif (castErr(view, U0_A).indexOf("Can\'t cast UnitE0 to TargetCls") < 0) return 8;');
			lines.push('\tif (castErr(view, P${count - 1}_Some(1, "z")).indexOf("Can\'t cast PayE${count - 1} to TargetCls") < 0) return 9;');
			lines.push('\tif (castErr(view, new Cls${count - 1}(1)).indexOf("Can\'t cast Cls${count - 1} to TargetCls") < 0) return 6;');
			lines.push("\treturn 42;");
			lines.push("}");
			var compiler = new Compiler("stdlib");
			compiler.livePatching = false;
			compiler.options = new compiler.CompileOptions({compatHaxe: true});
			compiler.configure("wasm-gc", "", ["target=wasm-gc"]);
			compiler.update("Main.hx", lines.join("\n"));
			var ir = compiler.compile("Main").ir;
			var compiled = new compiler.backend.wasm.WasmBackend().compile(ir, {
				target: WasmGc,
				debugNames: true
			});
			return {sizes: wasmFunctionSizes(compiled.bytes), bytes: compiled.bytes};
		}
		var small = measure(2), medium = measure(20), large = measure(40), xlarge = measure(60);
		var budgets:Map<String, Int> = [
			"__dynamic_equal" => 900,
			"$enum-dynamic-equal" => 200,
			"$enum-dynamic-reflect" => 200,
			"__haxeon_value_type_name" => 350,
			"__std_is_exact_type" => 650
		];
		for (name => budget in budgets) {
			var s = small.sizes.get(name),
				m = medium.sizes.get(name),
				l = large.sizes.get(name),
				xl = xlarge.sizes.get(name);
			if (s == null || m == null || l == null || xl == null)
				throw 'expected Wasm GC helper $name to be emitted';
			var sv:Int = s, mv:Int = m, lv:Int = l, xlv:Int = xl;
			var diff20To40 = lv > mv ? lv - mv : mv - lv;
			// Crossing 128 types/globals/functions widens ULEB128 immediates by 1 B per reference; past 128 it is 0 B.
			expect(diff20To40 <= 16,
				'$name grew from 20->40 types: small=${sv}B, medium=${mv}B, large=${lv}B, xlarge=${xlv}B');
			expect(lv == xlv,
				'$name grew from 40->60 types (must be 0 B O(1)): small=${sv}B, medium=${mv}B, large=${lv}B, xlarge=${xlv}B');
			expect(xlv <= budget, '$name exceeded O(1) budget ($budget B) at 60 types: ${xlv}B');
		}
		var path = "out/demand-enum-dynamic-equal-scaling-wasm-gc.wasm";
		sys.io.File.saveBytes(path, large.bytes);
		var js = [
			'const fs=require("fs"),b=fs.readFileSync(process.argv[1]);',
			'if(!WebAssembly.validate(b))throw Error("invalid wasm");',
			'const e=new WebAssembly.Instance(new WebAssembly.Module(b)).exports;',
			'const r=e.main();if(r!==42)throw Error("expected 42, got "+r);'
		].join("");
		var child = new sys.io.Process("node", ["-e", js, path]);
		var output = child.stdout.readAll().toString(),
			error = child.stderr.readAll().toString(),
			code = child.exitCode();
		child.close();
		if (sys.FileSystem.exists(path))
			sys.FileSystem.deleteFile(path);
		expect(code == 0, 'Wasm GC enum/dynamic equality scaling Node.js execution failed ($code): $output $error');
	}

	/**
	 * Verifies Wasm GC correctness across edge cases for `__dynamic_equal`, `$enum-dynamic-equal`,
	 * `$enum-dynamic-reflect`, `__haxeon_value_type_name`, and `Type.typeof` / `getClassName` / `getEnumName`:
	 * nulls, boxed scalars, strings, closures, arrays, classes, unit/payload/nested/recursive/custom-equals enums,
	 * structs, cross-type comparisons, and reflection diagnostics.
	 */
	static function checkWasmGcDynamicEqualAndTypeNameEdgeCases():Void {
		var source = [
			"interface HasId extends Equatable { function getId():Int; }",
			"class BaseCls { public final id:Int; public function new(id:Int) this.id = id; }",
			"class SubCls extends BaseCls { public function new(id:Int) super(id); }",
			"struct EqPair implements HasId {",
			"\tpublic final a:Int;",
			"\tpublic final b:Int;",
			"\tpublic function new(a:Int, b:Int) { this.a = a; this.b = b; }",
			"\tpublic function getId():Int return a;",
			"}",
			"struct NonEqPair { public final a:Int; public function new(a:Int) this.a = a; }",
			"enum Color { Red; Green; Blue; }",
			"enum Mood { Happy; Sad; }",
			"enum Inner implements Equatable { Empty; Num(n:Int); }",
			"enum Outer implements Equatable { Solo; Wrap(inner:Inner, tag:String); }",
			"enum Tree implements Equatable { Leaf(v:Int); Branch(l:Tree, r:Tree); }",
			"enum DynNode implements Equatable {",
			"\tVal(x:Int);",
			"\tPair(a:Dynamic, b:Dynamic);",
			"\tpublic function equals(other:DynNode):Bool {",
			"\t\treturn switch [this, other] {",
			"\t\t\tcase [Val(x), Val(y)]: x == y;",
			"\t\t\tcase [Pair(a1, b1), Pair(a2, b2)]: a1 == a2 && b1 == b2;",
			"\t\t\tdefault: false;",
			"\t\t};",
			"\t}",
			"}",
			"enum OpaquePayload { Secret(n:Int); }",
			"enum CustomEq implements Equatable {",
			"\tEntry(id:Int, label:String);",
			"\tpublic function equals(other:CustomEq):Bool {",
			"\t\treturn switch [this, other] {",
			"\t\t\tcase [Entry(a, _), Entry(b, _)]: a == b;",
			"\t\t};",
			"\t}",
			"}",
			"function eq(a:Dynamic, b:Dynamic):Bool return a == b;",
			"function req(a:Dynamic, b:Dynamic):Bool return Type.enumEq(a, b);",
			"function throwsMsg(fn:() -> Void, expected:String):Bool {",
			"\ttry { fn(); return false; } catch (err:Dynamic) { return '$err'.indexOf(expected) >= 0; }",
			"}",
			"function staticFn1(x:Int):Int return x + 1;",
			"function staticFn2(x:Int):Int return x + 2;",
			"function main():Int {",
			"\t// Nulls and boxed scalars (Int, Float, Bool, NaN, -0.0).",
			"\tif (!eq(null, null) || eq(null, 0) || eq(0, null) || eq(null, false) || eq(null, \"\")) return 1;",
			"\tif (!eq(7, 7) || eq(7, 8) || !eq(7, 7.0) || !eq(7.0, 7) || !eq(3.5, 3.5) || eq(3.5, 3.25)) return 2;",
			"\tvar negZero:Dynamic = -0.0, posZero:Dynamic = 0.0, nanVal:Dynamic = Math.NaN;",
			"\tif (!eq(negZero, posZero) || eq(nanVal, nanVal)) return 3;",
			"\tif (!eq(true, true) || !eq(false, false) || eq(true, false) || eq(true, 1) || eq(false, 0)) return 4;",
			"\t// Strings.",
			"\tvar s1:Dynamic = \"hel\" + \"lo\", s2:Dynamic = \"hello\", s3:Dynamic = \"world\";",
			"\tif (!eq(s1, s2) || eq(s1, s3) || eq(s1, 0) || eq(s1, null)) return 5;",
			"\t// Closures.",
			"\tvar f1:Dynamic = staticFn1, f1Copy:Dynamic = staticFn1, f2:Dynamic = staticFn2;",
			"\tvar adapted:(Dynamic) -> Dynamic = cast f1;",
			"\tif (!eq(f1, f1Copy) || !eq(f1, adapted) || eq(f1, f2) || eq(f1, null)) return 6;",
			"\t// Arrays and classes (reference identity).",
			"\tvar a1:Dynamic = [1, 2], a2:Dynamic = [1, 2];",
			"\tif (!eq(a1, a1) || eq(a1, a2) || eq(a1, null)) return 7;",
			"\tvar b1:Dynamic = new BaseCls(1), b2:Dynamic = new BaseCls(1), sub1:Dynamic = new SubCls(1);",
			"\tif (!eq(b1, b1) || eq(b1, b2) || eq(b1, sub1) || !eq(sub1, sub1)) return 8;",
			"\t// Unit enums (same constructor, different constructor, different enum with same tag 0).",
			"\tvar cRed1:Dynamic = Color.Red, cRed2:Dynamic = Color.Red, cBlue:Dynamic = Color.Blue, mHappy:Dynamic = Mood.Happy;",
			"\tif (!eq(cRed1, cRed2) || eq(cRed1, cBlue) || eq(cRed1, mHappy) || eq(cRed1, 0) || eq(cRed1, null)) return 9;",
			"\tif (!req(cRed1, cRed2) || req(cRed1, cBlue) || req(cRed1, mHappy)) return 10;",
			"\t// Payload and nested enums.",
			"\tvar o1:Dynamic = Outer.Wrap(Inner.Num(9), \"ok\");",
			"\tvar o2:Dynamic = Outer.Wrap(Inner.Num(9), \"ok\");",
			"\tvar o3:Dynamic = Outer.Wrap(Inner.Num(10), \"ok\");",
			"\tvar o4:Dynamic = Outer.Wrap(Inner.Empty, \"ok\");",
			"\tvar oSolo:Dynamic = Outer.Solo;",
			"\tif (!eq(o1, o2) || eq(o1, o3) || eq(o1, o4) || eq(o1, oSolo) || !eq(oSolo, Outer.Solo)) return 11;",
			"\tif (!req(o1, o2) || req(o1, o3) || !req(oSolo, Outer.Solo)) return 12;",
			"\t// Recursive enums (typed payload and Dynamic payload).",
			"\tvar t1:Dynamic = Tree.Branch(Tree.Leaf(1), Tree.Branch(Tree.Leaf(2), Tree.Leaf(3)));",
			"\tvar t2:Dynamic = Tree.Branch(Tree.Leaf(1), Tree.Branch(Tree.Leaf(2), Tree.Leaf(3)));",
			"\tvar t3:Dynamic = Tree.Branch(Tree.Leaf(1), Tree.Branch(Tree.Leaf(2), Tree.Leaf(4)));",
			"\tif (!eq(t1, t2) || eq(t1, t3) || eq(t1, o1) || !req(t1, t2) || req(t1, t3)) return 13;",
			"\tvar d1:Dynamic = DynNode.Pair(DynNode.Val(7), \"x\");",
			"\tvar d2:Dynamic = DynNode.Pair(DynNode.Val(7), \"x\");",
			"\tvar d3:Dynamic = DynNode.Pair(DynNode.Val(8), \"x\");",
			"\tif (!eq(d1, d2) || eq(d1, d3)) return 14;",
			"\t// Non-equatable enum: same type throws in ==, cross-type returns false, Type.enumEq compares structurally.",
			"\tvar op1:Dynamic = OpaquePayload.Secret(5), op2:Dynamic = OpaquePayload.Secret(5), op3:Dynamic = OpaquePayload.Secret(6);",
			"\tif (!throwsMsg(() -> eq(op1, op2), \"Enum value does not conform to Equatable\")) return 15;",
			"\tif (eq(op1, cRed1) || eq(op1, null) || eq(op1, b1) || eq(op1, new EqPair(1, 2))) return 16;",
			"\tif (!req(op1, op2) || req(op1, op3) || req(op1, cRed1)) return 17;",
			"\t// Custom equals vs reflective Type.enumEq.",
			"\tvar ce1:Dynamic = CustomEq.Entry(1, \"a\"), ce2:Dynamic = CustomEq.Entry(1, \"b\"), ce3:Dynamic = CustomEq.Entry(2, \"a\");",
			"\tif (!eq(ce1, ce2) || eq(ce1, ce3) || req(ce1, ce2) || !req(ce1, CustomEq.Entry(1, \"a\"))) return 18;",
			"\t// Structs / value types (raw, interface-boxed, non-equatable, cross-types).",
			"\tvar ifaceBox:HasId = new EqPair(3, 4);",
			"\tvar sp1:Dynamic = new EqPair(3, 4), spBox:Dynamic = ifaceBox, spDiff:Dynamic = new EqPair(3, 5);",
			"\tif (!eq(sp1, spBox) || !eq(spBox, sp1) || eq(sp1, spDiff) || eq(sp1, cRed1) || eq(sp1, b1) || eq(sp1, null)) return 19;",
			"\tvar np1:Dynamic = new NonEqPair(1), np2:Dynamic = new NonEqPair(1);",
			"\tif (!throwsMsg(() -> eq(np1, np2), \"Struct value does not conform to Equatable\")) return 20;",
			"\tif (eq(np1, sp1) || eq(np1, op1) || eq(np1, null)) return 21;",
			"\t// Type.typeof / Type.getClassName / Type.getEnumName.",
			"\tif (Type.typeof(null) != TNull || Type.typeof(1) != TInt || Type.typeof(1.5) != TFloat) return 22;",
			"\tif (Type.typeof(true) != TBool || Type.typeof(f1) != TFunction) return 23;",
			"\tvar strOk = switch Type.typeof(\"s\") { case TClass(c): Type.getClassName(c) == \"String\"; default: false; };",
			"\tvar clsOk = switch Type.typeof(sub1) { case TClass(c): Type.getClassName(c) == \"SubCls\"; default: false; };",
			"\tvar enumUnitOk = switch Type.typeof(cRed1) { case TEnum(e): Type.getEnumName(e) == \"Color\"; default: false; };",
			"\tvar enumPayOk = switch Type.typeof(t1) { case TEnum(e): Type.getEnumName(e) == \"Tree\"; default: false; };",
			"\tvar anonOk = Type.typeof({x: 1}) == TObject;",
			"\tif (!strOk || !clsOk || !enumUnitOk || !enumPayOk || !anonOk) return 24;",
			"\t// __haxeon_value_type_name via failing Array<Dynamic> checked casts.",
			"\tvar targetArr:Array<BaseCls> = [new BaseCls(0)];",
			"\tvar dynArr:Array<Dynamic> = cast targetArr;",
			"\tif (!throwsMsg(() -> dynArr.push(cRed1), \"Can't cast Color to BaseCls\")) return 25;",
			"\tif (!throwsMsg(() -> dynArr.push(o1), \"Can't cast Outer to BaseCls\")) return 26;",
			"\tif (!throwsMsg(() -> dynArr.push(t1), \"Can't cast Tree to BaseCls\")) return 27;",
			"\tif (!throwsMsg(() -> dynArr.push(op1), \"Can't cast OpaquePayload to BaseCls\")) return 28;",
			"\tif (!throwsMsg(() -> dynArr.push(\"bad\"), \"Can't cast String to BaseCls\")) return 29;",
			"\tif (!throwsMsg(() -> dynArr.push(123), \"Can't cast Int to BaseCls\")) return 30;",
			"\tif (!throwsMsg(() -> dynArr.push(true), \"Can't cast Bool to BaseCls\")) return 31;",
			"\tif (!throwsMsg(() -> dynArr.push(a1), \"Can't cast Array to BaseCls\")) return 32;",
			"\t// Unit enum array (EnumTag lane storage) and payload enum array (shared anyref storage).",
			"\tvar colorArr:Array<Color> = [Color.Red];",
			"\tvar colorView:Array<Dynamic> = cast colorArr;",
			"\tcolorView.push(Color.Blue);",
			"\tif (colorArr.length != 2 || colorArr[1] != Color.Blue) return 33;",
			"\tif (!throwsMsg(() -> colorView.push(mHappy), \"Array element type mismatch\")) return 34;",
			"\tif (!throwsMsg(() -> colorView.push(sub1), \"Array element type mismatch\")) return 35;",
			"\tvar outerArr:Array<Outer> = [Outer.Solo];",
			"\tvar outerView:Array<Dynamic> = cast outerArr;",
			"\touterView.push(o1);",
			"\tif (outerArr.length != 2 || outerArr[1] != o1) return 36;",
			"\tif (!throwsMsg(() -> outerView.push(mHappy), \"Can't cast Mood to Outer\")) return 37;",
			"\tif (!throwsMsg(() -> outerView.push(sub1), \"Can't cast SubCls to Outer\")) return 38;",
			"\treturn 42;",
			"}"
		].join("\n");
		var compiler = new Compiler("stdlib");
		compiler.livePatching = false;
		compiler.options = new compiler.CompileOptions({compatHaxe: true});
		compiler.configure("wasm-gc", "", ["target=wasm-gc"]);
		compiler.update("Main.hx", source);
		var ir = compiler.compile("Main").ir;
		var compiled = new compiler.backend.wasm.WasmBackend().compile(ir, {
			target: WasmGc,
			debugNames: true
		});
		var path = "out/demand-dynamic-equal-typename-edge-cases-wasm-gc.wasm";
		sys.io.File.saveBytes(path, compiled.bytes);
		var js = [
			'const fs=require("fs"),b=fs.readFileSync(process.argv[1]);',
			'if(!WebAssembly.validate(b))throw Error("invalid wasm");',
			'const e=new WebAssembly.Instance(new WebAssembly.Module(b)).exports;',
			'const r=e.main();if(r!==42)throw Error("expected 42, got "+r);'
		].join("");
		var child = new sys.io.Process("node", ["-e", js, path]);
		var output = child.stdout.readAll().toString(),
			error = child.stderr.readAll().toString(),
			code = child.exitCode();
		child.close();
		if (sys.FileSystem.exists(path))
			sys.FileSystem.deleteFile(path);
		expect(code == 0, 'Wasm GC edge cases Node.js execution failed ($code): $output $error');
	}

	/** Functions exceeding `MAX_LOCALS` still coalesce block-local temporaries cleanly. */
	static function checkBlockLocalCoalescingAboveCap():Void {
		var count = 4200;
		var locals:Array<WasmLocal> = [for (_ in 0...count) {type: I32}];
		var body:Array<WasmInstruction> = [];
		// Emit 4200 disjoint block-local temporaries across 420 blocks (10 per block).
		for (block in 0...420) {
			body.push(Block(null));
			for (k in 0...10) {
				var local = block * 10 + k;
				body.push(I32Const(local));
				body.push(LocalSet(local));
				body.push(LocalGet(local));
				body.push(Drop);
			}
			body.push(End);
		}
		body.push(I32Const(42));
		body.push(Return);
		var scratch = new WasmBodyScratch();
		scratch.load(body);
		var coalesced = WasmLocalCoalescing.run(scratch, locals, 0);
		expect(coalesced.length <= 4,
			'expected <= 4 coalesced locals for 4200 block-local temps, got ${coalesced.length}');
	}
}
