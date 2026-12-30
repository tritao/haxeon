using compiler.compilation.BackendArtifact.BackendArtifacts;
import compiler.Compiler;
import runtime.ValueText;
import std.code.LoadedModule;
import std.code.Patch;

/**
 * Lambdas are named by where they are written, not by their position among the lambdas of their function, so an edit that adds
 * a lambda beside others patches the running module: closures it made before the edit keep their code, and an edited lambda
 * that captures the same variables updates in place, stored closures included.
 */
class AddedLambdaPatchMain {
	static function main():Void {
		var program = (extra:String, times:String) -> "class Panel {\n"
			+ "  public var handlers:Array<Int->Int> = [];\n"
			+ "  public function new() build();\n"
			+ "  function build():Void {\n"
			+ "    var scale = 3;\n"
			+ "    var inc = (x:Int) -> x + 1;\n"
			+ "    handlers.push(inc);\n"
			+ extra
			+ "    var times = (x:Int) -> " + times + ";\n"
			+ "    handlers.push(times);\n"
			+ "  }\n"
			+ "  public function run():Int {\n"
			+ "    var total = 0;\n"
			+ "    for (handler in handlers) total += handler(10);\n"
			+ "    return total;\n"
			+ "  }\n"
			+ "}\n"
			+ "class Holder { public static var panel:Null<Panel> = null; }\n"
			+ "function main():Int {\n"
			+ "  var kept = Holder.panel;\n"
			+ "  if (kept == null) { kept = new Panel(); Holder.panel = kept; }\n"
			+ "  return kept.run() * 100 + new Panel().run();\n"
			+ "}\n";
		var compiler = new Compiler("stdlib");
		compiler.livePatching = true;
		compiler.update("Main.hx", program("", "x * scale"));
		var build = compiler.compile("Main"),
			live = LoadedModule.load(build.artifact.hashLink().hashLinkBytes().toBytes(),
				build.artifact.hashLink().runtimeIdentity).unwrap(),
			mainId = live.requireFunctionId("Main.main");
		var before = live.callInt(mainId);
		if (before != 4141)
			throw 'The program returned $before instead of 4141 before the edit';
		compiler.update("Main.hx",
			program("    var minus = (x:Int) -> x - 4;\n    handlers.push(minus);\n", "x * scale + 1"));
		var changed = compiler.compile("Main");
		if (changed.requiresReload || changed.artifact.hashLink().patchBytes == null)
			throw 'Adding a lambda required a reload (requiresReload ${changed.requiresReload}, patch ${changed.artifact.hashLink().patchBytes != null}): '
				+ [for (reason in changed.reloadReasons) ValueText.of(reason)].join(", ");
		live.apply(new Patch(build.revision, changed.revision,
			Needed.present(changed.artifact.hashLink().patchBytes, "patch bytes"),
			changed.changedFunctions)).unwrap();
		// The kept panel's two closures: 11, and the edited 31. A new panel: 11 + 6 + 31.
		var after = live.callInt(mainId);
		if (after != 4248)
			throw 'The patched module returned $after instead of 4248';
		var fresh = LoadedModule.load(changed.artifact.hashLink().hashLinkBytes().toBytes(),
			changed.artifact.hashLink().runtimeIdentity).unwrap();
		var clean = fresh.callInt(fresh.requireFunctionId("Main.main"));
		fresh.dispose();
		if (clean != 4848)
			throw 'The full module returned $clean instead of 4848';
		live.dispose();
		println("PASS: adding a lambda beside others patches the running module and keeps stored closures");
	}
}
