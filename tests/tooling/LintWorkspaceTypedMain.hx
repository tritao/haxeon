import build.Target;
import cli.TestEntry;
import cli.lint.LintCommand;
import cli.lint.TypedLint;
import haxe.io.Path;
import project.ProjectDiscovery;
import sys.FileSystem;
import sys.io.File;

/**
 * Tests workspace support for typed lint rules (`haxeon lint --only no-typedef-mutation --workspace FILE`) across
 * transitive path dependencies, `[lint].exclude`, optional path filters, clean workspaces, and entry-less `@:test`
 * discovery projects (`TestEntry.writeIfAny`, used by `haxeon workspace check`).
 */
class LintWorkspaceTypedMain {
	static function main():Void {
		var base = Path.join([FileSystem.absolutePath("out"), "lint-workspace-typed-" + Std.random(0x7fffffff)]);
		try {
			runTests(base);
			Sys.println("PASS: workspace typed lint and entry-less test discovery work across transitive dependencies");
		} catch (error:haxe.Exception) {
			removeTree(base);
			throw error;
		}
		removeTree(base);
	}

	static function runTests(base:String):Void {
		// Base library defines a structural typedef; no entry point and no @:test functions.
		write(base, "base/haxeon.toml",
			'version = 1\nsourceRoots = ["src"]\nscopeSourceRoots = false\n\n[package]\nname = "base"\n');
		write(base, "base/src/base/Geom.hx", [
			'package base;',
			'',
			'typedef Point = {',
			'	x:Int,',
			'	y:Int',
			'}',
			'',
			'function makePoint(x:Int, y:Int):Point',
			'	return {x: x, y: y};',
			''
		].join("\n"));

		// Mid library depends on base and mutates a typedef field in place.
		write(base, "mid/haxeon.toml", [
			'version = 1',
			'sourceRoots = ["src"]',
			'scopeSourceRoots = false',
			'',
			'[package]',
			'name = "mid"',
			'',
			'[dependencies]',
			'base = { path = "../base" }',
			''
		].join("\n"));
		var midPath = Path.join([base, "mid/src/mid/Mover.hx"]);
		write(base, "mid/src/mid/Mover.hx", [
			'package mid;',
			'',
			'import base.Geom;',
			'',
			'function nudge(p:Point):Point {',
			'	p.x += 1;',
			'	return p;',
			'}',
			''
		].join("\n"));

		// Entry-less @:test discovery project depending on mid (transitively reaching base).
		write(base, "mid/tests/haxeon.toml", [
			'version = 1',
			'sourceRoots = ["src"]',
			'scopeSourceRoots = false',
			'',
			'[package]',
			'name = "mid-tests"',
			'',
			'[dependencies]',
			'mid = { path = ".." }',
			''
		].join("\n"));
		write(base, "mid/tests/src/mid/tests/MoverTests.hx", [
			'package mid.tests;',
			'',
			'import base.Geom;',
			'import mid.Mover;',
			'import std.test.Expect;',
			'',
			'@:test function nudgesPoint():Void {',
			'	var p = Mover.nudge(Geom.makePoint(1, 2));',
			'	Expect.equal(p.x, 2);',
			'}',
			''
		].join("\n"));

		// Excluded project with a typedef mutation that must be ignored via [lint].exclude.
		write(base, "excluded_pkg/haxeon.toml",
			'version = 1\nentry = "excluded_pkg.Bad"\nsourceRoots = ["src"]\nscopeSourceRoots = false\n\n[package]\nname = "excluded_pkg"\n');
		write(base, "excluded_pkg/src/excluded_pkg/Bad.hx", [
			'package excluded_pkg;',
			'',
			'typedef Scratch = { n:Int }',
			'',
			'function main():Void {',
			'	var s:Scratch = {n: 0};',
			'	s.n = 1;',
			'}',
			''
		].join("\n"));

		var wsPath = Path.join([base, "demo.workspace.toml"]);
		write(base, "demo.workspace.toml", [
			'version = 1',
			'buildDir = "build/workspace"',
			'',
			'[lint]',
			'exclude = ["excluded_pkg"]',
			'',
			'[[projects]]',
			'path = "mid/tests/haxeon.toml"',
			'name = "mid-tests"',
			'',
			'[[projects]]',
			'path = "excluded_pkg/haxeon.toml"',
			'name = "excluded_pkg"',
			''
		].join("\n"));

		// 1. TestEntry.writeIfAny returns null for a pure library and synthesizes an entry for an @:test project.
		var libResolved = ProjectDiscovery.resolve(Path.join([base, "base/haxeon.toml"]), null, false, null, false);
		if (TestEntry.writeIfAny(libResolved, Path.join([libResolved.buildDirectory, "test-entry"]), [],
			Target.detectHost(), "") != null)
			throw new haxe.Exception("Expected TestEntry.writeIfAny to return null for a pure library without @:test functions");

		var testResolved = ProjectDiscovery.resolve(Path.join([base, "mid/tests/haxeon.toml"]), null, false, null,
			false);
		var entryRoot = TestEntry.writeIfAny(testResolved, Path.join([testResolved.buildDirectory, "test-entry"]), [],
			Target.detectHost(), "");
		if (entryRoot == null || !FileSystem.exists(Path.join([entryRoot, TestEntry.MODULE + ".hx"])))
			throw new haxe.Exception("Expected TestEntry.writeIfAny to synthesize TestEntry.hx for entry-less @:test project");
		var withEntry = ProjectDiscovery.resolve(Path.join([base, "mid/tests/haxeon.toml"]), null, false,
			testResolved.manifest.withGeneratedEntry(TestEntry.MODULE, entryRoot), false);
		if (withEntry.manifest.entry != TestEntry.MODULE)
			throw new haxe.Exception('Expected generated entry "${TestEntry.MODULE}", got "${withEntry.manifest.entry}"');

		// 2. TypedLint.findWorkspace catches the typedef mutation in transitive dep `mid`, ignores `excluded_pkg`, and types cleanly.
		var report = TypedLint.findWorkspace("no-typedef-mutation", wsPath, [], base, "stdlib");
		if (report.failed)
			throw new haxe.Exception('Expected workspace lint to type cleanly, got failed=true:\n${report.lines.join("\n")}');
		if (report.lines.length != 1)
			throw new haxe.Exception('Expected exactly 1 no-typedef-mutation finding, got ${report.lines.length}:\n${report.lines.join("\n")}');
		var expectedPrefix = '$midPath:6: mutating field "x" on anonymous typedef "';
		if (!StringTools.startsWith(report.lines[0], expectedPrefix))
			throw new haxe.Exception('Expected finding starting with "$expectedPrefix", got "${report.lines[0]}"');

		// 3. Optional path filter narrows findings strictly to matching files/directories.
		var filteredOut = TypedLint.findWorkspace("no-typedef-mutation", wsPath,
			[Path.join([base, "mid/tests"])], base, "stdlib");
		if (filteredOut.failed || filteredOut.lines.length != 0)
			throw new haxe.Exception('Expected path-filtered workspace lint to report 0 findings, got failed=${filteredOut.failed}:\n${filteredOut.lines.join("\n")}');

		// Clean workspace reports 0 findings and failed == false.
		write(base, "mid/src/mid/Mover.hx", [
			'package mid;',
			'',
			'import base.Geom;',
			'',
			'function nudge(p:Point):Point',
			'	return {x: p.x + 1, y: p.y};',
			''
		].join("\n"));
		var cleanReport = TypedLint.findWorkspace("no-typedef-mutation", wsPath, [], base, "stdlib");
		if (cleanReport.failed || cleanReport.lines.length != 0)
			throw new haxe.Exception('Expected clean workspace to pass, got failed=${cleanReport.failed}:\n${cleanReport.lines.join("\n")}');

		// 4b. Flat-layout rootPackage library (`flatlib/src/Roof.hx` declaring `package demo.flat;`) resolves its module name cleanly.
		write(base, "flatlib/haxeon.toml", [
			'version = 1',
			'sourceRoots = ["src"]',
			'rootPackage = "demo.flat"',
			'',
			'[package]',
			'name = "demo-flat"',
			''
		].join("\n"));
		var roofPath = Path.join([base, "flatlib/src/Roof.hx"]);
		write(base, "flatlib/src/Roof.hx", [
			'package demo.flat;',
			'',
			'typedef Slope = { pitch:Float }',
			'',
			'class Roof {',
			'	public static function flatten(s:Slope):Slope {',
			'		s.pitch = 0.0;',
			'		return s;',
			'	}',
			'}',
			''
		].join("\n"));
		write(base, "flatlib/src/Facade.hx", [
			'package demo.flat;',
			'',
			'function reset(s:Roof.Slope):Roof.Slope',
			'	return Roof.flatten(s);',
			''
		].join("\n"));
		var flatWsPath = Path.join([base, "flat.workspace.toml"]);
		write(base, "flat.workspace.toml", [
			'version = 1',
			'buildDir = "build/flat"',
			'',
			'[[projects]]',
			'path = "flatlib/haxeon.toml"',
			'name = "demo-flat"',
			''
		].join("\n"));
		var flatReport = TypedLint.findWorkspace("no-typedef-mutation", flatWsPath, [], base, "stdlib");
		if (flatReport.failed)
			throw new haxe.Exception('Expected flat-layout workspace lint to type cleanly, got failed=true:\n${flatReport.lines.join("\n")}');
		if (flatReport.lines.length != 1)
			throw new haxe.Exception('Expected exactly 1 finding in flat-layout package, got ${flatReport.lines.length}:\n${flatReport.lines.join("\n")}');
		var expectedRoofPrefix = '$roofPath:7: mutating field "pitch" on anonymous typedef "';
		if (!StringTools.startsWith(flatReport.lines[0], expectedRoofPrefix))
			throw new haxe.Exception('Expected flat-layout finding starting with "$expectedRoofPrefix", got "${flatReport.lines[0]}"');

		sharedAsAlone(Path.join([base, "shared"]));

		// 5. LintCommand CLI routing checks.
		var calls:Array<String> = [];
		function wsTyped(rule:String, file:String, filters:Array<String>, policy:Null<String>):Int {
			calls.push(rule + "|" + file + "|" + filters.join(",") + "|" + (policy ?? ""));
			return 0;
		}
		if (LintCommand.run(["--only", "no-typedef-mutation", "--workspace", wsPath], null, null, wsTyped) != 0
			|| calls.length != 1
			|| calls[0] != 'no-typedef-mutation|$wsPath||')
			throw new haxe.Exception('Unexpected workspace lint dispatch: $calls');
		calls = [];
		if (LintCommand.run(["--only", "no-typedef-mutation,throw-non-exception", "--workspace", wsPath, "mid/src"],
			null, null, wsTyped) != 0
			|| calls.length != 2)
			throw new haxe.Exception('Expected two typed workspace rule dispatches, got $calls');
		calls = [];
		if (LintCommand.run(["--only", "no-typedef-mutation,unused-imports", "--workspace", wsPath], null, null,
			wsTyped) != 0
			|| calls.length != 1)
			throw new haxe.Exception('Expected one typed dispatch beside the file rules, got $calls');
		expectThrows(() -> LintCommand.run(["--fix", "--only", "no-typedef-mutation", "--workspace", wsPath], null,
			null, wsTyped), "has no fix");
		expectThrows(() -> LintCommand.run(["--only", "layering", "--exclude", "shadowed-local", "--workspace", wsPath],
			null, null, wsTyped), "Usage:");
	}

	/**
	 * Projects typed together (`SharedLint`) are reported as each is by a compiler of its own: with findings, with a project that
	 * does not type, with one module name in two projects, and with a name that is another project's module and one's own value.
	 */
	static function sharedAsAlone(base:String):Void {
		function library(name:String, dependencies:Array<String>):Void
			write(base, '$name/haxeon.toml',
				'version = 1\nsourceRoots = ["src"]\n\n[package]\nname = "$name"\n\n[dependencies]\n'
				+ [for (dependency in dependencies) '$dependency = { path = "../$dependency" }\n'].join(""));
		library("shapes", []);
		write(base, "shapes/src/shapes/Kind.hx",
			"package shapes;\n\nenum Kind {\n	Press;\n	Lathe;\n}\n\nfunction isPress(kind:Kind):Bool\n	return switch kind {\n		case Press: true;\n		case Lathe: false;\n	};\n");
		for (name in ["first", "second", "third"]) {
			library(name, ["shapes"]);
			write(base, '$name/src/$name/Use.hx',
				'package $name;\n\nimport shapes.Kind;\n\nfunction use():Bool\n	return Kind.isPress(Press);\n');
			// The same module name in each, of no package.
			write(base, '$name/tests/haxeon.toml',
				'version = 1\nsourceRoots = ["src"]\nscopeSourceRoots = false\n\n[package]\nname = "$name-tests"\n\n[dependencies]\n$name = { path = ".." }\n');
			write(base, '$name/tests/src/UseTests.hx',
				'import $name.Use;\n\n@:test function uses():Void\n	std.test.Expect.equal(Use.use(), true);\n');
		}
		// A module of no package named as a constructor the others match on.
		write(base, "press/haxeon.toml",
			'version = 1\nsourceRoots = ["src"]\nscopeSourceRoots = false\n\n[package]\nname = "press"\n\n[dependencies]\nshapes = { path = "../shapes" }\n');
		write(base, "press/src/Press.hx",
			"class Press {\n	public static function kind():shapes.Kind\n		return shapes.Kind.Lathe;\n}\n");
		var listed = ["first", "first/tests", "second/tests", "third/tests", "press"],
			workspace = Path.join([base, "shared.workspace.toml"]);
		function writeWorkspace():Void
			write(base, "shared.workspace.toml", 'version = 1\nbuildDir = "build/workspace"\n\n'
				+ [for (path in listed)
				'[[projects]]\npath = "$path/haxeon.toml"\nname = "${StringTools.replace(path, "/", "-")}"\n']
				.join("\n"));
		writeWorkspace();

		/** Compares the two ways, and returns the projects the shared one cleared. */
		function cleared(label:String, findings:Int, failed:Bool):Array<String> {
			var alone = TypedLint.findWorkspace("no-typedef-mutation", workspace, [], base, "stdlib", null, false),
				together = TypedLint.findWorkspace("no-typedef-mutation", workspace, [], base, "stdlib"),
				names = together.cleared ?? [];
			if (alone.failed != failed || alone.lines.length != findings || (alone.cleared ?? []).length != 0)
				throw new haxe.Exception('$label: expected $findings findings and failed=$failed, got failed=${alone.failed}:\n${alone.lines.join("\n")}');
			if (together.failed != alone.failed || together.lines.join("\n") != alone.lines.join("\n"))
				throw new haxe.Exception('$label: typed together, failed=${together.failed} and:\n${together.lines.join("\n")}\nalone, failed=${alone.failed} and:\n${alone.lines.join("\n")}');
			names.sort(Reflect.compare);
			return names;
		}
		var clean = cleared("clean", 0, false);
		if (clean.length < 2)
			throw new haxe.Exception('Expected clean projects to be typed together, got $clean');

		write(base, "second/src/second/Use.hx",
			"package second;\n\ntypedef Counter = { n:Int }\n\nfunction use():Bool {\n	var counter:Counter = {n: 0};\n	counter.n = 1;\n	return true;\n}\n");
		if (cleared("a finding", 1, false).indexOf("second-tests") >= 0)
			throw new haxe.Exception("A project with a finding was cleared");

		write(base, "wrong/haxeon.toml", 'version = 1\nsourceRoots = ["src"]\n\n[package]\nname = "wrong"\n');
		write(base, "wrong/src/wrong/Wrong.hx",
			'package wrong;\n\nimport nowhere.Missing;\n\nfunction wrong():Int\n	return "text";\n');
		listed.push("wrong");
		writeWorkspace();
		if (cleared("a project that does not type", 1, true).indexOf("wrong") >= 0)
			throw new haxe.Exception("A project that does not type was cleared");
	}

	static function expectThrows(action:() -> Int, fragment:String):Void {
		var message:Null<String> = null;
		try
			action()
		catch (error:haxe.Exception)
			message = Std.string(error);
		if (message == null || message.indexOf(fragment) < 0)
			throw new haxe.Exception('Expected an error mentioning "$fragment", got ${message == null ? "none" : message}');
	}

	static function write(base:String, path:String, content:String):Void {
		var full = Path.join([base, path]);
		FileSystem.createDirectory(Path.directory(full));
		File.saveContent(full, content);
	}

	static function removeTree(path:String):Void {
		if (!FileSystem.exists(path))
			return;
		if (FileSystem.isDirectory(path)) {
			for (entry in FileSystem.readDirectory(path))
				removeTree(Path.join([path, entry]));
			FileSystem.deleteDirectory(path);
		} else {
			FileSystem.deleteFile(path);
		}
	}
}
