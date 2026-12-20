using compiler.compilation.BackendArtifact.BackendArtifacts;
import compiler.Compiler;
import std.code.LoadedModule;
import std.code.Patch;

/** An array write lowers to the array's data pointer and a memory store (ORefData, OSetMem), which a patch must accept as
	the module load does. */
class ArrayWritePatchMain {
	static function main():Void {
		var compiler = new Compiler("stdlib");
		compiler.livePatching = true;
		var program =
			(value:Int) -> "class Slots { public static function run():Int { var slots = [0, 0, 0]; slots[1] = "
			+ value
			+ "; return slots[1] + slots.length; } } function main():Int { return Slots.run(); }";
		compiler.update("Main.hx", program(9));
		var first = compiler.compile("Main"),
			live = LoadedModule.load(first.artifact.hashLink().hashLinkBytes().flatten(),
				first.artifact.hashLink().runtimeIdentity).unwrap(),
			mainId = live.requireFunctionId("Main.main");
		if (live.callInt(mainId) != 12)
			throw "The array-write program did not run correctly before the edit";
		compiler.update("Main.hx", program(20));
		var changed = compiler.compile("Main");
		if (changed.requiresReload || changed.artifact.hashLink().patchBytes == null)
			throw "A body edit did not produce a compatible patch";
		live.apply(new Patch(first.revision, changed.revision,
			Needed.present(changed.artifact.hashLink().patchBytes, "patch bytes"),
			changed.changedFunctions)).unwrap();
		if (live.callInt(mainId) != 23)
			throw "The patched function kept its old body";
		live.dispose();
		// The runtime fast paths also introduce Ref/Unref/Setref/RefOffset instructions and Ref types in patches.
		var fastCompiler = new Compiler("stdlib");
		fastCompiler.livePatching = true;
		var fastProgram =
			(value:Int) -> 'import std.bytes.Bytes; function main():Int {var a=[0,0,0];a.resize(0);var b=Bytes.alloc(1);a.push($value);b.set(0,a[0]);return b.get(0);}';
		fastCompiler.update("Main.hx", fastProgram(9));
		var initialFast = fastCompiler.compile("Main");
		var fastLive = LoadedModule.load(initialFast.artifact.hashLink().hashLinkBytes().flatten(),
			initialFast.artifact.hashLink().runtimeIdentity).unwrap();
		var fastMain = fastLive.requireFunctionId("Main.main");
		if (fastLive.callInt(fastMain) != 9)
			throw "Initial inline runtime operations failed";
		fastCompiler.update("Main.hx", fastProgram(42));
		var editedFast = fastCompiler.compile("Main");
		if (editedFast.requiresReload || editedFast.artifact.hashLink().patchBytes == null)
			throw "Inline runtime operations did not produce a patch";
		fastLive.apply(new Patch(initialFast.revision, editedFast.revision,
			Needed.present(editedFast.artifact.hashLink().patchBytes, "patch bytes"),
			editedFast.changedFunctions)).unwrap();
		if (fastLive.callInt(fastMain) != 42)
			throw "Patched inline runtime operations failed";
		fastLive.dispose();
		Sys.println("PASS: array writes and inline array/byte operations are patchable");
	}
}
