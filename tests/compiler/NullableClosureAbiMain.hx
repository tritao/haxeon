using compiler.compilation.BackendArtifacts;

import compiler.CompileOptions;
import compiler.Compiler;
import compiler.Compiler.CompileResult;
import compiler.backend.BackendTarget;
import compiler.backend.BackendTargets;
import compiler.backend.wasm.WasmBackend;
import compiler.ir.IrOpcode;
import compiler.ir.passes.nullability.IrNullableClosureAbi;
import compiler.ir.passes.nullability.IrOptionalValueFlow;
import runtime.ValueText;

/**
 * Verifies `IrNullableClosureAbi` across HashLink, Wasm32, and Wasm-GC:
 * 1. Escaped `KeyPath<Root, Null<Point>>` and generic `apply<Null<Point>>` / `apply<Null<Int>>` closures keep zero
 *    `$optional-value:box`/`unbox` calls and zero scalar `ToDyn` boxing in hot loops (with and without inlining).
 * 2. Warm edits with `--check-reuse` (body edit, struct layout edit, signature edit, Dynamic escape toggle) match fresh
 *    builds byte-for-byte.
 */
class NullableClosureAbiMain {
	static final IR_PROGRAM = "struct Point {\n"
		+ "\tpublic var x:Int;\n"
		+ "\tpublic function new(x:Int) this.x = x;\n"
		+ "}\n"
		+ "class Root {\n"
		+ "\tpublic var point:Null<Point>;\n"
		+ "\tpublic var count:Null<Int>;\n"
		+ "\tpublic function new() { point = new Point(1); count = 2; }\n"
		+ "}\n"
		+ "function incPoint(p:Null<Point>):Null<Point> return p == null ? null : new Point(p.x + 1);\n"
		+ "function incInt(v:Null<Int>):Null<Int> return v == null ? null : v + 1;\n"
		+ "function apply<T>(fn:T->T, x:T):T return fn(x);\n"
		+ "class Loops {\n"
		+ "\tstatic var root:Root = new Root();\n"
		+ "\tstatic var pPath:WritableKeyPath<Root, Null<Point>> = \\Root.point;\n"
		+ "\tstatic var iPath:WritableKeyPath<Root, Null<Int>> = \\Root.count;\n"
		+ "\tstatic var pFn:Null<Point>->Null<Point> = incPoint;\n"
		+ "\tstatic var iFn:Null<Int>->Null<Int> = incInt;\n"
		+ "\tstatic var capFn:Void->Null<Int> = () -> null;\n"
		+ "\tpublic static function setup():Void {\n"
		+ "\t\tvar ps = [\\Root.point]; pPath = ps[0];\n"
		+ "\t\tvar is = [\\Root.count]; iPath = is[0];\n"
		+ "\t\tvar pf = [incPoint]; pFn = pf[0];\n"
		+ "\t\tvar nf = [incInt]; iFn = nf[0];\n"
		+ "\t\tvar captured:Null<Int> = 5;\n"
		+ "\t\tcapFn = () -> captured;\n"
		+ "\t}\n"
		+ "\tpublic static function loopKeyPathPoint(n:Int):Int {\n"
		+ "\t\tvar sum = 0;\n"
		+ "\t\tfor (i in 0...n) {\n"
		+ "\t\t\tvar v = pPath.get(root);\n"
		+ "\t\t\tpPath.set(root, v);\n"
		+ "\t\t\tif (v != null) sum += v.x;\n"
		+ "\t\t}\n"
		+ "\t\treturn sum;\n"
		+ "\t}\n"
		+ "\tpublic static function loopKeyPathInt(n:Int):Int {\n"
		+ "\t\tvar sum = 0;\n"
		+ "\t\tfor (i in 0...n) {\n"
		+ "\t\t\tvar v = iPath.get(root);\n"
		+ "\t\t\tiPath.set(root, v);\n"
		+ "\t\t\tif (v != null) sum += v;\n"
		+ "\t\t}\n"
		+ "\t\treturn sum;\n"
		+ "\t}\n"
		+ "\tpublic static function loopClosures(n:Int):Int {\n"
		+ "\t\tvar sum = 0;\n"
		+ "\t\tfor (i in 0...n) {\n"
		+ "\t\t\tvar p = apply(pFn, (i & 1) == 0 ? new Point(1) : null);\n"
		+ "\t\t\tif (p != null) sum += p.x;\n"
		+ "\t\t\tvar v = apply(iFn, (i & 1) == 0 ? 1 : null);\n"
		+ "\t\t\tif (v != null) sum += v;\n"
		+ "\t\t\tvar c = capFn();\n"
		+ "\t\t\tif (c != null) sum += c;\n"
		+ "\t\t}\n"
		+ "\t\treturn sum;\n"
		+ "\t}\n"
		+ "}\n"
		+ "function main():Int {\n"
		+ "\tLoops.setup();\n"
		+ "\treturn Loops.loopKeyPathPoint(4) == 4 && Loops.loopKeyPathInt(4) == 8 && Loops.loopClosures(4) == 28 ? 42 : 1;\n"
		+ "}\n";

	static function checkIrAndTargets():Void {
		for (inlining in [false, true]) {
			for (target in [HashLink, Wasm32, WasmGc]) {
				var compiler = new Compiler("stdlib");
				compiler.livePatching = false;
				compiler.options = new CompileOptions({checkIrBody: true, inlining: inlining});
				if (target != HashLink) {
					var name = target == WasmGc ? "wasm-gc" : "wasm32";
					compiler.configure('nullable-closure-$name', 'nullable-closure-$name',
						BackendTargets.defines(name));
				}
				compiler.update("Main.hx", IR_PROGRAM);
				var result = compiler.compile("Main");
				for (loopName in ["Loops.loopKeyPathPoint", "Loops.loopKeyPathInt", "Loops.loopClosures"]) {
					var fn = result.ir.functions.find(f -> f.name == loopName);
					if (fn == null)
						throw 'Missing $loopName ($target, inlining=$inlining)';
					var body = fn.encodedBody();
					for (row in body.rows()) {
						if (body.opcode(row) == IrOpcode.Call
							&& IrOptionalValueFlow.isBoundaryHelper(body.symbol(row).name))
							throw '$loopName still calls ${body.symbol(row).name} ($target, inlining=$inlining)';
						if (body.opcode(row) == IrOpcode.ToDyn && body.valueType(body.output(row)).match(Nullable(_)))
							throw '$loopName still boxes nullable scalar via ToDyn ($target, inlining=$inlining)';
					}
				}
				if (target == HashLink) {
					var exit = GeneratedProgramRunner.exitCode(result);
					if (exit != 42)
						throw 'HashLink (inlining=$inlining) exited with $exit';
				} else {
					var bytes = new WasmBackend().compile(result.ir, {target: target, debugNames: true}).bytes;
					if (bytes.length == 0)
						throw '$target emitted empty module';
				}
			}
		}
	}

	static final ptSrc = "struct Pt { public var x:Int; public function new(x:Int) this.x = x; }";
	static final fnSrc = "class Ops {\n"
		+ "\tpublic static function bumpPt(p:Null<Pt>):Null<Pt> return p == null ? null : new Pt(p.x + 1);\n"
		+ "\tpublic static function bumpInt(v:Null<Int>):Null<Int> return v == null ? null : v + 1;\n"
		+ "}\n";
	static final callSrc = "class Caller {\n"
		+ "\tpublic static function run(f:Null<Pt>->Null<Pt>, g:Null<Int>->Null<Int>, n:Int):Int {\n"
		+ "\t\tvar p = f(n > 0 ? new Pt(n) : null);\n"
		+ "\t\tvar v = g(n > 0 ? n : null);\n"
		+ "\t\treturn (p == null ? 0 : p.x) + (v == null ? 0 : v);\n"
		+ "\t}\n"
		+ "}\n";
	static final mainSrc = "class Main {\n"
		+ "\tstatic function main():Int {\n"
		+ "\t\tvar pf:Array<Null<Pt>->Null<Pt>> = [Ops.bumpPt];\n"
		+ "\t\tvar nf:Array<Null<Int>->Null<Int>> = [Ops.bumpInt];\n"
		+ "\t\treturn Caller.run(pf[0], nf[0], 20);\n"
		+ "\t}\n"
		+ "}\n";

	static function initialWarmSources():Map<String, String>
		return [
			"Pt.hx" => ptSrc,
			"Ops.hx" => fnSrc,
			"Caller.hx" => callSrc,
			"Main.hx" => mainSrc
		];

	static function newCompiler(files:Map<String, String>, checkReuse:Bool):Compiler {
		var c = new Compiler("stdlib");
		c.livePatching = false;
		c.options = new CompileOptions({checkReuse: checkReuse, checkIrBody: true});
		for (path => text in files)
			c.update(path, text);
		return c;
	}

	static function checkWarmEdit(failures:Array<String>, label:String, change:Map<String, String>->Void):Void {
		for (check in [false, true])
			try {
				var files = initialWarmSources(),
					session = newCompiler(files, check);
				var first = session.compile("Main");
				if (!first.ir.functions.any(fn -> fn.name.contains(IrNullableClosureAbi.ADAPTER_PREFIX)))
					throw "Expected nullable closure adapter in initial build";
				change(files);
				for (path => text in files)
					session.update(path, text);
				session.addSourceRoot("stdlib");
				var warm = session.compile("Main"),
					fresh = newCompiler(files, false).compile("Main");
				var warmBytes = warm.artifact.hashLink().hashLinkBytes().toBytes(),
					freshBytes = fresh.artifact.hashLink().hashLinkBytes().toBytes();
				if (warmBytes.compare(freshBytes) != 0)
					throw 'warm module differs from fresh (${warmBytes.length} vs ${freshBytes.length} bytes)';
				if (GeneratedProgramRunner.exitCode(warm) != GeneratedProgramRunner.exitCode(fresh))
					throw "warm execution differs from fresh";
			} catch (error:Dynamic) {
				failures.push(label + (check ? ", --check-reuse" : "") + ": " + ValueText.of(error));
			}
	}

	static function main():Void {
		checkIrAndTargets();
		var failures:Array<String> = [];
		checkWarmEdit(failures, "no-op rebuild", _ -> {});
		checkWarmEdit(failures, "body edit of closure target", files -> files.set("Ops.hx",
			fnSrc.replace("p.x + 1", "p.x + 2").replace("v + 1", "v + 2")));
		checkWarmEdit(failures, "struct layout edit adding a field", files -> files.set("Pt.hx",
			"struct Pt { public var x:Int; public var y:Int; public function new(x:Int) { this.x = x; this.y = 7; } }"));
		checkWarmEdit(failures, "adding a Dynamic escape and cast of nullable closures", files -> files.set("Main.hx",
			"class Main {\n"
			+ "\tstatic function main():Int {\n"
			+ "\t\tvar pf:Null<Pt>->Null<Pt> = Ops.bumpPt;\n"
			+ "\t\tvar dp:Dynamic = pf;\n"
			+ "\t\tvar rp:Null<Pt>->Null<Pt> = cast dp;\n"
			+ "\t\tvar nf:Null<Int>->Null<Int> = Ops.bumpInt;\n"
			+ "\t\tvar dn:Dynamic = nf;\n"
			+ "\t\tvar rn:Null<Int>->Null<Int> = cast dn;\n"
			+ "\t\treturn Caller.run(rp, rn, 20);\n"
			+ "\t}\n"
			+ "}\n"));
		checkWarmEdit(failures, "changing closure signature from Null<Pt> to non-null Pt", files -> {
			files.set("Ops.hx",
				"class Ops {\n"
				+ "\tpublic static function bumpPt(p:Pt):Pt return new Pt(p.x + 1);\n"
				+ "\tpublic static function bumpInt(v:Null<Int>):Null<Int> return v == null ? null : v + 1;\n"
				+ "}\n");
			files.set("Caller.hx",
				"class Caller {\n"
				+ "\tpublic static function run(f:Pt->Pt, g:Null<Int>->Null<Int>, n:Int):Int {\n"
				+ "\t\tvar p = f(new Pt(n));\n"
				+ "\t\tvar v = g(n > 0 ? n : null);\n"
				+ "\t\treturn p.x + (v == null ? 0 : v);\n"
				+ "\t}\n"
				+ "}\n");
			files.set("Main.hx",
				"class Main {\n"
				+ "\tstatic function main():Int {\n"
				+ "\t\tvar pf:Array<Pt->Pt> = [Ops.bumpPt];\n"
				+ "\t\tvar nf:Array<Null<Int>->Null<Int>> = [Ops.bumpInt];\n"
				+ "\t\treturn Caller.run(pf[0], nf[0], 20);\n"
				+ "\t}\n"
				+ "}\n");
		});
		if (failures.length > 0)
			throw failures.join("\n");
		println("PASS: nullable callable ABI lowers Null<Struct> and Null<Scalar> closures unboxed across HL/Wasm32/Wasm-GC and passes warm --check-reuse edits");
	}
}
