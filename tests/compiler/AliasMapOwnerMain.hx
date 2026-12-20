import compiler.CompileOptions;
import compiler.Compiler;
import haxe.io.Path;
import sys.FileSystem;
import sys.io.File;

/**
 * A structure a typedef names is an object of the program though nothing uses it, so the map owners and enum specializations its
 * fields hold are registered with it: a dependency package's typedef with a `Map<String, Array<String>>` field, and an
 * application's with an enum instance, build cold and again after an edit.
 */
class AliasMapOwnerMain {
	static final CODEC = "package lib;\n\n"
		+ "typedef Sources = {\n"
		+ "\tvar faces:Map<String, Array<String>>;\n"
		+ "}\n"
		+ "class Codec {\n"
		+ "\tpublic static function number(x:Int):Int return x * 2;\n"
		+ "\tpublic static function other(s:Sources):Bool return s.faces.exists(\"a\");\n"
		+ "}\n";

	static function app(value:Int):String
		return "enum Choice<T> { Some(v:T); None; }\n"
			+ "typedef Local = {\n"
			+ "\tvar choice:Choice<Array<Float>>;\n"
			+ "\tvar names:Map<Int, Array<String>>;\n"
			+ "}\n"
			+ 'class Main { static function main():Int return lib.Codec.number($value); }\n';

	static function main():Void {
		var root = Path.join([
			Sys.getEnv("TMPDIR") ?? "/tmp",
			'haxeon-alias-map-owner-${Std.int(Sys.time() * 1000)}-${Std.random(1000000)}'
		]);
		FileSystem.createDirectory(Path.join([root, "lib"]));
		File.saveContent(Path.join([root, "lib", "Codec.hx"]), CODEC);
		try {
			var session = new Compiler("stdlib");
			session.livePatching = false;
			session.options = new CompileOptions({checkReuse: true, keepSession: true});
			session.addSourceRoot(root, true);
			for (value in [21, 20]) {
				session.update("Main.hx", app(value));
				var result = session.compile("Main");
				var code = GeneratedProgramRunner.exitCode(result);
				if (code != value * 2)
					throw 'expected ${value * 2}, got $code';
				assertMapOwner(result.ir, "String");
				assertMapOwner(result.ir, "Int");
			}
		} catch (error:haxe.Exception) {
			remove(root);
			throw error;
		}
		remove(root);
		Sys.println("PASS: an unused typedef's map owners and enum specializations are registered");
	}

	/** The program has the `HashMap` owner of `key` keys to arrays, which it stores as shared references. */
	static function assertMapOwner(program:compiler.ir.Ir.IrProgram, key:String):Void {
		var suffix = ']<$key,abstract:runtime.SharedReference<>>';
		for (object in program.objects)
			if (object.name.indexOf("$owner:std.collections.HashMap[") >= 0
				&& StringTools.endsWith(object.name, suffix))
				return;
		throw 'no HashMap owner for $key keys to arrays';
	}

	static function remove(path:String):Void {
		if (!FileSystem.exists(path))
			return;
		if (FileSystem.isDirectory(path)) {
			for (entry in FileSystem.readDirectory(path))
				remove(Path.join([path, entry]));
			FileSystem.deleteDirectory(path);
		} else
			FileSystem.deleteFile(path);
	}
}
