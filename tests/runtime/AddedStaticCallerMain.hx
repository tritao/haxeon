using compiler.compilation.BackendArtifact.BackendArtifacts;
import compiler.Compiler;
import runtime.ValueText;
import std.code.LoadedModule;
import std.code.Patch;

/** An edit adding a static function that existing methods of the same class start calling patches the module. */
class AddedStaticCallerMain {
	static function main():Void {
		var program = (extra:String, label:String) -> "class Panel {\n"
			+ "  var keys:Array<String>;\n"
			+ "  public function new() keys = [\"t:1\", \"t:2\", \"a:3\"];\n"
			+ "  static function plural(count:Int, noun:String):String return count + \" \" + noun + (count == 1 ? \"\" : \"s\");\n" // The library code the edit uses is already part of the program, as it is in an application.
			+ "  public function terminals():String return '(${keys.filter(function(key) return key.startsWith(\"t:\")).length} of ${keys.length})';\n"
			+ extra
			+ "  public function menu():String return " + label + ";\n"
			+ "  public function header():String return " + label + ";\n"
			+ "}\n"
			+ "function main():Int {\n"
			+ "  var panel = new Panel();\n"
			+ "  return panel.menu().byteLength() + panel.header().byteLength();\n"
			+ "}\n";
		var compiler = new Compiler("stdlib");
		compiler.livePatching = true;
		compiler.update("Main.hx", program("", "plural(keys.length, \"Item\")"));
		var build = compiler.compile("Main"),
			live = LoadedModule.load(build.artifact.hashLink().hashLinkBytes().toBytes(),
				build.artifact.hashLink().runtimeIdentity).unwrap(),
			mainId = live.requireFunctionId("Main.main");
		if (live.callInt(mainId) != 14)
			throw "The program did not run correctly before the edit";
		compiler.update("Main.hx", program("  static function closeLabel(keys:Array<String>):String {\n"
			+ "    var terminals = keys.filter(function(key) return key.startsWith(\"t:\")).length;\n"
			+ "    return \"Close \" + plural(keys.length, terminals == keys.length ? \"Terminal\" : \"Item\") + ' ($terminals)';\n"
			+ "  }\n", "closeLabel(keys)"));
		var changed = compiler.compile("Main");
		if (changed.requiresReload || changed.artifact.hashLink().patchBytes == null)
			throw 'The edit required a reload (requiresReload ${changed.requiresReload}, patch ${changed.artifact.hashLink().patchBytes != null}): '
				+ [for (reason in changed.reloadReasons) ValueText.of(reason)].join(", ");
		live.apply(new Patch(build.revision, changed.revision,
			Needed.present(changed.artifact.hashLink().patchBytes, "patch bytes"),
			changed.changedFunctions)).unwrap();
		// "Close 3 Items (2)" twice.
		var result = live.callInt(mainId);
		if (result != 34)
			throw 'The patched module returned $result instead of 34';
		// Undoing the edit removes the function again, which patches too.
		compiler.update("Main.hx", program("", "plural(keys.length, \"Item\")"));
		var undone = compiler.compile("Main");
		if (undone.requiresReload || undone.artifact.hashLink().patchBytes == null)
			throw 'Removing the function required a reload: '
				+ [for (reason in undone.reloadReasons) ValueText.of(reason)].join(", ");
		live.apply(new Patch(changed.revision, undone.revision,
			Needed.present(undone.artifact.hashLink().patchBytes, "patch bytes"),
			undone.changedFunctions)).unwrap();
		result = live.callInt(mainId);
		if (result != 14)
			throw 'After removing the function the patched module returned $result instead of 14';
		var fresh = LoadedModule.load(undone.artifact.hashLink().hashLinkBytes().toBytes(),
			undone.artifact.hashLink().runtimeIdentity).unwrap();
		result = fresh.callInt(fresh.requireFunctionId("Main.main"));
		fresh.dispose();
		if (result != 14)
			throw 'After removing the function the full module returned $result instead of 14';
		live.dispose();
		println("PASS: adding a static function that existing methods call, and removing it again, patch the running module");
	}
}
