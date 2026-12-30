import cli.CliDocAndFormatCommands;
import cli.CliHelp;
import compiler.core.Paths;
import lint.LintCommand;
import lint.TypedLint;
import lint.TypedLint.TypedLintReport;
import platform.HostFiles;
import project.PathGlob;
import runtime.SystemRandom;
import runtime.ValueText;
import std.Exception;
import std.fs.FileTree;
import workspace.WorkspaceFiles;

/**
 * `haxeon lint --workspace FILE` and `haxeon fmt --workspace FILE`: both work on the `.hx` files `WorkspaceFiles` finds, without
 * those `[lint]` `exclude` and `excludeFiles` leave out. Lint reads each file's rules from its nearest manifest and resolves imports
 * against every manifest of the workspace, in one pass.
 */
class WorkspaceFilesMain {
	static final CAST = "function convert(value:Any):String\n\treturn cast value;\n";
	static final UNFORMATTED = "function  spaced( ):Void {}\n";

	static function main():Void {
		checkGlobs();
		checkPathSpellings();
		var base = Paths.join([HostFiles.absolutePath("out"), "workspace-files-" + SystemRandom.next(0x7fffffff)]);
		checkDiscovery(Paths.join([base, "discovery"]));
		checkLint(Paths.join([base, "lint"]));
		checkImports(Paths.join([base, "imports"]));
		checkTypedRules(Paths.join([base, "typed"]));
		checkProjectRules(Paths.join([base, "projects"]));
		checkFormat(Paths.join([base, "format"]));
		checkHelp();
		FileTree.removeAll(base).unwrap();
		println("PASS: lint --workspace and fmt --workspace cover a workspace's files in one pass");
	}

	static function checkGlobs():Void {
		function matches(pattern:String, path:String, expected:Bool):Void
			if (new PathGlob(pattern).matches(path) != expected)
				throw 'Expected "$pattern" ${expected ? "" : "not "}to match "$path"';
		matches("core/*", "core/math", true);
		matches("core/*", "core/math/tests", false);
		matches("core/*", "core", false);
		matches("core/**", "core/math/tests", true);
		matches("core/**", "core", false);
		matches("core/**", "corely/math", false);
		matches("**/tests", "tests", true);
		matches("**/tests", "a/b/tests", true);
		matches("a/**/z", "a/z", true);
		matches("a/**/z", "a/b/c/z", true);
		matches("./gen/", "gen", true);
		matches("gen\\Table.hx", "gen/Table.hx", true);
		matches("*.gen.hx", "Table.gen.hx", true);
		matches("*.gen.hx", "gen.hx", false);
		matches("a*b*c", "a-b-b-c", true);
		matches("a*bc*c", "abc", false);
		matches("ab*ba", "aba", false);
		matches("", "", false);

		var specific =
			[for (text in ["core/base", "core/ba*", "core/*-kit", "core/*", "core/**", "**/base"]) new PathGlob(text)];
		for (index in 1...specific.length)
			if (PathGlob.compareSpecificity(specific[index - 1], specific[index]) >= 0
				|| PathGlob.compareSpecificity(specific[index], specific[index - 1]) <= 0)
				throw 'Expected "${specific[index - 1].pattern}" to be more specific than "${specific[index].pattern}"';
		if (PathGlob.compareSpecificity(new PathGlob("ab/*c"), new PathGlob("ab/*d")) != 0)
			throw "Expected patterns that say equally much to compare equal";
	}

	/** Windows spellings of a path below a directory, which are checked as text on every system. */
	static function checkPathSpellings():Void {
		function below(root:String, path:String, expected:Null<String>):Void {
			var actual = WorkspaceFiles.relativeBelow(root, path);
			if (actual != expected)
				throw 'Expected "$path" below "$root" to be $expected, got $actual';
		}
		below("D:/tmp/ws", "D:\\tmp\\ws\\app\\Main.hx", "app/Main.hx");
		below("D:\\tmp\\ws\\", "d:/tmp/ws/app/Main.hx", "app/Main.hx");
		// An editor's `/tmp/...`, beside a resolved workspace directory, and the other way round.
		below("D:/tmp/ws", "/tmp/ws/app/Main.hx", "app/Main.hx");
		below("\\tmp\\ws", "C:\\tmp\\ws\\app\\Main.hx", "app/Main.hx");
		below("D:/", "/Main.hx", "Main.hx");
		below("D:/tmp/ws", "C:/tmp/ws/app/Main.hx", null);
		below("D:/tmp/ws", "/tmp/wsx/Main.hx", null);
		below("D:/tmp/ws", "/tmp/ws", null);
		below("D:/tmp/ws", "tmp/ws/Main.hx", null);
		below("/tmp/ws", "/tmp/ws/app/../Main.hx", "Main.hx");
	}

	static function checkDiscovery(root:String):Void {
		workspace(root, 'buildDir = "generated/ws"\n',
			'exclude = ["legacy", "tools/old"]\nexcludeFiles = ["kit/src/Imported.hx", "*.gen.hx", "schemas/**"]\n');
		library(root, "kit");
		for (path in [
			"Loose.hx",
			"kit/src/A.hx",
			"kit/src/Imported.hx",
			"kit/src/Table.gen.hx",
			"other/src/Imported.hx",
			"tools/old/Old.hx",
			"tools/new/New.hx",
			"kit/legacy/L.hx",
			"kit/build/B.hx",
			"kit/out/O.hx",
			"vendor/V.hx",
			"third_party/T.hx",
			".git/G.hx",
			"kit/.cache/C.hx",
			"generated/ws/W.hx",
			"schemas/deep/S.hx",
			"legacy.hx"
		])
			write(root, path, "class C {}\n");
		write(root, "kit/haxeon.live.toml", 'version = 1\n[package]\nname = "live"\n');
		write(root, "schemas/haxeon.toml", 'version = 1\n[package]\nname = "schemas"\n');
		write(root, "legacy/haxeon.toml", 'version = 1\n[package]\nname = "legacy"\n');
		var files = WorkspaceFiles.load(file(root));
		expectPaths(root, files.sources(), [
			"Loose.hx",
			"kit/src/A.hx",
			"legacy.hx",
			"other/src/Imported.hx",
			"tools/new/New.hx"
		]);
		// `excludeFiles` leaves out sources, never a manifest.
		expectPaths(root, files.manifests(), ["kit/haxeon.live.toml", "kit/haxeon.toml", "schemas/haxeon.toml"]);
		expectPaths(root, files.sources([Paths.join([root, "kit"]), Paths.join([root, "legacy.hx"])]),
			["kit/src/A.hx", "legacy.hx"]);
		expectPaths(root, files.sources([Paths.join([root, "kit/src/Imported.hx"])]), []);
		for (path in ["kit/src/Imported.hx", "tools/old/Old.hx", "schemas/deep/S.hx"])
			if (!files.excludes(Paths.join([root, path]).replace("/", "\\")))
				throw 'Expected the backslash spelling of $path to be left out';
		expectError(() -> files.sources([Paths.join([root, "kit/src/None.hx"])]), "not found");

		// A policy file's [lint] section stands for the workspace's; without one the workspace's applies.
		write(root, "policy.toml", '[lint]\nexclude = ["kit", "tools", "schemas", "other"]\n');
		write(root, "bare.toml", "[layering]\nlayers = []\n");
		expectPaths(root, WorkspaceFiles.load(file(root), Paths.join([root, "policy.toml"])).sources(),
			["Loose.hx", "legacy.hx"]);
		expectPaths(root, WorkspaceFiles.load(file(root), Paths.join([root, "bare.toml"])).sources(), [
			"Loose.hx",
			"kit/src/A.hx",
			"legacy.hx",
			"other/src/Imported.hx",
			"tools/new/New.hx"
		]);
		workspace(root, "", 'excludeFiles = "kit"\n');
		expectError(() -> WorkspaceFiles.load(file(root)), "excludeFiles");
	}

	static function checkLint(root:String):Void {
		var rules = '[defaults.lint]\nenable = ["no-unsafe-cast", "no-dynamic", "duplicate-branch"]\n';
		workspace(root, rules, "", "strict");
		library(root, "strict");
		library(root, "lenient", '[lint]\ndisable = ["no-unsafe-cast"]\n');
		write(root, "lenient/src/Cast.hx", CAST);
		// Clean: the one cast is in the package that turns the inherited rule off.
		expectStatus(["--workspace", file(root)], 0, "a clean workspace");

		write(root, "strict/src/Cast.hx", CAST);
		expectStatus(["--workspace", file(root)], 1, "an inherited rule");
		expectStatus(["--workspace", file(root), Paths.join([root, "lenient"])], 0, "a path without findings");
		expectStatus(["--workspace", file(root), Paths.join([root, "strict"])], 1, "a path with one");
		expectStatus(["--workspace", file(root), "--exclude", "no-unsafe-cast"], 0, "--exclude");
		expectStatus(["--workspace", file(root), "--only", "no-dynamic"], 0, "--only a rule without findings");
		expectStatus(["--workspace", file(root), "--only", "no-dynamic,no-unsafe-cast"], 1, "--only a rule with one");
		expectStatus(["--workspace", file(root), "--only", "no-unsafe-cast", "--exclude", "no-unsafe-cast"], 0,
			"--exclude of the rule --only names");

		workspace(root, rules, 'excludeFiles = ["strict/src/Cast.hx"]\n', "strict");
		expectStatus(["--workspace", file(root)], 0, "excludeFiles");
		workspace(root, rules, 'exclude = ["strict"]\n', "strict");
		expectStatus(["--workspace", file(root)], 0, "exclude");
		workspace(root, rules, "", "strict");
		write(root, "policy.toml", '[lint]\nexclude = ["strict"]\n');
		expectStatus(["--workspace", file(root), "--layering", Paths.join([root, "policy.toml"])], 0, "--layering");

		// --fix rewrites the workspace's files, but not an excluded one.
		var redundant =
			"function first(left:Int):Int\n\treturn left;\n\nfunction second(left:Int):Int\n\treturn first(left: left);\n";
		workspace(root, "", 'excludeFiles = ["strict/src/Kept.hx"]\n', "strict");
		write(root, "strict/src/Fixed.hx", redundant);
		write(root, "strict/src/Kept.hx", redundant);
		expectStatus(["--workspace", file(root)], 1, "a default rule");
		expectStatus(["--fix", "--workspace", file(root)], 0, "--fix");
		if (!HostFiles.readText(Paths.join([root, "strict/src/Fixed.hx"])).contains("first(left:)"))
			throw "lint --fix --workspace did not fix a file";
		if (HostFiles.readText(Paths.join([root, "strict/src/Kept.hx"])) != redundant)
			throw "lint --fix --workspace changed an excluded file";

		// What was an error stays one.
		expectError(() -> LintCommand.run(["--workspace", file(root), "--manifest", "haxeon.toml"]), "Usage:");
		expectError(() -> LintCommand.run(["--only", "split-packages,no-dynamic", "File.hx"]), "Usage:");
		expectError(() -> LintCommand.run(["--only", "split-packages", "--workspace", file(root), root]), "Usage:");
		expectError(() -> LintCommand.run(["--only", "split-packages,no-dynamic", "--workspace", file(root), root]),
			"do not accept path filters");
		expectError(() -> LintCommand.run(["--only", "split-packages,no-such-rule", "--workspace", file(root)]),
			"Unknown lint rule");
		expectError(() -> LintCommand.run(["--layering", "policy.toml", "File.hx"]), "requires \"--workspace FILE\"");
		expectError(() -> LintCommand.run([]), "at least one file");
	}

	/** An import of a package the file's own manifest does not depend on resolves, as `--manifest` makes it. */
	static function checkImports(root:String):Void {
		workspace(root, "", "");
		library(root, "kit", 'rootPackage = "demo.kit"\n', true);
		write(root, "kit/src/Tool.hx", "package demo.kit;\n\nclass Tool {}\n");
		library(root, "app");
		var source = "import demo.kit.Tool;\n\nclass App {}\n";
		write(root, "app/src/App.hx", source);
		expectStatus([Paths.join([root, "app/src/App.hx"])], 0, "an import no manifest resolves");
		expectStatus(["--manifest", Paths.join([root, "kit/haxeon.toml"]), Paths.join([root, "app/src/App.hx"])], 1,
			"an unused import --manifest resolves");
		expectStatus(["--workspace", file(root)], 1, "an unused import of another package");
		write(root, "app/src/App.hx", source.split("{}").join("{\n\tvar tool:Tool;\n}"));
		expectStatus(["--workspace", file(root)], 0, "a used import of another package");
	}

	/**
	 * Typed rules a manifest or a group enables get the projects, for the files that enable them, and by themselves the files no
	 * project reaches (`two`); those `--only` names get the projects alone. A directory stands for its files: here the workspace's, `typed`.
	 */
	static function checkTypedRules(root:String):Void {
		workspace(root, "", "", "one");
		library(root, "one", '[lint]\nenable = ["mutex-defer-release"]\n');
		library(root, "two");
		write(root, "one/src/One.hx", "class One {}\n");
		write(root, "two/src/Two.hx", "class Two {}\n");
		var calls:Array<String> = [], status = 0;
		function run(arguments:Array<String>):Int {
			calls = [];
			return LintCommand.run(arguments, null, (rule, files, fix) -> {
				calls.push('$rule ${[for (path in files) Paths.withoutDirectory(path)].join(",")}');
				return status;
			}, (rule, workspaceFile, paths, policy) -> {
				calls.push('$rule workspace${[for (path in paths) " " + Paths.withoutDirectory(path)].join("")}');
				return status;
			});
		}
		function expectCalls(arguments:Array<String>, expected:Array<String>):Void
			if (run(arguments) != status || calls.join("; ") != expected.join("; "))
				throw 'lint ${arguments.join(" ")}: expected ${expected.join("; ")}, got ${calls.join("; ")}';
		expectCalls(["--workspace", file(root)], ["mutex-defer-release workspace typed"]);
		status = 1;
		expectCalls(["--workspace", file(root)], ["mutex-defer-release workspace typed"]);
		status = 0;
		expectCalls(["--only", "mutex-defer-release", "--workspace", file(root)], ["mutex-defer-release workspace"]);
		expectCalls(["--only", "missing-import", "--workspace", file(root)], ["missing-import One.hx,Two.hx"]);
		expectCalls(["--only", "correctness", "--exclude", "throw-non-exception", "--workspace", file(root)], [
			"unbound-local workspace typed",
			"unbound-local Two.hx",
			"unreachable workspace typed",
			"unreachable Two.hx",
			"missing-import One.hx,Two.hx"
		]);

		checkMixedRules(root, expectCalls, found -> status = found);

		// More files than one command line holds go to several runs, each file to one.
		// No project reaches them, so they are given by themselves.
		workspace(root, "", "", "two");
		var count = 300;
		for (index in 0...count)
			write(root, 'one/src/Generated${ValueText.of(index).padStart(70, "0")}.hx', "class G {}\n");
		run(["--workspace", file(root)]);
		var given:Map<String, Bool> = [];
		for (call in calls)
			for (name in call.split(" ")[1].split(","))
				given.set(name, true);
		if (calls.length < 2 || [for (name in given.keys()) name].length != count + 1)
			throw 'Expected ${count + 1} files over several typed runs, got others over ${calls.length}';
	}

	/**
	 * The typed rules of `[defaults.lint]` check a workspace through its projects, each typed with the packages it depends on: they
	 * report the files that enable the rule alone, and tell apart modules of one name in two projects, which typed together would
	 * hide one another.
	 */
	static function checkProjectRules(root:String):Void {
		var used = "package demo.PACKAGE;\n\nimport demo.base.Shape;\n\nclass NAME {\n\tstatic var last = 0;\n\n"
			+ "\tpublic static function make():Shape\n\t\treturn new Shape(++last);\n}\n";
		function user(path:String, name:String):Void
			write(root, path, used.split("PACKAGE").join(path.split("/")[0]).split("NAME").join(name));
		function manifest(name:String, settings:String):Void
			write(root, '$name/haxeon.toml',
				'name = "$name"\nrootPackage = "demo.$name"\n'
				+ (name == "base" ? "" : 'dependencies = ["base"]\n') + settings);
		write(root, "demo.workspace.toml",
			'version = 1\nmembers = ["base", "app", "quiet", "alone"]\n\n[defaults.lint]\nenable = ["shared-mutable-static", "discarded-result"]\n\n'
			+ '[lint.excludeFilesByRule]\nshared-mutable-static = ["app/src/Skipped.hx"]\n'
			+ [for (name in ["app", "quiet", "first", "second"])
			'\n[[projects]]\nname = "$name"\npath = "$name/haxeon.toml"\n']
			.join(""));
		manifest("base", "");
		write(root, "base/src/Shape.hx",
			"package demo.base;\n\nclass Shape {\n\tpublic final size:Int;\n\n\tpublic function new(size:Int)\n\t\tthis.size = size;\n}\n");
		manifest("app", "");
		user("app/src/Use.hx", "Use");
		user("app/src/Skipped.hx", "Skipped");
		manifest("quiet", '\n[lint]\ndisable = ["shared-mutable-static"]\n');
		user("quiet/src/Quiet.hx", "Quiet");
		// A dropped Result is an error of the program too, so it is in the package the other rule does not type.
		write(root, "quiet/src/Dropped.hx",
			"package demo.quiet;\n\nfunction parsed():Result<Int, String>\n\treturn Ok(1);\n\nfunction drop():Void {\n\tparsed();\n}\n");
		// A library no project depends on.
		manifest("alone", "");
		user("alone/src/Alone.hx", "Alone");
		for (name in ["first", "second"]) {
			write(root, '$name/haxeon.toml', 'name = "$name"\nentry = "Main"\ndependencies = ["base"]\n');
			write(root, '$name/src/Main.hx', "function main():Void\n\ttrace(Helper.make().size);\n");
			write(root, '$name/src/Helper.hx',
				used.split("package demo.PACKAGE;\n\n").join("").split("NAME").join("Helper"));
		}

		var found:Array<String> = [], full = Paths.normalize(HostFiles.fullPath(root));
		function add(rule:String, report:TypedLintReport):Int {
			if (report.failed)
				throw 'lint --workspace did not type for $rule: ${report.lines.join("\n")}';
			for (line in report.lines)
				found.push('$rule ${Needed.present(line.splitOnce(".hx:"), line).before.removePrefix(full).removePrefix("/").removePrefix("\\") + ".hx"}');
			return report.lines.length > 0 ? 1 : 0;
		}
		function expectFound(arguments:Array<String>, expected:Array<String>):Void {
			found = [];
			var status = LintCommand.run(arguments.concat(["--workspace", file(root)]), null,
				(rule, files, _) -> add(rule, TypedLint.find(rule, files, full)),
				(rule, workspaceFile, paths, policy) -> add(rule,
				TypedLint.findWorkspace(rule, workspaceFile, paths, full, policyFile: policy)));
			if (found.join("; ") != expected.join("; ") || status != (expected.length > 0 ? 1 : 0))
				throw 'lint ${arguments.join(" ")}: expected ${expected.join("; ")}, got status $status and ${found.join("; ")}';
		}
		var statics = [
			for (path in ["app/src/Use.hx", "first/src/Helper.hx", "second/src/Helper.hx", "alone/src/Alone.hx"])
				'shared-mutable-static $path'
		];
		expectFound([], ["discarded-result quiet/src/Dropped.hx"].concat(statics));
		expectFound(["--exclude", "discarded-result"], statics);
		expectFound([Paths.join([root, "first"]), Paths.join([root, "quiet/src/Quiet.hx"])],
			["shared-mutable-static first/src/Helper.hx"]);
		expectFound(["--exclude", "shared-mutable-static", Paths.join([root, "app/src/Use.hx"])], []);
	}

	/** `--only` with rules of several kinds: each goes to its own pass, and a finding of any gives status 1. */
	static function checkMixedRules(root:String, expectCalls:(arguments:Array<String>, expected:Array<String>) -> Void,
			setStatus:(status:Int) -> Void):Void {
		function mixed(rules:String, more:Array<String>):Array<String>
			return ["--only", rules, "--workspace", file(root)].concat(more);
		var typed = "no-typedef-mutation workspace", shadow = Paths.join([root, "one/src/Shadow.hx"]);
		for (rules in ["shadowed-local", "class-view", "split-packages", "split-packages,shadowed-local"])
			for (found in [0, 1]) {
				setStatus(found);
				expectCalls(mixed('$rules,no-typedef-mutation', []), [typed]);
			}
		setStatus(0);
		expectCalls(mixed("shared-mutable-static,no-typedef-mutation", []), [typed, "shared-mutable-static workspace"]);
		// `missing-import` is typed too, but file by file.
		expectCalls(mixed("no-typedef-mutation,missing-import", [Paths.join([root, "one"])]),
			["missing-import One.hx", '$typed one']);
		expectCalls(mixed("split-packages,shadowed-local", ["--exclude", "shadowed-local"]), []);

		// The typed pass finds nothing here, so status 1 is the file pass's.
		var source =
			"function shadow():Int {\n\tfinal x = 1;\n\t{\n\t\tfinal x = 2;\n\t\ttrace(x);\n\t}\n\treturn x;\n}\n",
			ran = 0;
		function status(arguments:Array<String>, expected:Int, expectedRuns:Int = 1):Void {
			ran = 0;
			var got = LintCommand.run(arguments, null, null, (_, _, _, _) -> {
				ran++;
				return 0;
			});
			if (got != expected || ran != expectedRuns)
				throw new Exception('lint ${arguments.join(" ")}: expected status $expected and $expectedRuns typed run(s), got $got and $ran');
		}
		write(root, "one/src/Shadow.hx", source);
		status(mixed("shadowed-local,no-typedef-mutation", []), 1);
		status(mixed("shadowed-local,no-typedef-mutation", [Paths.join([root, "two"])]), 0);
		status(mixed("shared-mutable-static,no-typedef-mutation", []), 0, 2);
		status(mixed("split-packages,shadowed-local,no-typedef-mutation", []), 1);
		workspace(root, "", '[lint.excludeFilesByRule]\nshadowed-local = ["one/src/Shadow.hx"]\n', "one");
		status(mixed("shadowed-local,no-typedef-mutation", []), 0);
		workspace(root, "", "", "one");
		status(["--fix"].concat(mixed("shadowed-local,no-typedef-mutation", [])), 0);
		if (HostFiles.readText(shadow) == source)
			throw new Exception("lint --fix with a typed rule beside shadowed-local did not fix the file");
		expectError(() -> LintCommand.run(["--fix"].concat(mixed("split-packages,no-typedef-mutation", []))),
			"has no fix");
		HostFiles.deleteFile(shadow);
	}

	static function checkFormat(root:String):Void {
		workspace(root, "", 'exclude = ["legacy"]\nexcludeFiles = ["kit/src/Imported.hx"]\n');
		library(root, "kit");
		for (path in ["kit/src/A.hx", "kit/src/Imported.hx", "legacy/L.hx", "other/B.hx"])
			write(root, path, UNFORMATTED);
		function text(path:String):String
			return HostFiles.readText(Paths.join([root, path]));
		function fmt(arguments:Array<String>, expected:Int):Void {
			var status = CliDocAndFormatCommands.fmt(arguments);
			if (status != expected)
				throw 'fmt ${arguments.join(" ")}: expected status $expected, got $status';
		}
		fmt(["--check", "--workspace", file(root)], 1);
		if (text("kit/src/A.hx") != UNFORMATTED)
			throw "fmt --check --workspace wrote a file";
		fmt(["--workspace", file(root), Paths.join([root, "kit"])], 0);
		if (text("kit/src/A.hx") == UNFORMATTED || text("other/B.hx") != UNFORMATTED)
			throw "fmt --workspace FILE PATH did not format the files of PATH alone";
		fmt(["--workspace=" + file(root)], 0);
		if (text("other/B.hx") == UNFORMATTED)
			throw "fmt --workspace left a file unformatted";
		if (text("kit/src/Imported.hx") != UNFORMATTED || text("legacy/L.hx") != UNFORMATTED)
			throw "fmt --workspace changed an excluded file";
		fmt(["--check", "--workspace", file(root)], 0);

		// HXON documents are formatted beside the sources, each by itself, and left out by the same lists.
		var loose = "house   \"One\" {\n import \"missing.hxon\"\n  sizes=[1,2,]\n}\n", house = "kit/house.hxon";
		for (path in [house, "legacy/old.hxon"])
			write(root, path, loose);
		fmt(["--check", "--workspace", file(root)], 1);
		fmt(["--check", Paths.join([root, house])], 1);
		fmt(["--check", Paths.join([root, "kit"])], 1);
		if (text(house) != loose)
			throw "fmt --check wrote an HXON document";
		fmt(["--workspace", file(root)], 0);
		var tidy = "house \"One\" {\n  import \"missing.hxon\"\n  sizes = [1,2]\n}\n";
		if (text(house) != tidy)
			throw 'fmt --workspace gave an HXON document the layout ${text(house)}';
		if (text("legacy/old.hxon") != loose)
			throw "fmt --workspace changed an excluded HXON document";
		fmt(["--check", Paths.join([root, house])], 0);
		write(root, "kit/broken.hxon", "house \"One\" {\n  width = \n}\n");
		fmt([Paths.join([root, "kit/broken.hxon"])], 2);
		fmt(["--check", Paths.join([root, "kit/broken.hxon"]), Paths.join([root, house])], 2);
		if (text("kit/broken.hxon") != "house \"One\" {\n  width = \n}\n")
			throw "fmt changed a document that does not parse";
		expectError(() -> CliDocAndFormatCommands.fmt(["--stdin", "--workspace", file(root)]), "cannot be combined");
		expectError(() -> CliDocAndFormatCommands.fmt(["--stdin", "a.hxon", "b.hxon"]), "takes one path");
		expectError(() -> CliDocAndFormatCommands.fmt(["--workspace"]), "requires a value");
		expectError(() -> CliDocAndFormatCommands.fmt(["--check"]), "--workspace FILE");
	}

	static function checkHelp():Void {
		for (command => expected in ["lint" => "excludeFiles", "fmt" => "--workspace FILE",
			"check" => "names no entry"])
			if (!(CliHelp.command(command) ?? "").contains(expected))
				throw 'haxeon $command --help does not mention "$expected"';
	}

	static function file(root:String):String
		return Paths.join([root, "demo.workspace.toml"]);

	/** The workspace file, with `top` before its tables, or as one of them. Its project is a library the tests add. */
	static function workspace(root:String, top:String, lint:String, project:String = "kit"):Void
		write(root, "demo.workspace.toml",
			'version = 1\n$top\n[[projects]]\npath = "$project/haxeon.toml"\n\n[lint]\n$lint');

	static function library(root:String, name:String, settings:String = "", top:Bool = false):Void
		write(root, '$name/haxeon.toml', top ? 'version = 1\n$settings\n[package]\nname = "$name"\n'
			: 'version = 1\n[package]\nname = "$name"\n\n$settings');

	static function expectStatus(arguments:Array<String>, expected:Int, what:String):Void {
		var status = LintCommand.run(arguments);
		if (status != expected)
			throw '$what: expected status $expected from lint ${arguments.join(" ")}, got $status';
	}

	static function expectPaths(root:String, found:Array<String>, expected:Array<String>):Void {
		var full = HostFiles.fullPath(root),
			relative = [for (path in found) path.removePrefix(Paths.normalize(full) + "/")];
		if (relative.join("\n") != expected.join("\n"))
			throw 'Expected the files\n${expected.join("\n")}\ngot\n${relative.join("\n")}';
	}

	static function expectError(action:() -> Any, fragment:String):Void {
		var message = "";
		try
			action()
		catch (error:Exception)
			message = error.message;
		if (!message.contains(fragment))
			throw 'Expected an error mentioning "$fragment", got "$message"';
	}

	static function write(root:String, relative:String, text:String):Void {
		var path = Paths.join([root, relative]);
		HostFiles.createDirectory(Paths.directory(path));
		HostFiles.writeText(path, text);
	}
}
