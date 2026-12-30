using compiler.compilation.BackendArtifact.BackendArtifacts;
import compiler.Compiler.CompileResult;
import compiler.driver.CompilerArguments;
import compiler.driver.CompilerDriver;
import compiler.driver.CompilerSession;
import platform.HostFiles;
import runtime.SystemRandom;

/**
 * A live edit lowers again only the functions it regenerated. A function in an untouched file that inlined the same
 * library code as the edited function keeps its lowering: re-lowering every function that touched a file a
 * regenerated function touched redid most of the editor on each edit, for identical bytes.
 */
class LiveLoweringReuseMain {
	static function main():Void {
		var root = HostFiles.fullPath(".") + "/out/live-lowering-reuse-test-" + SystemRandom.next(0x3fffffff);
		HostFiles.createDirectory(root);
		var lib = root + "/Lib.hx",
			edited = root + "/Edited.hx",
			other = root + "/Other.hx",
			main = root + "/Main.hx",
			output = root + "/main.hl";
		HostFiles.writeText(lib, "class Lib { public static function twice(value:Int):Int { return value * 2; } }");
		HostFiles.writeText(edited, "class Edited { public static function value():Int { return Lib.twice(3); } }");
		HostFiles.writeText(other, "class Other { public static function value():Int { return Lib.twice(5); } }");
		HostFiles.writeText(main,
			"class Main { public static function main():Int { return Edited.value() + Other.value(); } }");
		var args = [
			"--target=hl",
			"--entry=Main",
			"--root=" + root,
			"--live",
			"--output=" + output,
			main,
			lib,
			edited,
			other
		],
			session = new CompilerSession();
		function compile()
			return CompilerDriver.compile(CompilerArguments.parse(args), _ -> {}, session);
		var initial = compile();
		HostFiles.writeText(edited, "class Edited { public static function value():Int { return Lib.twice(4); } }");
		var changed = compile();
		expect(functionByName(initial, "Edited.value") != functionByName(changed, "Edited.value"),
			"the edited function must be lowered again");
		expect(functionByName(initial, "Other.value") == functionByName(changed, "Other.value"),
			"a function in an untouched file must keep its lowering, even if it inlined the same code as the edited function");
		for (path in HostFiles.readDirectory(root))
			HostFiles.deleteFile(root + "/" + path);
		HostFiles.deleteDirectory(root);
		println("PASS: a live edit lowers again only the functions it regenerated");
	}

	static function functionByName(result:CompileResult, name:String):compiler.backend.hl.HlFunction {
		var module = result.artifact.hashLink().module, position = module.functionNames.indexOf(name);
		if (position < 0)
			throw 'Missing lowered function "$name"';
		return module.functions[position];
	}

	static function expect(condition:Bool, message:String):Void {
		if (!condition)
			throw message;
	}
}
