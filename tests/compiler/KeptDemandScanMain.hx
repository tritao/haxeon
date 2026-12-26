using compiler.compilation.BackendArtifact.BackendArtifacts;

import compiler.CompileOptions;
import compiler.Compiler;

/**
 * The demand walk reads a body to learn what it names once (`DemandedBodies.keptScan`): a function typed again because
 * something it read changed is the function its last scan read, so the walk follows that scan. A body an edit changed, or
 * moved to other lines, is read again. Each warm module is a fresh build's, as it is and checking its reuse, which makes every
 * kept scan again and compares.
 *
 * The bodies themselves the session holds packed between builds (`SessionState.packBodies`): one typed again is read as it
 * was, and held packed again after.
 */
class KeptDemandScanMain {
	static final libSource = "class Lib { public static function a(x:Int):Int return x + 1; "
		+ "public static function b():Int return 2; }";
	static final helperSource = "class Helper { public static function h():Int return 3; "
		+ "public static function unused():Int return 4; }";
	static final userSource = "class User { public static function use():Int return Lib.a(1) + Helper.h(); "
		+ "public static function other():Int return Lib.b(); }";
	static final mainSource = "class Main { static function main():Int return User.use() + User.other(); }";

	static function initialSources():Map<String, String>
		return [
			"Lib.hx" => libSource,
			"Helper.hx" => helperSource,
			"User.hx" => userSource,
			"Main.hx" => mainSource
		];

	static function newCompiler(files:Map<String, String>, check:Bool):Compiler {
		var compiler = new Compiler("stdlib");
		compiler.livePatching = false;
		compiler.developmentMetadata = true;
		compiler.options = new CompileOptions({checkReuse: check});
		compiler.addSourceRoot("stdlib");
		for (path => text in files)
			compiler.update(path, text);
		return compiler;
	}

	/**
	 * Builds `files` warm and checks the module against a fresh build's; `scans` is how many bodies the walk may read, where
	 * the build does not check its reuse (a checked one walks whole as well).
	 */
	static function step(compiler:Compiler, files:Map<String, String>, check:Bool, label:String, scans:Int,
			retyped:Int):Void {
		for (path => text in files)
			compiler.update(path, text);
		var warm = compiler.compile("Main"), fresh = newCompiler(files, false).compile("Main");
		var warmBytes = warm.artifact.hashLink().hashLinkBytes().flatten(),
			freshBytes = fresh.artifact.hashLink().hashLinkBytes().flatten();
		if (warmBytes.compare(freshBytes) != 0)
			throw '$label: the warm module differs from a fresh one (${warmBytes.length} and ${freshBytes.length} bytes)';
		if (warm.metrics.retypedFunctions < retyped)
			throw '$label: typed ${warm.metrics.retypedFunctions} functions again, expected at least $retyped';
		if (!check && warm.metrics.scannedBodies != scans)
			throw '$label: the walk read ${warm.metrics.scannedBodies} bodies, expected $scans';
	}

	static function run(check:Bool):Void {
		var files = initialSources(), compiler = newCompiler(files, check);
		var cold = compiler.compile("Main");
		if (cold.metrics.scannedBodies < 6)
			throw 'the first build read ${cold.metrics.scannedBodies} bodies, expected every one the program reaches';
		// `User.use` reads the signature that changed and is typed again; its body is the one the first build scanned.
		files.set("Lib.hx",
			StringTools.replace(libSource, "a(x:Int):Int return x + 1", "a(x:Int, y:Int = 0):Int return x + y + 1"));
		step(compiler, files, check, "a signature its caller reads changes", 1, 2);
		// The caller's own body changes: it is read again, and no other.
		files.set("User.hx", StringTools.replace(userSource, "Lib.a(1) + Helper.h()", "Lib.a(1) + Helper.unused()"));
		step(compiler, files, check, "the caller names another function", 1, 1);
		// The signature changes back while the caller keeps its new body: the scan the last build kept of it is followed.
		files.set("Lib.hx", libSource);
		step(compiler, files, check, "the signature changes back", 1, 2);
		// A line more above the functions of a module: each is at other lines, and is read again.
		files.set("User.hx", "\n" + (files.get("User.hx") ?? ""));
		step(compiler, files, check, "a module's functions move a line", 2, 2);
		// A signature the module's other function reads, after the move: that function is typed again and not read.
		files.set("Lib.hx", StringTools.replace(libSource, "b():Int return 2", "b(k:Int = 5):Int return 2 + k"));
		step(compiler, files, check, "another signature changes after the move", 1, 2);
	}

	static function packedBodies(check:Bool):Void {
		var files = initialSources();
		files.set("Long.hx", "class Long { public static function sum(values:Array<Int>):Int { var total = 0; "
			+ [for (i in 0...60) 'total += values[$i % values.length] * ${i + 1} + Lib.a($i);'].join(" ")
			+ " return total; } }");
		files.set("Main.hx",
			"class Main { static function main():Int return User.use() + User.other() + Long.sum([1, 2, 3]); }");
		var compiler = newCompiler(files, check);
		compiler.compile("Main");
		if (compiler.state.packBodies() <= 0)
			throw "the session held no body packed after its first build";
		if (compiler.state.packBodies() != 0)
			throw "the session packed bodies twice with no build between";
		// `Long.sum` reads the signature that changes: it is typed again, from the body the session holds packed.
		files.set("Lib.hx",
			StringTools.replace(libSource, "a(x:Int):Int return x + 1", "a(x:Int, y:Int = 0):Int return x + y + 1"));
		step(compiler, files, check, "a packed body is typed again", 1, 3);
		if (compiler.state.packBodies() <= 0)
			throw "the body the build read was not held packed again";
		files.set("Long.hx",
			StringTools.replace(files.get("Long.hx") ?? "", "var total = 0;", "var total = values.length;"));
		step(compiler, files, check, "a packed body changes", 1, 1);
	}

	/**
	 * A class without a constructor has its base's, made from the base's arguments: its own declaration does not change when
	 * they do, and the scan kept of it is of the arguments it had. Only a build that checks its reuse tells the two scans apart.
	 */
	static function inheritedConstructor():Void {
		var baseSource = "class Base { public var v:Int; public function new(v:Int) this.v = v; }";
		var files = [
			"Base.hx" => baseSource,
			"Sub.hx" => "class Sub extends Base {}",
			"Main.hx" => "class Main { static function main():Int return new Sub(1).v; }"
		];
		var compiler = newCompiler(files, true);
		compiler.compile("Main");
		files.set("Base.hx", StringTools.replace(baseSource, "new(v:Int)", "new(v:Int, ?label:String)"));
		step(compiler, files, true, "the base's constructor takes another argument", 0, 1);
		files.set("Base.hx", baseSource);
		step(compiler, files, true, "the base's constructor changes back", 0, 1);
	}

	/**
	 * The constructor made for a class without one stands at the class's header, so it moves with the class and is typed again
	 * over the declarations the session kept. Its parameters are all at that one place, told apart only by the identities they
	 * were made with: typed again without them, each would name the last.
	 */
	static function inheritedConstructorMoves(check:Bool):Void {
		var subSource = "class Sub extends Base {}";
		var files = [
			"Base.hx" => "class Base { public var v:Int; public var label:String; "
				+ "public function new(v:Int, label:String) { this.v = v; this.label = label; } }",
			"Sub.hx" => subSource,
			"Main.hx" => "class Main { static function main():Int return new Sub(1, \"one\").v; }"
		];
		var compiler = newCompiler(files, check);
		compiler.compile("Main");
		files.set("Sub.hx", "\n" + subSource);
		step(compiler, files, check, "a class with its base's constructor moves a line", 1, 0);
	}

	/**
	 * Built-in compiler metadata on a dependency field (such as `@:allow(UnusedFriend)`) names access-control targets rather
	 * than value expressions, so the demand walk must not pull `UnusedFriend` into the program. User-defined `@:annotation`
	 * metadata on a struct field (such as `@:Bounds(nominal: 10mm)`) still demands any unit abstract its arguments name.
	 */
	static function fieldMetadataDemand():Void {
		var compiler = new Compiler("stdlib");
		compiler.livePatching = false;
		compiler.options = new CompileOptions({inlining: false});
		compiler.addSourceRoot("stdlib");
		compiler.update("UnusedFriend.hx",
			"class UnusedFriend { public function new() {} public function paint():Int return 99; }", null, null, true);
		compiler.update("Holder.hx",
			"class Holder { @:allow(UnusedFriend) var secret:Int = 1; public function new() {} public function paint():Int return secret; }",
			null, null, true);
		compiler.update("Bounds.hx",
			"import std.units.Length;\n@:annotation struct Bounds { public final nominal:Length; }", null, null, true);
		compiler.update("Spec.hx",
			"import Bounds;\nimport std.units.Length;\nstruct Spec { @:Bounds(nominal: 10mm) public final count:Int = 1; }",
			null, null, true);
		compiler.update("Main.hx",
			"import Holder;\nimport Spec;\n"
			+ "class Main { static function main():Int {\n"
			+ "\tfinal h = new Holder();\n"
			+ "\tfinal info = typeInfo<Spec>();\n"
			+ "\tfinal arg = info.fields[0].annotationValues[0].arguments[0];\n"
			+ "\treturn h.paint() + (Math.abs((cast arg.value:Float) - 0.01) < 1e-9 ? 1 : 0);\n"
			+ "} }");
		var compiled = compiler.compile("Main");
		var names = [for (fn in compiled.ir.functions) fn.name => true];
		if (names.exists("UnusedFriend.paint") || names.exists("UnusedFriend.new"))
			throw "field @:allow(UnusedFriend) falsely demanded UnusedFriend into the program";
		var exitCode = GeneratedProgramRunner.exitCode(compiled);
		if (exitCode != 2)
			throw 'fieldMetadataDemand expected exit code 2, got $exitCode';
	}

	static function main():Void {
		run(false);
		run(true);
		packedBodies(false);
		packedBodies(true);
		inheritedConstructor();
		inheritedConstructorMoves(false);
		inheritedConstructorMoves(true);
		fieldMetadataDemand();
		Sys.println("PASS: the demand walk reads a body it typed again only when the body changed, from the packed body the session holds");
	}
}
