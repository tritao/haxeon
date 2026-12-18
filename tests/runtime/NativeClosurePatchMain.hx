using compiler.compilation.BackendArtifact.BackendArtifacts;
import compiler.Compiler;
import std.code.LoadedModule;
import std.code.Patch;

/** A function that passes a native as a value builds a static closure of it, and must still be patchable. The closure is
	also called dynamically, which reads its type, so the patched code must give it the native's type. */
class NativeClosurePatchMain {
	static function main():Void {
		var compiler = new Compiler("stdlib");
		compiler.livePatching = true;
		compiler.update("StdMath.hx",
			'@:hlNative("std") extern class StdMath { static function math_sqrt(value:Float):Float; }');
		var program =
			(offset:Int) -> "class Calc { static function apply(f:Float->Float, value:Float):Float return f(value); "
			+ "public static function run():Int { var root = StdMath.math_sqrt; var dynamicRoot:Dynamic = root; "
			+ "return (apply(root, 16.0) == 4.0 ? 2 : 0) + (dynamicRoot(4.0) == 2.0 ? 2 : 0) + "
			+ offset
			+ "; } } function main():Int { return Calc.run(); }";
		compiler.update("Main.hx", program(1));
		var first = compiler.compile("Main"),
			live = LoadedModule.load(first.artifact.hashLink().hashLinkBytes().flatten(),
				first.artifact.hashLink().runtimeIdentity).unwrap(),
			mainId = live.requireFunctionId("Main.main");
		if (live.callInt(mainId) != 5)
			throw "The native-closure program did not run correctly before the edit";
		compiler.update("Main.hx", program(2));
		var changed = compiler.compile("Main");
		if (changed.requiresReload || changed.artifact.hashLink().patchBytes == null)
			throw "A body edit did not produce a compatible patch";
		live.apply(new Patch(first.revision, changed.revision,
			Needed.present(changed.artifact.hashLink().patchBytes, "patch bytes"),
			changed.changedFunctions)).unwrap();
		if (live.callInt(mainId) != 6)
			throw "The patched function kept its old body";
		live.dispose();
		Sys.println("PASS: a function that takes a native as a value is patchable");
	}
}
