using compiler.compilation.BackendArtifact.BackendArtifacts;
import compiler.Compiler;
import runtime.ValueText;

/**
 * An edit that declares a runtime native with another signature publishes a fresh module: the running module's code calls
 * the native as it was declared before.
 */
class ChangedNativeLayoutMain {
	static function main():Void {
		var compiler = new Compiler("stdlib");
		compiler.livePatching = true;
		var program = (result:String) -> 'extern class Counts {\n'
			+ '\t@:hlNative("haxeon_runtime", "__collector_collections") public static function collections():$result;\n'
			+ '}\n'
			+ 'function main():Int { var count = Counts.collections(); return 42; }\n';
		compiler.update("Main.hx", program("Float"));
		compiler.compile("Main");
		compiler.update("Main.hx", program("Int64"));
		var after = compiler.compile("Main");
		var reasons = [for (reason in after.reloadReasons) ValueText.of(reason)].join(", ");
		if (!after.requiresReload || after.artifact.hashLink().patchBytes != null)
			throw 'Changing a native\'s signature patched the running module: $reasons';
		if (!reasons.contains("runtime natives changed"))
			throw 'The reload does not name the changed native: $reasons';
		println("PASS: a native declared with another signature publishes a fresh module");
	}
}
