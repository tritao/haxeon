import compiler.CompileOptions;
import compiler.Compiler;
import haxe.io.Path;
import sys.FileSystem;
import sys.io.File;

/**
 * Regression test for two IR lowering/rewrite fixes:
 * 1. Nullable value-struct receiver field chains under nullSafety="warn" (IrBodyLowering.lowerOwnerReceiver).
 * 2. Per-element-type value-array slot namespaces remaining stable across incremental edits
 *    (IrValueArrayProgramRewrite.ValueArrayProgramState).
 */
class NullableStructAndValueArrayMain {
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
		var root = Path.join([
			Sys.getEnv("TMPDIR") ?? "/tmp",
			'haxeon-nullable-struct-va-${Std.int(Sys.time() * 1000)}-${Std.random(1000000)}'
		]);
		FileSystem.createDirectory(root);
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
		} catch (error:haxe.Exception) {
			remove(root);
			throw error;
		}
		remove(root);
		Sys.println("PASS: nullable struct receiver lowering and per-type value-array slot namespaces");
	}

	static function remove(path:String):Void {
		if (!FileSystem.exists(path)) return;
		if (FileSystem.isDirectory(path)) {
			for (entry in FileSystem.readDirectory(path)) remove(Path.join([path, entry]));
			FileSystem.deleteDirectory(path);
		} else FileSystem.deleteFile(path);
	}
}
