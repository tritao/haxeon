using compiler.compilation.BackendArtifact.BackendArtifacts;

import compiler.CompileOptions;
import compiler.Compiler;

/**
 * A dependency's bodies are typed when the program reaches them, and no source names a class's `__init__`: it is a root of the
 * walk, as a static initializer is (`DemandedBodies.rootInitializers`), and what it calls is reached from it. An edit of the
 * dependency that takes it away or gives it leaves the module a fresh build writes.
 */
class LibraryClassInitMain {
	static final withInit =
		"class Registry { static var ready:Null<Int>; static function __init__():Void ready = made(); "
		+ "static function made():Int return 7; public static function use():Int return ready ?? 0; }";
	static final withCtorAndInit =
		"class Registry { public function new() {} static var ready:Null<Int>; "
		+ "static function __init__():Void ready = made(); "
		+ "static function made():Int return 7; public static function use():Int return ready ?? 0; }";
	static final withoutInit = "class Registry { static var ready:Null<Int>; "
		+ "static function made():Int return 7; public static function use():Int return ready ?? 0; }";
	static final withCtorWithoutInit = "class Registry { public function new() {} static var ready:Null<Int>; "
		+ "static function made():Int return 7; public static function use():Int return ready ?? 0; }";
	static final feature =
		"class Feature { static function __init__():Void Sink.add(10); public function new() {} }";
	static final sink =
		"class Sink { public static var total:Null<Int>; public static function add(n:Int):Void total = (total ?? 0) + n; }";
	static final user =
		"import Feature;\nclass User { public static final kept:Int = Registry.use() + (Sink.total ?? 0); }";
	static final entry = "function main():Int return User.kept;";

	static function newCompiler(registry:String, mainSource:String, check:Bool):Compiler {
		var compiler = new Compiler("stdlib");
		compiler.livePatching = false;
		compiler.options = new CompileOptions({checkReuse: check, inlining: false});
		compiler.addSourceRoot("stdlib");
		compiler.update("Sink.hx", sink, null, null, true);
		compiler.update("Feature.hx", feature, null, null, true);
		compiler.update("Registry.hx", registry, null, null, true);
		compiler.update("User.hx", user, null, null, true);
		compiler.update("Main.hx", mainSource);
		return compiler;
	}

	/** Builds with `registry` as the dependency's source: the program holds its `__init__`, runs it before `User.kept`, and matches a fresh build. */
	static function step(compiler:Compiler, registry:String, mainSource:String, present:Bool, expected:Int,
			label:String):Void {
		compiler.update("Registry.hx", registry, null, null, true);
		compiler.update("Main.hx", mainSource);
		var warm = compiler.compile("Main"), fresh = newCompiler(registry, mainSource, false).compile("Main");
		var names = [for (fn in warm.ir.functions) fn.name => true];
		for (name in ["Registry.__init__", "Registry.made"])
			if (names.exists(name) != present)
				throw '$label: the program ${present ? "leaves out" : "still holds"} $name';
		if (!names.exists("Feature.__init__"))
			throw '$label: the program leaves out imported-only Feature.__init__';
		var actual = GeneratedProgramRunner.exitCode(warm);
		if (actual != expected)
			throw '$label: expected exit code $expected, got $actual';
		if (BackendArtifacts.hashLinkBytes(BackendArtifacts.hashLink(warm.artifact)).flatten()
			.compare(BackendArtifacts.hashLinkBytes(BackendArtifacts.hashLink(fresh.artifact)).flatten()) != 0)
			throw '$label: the warm module differs from a fresh one';
	}

	static function main():Void {
		for (check in [false, true]) {
			var compiler = newCompiler(withInit, entry, check);
			step(compiler, withInit, entry, true, 17, "a first build");
			step(compiler, withoutInit, entry, false, 10, "an edit that takes __init__ away");
			step(compiler, withInit, entry, true, 17, "an edit that gives __init__");
			step(compiler, StringTools.replace(withInit, "7", "8"), entry, true, 18,
				"an edit of what __init__ calls");

			// A dependency class with an unconstructed constructor exercises settledModule() in DemandedBodies.
			var ctorCompiler = newCompiler(withCtorAndInit, entry, check);
			step(ctorCompiler, withCtorAndInit, entry, true, 17, "a first build with constructor");
			step(ctorCompiler, withCtorAndInit, "function main():Int return User.kept + 1;", true, 18,
				"an entry edit while dependency with constructor is settled");
			step(ctorCompiler, withCtorWithoutInit, "function main():Int return User.kept + 1;", false, 11,
				"an edit that takes __init__ away on class with constructor");
			step(ctorCompiler, withCtorAndInit, entry, true, 17,
				"an edit that gives __init__ back on class with constructor");
		}
		Sys.println("PASS: a dependency's class __init__ is in the program, runs before static initializers, and edits of it match a fresh build");
	}
}
