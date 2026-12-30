import compiler.CompileOptions;
import compiler.Compiler;
import compiler.backend.BackendTarget;
import compiler.backend.BackendTargets;
import compiler.backend.wasm.WasmBackend;
import std.Exception;

/**
 * Regression test for `IrOptionalScalarFlow` unboxing the optional-struct result of a `MethodCall` on an aliased
 * `Null<Struct>` receiver (`boundaryCall` rather than raw `emit`). Covers safe-nav field/method calls, chained `?.`
 * across `Null<Struct>` values, `??` fallback and `?? throw`, and `!= null && ...` short-circuiting on both HashLink
 * (IR verification + runtime execution) and Wasm32 / WasmGC (IR verification + backend lowering).
 */
class NullableStructChainedOpsMain {
	static final PROGRAM = "struct Leaf {\n"
		+ "\tpublic final label:String;\n"
		+ "\tpublic function text():String return label;\n"
		+ "}\n"
		+ "struct Inner {\n"
		+ "\tpublic final name:String;\n"
		+ "\tpublic final count:Int;\n"
		+ "\tpublic final leaf:Null<Leaf>;\n"
		+ "\tpublic function tag():String return name;\n"
		+ "\tpublic function getLeaf():Null<Leaf> return leaf;\n"
		+ "}\n"
		+ "struct Outer {\n"
		+ "\tpublic final items:Array<Inner>;\n"
		+ "\tpublic final primary:Null<Inner>;\n"
		+ "\tpublic function find(name:String):Null<Inner> {\n"
		+ "\t\tfor (item in items) if (item.name == name) return item;\n"
		+ "\t\treturn null;\n"
		+ "\t}\n"
		+ "}\n"
		+ "class Box {\n"
		+ "\tpublic var maybeOuter:Null<Outer>;\n"
		+ "\tpublic var saved:Null<Inner>;\n"
		+ "\tpublic function new(o:Null<Outer>) { this.maybeOuter = o; this.saved = null; }\n"
		+ "}\n"
		+ "function safeNavMethod(outer:Outer):Null<String> return outer.find(\"a\")?.tag();\n"
		+ "function safeNavField(outer:Outer):Null<String> return outer.find(\"a\")?.name;\n"
		+ "function safeNavMap(m:Map<String, Inner>):Null<String> return m.get(\"a\")?.tag();\n"
		+ "function safeNavPrimary(outer:Outer):Null<String> return outer.primary?.tag();\n"
		+ "function narrowedOuterMethod(outer:Null<Outer>):Null<String> {\n"
		+ "\tif (outer == null) return null;\n"
		+ "\treturn outer.find(\"a\")?.tag();\n"
		+ "}\n"
		+ "function chainedMethod(maybeOuter:Null<Outer>):Null<String> return maybeOuter?.find(\"a\")?.tag();\n"
		+ "function chainedField(maybeOuter:Null<Outer>):Null<String> return maybeOuter?.find(\"a\")?.name;\n"
		+ "function chainedDeep(maybeOuter:Null<Outer>):Null<String> return maybeOuter?.find(\"a\")?.getLeaf()?.text();\n"
		+ "function chainedNonNullDeep(outer:Outer):Null<String> return outer.find(\"a\")?.getLeaf()?.text();\n"
		+ "function chainedMap(m:Map<String, Outer>):Null<String> return m.get(\"k\")?.find(\"a\")?.tag();\n"
		+ "function chainedBox(b:Box):Null<String> return b.maybeOuter?.find(\"a\")?.tag();\n"
		+ "function chainedArray(xs:Array<Null<Outer>>):Null<String> return xs[0]?.find(\"a\")?.tag();\n"
		+ "function coalesceThrow(outer:Outer, key:String):Inner return outer.find(key) ?? throw new Exception(\"missing\");\n"
		+ "function coalesceFallback(outer:Outer, key:String):Inner return outer.find(key) ?? new Inner(\"fallback\", 7, null);\n"
		+ "function chainedCoalesceThrow(maybeOuter:Null<Outer>, key:String):Inner return maybeOuter?.find(key) ?? throw new Exception(\"missing\");\n"
		+ "function chainedCoalesceFallback(maybeOuter:Null<Outer>, key:String):Inner return maybeOuter?.find(key) ?? new Inner(\"fallback\", 7, null);\n"
		+ "function doubleCoalesce(a:Null<Outer>, b:Null<Outer>):Inner return a?.find(\"x\") ?? b?.find(\"a\") ?? new Inner(\"fb\", 0, null);\n"
		+ "function shortCircuitNonNull(outer:Outer, key:String):Bool return outer.find(key) != null && (outer.find(key)?.name == key);\n"
		+ "function shortCircuitNullable(maybeOuter:Null<Outer>, key:String):Bool return maybeOuter != null && (maybeOuter.find(key)?.name == key);\n"
		+ "function shortCircuitChained(maybeOuter:Null<Outer>, key:String):Bool return maybeOuter?.find(key) != null && (maybeOuter?.find(key)?.name == key);\n"
		+ "function returnFromAlias(maybeOuter:Null<Outer>):Null<Inner> return maybeOuter?.find(\"a\");\n"
		+ "function storeFromAlias(b:Box, maybeOuter:Null<Outer>):Null<String> { b.saved = maybeOuter?.find(\"a\"); return b.saved?.tag(); }\n"
		+ "struct Bounds {\n"
		+ "\tpublic final min:Float;\n"
		+ "\tpublic final max:Float;\n"
		+ "}\n"
		+ "struct FieldLike {\n"
		+ "\tpublic final min:Null<Float>;\n"
		+ "\tpublic final max:Null<Float>;\n"
		+ "\tpublic final range:Null<Bounds>;\n"
		+ "}\n"
		+ "function coalesceNullablePair(a:Null<Float>, b:Null<Float>):Null<Float> {\n"
		+ "\tfinal chosen = a ?? b;\n"
		+ "\treturn chosen;\n"
		+ "}\n"
		+ "function coalesceSafeNavNullable(field:FieldLike):Null<Float> {\n"
		+ "\tfinal outMin = field.min ?? field.range?.min;\n"
		+ "\treturn outMin;\n"
		+ "}\n"
		+ "function coalesceTripleNullable(a:Null<Float>, b:Null<Float>, c:Null<Float>):Null<Float> {\n"
		+ "\tfinal chosen = a ?? b ?? c;\n"
		+ "\treturn chosen;\n"
		+ "}\n"
		+ "function coalesceSafeNavDefault(field:FieldLike):Float {\n"
		+ "\tfinal outMin = field.min ?? field.range?.min ?? 0.0;\n"
		+ "\treturn outMin;\n"
		+ "}\n"
		+ "function coalesceTripleNonNull(a:Null<Float>, b:Null<Float>):Float {\n"
		+ "\tfinal chosen = a ?? b ?? 1.5;\n"
		+ "\treturn chosen;\n"
		+ "}\n"
		+ "function coalesceMixedNumericNullable(a:Null<Int>, b:Null<Float>):Null<Float> {\n"
		+ "\tfinal chosen = a ?? b;\n"
		+ "\treturn chosen;\n"
		+ "}\n"
		+ "function main():Int {\n"
		+ "\tfinal innerA = new Inner(\"a\", 1, new Leaf(\"L\"));\n"
		+ "\tfinal innerB = new Inner(\"b\", 2, null);\n"
		+ "\tfinal outer = new Outer([innerA, innerB], innerA);\n"
		+ "\tfinal box = new Box(outer);\n"
		+ "\tfinal innerMap:Map<String, Inner> = [\"a\" => innerA];\n"
		+ "\tfinal outerMap:Map<String, Outer> = [\"k\" => outer];\n"
		+ "\tfinal outers:Array<Null<Outer>> = [outer, null];\n"
		+ "\tif (safeNavMethod(outer) != \"a\") return 1;\n"
		+ "\tif (safeNavField(outer) != \"a\") return 2;\n"
		+ "\tif (safeNavMap(innerMap) != \"a\") return 3;\n"
		+ "\tif (safeNavPrimary(outer) != \"a\") return 4;\n"
		+ "\tif (narrowedOuterMethod(outer) != \"a\" || narrowedOuterMethod(null) != null) return 5;\n"
		+ "\tif (chainedMethod(outer) != \"a\" || chainedMethod(null) != null) return 6;\n"
		+ "\tif (chainedField(outer) != \"a\" || chainedField(null) != null) return 7;\n"
		+ "\tif (chainedDeep(outer) != \"L\" || chainedDeep(null) != null) return 8;\n"
		+ "\tif (chainedNonNullDeep(outer) != \"L\") return 9;\n"
		+ "\tif (chainedMap(outerMap) != \"a\" || chainedMap(new Map()) != null) return 10;\n"
		+ "\tif (chainedBox(box) != \"a\" || chainedBox(new Box(null)) != null) return 11;\n"
		+ "\tif (chainedArray(outers) != \"a\" || chainedArray([null]) != null) return 12;\n"
		+ "\tif (coalesceThrow(outer, \"a\").name != \"a\") return 13;\n"
		+ "\tvar threw = false;\n"
		+ "\ttry { coalesceThrow(outer, \"z\"); } catch (e:Exception) { threw = e.message == \"missing\"; }\n"
		+ "\tif (!threw) return 14;\n"
		+ "\tif (coalesceFallback(outer, \"a\").name != \"a\" || coalesceFallback(outer, \"z\").name != \"fallback\") return 15;\n"
		+ "\tif (chainedCoalesceThrow(outer, \"a\").name != \"a\") return 16;\n"
		+ "\tthrew = false;\n"
		+ "\ttry { chainedCoalesceThrow(null, \"a\"); } catch (e:Exception) { threw = e.message == \"missing\"; }\n"
		+ "\tif (!threw) return 17;\n"
		+ "\tthrew = false;\n"
		+ "\ttry { chainedCoalesceThrow(outer, \"z\"); } catch (e:Exception) { threw = e.message == \"missing\"; }\n"
		+ "\tif (!threw) return 18;\n"
		+ "\tif (chainedCoalesceFallback(outer, \"a\").name != \"a\" || chainedCoalesceFallback(null, \"a\").name != \"fallback\" || chainedCoalesceFallback(outer, \"z\").name != \"fallback\") return 19;\n"
		+ "\tif (doubleCoalesce(null, outer).name != \"a\" || doubleCoalesce(null, null).name != \"fb\") return 20;\n"
		+ "\tif (!shortCircuitNonNull(outer, \"a\") || shortCircuitNonNull(outer, \"z\")) return 21;\n"
		+ "\tif (!shortCircuitNullable(outer, \"a\") || shortCircuitNullable(null, \"a\") || shortCircuitNullable(outer, \"z\")) return 22;\n"
		+ "\tif (!shortCircuitChained(outer, \"a\") || shortCircuitChained(null, \"a\") || shortCircuitChained(outer, \"z\")) return 23;\n"
		+ "\tif (returnFromAlias(outer)?.name != \"a\" || returnFromAlias(null) != null) return 24;\n"
		+ "\tif (storeFromAlias(box, outer) != \"a\" || storeFromAlias(box, null) != null) return 25;\n"
		+ "\tif (coalesceNullablePair(null, 2.5) != 2.5 || coalesceNullablePair(1.5, 2.5) != 1.5 || coalesceNullablePair(null, null) != null) return 26;\n"
		+ "\tfinal f1 = new FieldLike(null, null, new Bounds(0.4, 3.0));\n"
		+ "\tfinal f2 = new FieldLike(0.2, null, new Bounds(0.4, 3.0));\n"
		+ "\tfinal f3 = new FieldLike(null, null, null);\n"
		+ "\tif (coalesceSafeNavNullable(f1) != 0.4 || coalesceSafeNavNullable(f2) != 0.2 || coalesceSafeNavNullable(f3) != null) return 27;\n"
		+ "\tif (coalesceTripleNullable(null, null, 9.0) != 9.0 || coalesceTripleNullable(null, 4.0, 9.0) != 4.0 || coalesceTripleNullable(null, null, null) != null) return 28;\n"
		+ "\tif (coalesceSafeNavDefault(f1) != 0.4 || coalesceSafeNavDefault(f2) != 0.2 || coalesceSafeNavDefault(f3) != 0.0) return 29;\n"
		+ "\tif (coalesceTripleNonNull(null, null) != 1.5 || coalesceTripleNonNull(null, 3.5) != 3.5 || coalesceTripleNonNull(2.5, 3.5) != 2.5) return 30;\n"
		+ "\tif (coalesceMixedNumericNullable(null, 2.5) != 2.5 || coalesceMixedNumericNullable(3, null) != 3.0 || coalesceMixedNumericNullable(null, null) != null) return 31;\n"
		+ "\treturn 42;\n"
		+ "}\n";

	static function compileAndVerify(target:BackendTarget, inlining:Bool):Void {
		var compiler = new Compiler("stdlib");
		compiler.livePatching = false;
		compiler.options = new CompileOptions({
			checkIrBody: true,
			inlining: inlining
		});
		if (target != HashLink) {
			var name = target == WasmGc ? "wasm-gc" : "wasm32";
			compiler.configure('null-struct-chained-$name', 'null-struct-chained-$name',
				BackendTargets.defines(name));
		}
		compiler.update("Main.hx", PROGRAM);
		var result = compiler.compile("Main");
		if (target == HashLink) {
			var exit = GeneratedProgramRunner.exitCode(result);
			if (exit != 42)
				throw new Exception('Null<Struct> chained ops (inlining=$inlining) failed with exit $exit');
		} else {
			var bytes = new WasmBackend().compile(result.ir, {target: target, debugNames: true}).bytes;
			if (bytes.length == 0)
				throw new Exception('Null<Struct> chained ops ($target) emitted empty Wasm module');
		}
	}

	static function checkStrictNullSafetyRejects():Void {
		var cases = [
			{
				name: "Null<Float> ?? Null<Float> assigned to Float",
				source: "function f(a:Null<Float>, b:Null<Float>):Float { final x = a ?? b; return x; }\nfunction main():Void {}\n"
			},
			{
				name: "a ?? b?.c assigned to Float",
				source: "struct R { public final min:Float; }\nfunction f(a:Null<Float>, r:Null<R>):Float { final x = a ?? r?.min; return x; }\nfunction main():Void {}\n"
			},
			{
				name: "a ?? b?.c with explicit Float expected type",
				source: "struct R { public final min:Float; }\nfunction f(a:Null<Float>, r:Null<R>):Float { final x:Float = a ?? r?.min; return x; }\nfunction main():Void {}\n"
			},
			{
				name: "a ?? b ?? c (all nullable) assigned to Float",
				source: "function f(a:Null<Float>, b:Null<Float>, c:Null<Float>):Float { final x = a ?? b ?? c; return x; }\nfunction main():Void {}\n"
			}
		];
		for (entry in cases) {
			var compiler = new Compiler("stdlib");
			compiler.livePatching = false;
			compiler.update("Main.hx", entry.source);
			var failed = false;
			try {
				compiler.compile("Main");
			} catch (_:compiler.core.Diagnostic.CompileError) {
				failed = true;
			}
			if (!failed)
				throw 'Expected strict null safety error for ${entry.name}';
		}
	}

	static function main():Void {
		checkStrictNullSafetyRejects();
		compileAndVerify(HashLink, true);
		compileAndVerify(HashLink, false);
		compileAndVerify(Wasm32, true);
		compileAndVerify(WasmGc, true);
		println("PASS: Null<Struct> safe-nav, chaining, coalescing, and short-circuit IR verification and execution");
	}
}
