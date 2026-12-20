import compiler.compilation.BackendArtifact.BackendArtifacts;
import compiler.Compiler; // @formatter:off: the debugger test addresses this file by line
import std.code.LoadedModule;
import std.code.Patch;

class DapHotReloadProbe {
	static function disposeLoaded(loaded:std.code.LoadedModule):Void
		loaded.dispose();

	// Where a DAP driver breaks to look at the module before the probe goes on (the DAP hot-reload test). The runtime itself needs no
	// pause: loading, patching and retiring a module each wait for the attached debugger to acknowledge the change.
	static function checkpoint(stage:String):Void {}

	// The test's revisions of Value.hx (its path is the second argument), as the test writes them: first indented by spaces
	// and returning 42 (when loaded), then as written (43), then returning 44.
	static function main() {
		var compiler = new Compiler(Sys.args()[0]), source = sys.io.File.getContent(Sys.args()[1]);
		// The probe patches the module it loaded, which takes the revisions only a live-patching build counts.
		compiler.livePatching = true;
		compiler.update("Value.hx", StringTools.replace(StringTools.replace(source, "var result = 43;", "var result = 42;"), "\t", "  "));
		compiler.update("Main.hx", "function main():Int { return Value.value(); }");
		var initial = compiler.compile("Main");
		var loaded = LoadedModule.load(BackendArtifacts.hashLinkBytes(BackendArtifacts.hashLink(initial.artifact)).flatten(), BackendArtifacts.hashLink(initial.artifact).runtimeIdentity).unwrap();
		var functionIndex = loaded.requireFunctionId("Value.value");
		checkpoint("loaded");
		var initialValue = loaded.callInt(functionIndex);

		compiler.update("Value.hx", source);
		var changed = compiler.compile("Main");
		compiler.update("Value.hx", StringTools.replace(source, "var result = 43;", "var result = 44;"));
		var changedAgain = compiler.compile("Main");
		loaded.apply(new Patch(initial.revision, changed.revision, BackendArtifacts.hashLink(changed.artifact).patchBytes, changed.changedFunctions)).unwrap();
		checkpoint("patched");
		var patchedValue = loaded.callInt(functionIndex);

		loaded.apply(new Patch(changed.revision, changedAgain.revision, BackendArtifacts.hashLink(changedAgain.artifact).patchBytes, changedAgain.changedFunctions)).unwrap();
		checkpoint("patchedAgain");
		var patchedAgainValue = loaded.callInt(functionIndex);
		disposeLoaded(loaded);
		LoadedModule.retryRetirements();
		checkpoint("retired");
		Sys.println('$initialValue -> $patchedValue -> $patchedAgainValue');
	}
}
