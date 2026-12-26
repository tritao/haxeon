import compiler.Compiler;
import compiler.backend.BackendTarget;
import compiler.backend.wasm.WasmModule;
import compiler.backend.wasm.WasmTypes;
import compiler.backend.wasm.gc.WasmGcContext;
import compiler.backend.wasm.gc.WasmGcDynamicArrays;
import compiler.backend.wasm.gc.WasmGcRepresentation;
import compiler.backend.wasm.gc.WasmGcTypePlan;
import compiler.backend.wasm.lower.WasmLocalCoalescing;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir;
import compiler.ir.IrOpcode;
import compiler.ir.IrTypeIdentity;
import compiler.ir.inspect.IrInterpreter;
import portable.Arena;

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
		checkWasmGcTableScaling();
		checkBlockLocalCoalescingAboveCap();
		Sys.println("PASS: demand-driven $value-dynamic-equal, Wasm GC name tables, and large-function block-local coalescing");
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
		var arena = new Arena();
		var result = WasmLocalCoalescing.run(body, locals, 0, arena);
		expect(result.locals.length <= 4,
			'expected <= 4 coalesced locals for 4200 block-local temps, got ${result.locals.length}');
	}
}
