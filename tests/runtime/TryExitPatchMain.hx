using compiler.compilation.BackendArtifact.BackendArtifacts;
import compiler.Compiler;
import std.code.LoadedModule;
import std.code.Patch;

/** A function that leaves a try body early closes its trap on each exit path, and must still be patchable. */
class TryExitPatchMain {
	static function main():Void {
		var compiler = new Compiler("stdlib");
		compiler.livePatching = true;
		var program = (early:Int,
			late:Int) -> "class Gate { public static var open:Bool = true; public static function pick():Int { try { if (open) return "
			+ early
			+ "; open = true; } catch (error:Dynamic) { return 0; } return "
			+ late
			+ "; } } function main():Int { var first = Gate.pick(); Gate.open = false; return first * 100 + Gate.pick(); }";
		compiler.update("Main.hx", program(1, 2));
		var first = compiler.compile("Main"),
			live = LoadedModule.load(first.artifact.hashLink().hashLinkBytes().flatten(),
				first.artifact.hashLink().runtimeIdentity).unwrap(),
			mainId = live.requireFunctionId("Main.main");
		if (live.callInt(mainId) != 102)
			throw "The early-exit program did not run correctly before the edit";
		compiler.update("Main.hx", program(3, 4));
		var changed = compiler.compile("Main");
		if (changed.requiresReload || changed.artifact.hashLink().patchBytes == null)
			throw "A body edit did not produce a compatible patch";
		live.apply(new Patch(first.revision, changed.revision,
			Needed.present(changed.artifact.hashLink().patchBytes, "patch bytes"),
			changed.changedFunctions)).unwrap();
		// The first run left Gate.open true again, so the patched body takes the early exit and then the late one.
		if (live.callInt(mainId) != 304)
			throw "The patched function kept its old body";
		live.dispose();
		Sys.println("PASS: a function that leaves a try body early is patchable");
	}
}
