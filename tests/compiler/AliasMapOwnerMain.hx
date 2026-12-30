import compiler.CompileOptions;
import compiler.Compiler;
import compiler.core.Paths;
import platform.HostFiles;
import runtime.SystemRandom;
import std.process.Environment;
import std.time.Clock;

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
		var root = Paths.join([
			Environment.variable("TMPDIR") ?? "/tmp",
			'haxeon-alias-map-owner-${Math.trunc(Clock.unixTime() * 1000)}-${SystemRandom.next(1000000)}'
		]);
		HostFiles.createDirectory(Paths.join([root, "lib"]));
		HostFiles.writeText(Paths.join([root, "lib", "Codec.hx"]), CODEC);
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
		} catch (error:Exception) {
			remove(root);
			throw error;
		}
		remove(root);
		println("PASS: an unused typedef's map owners and enum specializations are registered");
	}

	/** The program has the `HashMap` owner of `key` keys to arrays, which it stores as shared references. */
	static function assertMapOwner(program:compiler.ir.Ir.IrProgram, key:String):Void {
		var suffix = ']<$key,abstract:runtime.SharedReference<>>';
		for (object in program.objects)
			if (object.name.contains("$owner:std.collections.HashMap[")
				&& object.name.endsWith(suffix))
				return;
		throw 'no HashMap owner for $key keys to arrays';
	}

	static function remove(path:String):Void {
		if (!HostFiles.exists(path))
			return;
		if (HostFiles.isDirectory(path)) {
			for (entry in HostFiles.readDirectory(path))
				remove(Paths.join([path, entry]));
			HostFiles.deleteDirectory(path);
		} else
			HostFiles.deleteFile(path);
	}
}
