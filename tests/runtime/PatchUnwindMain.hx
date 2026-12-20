using compiler.compilation.BackendArtifact.BackendArtifacts;
import compiler.Compiler;
import std.code.LoadedModule;
import std.code.Patch;

/**
 * Windows walks exception stacks with the unwind tables the JIT registers, so patched code needs its own table and must
 * leave the module's table alone: a patched function that throws still reports itself and the unpatched frames below it.
 */
class PatchUnwindMain {
	static function main():Void {
		var compiler = new Compiler("stdlib");
		compiler.livePatching = true;
		var program = (message:String) -> "import std.StackTrace;\n"
			+ "@:noReturn function fail():Void { throw '"
			+ message
			+ "'; }\n"
			+ "function probe():Int { try { fail(); } catch (error:Dynamic) { var stack = StackTrace.toString(StackTrace.exceptionStack());"
			+ " return (stack.indexOf('fail') >= 0 ? 1 : 0) + (stack.indexOf('probe') >= 0 ? 2 : 0) + (stack.indexOf('main') >= 0 ? 4 : 0); } }\n"
			+ "function main():Int { return probe(); }\n";
		compiler.update("Main.hx", program("boom"));
		var first = compiler.compile("Main"),
			live = LoadedModule.load(first.artifact.hashLink().hashLinkBytes().flatten(),
				first.artifact.hashLink().runtimeIdentity).unwrap(),
			mainId = live.requireFunctionId("Main.main");
		var before = live.callInt(mainId);
		if (before != 7)
			throw 'The exception stack is incomplete before any patch: $before';
		compiler.update("Main.hx", program("bang"));
		var changed = compiler.compile("Main");
		if (changed.requiresReload || changed.artifact.hashLink().patchBytes == null)
			throw "Editing the thrown message did not produce a patch";
		live.apply(new Patch(first.revision, changed.revision,
			Needed.present(changed.artifact.hashLink().patchBytes, "patch bytes"),
			changed.changedFunctions)).unwrap();
		var after = live.callInt(mainId);
		if (after != 7)
			throw 'The exception stack lost frames after a patch: $after';
		live.dispose();
		Sys.println("PASS: exception stacks walk through patched code and the frames below it");
	}
}
