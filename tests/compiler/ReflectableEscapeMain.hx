import compiler.CompileOptions;
import compiler.core.Symbol.SymbolTable;
import compiler.ir.Ir;
import compiler.ir.IrBuilder;
import compiler.ir.IrFunction;
import compiler.ir.passes.objects.IrObjectReflection;
import compiler.ir.passes.objects.IrReflectableTypes;
import compiler.ir.passes.objects.IrTypeDescriptors;
import compiler.ir.pipeline.ProgramFacts;

/**
 * Verifies whole-program dynamic-escape reachability in `IrReflectableTypes` and
 * `IrObjectReflection`: escaped types, subclasses, interface implementors, boxed values,
 * transitive fields/containers/enums/methods, structure fallbacks, and warm-edit escape
 * transitions stay reflectable, while non-escaped classes emit zero reflection helpers.
 */
class ReflectableEscapeMain {
	static function main():Void {
		testFilterSoundness();
		testDynamicClassCreationFallback();
		testSameFunctionContribution();
		testEndToEndAndWarmEdit();
		Sys.println("PASS: ReflectableEscapeMain");
	}

	static function obj(name:String, ?base:String, ?ifaces:Array<String>, ?fields:Array<IrObjectField>,
			?methods:Array<IrObjectMethod>, isValue:Bool = false, ?boxedValue:String):IrObject
		return {
			name: name,
			isValue: isValue,
			base: base,
			interfaces: ifaces ?? [],
			fields: fields ?? [],
			methods: methods ?? [],
			boxedValue: boxedValue
		};

	static function testFilterSoundness():Void {
		var objects:Array<IrObject> = [
			obj("NonEscaped", null, [], [{name: "secret", type: I32}]),
			obj("Base", null, [], [{name: "id", type: I32}]),
			obj("Sub", "Base", [], [{name: "label", type: Bytes}]),
			obj("Outer", null, [], [
				{name: "inner", type: Obj(SymbolTable.intern("Inner"))},
				{name: "items", type: Array(Obj(SymbolTable.intern("Elem")))},
				{name: "tag", type: Enum(SymbolTable.intern("Tag"))}
			]),
			obj("Inner", null, [], [{name: "deep", type: Obj(SymbolTable.intern("Deep"))}]),
			obj("Deep", null, [], [{name: "v", type: I32}]),
			obj("Elem", null, [], [{name: "n", type: I32}]),
			obj("Payload", null, [], [{name: "p", type: I32}]),
			obj("Impl", null, ["Iface"], [{name: "x", type: I32}]),
			obj("BoxedStruct", null, [], [{name: "sv", type: I32}], [], true),
			obj("$box:BoxedStruct", null, ["SubIface"], [], [], false, "BoxedStruct"),
			obj("AnonRec", null, [], [{name: "a", type: I32}]),
			obj("StructAdaptee", null, [], [{name: "k", type: I32}]),
			obj("ThrownErr", null, [], [{name: "msg", type: Bytes}]),
			obj("RetTarget", null, [], [{name: "r", type: I32}]),
			obj("ArgOnly", null, [], [{name: "a", type: I32}])
		];
		var interfaces:Array<IrInterface> = [
			{name: "Iface", bases: [], methods: []},
			{name: "SubIface", bases: ["Iface"], methods: []}
		];
		var enums:Array<IrEnum> = [
			{
				name: "Tag",
				cases: [
					{name: "Wrap", params: [Obj(SymbolTable.intern("Payload"))]}
				]
			}
		];
		var natives:Array<IrNative> = [
			{
				name: "objectField",
				library: "haxeon_runtime",
				symbol: "__reflect_object_field",
				arguments: [Dyn, Bytes],
				result: Dyn
			}
		];

		var b = new IrBuilder();
		var pBase = b.argument("base", Obj(SymbolTable.intern("Base")));
		var pOuter = b.argument("outer", Obj(SymbolTable.intern("Outer")));
		var pIface = b.argument("iface", Virtual(SymbolTable.intern("Iface")));
		var pAnon = b.argument("anon", Obj(SymbolTable.intern("AnonRec")));
		var pAdaptee = b.argument("adaptee", Obj(SymbolTable.intern("StructAdaptee")));
		var pErr = b.argument("err", Obj(SymbolTable.intern("ThrownErr")));
		var pCb = b.argument("cb",
			Function([Obj(SymbolTable.intern("ArgOnly"))], Obj(SymbolTable.intern("RetTarget"))));
		b.toDyn(pBase);
		b.toDyn(pOuter);
		b.toDyn(pIface);
		b.toDyn(pAnon);
		b.toDyn(pCb);
		var asStruct = b.toVirtual(pAdaptee, Structure(SymbolTable.intern("HasK")));
		b.fieldGet(asStruct, "k", I32);
		var t = b.createBlock();
		var ok = b.createBlock();
		b.branch(b.constBool(false), t, ok);
		b.select(t);
		b.throwValue(pErr);
		b.select(ok);
		b.returnVoid();
		var entryFn = b.finish("main", Void, Ordinary);

		var allNames = [for (o in objects) o.name];
		var filtered = IrReflectableTypes.filter(objects, interfaces, enums, [entryFn], natives, [], "main",
			allNames, null);
		var kept:Map<String, Bool> = [for (name in filtered) name => true];

		var expected = [
			"Base",
			"Sub",
			"Outer",
			"Inner",
			"Deep",
			"Elem",
			"Payload",
			"Impl",
			"$box:BoxedStruct",
			"BoxedStruct",
			"AnonRec",
			"StructAdaptee",
			"ThrownErr",
			"RetTarget"
		];
		for (name in expected)
			if (!kept.exists(name))
				throw new haxe.Exception('Expected "$name" to be reflectable, got: ${filtered.join(", ")}');
		for (name in ["NonEscaped", "ArgOnly"])
			if (kept.exists(name))
				throw new haxe.Exception('Expected "$name" NOT to be reflectable, got: ${filtered.join(", ")}');

		var generated:Array<IrFunction> = [];
		IrObjectReflection.generate(ProgramFacts.empty(), natives, objects, filtered, generated, true, null, true);
		for (fn in generated)
			if (StringTools.endsWith(fn.name, ".NonEscaped"))
				throw new haxe.Exception('NonEscaped must not have reflection helper ${fn.name}');
	}

	static function testDynamicClassCreationFallback():Void {
		var objects = [
			obj("CreatedByValue"),
			obj("Unmentioned")
		];
		var createNative:IrNative = {
			name: "create",
			library: "haxeon_runtime",
			symbol: IrTypeDescriptors.CLASS_CREATE,
			arguments: [Obj(SymbolTable.intern("runtime.TypeDescriptor")), Array(Dyn)],
			result: Dyn
		};
		var resolveNative:IrNative = {
			name: "resolve",
			library: "haxeon_runtime",
			symbol: IrTypeDescriptors.RESOLVE_CLASS,
			arguments: [Bytes],
			result: Obj(SymbolTable.intern("runtime.TypeDescriptor"))
		};
		var b = new IrBuilder();
		b.typeValue(Obj(SymbolTable.intern("CreatedByValue")));
		b.returnVoid();
		var mainFn = b.finish("main", Void, Ordinary);
		var names = ["CreatedByValue", "Unmentioned"];

		// createInstance without resolveClass: only TypeValue-referenced classes are rooted.
		var withoutResolve = IrReflectableTypes.filter(objects, [], [], [mainFn], [createNative], [], "main",
			names, null);
		if (withoutResolve.length != 1 || withoutResolve[0] != "CreatedByValue")
			throw new haxe.Exception('Expected only CreatedByValue without resolveClass, got: ${withoutResolve.join(", ")}');

		// createInstance with resolveClass: conservative fallback keeps all reflectable layouts.
		var withResolve = IrReflectableTypes.filter(objects, [], [], [mainFn], [createNative, resolveNative], [],
			"main", names, null);
		if (withResolve.length != 2)
			throw new haxe.Exception('Expected conservative fallback with resolveClass, got: ${withResolve.join(", ")}');
	}

	static function testSameFunctionContribution():Void {
		var b1 = new IrBuilder();
		var a1 = b1.argument("x", Obj(SymbolTable.intern("Foo")));
		b1.returnValue(a1);
		var f1 = b1.finish("helper", Obj(SymbolTable.intern("Foo")), Ordinary);

		var b2 = new IrBuilder();
		var a2 = b2.argument("x", Obj(SymbolTable.intern("Foo")));
		b2.constInt(1);
		b2.returnValue(a2);
		var f2 = b2.finish("helper", Obj(SymbolTable.intern("Foo")), Ordinary);

		if (!IrReflectableTypes.sameFunctionContribution(f1, f2, "main"))
			throw new haxe.Exception("Unrelated body edit should keep identical escape contribution");

		var b3 = new IrBuilder();
		var a3 = b3.argument("x", Obj(SymbolTable.intern("Foo")));
		b3.toDyn(a3);
		b3.returnValue(a3);
		var f3 = b3.finish("helper", Obj(SymbolTable.intern("Foo")), Ordinary);

		if (IrReflectableTypes.sameFunctionContribution(f1, f3, "main"))
			throw new haxe.Exception("Adding ToDyn must invalidate escape contribution");
	}

	static function hasHelperFor(ir:IrProgram, className:String):Bool {
		var suffix = '.$className';
		for (fn in ir.functions)
			if (fn.name.indexOf("runtime.DynamicAccess.object") >= 0
				&& StringTools.endsWith(fn.name, suffix))
				return true;
		return false;
	}

	static function checkWasmGcExit(session:compiler.Compiler, ir:IrProgram, label:String):Void {
		var binary = new compiler.backend.wasm.WasmBackend().compile(ir, {
			target: WasmGc,
			debugNames: true
		}).bytes;
		var temp = Sys.getEnv("TMPDIR") ?? "/tmp";
		var path = temp + "/reflectable-escape-" + Std.random(0x7fffffff) + ".wasm";
		sys.io.File.saveBytes(path, binary);
		try {
			var script =
				'const e=new WebAssembly.Instance(new WebAssembly.Module(require("fs").readFileSync(process.argv[1]))).exports; if(e.main()!==0) process.exit(1);';
			var child = new sys.io.Process("node", ["-e", script, path]);
			var output = child.stdout.readAll().toString(),
				error = child.stderr.readAll().toString(),
				status = child.exitCode();
			child.close();
			if (status != 0)
				throw new haxe.Exception('$label wasm-gc failed ($status): $output$error');
		} catch (e:haxe.Exception) {
			if (sys.FileSystem.exists(path))
				sys.FileSystem.deleteFile(path);
			throw e;
		}
		sys.FileSystem.deleteFile(path);
	}

	static function testEndToEndAndWarmEdit():Void {
		var session = new compiler.Compiler("stdlib");
		session.configure("reflectable-escape-wasm-gc", "reflectable-escape",
			compiler.backend.BackendTargets.defines("wasm-gc"));
		session.options = new CompileOptions({inlining: true, compatHaxe: true});

		function source(escapeMaybe:Bool):String {
			var maybeCall = escapeMaybe
				? '  var rm:Dynamic = Reflect.field(m, "v");\n  if (rm != 7) return 3;\n'
				: '';
			return 'class NonEscaped { public var x:Int; public function new(x:Int) { this.x = x; } }\n'
				+ 'class MaybeEscaped { public var v:Int; public function new(v:Int) { this.v = v; } }\n'
				+ 'class EscapedBase { public var id:Int; public function new(id:Int) { this.id = id; } }\n'
				+ 'class EscapedSub extends EscapedBase { public var tag:String; public function new(id:Int, tag:String) { super(id); this.tag = tag; } }\n'
				+ 'class Inner { public var score:Int; public function new(s:Int) { this.score = s; } }\n'
				+ 'class Outer { public var inner:Inner; public function new(i:Inner) { this.inner = i; } }\n'
				+ 'function main():Int {\n'
				+ '  var n = new NonEscaped(10);\n'
				+ '  if (n.x != 10) return 1;\n'
				+ '  var m = new MaybeEscaped(7);\n'
				+ '  if (m.v != 7) return 2;\n'
				+ maybeCall
				+ '  var b:EscapedBase = new EscapedBase(1);\n'
				+ '  if (Reflect.field(b, "id") != 1) return 6;\n'
				+ '  var sub:EscapedBase = new EscapedSub(5, "ok");\n'
				+ '  if (Reflect.field(sub, "tag") != "ok") return 4;\n'
				+ '  var o = new Outer(new Inner(42));\n'
				+ '  var inner:Dynamic = Reflect.field(o, "inner");\n'
				+ '  if (Reflect.field(inner, "score") != 42) return 5;\n'
				+ '  return 0;\n'
				+ '}\n';
		}

		// Revision 1: MaybeEscaped does NOT escape.
		session.update("Main.hx", source(false));
		var ir1 = session.compile("Main").ir;
		if (hasHelperFor(ir1, "NonEscaped"))
			throw new haxe.Exception("Rev 1: NonEscaped must not have reflection helpers");
		if (hasHelperFor(ir1, "MaybeEscaped"))
			throw new haxe.Exception("Rev 1: MaybeEscaped must not have reflection helpers");
		for (name in ["EscapedBase", "EscapedSub", "Outer", "Inner"])
			if (!hasHelperFor(ir1, name))
				throw new haxe.Exception('Rev 1: expected reflection helper for $name');
		checkWasmGcExit(session, ir1, "Rev 1");

		// Revision 2 (warm edit): MaybeEscaped NOW escapes.
		session.update("Main.hx", source(true));
		var ir2 = session.compile("Main").ir;
		if (!hasHelperFor(ir2, "MaybeEscaped"))
			throw new haxe.Exception("Rev 2 (warm edit): MaybeEscaped MUST gain reflection helpers after escaping");
		if (hasHelperFor(ir2, "NonEscaped"))
			throw new haxe.Exception("Rev 2: NonEscaped must remain non-reflectable");
		checkWasmGcExit(session, ir2, "Rev 2");

		// Revision 3 (warm edit): MaybeEscaped stops escaping again.
		session.update("Main.hx", source(false));
		var ir3 = session.compile("Main").ir;
		if (hasHelperFor(ir3, "MaybeEscaped"))
			throw new haxe.Exception("Rev 3 (warm edit): MaybeEscaped should drop reflection helpers after un-escaping");
		checkWasmGcExit(session, ir3, "Rev 3");
	}
}
