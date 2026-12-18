using compiler.compilation.BackendArtifact.BackendArtifacts;
import compiler.Compiler;
import std.code.LoadedModule;
import std.code.Patch;

class StaticFieldMain {
	static function main():Void {
		var compiler = new Compiler(TestStdlib.root());
		compiler.livePatching = true;
		compiler.update("Main.hx",
			"class Counter { public static var value:Int = 40; public static function bump():Int { value++; return value; } } function main():Int { return Counter.bump(); }");
		var first = compiler.compile("Main"),
			live = LoadedModule.load(first.artifact.hashLink().hashLinkBytes().flatten(),
				first.artifact.hashLink().runtimeIdentity).unwrap(),
			mainId = live.requireFunctionId("Main.main");
		if (live.callInt(mainId) != 41)
			throw "Static field initializer did not run before the first call";
		compiler.update("Main.hx",
			"class Counter { public static var value:Int = 40; public static function bump():Int { value++; value++; return value; } } function main():Int { return Counter.bump(); }");
		var changed = compiler.compile("Main");
		if (changed.requiresReload || changed.artifact.hashLink().patchBytes == null)
			throw "Static field body edit did not produce a compatible patch";
		live.apply(new Patch(first.revision, changed.revision,
			Needed.present(changed.artifact.hashLink().patchBytes, "patch bytes"),
			changed.changedFunctions)).unwrap();
		if (live.callInt(mainId) != 43)
			throw "Static global state was not retained across a body patch";
		live.dispose();
		Sys.println("PASS: static fields lower to persistent HashLink globals");
	}
}
