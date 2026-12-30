import cli.IdentityPath;
import compiler.driver.CompilerArguments;
import compiler.driver.CompilerDriver;
import compiler.driver.CompilerSession;
import driver.NamedMains;
import platform.HostFiles;
import runtime.SystemRandom;
import std.fs.FileTree;
import std.process.Environment;

/**
 * `haxeon identity-path`: the import graph the compiler makes identities from (written when `HAXEON_IDENTITY_GRAPH` is set) and
 * the report built from it: shortest path, closure size, direct importers, cycles, unknown modules.
 *
 * Module graph (an arrow is an import): Main -> A, D, E, Z; A -> B -> C; D -> C; Z -> X <-> Y.
 */
class IdentityPathMain {
	static var checks = 0;

	static function main():Void {
		var restore = NamedMains.keeping(["HAXEON_IDENTITY_GRAPH"]);
		var root = HostFiles.fullPath(".") + "/out/identity-path-test-" + SystemRandom.next(0x3fffffff);
		HostFiles.createDirectory(root);
		var files = [
			"Main"
				=> 'import std.build.CodeIdentity;
class Main {
	static function main():Int {
		println(CodeIdentity.ofModule("Main"));
		return A.value() + D.value() + E.value() + Z.value() - 12;
	}
}',
			"A" => "class A { public static function value():Int return B.value() + 1; }",
			"B" => "class B { public static function value():Int return C.value() + 1; }",
			"C" => "class C { public static function value():Int return 1; }",
			"D" => "class D { public static function value():Int return C.value() + 2; }",
			"E" => "class E { public static function value():Int return 5; }",
			"X" => "class X { public static function value():Int return 1; public static function viaY():Int return Y.value(); }",
			"Y" => "class Y { public static function value():Int return 2; public static function viaX():Int return X.value(); }",
			"Z" => "class Z { public static function value():Int return X.viaY(); }"
		];
		var names = [for (name in files.keys()) name];
		for (name => text in files)
			HostFiles.writeText(root + "/" + name + ".hx", text);
		var graph = root + "/graph.txt";
		Environment.setVariable("HAXEON_IDENTITY_GRAPH", graph);
		CompilerDriver.compile(CompilerArguments.parse([
			"--target=hl",
			"--entry=Main",
			"--root=" + root,
			"--output=" + root + "/out.hl"
		]
			.concat([for (name in names) root + "/" + name + ".hx"])), _ -> {}, new CompilerSession());
		expect(HostFiles.exists(graph), "the compiler wrote the import graph");
		var text = HostFiles.readText(graph);
		var lines = [for (line in text.split("\n")) if (line != "") line];
		// The graph also holds the standard-library modules the program reaches.
		expect(lines.length >= 9, "one line per module: " + lines.length);
		var mainLine = [for (line in lines) if (line.startsWith("Main\t")) line][0];
		expect(mainLine.utf8Bytes().indexOf("A,D,E") > 0 && mainLine.utf8Bytes().indexOf("Z") > 0,
			"Main's imports: " + mainLine);
		expect(lines.indexOf("C\t") >= 0, "a leaf has no imports");
		expect(lines.indexOf("X\tY") >= 0 && lines.indexOf("Y\tX") >= 0, "a cycle is two edges");

		var toC = IdentityPath.report(text, "Main", "C");
		expect(toC.contains("covers ") && toC.utf8Bytes().indexOf(" modules (itself included).") > 0,
			"Main's closure is reported: " + toC);
		expect(toC.contains("Shortest import path (2 edges):\n  Main -> D\n  D -> C"),
			"shortest path Main to C: " + toC);
		expect(toC.contains("import C directly (2):") && toC.contains("B -> C") && toC.contains("D -> C"),
			"both importers of C: " + toC);
		var fromA = IdentityPath.report(text, "A", "C");
		expect(fromA.contains("covers 3 modules")
			&& fromA.contains("Shortest import path (2 edges):\n  A -> B\n  B -> C"), "from A: " + fromA);
		expect(IdentityPath.report(text, "A", "E").contains("does not depend on E"), "A does not reach E");
		expect(IdentityPath.report(text, "C", "Main").contains("does not depend on Main"),
			"a leaf reaches nothing");
		expect(IdentityPath.report(text, "X", "Y").contains("Shortest import path (1 edges):\n  X -> Y"),
			"cycle, one way");
		expect(IdentityPath.report(text, "Y", "X").contains("Shortest import path (1 edges):\n  Y -> X"),
			"cycle, the other way");
		expect(IdentityPath.report(text, "Z", "Y").contains("covers 3 modules"), "Z reaches Z, X, Y");
		expect(IdentityPath.report(text, "Nope", "C").contains('"Nope" is not in the program'), "unknown source");
		expect(IdentityPath.report(text, "Main", "Nope").contains('"Nope" is not in the program'),
			"unknown target");
		expect(IdentityPath.report(text, "Main", "Main").contains("0 edges"),
			"a module reaches itself in zero edges");

		FileTree.removeAll(root).unwrap();
		println("PASS: identity-path (" + checks + " checks)");
		restore();
	}

	static function expect(condition:Bool, message:String):Void {
		if (!condition)
			throw message;
		checks++;
	}
}
