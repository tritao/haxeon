import compiler.core.InternalError;
import compiler.core.Paths;
import compiler.core.UsageError;
import lint.BoundaryLint;
import lint.LintCommand;
import lint.TypedLint;
import platform.HostFiles;
import project.ModuleBoundary;
import project.PackageManifest;
import runtime.SystemRandom;

/**
 * `[[boundaries]]` of haxeon.toml: how the manifest parses them and refuses malformed ones, what `ModuleBoundary` finds in a
 * module graph, and `haxeon lint` checking them against the graph of a project it types.
 */
class LintBoundariesMain {
	static function main():Void {
		testParse();
		testMatcher();
		testLint(Paths.join([
			HostFiles.absolutePath("out"),
			"lint-boundaries-" + SystemRandom.next(0x7fffffff)
		]));
		println("PASS: [[boundaries]] parse, report shortest chains, take back allowed modules, and run in haxeon lint");
	}

	static function testParse():Void {
		var head = 'version = 1\n\n';
		expect("no boundaries", [for (entry in PackageManifest.parseBoundaries("haxeon.toml", head)) entry.name], []);
		var parsed = PackageManifest.parseBoundaries("haxeon.toml",
			head
			+ '[[boundaries]]\nname = "core"\nroots = ["core.*"]\ndeny = ["io.*"]\nallow = ["io.Types"]\n\n[[boundaries]]\nname = "lsp"\nroots = ["Main"]\ndeny = ["compiler.Compiler"]\n');
		expect("names", [for (entry in parsed) entry.name], ["core", "lsp"]);
		expect("roots", parsed[0].roots, ["core.*"]);
		expect("deny", parsed[0].deny, ["io.*"]);
		expect("allow", parsed[0].allow, ["io.Types"]);
		expect("allow left out", parsed[1].allow, []);

		var valid = 'name = "a"\nroots = ["a.A"]\ndeny = ["b.*"]\n';
		refuses('boundaries = "core"\n', '"boundaries" must be an array of tables');
		refuses('[boundaries]\nname = "a"\n', '"boundaries" must be an array of tables');
		refuses('boundaries = ["core"]\n', "boundaries[0] must be a table");
		refuses('[[boundaries]]\n$valid' + 'except = []\n', 'unknown setting "except"');
		refuses('[[boundaries]]\nroots = ["a.A"]\ndeny = ["b.*"]\n', 'requires a non-empty "name"');
		refuses('[[boundaries]]\nname = "a"\ndeny = ["b.*"]\n', 'requires a non-empty "roots"');
		refuses('[[boundaries]]\nname = "a"\nroots = ["a.A"]\ndeny = []\n', 'requires a non-empty "deny"');
		refuses('[[boundaries]]\nname = "a"\nroots = "a.A"\ndeny = ["b.*"]\n', '"roots"');
		refuses('[[boundaries]]\n$valid\n[[boundaries]]\n$valid', 'duplicate boundary name "a"');
		for (pattern in ["*", "a.*.b", "a*", "a..b", "a/b", "1a"])
			refuses('[[boundaries]]\nname = "a"\nroots = ["a.A"]\ndeny = ["$pattern"]\n', 'entry "$pattern"');
		// A build of the package refuses them too, not only lint.
		expectThrows(() -> PackageManifest.parse("/pkg/haxeon.toml", head + '[[boundaries]]\nname = "a"\n'),
			'requires a non-empty "roots"');
	}

	static function testMatcher():Void {
		// `app.Main` reaches `x.Bad` in three steps and in one, through `x.Ok`.
		var graph:Map<String, Array<String>> = [
			"app.Main" => ["app.Long", "x.Ok"],
			"app.Long" => ["app.Longer"],
			"app.Longer" => ["x.Bad"],
			"x.Ok" => ["x.Bad"],
			"x.Bad" => [],
			"xy.Other" => []
		];
		function check(deny:Array<String>, allow:Array<String>, ?roots:Array<String>):Array<String> {
			var boundary = new ModuleBoundary("b", roots ?? ["app.Main"], deny, allow);
			return boundary.check(boundary.roots, graph);
		}
		expect("passing", check(["y.*", "x.Absent"], []), []);
		expect("shortest chain", check(["x.Bad"], []), ['boundary "b" reaches x.Bad:\n    app.Main -> x.Ok -> x.Bad']);
		expect("allow takes back from a wildcard", check(["x.*"], ["x.Ok"]),
			['boundary "b" reaches x.Bad:\n    app.Main -> x.Ok -> x.Bad']);
		expect("wildcard allow", check(["x.*"], ["x.*"]), []);
		expect("unused allow", check(["x.Bad"], ["x.Bad", "x.Ok"]),
			['boundary "b" allows x.Ok, which no denied module it reaches matches: remove it from "allow"']);
		expect("a root that is not loaded", check(["x.Bad"], [], ["app.Gone"]),
			['boundary "b": root module app.Gone was not loaded']);
		var many = new ModuleBoundary("b", ["app.Main"], ["app.*", "x.*"], []).check(["app.Main"], graph, 2);
		expect("limit", [many[many.length - 1]], ['boundary "b" reaches 3 more denied modules']);

		var named = new ModuleBoundary("b", ["x.*", "xy.Other", "z.*"], ["a"], []).rootModules([
			"xy.Other",
			"x.Ok",
			"x.Bad"
		]);
		expect("wildcard roots", named.roots, ["x.Bad", "x.Ok", "xy.Other"]);
		expect("unmatched roots", named.unmatched, ["z.*"]);
	}

	static function testLint(root:String):Void {
		var manifest = Paths.join([root, "haxeon.toml"]),
			main = Paths.join([root, "src/app/Main.hx"]),
			helper = Paths.join([root, "src/core/Helper.hx"]);
		var boundary = '\n[[boundaries]]\nname = "core"\nroots = ["core.*"]\ndeny = ["io.*"]\nallow = ["io.Types"]\n';
		var project = 'version = 1\nentry = "app.Main"\nscopeSourceRoots = false\n';
		write(manifest, project + boundary);
		write(main,
			'package app;\n\nimport core.Logic;\n\nclass Main {\n\tstatic function main():Void\n\t\tLogic.run();\n}\n');
		write(Paths.join([root, "src/core/Logic.hx"]),
			'package core;\n\nimport core.Helper;\nimport io.Types;\n\nclass Logic {\n\tpublic static function run():Void {\n\t\tfinal types:Types = new Types();\n\t\tHelper.go(types);\n\t}\n}\n');
		var clean =
			'package core;\n\nimport io.Types;\n\nclass Helper {\n\tpublic static function go(types:Types):Void {}\n}\n',
			broken =
				'package core;\n\nimport io.Disk;\nimport io.Types;\n\nclass Helper {\n\tpublic static function go(types:Types):Void\n\t\tDisk.write();\n}\n';
		write(helper, clean);
		write(Paths.join([root, "src/io/Disk.hx"]),
			'package io;\n\nclass Disk {\n\tpublic static function write():Void {}\n}\n');
		write(Paths.join([root, "src/io/Types.hx"]),
			'package io;\n\nclass Types {\n\tpublic function new() {}\n}\n');

		var checked = 0;
		var typedRules = (rule:String, files:Array<String>, fix:Bool) -> {
			if (rule == "boundaries")
				checked++;
			return TypedLint.run(rule, files, root, "stdlib", fix);
		};
		function lint(arguments:Array<String>):Int
			return LintCommand.run(arguments, null, typedRules);

		expect("passing project", BoundaryLint.find(manifest, "stdlib"), []);
		expectStatus("lint, passing", lint([main]), 0);
		expectStatus("boundaries ran", checked, 1);

		write(helper, broken);
		expect("broken project", BoundaryLint.find(manifest, "stdlib"),
			['boundary "core" reaches io.Disk:\n    core.Helper -> io.Disk']);
		// However many files of a project are linted, it is checked once.
		checked = 0;
		expectStatus("lint, broken", lint([main, helper]), 1);
		expectStatus("checked once", checked, 1);
		expectStatus("--only boundaries", lint(["--only", "boundaries", main]), 1);
		expectStatus("--all", lint(["--all", "--exclude", "style", main]), 1);
		checked = 0;
		expectStatus("--exclude boundaries", lint(["--exclude", "boundaries", main]), 0);
		expectStatus("--only another rule", lint(["--only", "unused-imports", main]), 0);
		expectStatus("boundaries left out", checked, 0);

		write(manifest, project + boundary.replace('roots = ["core.*"]', 'roots = ["app.Main", "gone.*"]'));
		expect("roots that reach and roots that name nothing", BoundaryLint.find(manifest, "stdlib"), [
			'boundary "core": root gone.* matches no module of the project',
			'boundary "core" reaches io.Disk:\n    app.Main -> core.Logic -> core.Helper -> io.Disk'
		]);

		write(manifest, project + boundary);
		write(helper, 'package core;\n\nclass Helper {\n\tpublic static function go(types:Missing):Void {}\n}\n');
		var untyped = BoundaryLint.find(manifest, "stdlib");
		expectStatus("a program that does not type", untyped.length, 1);
		if (!untyped[0].startsWith("cannot check boundaries: "))
			throw new InternalError("Expected the typing error, got " + untyped[0]);

		write(helper, clean);
		write(manifest, project);
		expectThrows(() -> lint(["--only", "boundaries", main]), "no [[boundaries]]");
		checked = 0;
		expectStatus("a project without boundaries", lint([main]), 0);
		expectStatus("which is not typed", checked, 0);

		removeTree(root);
	}

	static function refuses(toml:String, fragment:String):Void
		expectThrows(() -> PackageManifest.parseBoundaries("haxeon.toml", "version = 1\n" + toml), fragment);

	static function expectThrows(action:() -> Dynamic, fragment:String):Void {
		try {
			action();
		} catch (error:Exception) {
			if (!'$error'.contains(fragment))
				throw new InternalError('Expected an error containing "$fragment", got: $error');
			return;
		}
		throw new InternalError('Expected an error containing "$fragment"');
	}

	static function expect(label:String, actual:Array<String>, expected:Array<String>):Void
		if (actual.join("\n") != expected.join("\n"))
			throw new InternalError('$label: expected\n${expected.join("\n")}\ngot\n${actual.join("\n")}');

	static function expectStatus(label:String, actual:Int, expected:Int):Void
		if (actual != expected)
			throw new InternalError('$label: expected $expected, got $actual');

	static function write(path:String, content:String):Void {
		HostFiles.createDirectory(Paths.directory(path));
		HostFiles.writeText(path, content);
	}

	static function removeTree(path:String):Void {
		if (HostFiles.isDirectory(path)) {
			for (entry in HostFiles.readDirectory(path))
				removeTree(Paths.join([path, entry]));
			HostFiles.deleteDirectory(path);
		} else
			HostFiles.deleteFile(path);
	}
}
