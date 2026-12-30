import compiler.CompileOptions;
import compiler.Compiler;
import compiler.NullSafetyRule;
import compiler.core.Paths;
import platform.HostFiles;
import runtime.SystemRandom;
import std.process.Environment;
import std.time.Clock;

/**
 * Regression test for two IR lowering/rewrite fixes:
 * 1. Nullable value-struct receiver field chains under nullSafety="warn" (IrBodyLowering.lowerOwnerReceiver).
 * 2. Per-element-type value-array slot namespaces remaining stable across incremental edits
 *    (IrValueArrayProgramRewrite.ValueArrayProgramState).
 * The first also covers a getter called on a nullable struct field of an array element, which the array rewrite reads in
 * place: the receiver has to be unwrapped before it.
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
