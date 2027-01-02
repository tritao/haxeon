import compiler.CompileOptions;
import compiler.Compiler;
import compiler.NullSafetyRule;
import compiler.core.Paths;
import compiler.ir.IrVerifier;
import platform.HostFiles;
import runtime.SystemRandom;
import std.process.Environment;
import std.time.Clock;

/**
 * Regression test for nullable struct + value-array IR lowering/rewrite fixes:
 * 1. Nullable value-struct receiver field chains under nullSafety="warn" (IrBodyLowering.lowerOwnerReceiver).
 * 2. Per-element-type value-array slot namespaces remaining stable across incremental edits
 *    (IrValueArrayProgramRewrite.ValueArrayProgramState).
 * 3. Array-place method specialization (`IrValueArrayPlaceMethods`) and place rewrite (`IrValueArrayPlaceRewrite`)
 *    handling `$optional-field:*` calls, nested optional-struct mutations, general nullable-scalar producers/consumers,
 *    and escaping aliases (e.g. `InstanceClosure`).
 */
class NullableStructAndValueArrayMain {
	static final ELEMENT_RECEIVER = "struct Handler<F> {\n"
		+ "\tfinal cell:Cell<F>;\n"
		+ "\tpublic var call(get, never):F;\n"
		+ "\tfunction get_call():F return cell.target;\n"
		+ "\tpublic function new(call:F) this.cell = new Cell(call);\n"
		+ "}\n"
		+ "class Cell<F> { public var target:F; public function new(target:F) this.target = target; }\n"
		+ "struct Item {\n"
		+ "\tpublic final label:String;\n"
		+ "\tpublic final onSelect:Null<Handler<Void->Void>>;\n"
		+ "\tpublic function new(label:String, ?onSelect:Void->Void) {\n"
		+ "\t\tthis.label = label;\n"
		+ "\t\tthis.onSelect = onSelect == null ? null : new Handler(onSelect);\n"
		+ "\t}\n"
		+ "}\n"
		+ "class Main {\n"
		+ "\tstatic function main():Int {\n"
		+ "\t\tvar hits = 0, actions = [new Item(\"a\"), new Item(\"b\", () -> hits += 9)];\n"
		+ "\t\tactions[1].onSelect.call();\n"
		+ "\t\treturn hits;\n"
		+ "\t}\n"
		+ "}\n";

	static function minimalOptionalPlaceSource(presentValue:Bool):String
		return "struct Vec2 {\n"
			+ "\tpublic var x:Int;\n"
			+ "\tpublic function new(x:Int) this.x = x;\n"
			+ "\tpublic function score():Int return x;\n"
			+ "}\n"
			+ "struct Frame {\n"
			+ "\tpublic var aux:Null<Vec2>;\n"
			+ "\tpublic function new(aux:Null<Vec2>) this.aux = aux;\n"
			+ "\tpublic function digest():Int return aux == null ? 0 : aux.score();\n"
			+ "}\n"
			+ "function main():Int {\n"
			+ "\tvar frames:Array<Frame> = [new Frame(" + (presentValue ? "new Vec2(7)" : "null") + ")];\n"
			+ "\treturn frames[0].digest();\n"
			+ "}\n";

	static final OPTIONAL_PLACE_METHODS_FULL = "function mkOptInt():Null<Int> return 2;\n"
		+ "function useOptInt(v:Null<Int>):Int return v ?? 0;\n"
		+ "struct Vec2 {\n"
		+ "\tpublic var x:Int;\n"
		+ "\tpublic var note:Null<Int>;\n"
		+ "\tpublic function new(x:Int, ?note:Int) { this.x = x; this.note = note; }\n"
		+ "\tpublic function score():Int return x + (note ?? 0);\n"
		+ "\tpublic function bump(d:Int):Int { x += d; return x; }\n"
		+ "}\n"
		+ "struct Sub {\n"
		+ "\tpublic var aux:Null<Vec2>;\n"
		+ "\tpublic function new(aux:Null<Vec2>) this.aux = aux;\n"
		+ "}\n"
		+ "struct Frame {\n"
		+ "\tpublic var aux:Null<Vec2>;\n"
		+ "\tpublic var tag:Null<Int>;\n"
		+ "\tpublic var sub:Sub;\n"
		+ "\tpublic function new(aux:Null<Vec2>, ?tag:Int) { this.aux = aux; this.tag = tag; this.sub = new Sub(aux); }\n"
		+ "\tpublic function digest():Int return aux == null ? 0 : aux.score();\n"
		+ "\tpublic function subDigest():Int return sub.aux == null ? 0 : sub.aux.score();\n"
		+ "\tpublic function bumpAux(d:Int):Int return aux == null ? 0 : aux.bump(d);\n"
		+ "\tpublic function getAux():Null<Vec2> return aux;\n"
		+ "\tpublic function setAux(v:Null<Vec2>):Void this.aux = v;\n"
		+ "\tpublic function setTag(v:Null<Int>):Void this.tag = v;\n"
		+ "\tpublic function setTagFromCall():Void this.tag = mkOptInt();\n"
		+ "\tpublic function getTag():Null<Int> return tag;\n"
		+ "\tpublic function passTag():Int return useOptInt(tag);\n"
		+ "\tpublic function getTagClosure():Void->Int return this.passTag;\n"
		+ "}\n"
		+ "struct Leaf {\n"
		+ "\tpublic var x:Int;\n"
		+ "\tpublic function new(x:Int) this.x = x;\n"
		+ "\tpublic function bump(d:Int):Int { x += d; return x; }\n"
		+ "}\n"
		+ "struct Mid {\n"
		+ "\tpublic var leaf:Null<Leaf>;\n"
		+ "\tpublic function new(leaf:Null<Leaf>) this.leaf = leaf;\n"
		+ "\tpublic function bumpLeaf(d:Int):Int return leaf == null ? 0 : leaf.bump(d);\n"
		+ "}\n"
		+ "struct Outer {\n"
		+ "\tpublic var mid:Null<Mid>;\n"
		+ "\tpublic function new(mid:Null<Mid>) this.mid = mid;\n"
		+ "\tpublic function run(d:Int):Int return mid == null ? 0 : mid.bumpLeaf(d);\n"
		+ "}\n"
		+ "struct Writer {\n"
		+ "\tpublic var pad:Int;\n"
		+ "\tpublic function new() this.pad = 0;\n"
		+ "\tpublic function writeAux(frames:Array<Frame>, i:Int, v:Null<Vec2>):Void frames[i].aux = v;\n"
		+ "}\n"
		+ "function main():Int {\n"
		+ "\tvar frames:Array<Frame> = [new Frame(new Vec2(4, 1), 3), new Frame(null, null)];\n"
		+ "\tvar d0 = frames[0].digest();\n"
		+ "\tvar d1 = frames[1].digest();\n"
		+ "\tvar b0 = frames[0].bumpAux(3);\n"
		+ "\tvar d0After = frames[0].digest();\n"
		+ "\tvar sd0 = frames[0].subDigest();\n"
		+ "\tframes[1].setAux(new Vec2(2, 1));\n"
		+ "\tvar g1 = frames[1].getAux();\n"
		+ "\tvar x1 = g1 == null ? 0 : g1.score();\n"
		+ "\tvar writer = new Writer();\n"
		+ "\twriter.writeAux(frames, 1, null);\n"
		+ "\tvar d1Cleared = frames[1].digest();\n"
		+ "\tframes[1].setTag(4);\n"
		+ "\tvar t1 = frames[1].getTag() ?? 0;\n"
		+ "\tframes[1].setTagFromCall();\n"
		+ "\tvar t1Call = frames[1].getTagClosure()();\n"
		+ "\tvar optFrames:Array<Null<Frame>> = [new Frame(new Vec2(1, 0), null), null];\n"
		+ "\tvar of0 = optFrames[0] == null ? 0 : optFrames[0].digest();\n"
		+ "\tvar outers:Array<Outer> = [new Outer(new Mid(new Leaf(2))), new Outer(null)];\n"
		+ "\tvar o0 = outers[0].run(1);\n"
		+ "\tvar o0After = outers[0].mid == null || outers[0].mid.leaf == null ? 0 : outers[0].mid.leaf.x;\n"
		+ "\tvar o1 = outers[1].run(1);\n"
		+ "\t// 5 + 0 + 7 + 8 + 5 + 3 + 0 + 4 + 2 + 1 + 3 + 3 + 0 = 41 (+ 1 for null check) = 42\n"
		+ "\treturn d0 + d1 + b0 + d0After + sd0 + x1 + d1Cleared + t1 + t1Call + of0 + o0 + o0After + o1 + (frames[1].aux == null ? 1 : 0);\n"
		+ "}\n";

	static function source(includeExtraArray:Bool):String {
		var extra = includeExtraArray
			? "struct Extra { public final x:Int; public function new(x:Int) this.x = x; }\n"
			: "";
		var extraUse = includeExtraArray
			? "\t\tvar ex:Array<Extra> = [new Extra(1)];\n\t\tex.unshift(new Extra(2));\n\t\ttotal += ex.length;\n"
			: "";
		return "struct Inner { public final id:Int; public function new(id:Int) this.id = id; }\n"
			+ "struct Outer { public final inner:Inner; public function new(inner:Inner) this.inner = inner; }\n"
			+ "struct Item { public final a:Int; public final b:Int; public function new(a:Int, b:Int) { this.a = a; this.b = b; } }\n"
			+ extra
			+ "class Main {\n"
			+ "\tstatic function readId(o:Null<Outer>):Int {\n"
			+ "\t\tvar inner = o == null ? null : o.inner;\n"
			+ "\t\treturn inner == null ? 0 : inner.id;\n"
			+ "\t}\n"
			+ "\tstatic function main():Int {\n"
			+ "\t\tvar items:Array<Item> = [new Item(10, 20)];\n"
			+ "\t\titems.unshift(new Item(3, 4));\n"
			+ "\t\tvar total = readId(new Outer(new Inner(7))) + readId(null) + items[0].a + items[1].b;\n"
			+ extraUse
			+ "\t\treturn total;\n"
			+ "\t}\n"
			+ "}\n";
	}

	static function verifyWasmGc(source:String, expected:Int, inlining:Bool, root:String, label:String):Void {
		var c = new Compiler("stdlib");
		c.livePatching = false;
		c.configure("nullable-struct-va", "nullable-struct-va", compiler.backend.BackendTargets.defines("wasm-gc"));
		c.options = new CompileOptions({verifyIr: true, inlining: inlining});
		c.update("Main.hx", source);
		var result = c.compile("Main");
		IrVerifier.verify(result.ir);
		var bytes = new compiler.backend.wasm.WasmBackend().compile(result.ir, {
			target: WasmGc,
			debugNames: true,
			developmentMetadata: !inlining
		}).bytes;
		var wasmPath = Paths.join([root, '$label-${inlining ? "rel" : "dev"}.wasm']);
		HostFiles.writeBytes(wasmPath, bytes);
		var script =
			'const fs=require("fs"); const i=new WebAssembly.Instance(new WebAssembly.Module(fs.readFileSync(process.argv[1]))); console.log(i.exports.main());';
		var process = new TestProcess("node", ["-e", script, wasmPath]),
			stdout = process.stdout.text().trim(),
			stderr = process.stderr.text(),
			status = process.exitCode();
		process.close();
		if (status != 0 || stdout != '$expected')
			throw 'Wasm-GC ($label, inlining=$inlining) expected $expected, got status=$status out="$stdout" err="$stderr"';
	}

	static function main():Void {
		var root = Paths.join([
			Environment.variable("TMPDIR") ?? "/tmp",
			'haxeon-nullable-struct-va-${Math.trunc(Clock.unixTime() * 1000)}-${SystemRandom.next(1000000)}'
		]);
		HostFiles.createDirectory(root);
		try {
			var session = new Compiler("stdlib");
			session.livePatching = false;
			session.options = new CompileOptions({checkReuse: true, keepSession: true});
			session.addSourceRoot(root, true);

			session.update("Main.hx", source(false));
			var first = session.compile("Main");
			var code1 = GeneratedProgramRunner.exitCode(first);
			if (code1 != 30) throw 'expected 30, got $code1';

			session.update("Main.hx", source(true));
			var second = session.compile("Main");
			var code2 = GeneratedProgramRunner.exitCode(second);
			if (code2 != 32) throw 'expected 32, got $code2';

			var unchecked = new Compiler("stdlib");
			unchecked.livePatching = false;
			unchecked.options = new CompileOptions({nullSafety: [new NullSafetyRule("", Off)]});
			unchecked.update("Main.hx", ELEMENT_RECEIVER);
			var code3 = GeneratedProgramRunner.exitCode(unchecked.compile("Main"));
			if (code3 != 9) throw 'expected 9, got $code3';

			// Exact minimal repro (present + null) with incremental reuse check, IR verification, and dev/release modes.
			for (inlining in [false, true]) {
				var placeSession = new Compiler("stdlib");
				placeSession.livePatching = false;
				placeSession.options = new CompileOptions({
					checkReuse: true,
					keepSession: true,
					verifyIr: true,
					inlining: inlining
				});
				placeSession.update("Main.hx", minimalOptionalPlaceSource(true));
				var presentRes = placeSession.compile("Main");
				IrVerifier.verify(presentRes.ir);
				var presentCode = GeneratedProgramRunner.exitCode(presentRes);
				if (presentCode != 7) throw 'minimal optional place (inlining=$inlining) expected 7, got $presentCode';

				placeSession.update("Main.hx", minimalOptionalPlaceSource(false));
				var nullRes = placeSession.compile("Main");
				IrVerifier.verify(nullRes.ir);
				var nullCode = GeneratedProgramRunner.exitCode(nullRes);
				if (nullCode != 0) throw 'minimal optional place null (inlining=$inlining) expected 0, got $nullCode';

				placeSession.update("Main.hx", OPTIONAL_PLACE_METHODS_FULL);
				var fullRes = placeSession.compile("Main");
				IrVerifier.verify(fullRes.ir);
				var fullCode = GeneratedProgramRunner.exitCode(fullRes);
				if (fullCode != 42) throw 'optional place methods full (inlining=$inlining) expected 42, got $fullCode';

				verifyWasmGc(minimalOptionalPlaceSource(true), 7, inlining, root, "min-present");
				verifyWasmGc(minimalOptionalPlaceSource(false), 0, inlining, root, "min-null");
				verifyWasmGc(OPTIONAL_PLACE_METHODS_FULL, 42, inlining, root, "full-matrix");
			}
		} catch (error:Exception) {
			remove(root);
			throw error;
		}
		remove(root);
		println("PASS: nullable struct receiver lowering and per-type value-array slot namespaces");
	}

	static function remove(path:String):Void {
		if (!HostFiles.exists(path)) return;
		if (HostFiles.isDirectory(path)) {
			for (entry in HostFiles.readDirectory(path)) remove(Paths.join([path, entry]));
			HostFiles.deleteDirectory(path);
		} else HostFiles.deleteFile(path);
	}
}
