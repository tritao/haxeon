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
	static final withoutInit = "class Registry { static var ready:Null<Int>; "
		+ "static function made():Int return 7; public static function use():Int return ready ?? 0; }";
	static final user = "class User { public static final kept:Int = Registry.use(); }";
	static final entry = "function main():Int return User.kept;";

	static function newCompiler(registry:String, check:Bool):Compiler {
		var compiler = new Compiler("stdlib");
		compiler.livePatching = false;
		compiler.options = new CompileOptions({checkReuse: check, inlining: false});
		compiler.addSourceRoot("stdlib");
		compiler.update("Registry.hx", registry, null, null, true);
		compiler.update("User.hx", user, null, null, true);
		compiler.update("Main.hx", entry);
		return compiler;
	}

	/** Builds with `registry` as the dependency's source: the program holds its `__init__` and what that calls when `present`. */
	static function step(compiler:Compiler, registry:String, present:Bool, label:String):Void {
		compiler.update("Registry.hx", registry, null, null, true);
		var warm = compiler.compile("Main"), fresh = newCompiler(registry, false).compile("Main");
		var names = [for (fn in warm.ir.functions) fn.name => true];
		for (name in ["Registry.__init__", "Registry.made"])
			if (names.exists(name) != present)
				throw '$label: the program ${present ? "leaves out" : "still holds"} $name';
		if (BackendArtifacts.hashLinkBytes(BackendArtifacts.hashLink(warm.artifact)).flatten()
			.compare(BackendArtifacts.hashLinkBytes(BackendArtifacts.hashLink(fresh.artifact)).flatten()) != 0)
			throw '$label: the warm module differs from a fresh one';
	}

	static function main():Void {
		for (check in [false, true]) {
			var compiler = newCompiler(withInit, check);
			step(compiler, withInit, true, "a first build");
			step(compiler, withoutInit, false, "an edit that takes __init__ away");
			step(compiler, withInit, true, "an edit that gives __init__");
			step(compiler, StringTools.replace(withInit, "7", "8"), true, "an edit of what __init__ calls");
		}
		Sys.println("PASS: a dependency's class __init__ is in the program, and edits of it match a fresh build");
	}
}
