using compiler.compilation.BackendArtifact.BackendArtifacts;
import compiler.Compiler;
import std.code.LoadedModule;
import std.code.Patch;

class GdbPatchCoreMain {
	static function main():Void {
		var compiler = new Compiler(TestStdlib.root());
		compiler.livePatching = true;
		compiler.update("PatchCrash.hx",
			'@:hlNative("patch_core") extern class PatchCrash { static function fault(address:Int):Void; }');
		compiler.update("CrashPoint.hx", "function run():Int { PatchCrash.fault(0); return 42; }");
		compiler.update("Main.hx", "function main():Int { return CrashPoint.run(); }");
		var initial = compiler.compile("Main"),
			live = LoadedModule.load(initial.artifact.hashLink().hashLinkBytes().flatten(),
				initial.artifact.hashLink().runtimeIdentity).unwrap(),
			runId = live.requireFunctionId("CrashPoint.run");
		if (live.callInt(runId) != 42)
			throw "initial crash probe returned the wrong value";
		var generationOneSource = [for (_ in 0...8) ""].join("\n")
			+ "\nfunction run():Int { PatchCrash.fault(0); return 43; }";
		compiler.update("CrashPoint.hx", generationOneSource);
		var generationOne = compiler.compile("Main");
		if (generationOne.requiresReload || generationOne.artifact.hashLink().patchBytes == null)
			throw "first crash probe edit did not produce a hot patch";
		live.apply(new Patch(initial.revision, generationOne.revision,
			Needed.present(generationOne.artifact.hashLink().patchBytes, "patch bytes"),
			generationOne.changedFunctions)).unwrap();
		if (live.callInt(runId) != 43)
			throw "first crash probe patch returned the wrong value";
		var generationTwoSource = [for (_ in 0...16) ""].join("\n")
			+ "\nfunction run():Int { PatchCrash.fault(1); return 44; }";
		compiler.update("CrashPoint.hx", generationTwoSource);
		var generationTwo = compiler.compile("Main");
		if (generationTwo.requiresReload || generationTwo.artifact.hashLink().patchBytes == null)
			throw "second crash probe edit did not produce a hot patch";
		live.apply(new Patch(generationOne.revision, generationTwo.revision,
			Needed.present(generationTwo.artifact.hashLink().patchBytes, "patch bytes"),
			generationTwo.changedFunctions)).unwrap();
		live.callInt(runId);
	}
}
