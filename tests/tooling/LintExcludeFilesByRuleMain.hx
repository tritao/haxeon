import build.WorkspaceManifest;
import cli.CliDocAndFormatCommands;
import cli.CliHelp;
import compiler.core.Paths;
import lint.LintCommand;
import lint.TypedLint;
import platform.HostFiles;
import runtime.SystemRandom;
import runtime.ValueText;
import std.fs.FileTree;
import workspace.WorkspaceFiles;

/**
 * `[lint.excludeFilesByRule]` leaves a source file out of one lint rule, or of a group's rules, while the others still check it: in
 * the rules that read files and in the typed rules that check a workspace. `[lint] excludeFiles` still leaves files out of all.
 */
class LintExcludeFilesByRuleMain {
	/** One finding of `no-unsafe-cast`, one of `no-dynamic` and one of `shadowed-local`. */
	static final MIXED =
		"function convert(value:Any, other:Dynamic):String {\n\tif (value != null) {\n\t\tfinal other = 1;\n\t}\n"
		+ "\treturn cast value;\n}\n";

	static final LOCKING =
		"import std.thread.Mutex;\n\nfunction hold(mutex:Mutex):Void {\n\tmutex.acquire();\n}\n";

	static function main():Void {
		var base = Paths.join([HostFiles.absolutePath("out"), "exclude-by-rule-" + SystemRandom.next(0x7fffffff)]);
		checkMatching(Paths.join([base, "matching"]));
		checkErrors(Paths.join([base, "errors"]));
		checkFileRules(Paths.join([base, "files"]));
		checkFix(Paths.join([base, "fix"]));
		checkTypedFileRules(Paths.join([base, "typed-files"]));
		checkTypedWorkspace(Paths.join([base, "typed-workspace"]));
		if (!(CliHelp.command("lint") ?? "").contains("[lint.excludeFilesByRule]"))
			throw "haxeon lint --help does not mention [lint.excludeFilesByRule]";
		FileTree.removeAll(base).unwrap();
		println("PASS: [lint.excludeFilesByRule] leaves files out of single lint rules");
	}

	/** The entries match as those of `excludeFiles` do: each pattern leaves out the same files in either place. */
	static function checkMatching(root:String):Void {
		var paths = [
			"kit/src/A.hx", "kit/src/Imported.hx", "other/src/Imported.hx", "kit/src/Table.gen.hx", "gen/deep/G.hx",
			"gen/H.hx"
		];
		for (path in paths)
			write(root, path, "class C {}\n");
		write(root, "kit/haxeon.toml", 'version = 1\n[package]\nname = "kit"\n');
		for (pattern => expected in [
			"kit/src/Imported.hx" => ["kit/src/Imported.hx"],
			"Imported.hx" => ["kit/src/Imported.hx", "other/src/Imported.hx"],
			"*.gen.hx" => ["kit/src/Table.gen.hx"],
			"gen/*" => ["gen/H.hx"],
			"gen/**" => ["gen/deep/G.hx", "gen/H.hx"],
			"**/src/I*.hx" => ["kit/src/Imported.hx", "other/src/Imported.hx"],
			"./gen/H.hx" => ["gen/H.hx"],
			"src/A.hx" => []
		]) {
			workspace(root, '[lint.excludeFilesByRule]\nshadowed-local = ["$pattern"]\n');
			var files = WorkspaceFiles.load(file(root));
			if (files.sources().length != paths.length)
				throw '"$pattern" took files from the workspace, not only from a rule';
			for (path in paths) {
				var full = Paths.join([HostFiles.fullPath(root), path]),
					rules = files.excludedRules(full).join(",");
				equal(rules, expected.indexOf(path) >= 0 ? "shadowed-local" : "",
					'the rules "$pattern" keeps from $path');
				if (files.excludes(full))
					throw '"$pattern" left $path out of every rule';
			}
			workspace(root, '[lint]\nexcludeFiles = ["$pattern"]\n');
			var global = WorkspaceFiles.load(file(root));
			for (path in paths)
				equal(ValueText.of(global.excludes(Paths.join([HostFiles.fullPath(root), path]))),
					ValueText.of(expected.indexOf(path) >= 0), 'whether excludeFiles "$pattern" excludes $path');
		}
		// A group stands for its rules, and adds to what a rule of it lists.
		workspace(root,
			'[lint.excludeFilesByRule]\ncorrectness = ["kit/src/A.hx"]\nshadowed-local = ["gen/H.hx"]\n');
		var files = WorkspaceFiles.load(file(root)),
			grouped = files.excludedRules(Paths.join([HostFiles.fullPath(root), "kit/src/A.hx"]));
		for (rule in ["shadowed-local", "unbound-local", "missing-import"])
			if (grouped.indexOf(rule) < 0)
				throw 'Expected "correctness" to stand for "$rule", got $grouped';
		equal(files.excludedRules(Paths.join([HostFiles.fullPath(root), "gen/H.hx"])).join(","), "shadowed-local",
			"the rules of gen/H.hx");
		equal(files.excludedRules("/elsewhere/kit/src/A.hx").join(","), "",
			"the rules of a file outside the workspace");
	}

	static function checkErrors(root:String):Void {
		write(root, "kit/haxeon.toml", 'version = 1\n[package]\nname = "kit"\n');
		for (entry => fragment in [
			'shadowed-locals = ["A.hx"]' => '"shadowed-locals"',
			'split-packages = ["A.hx"]' => '"split-packages"',
			'layering = ["A.hx"]' => '"layering"',
			'shadowed-local = "A.hx"' => '"shadowed-local" must be an array of strings'
		]) {
			workspace(root, '[lint.excludeFilesByRule]\n$entry\n');
			var message = "";
			try
				WorkspaceManifest.load(file(root))
			catch (error:Exception)
				message = error.message;
			if (!message.contains("[lint.excludeFilesByRule]") || !message.contains(fragment))
				throw 'Expected an error on "$entry" naming $fragment, got "$message"';
		}
	}

	static function checkFileRules(root:String):Void {
		var rules = "no-unsafe-cast,no-dynamic,shadowed-local";
		write(root, "kit/haxeon.toml",
			'version = 1\n[package]\nname = "kit"\n\n[lint]\nenable = ["no-unsafe-cast", "no-dynamic", "shadowed-local"]\n');
		write(root, "kit/src/Mixed.hx", MIXED);
		function status(arguments:Array<String>, expected:Int, what:String):Void
			equal(ValueText.of(LintCommand.run(arguments.concat(["--workspace", file(root)]))), ValueText.of(expected),
				'the status of lint with $what');
		function each(casts:Int, dynamics:Int, shadows:Int, what:String):Void {
			status(["--only", "no-unsafe-cast"], casts, '$what: no-unsafe-cast');
			status(["--only", "no-dynamic"], dynamics, '$what: no-dynamic');
			status(["--only", "shadowed-local"], shadows, '$what: shadowed-local');
		}
		workspace(root, "");
		each(1, 1, 1, "no exclusion");

		// One rule skips the file, whether the command line or its manifest chooses the rules; the others report it.
		workspace(root, '[lint.excludeFilesByRule]\nshadowed-local = ["kit/src/Mixed.hx"]\n');
		each(1, 1, 0, "one rule excluded");
		status(["--only", rules], 1, "several rules, one excluded");
		status([], 1, "the manifest's rules, one excluded");
		write(root, "kit/src/Other.hx", MIXED);
		each(1, 1, 1, "another file");
		HostFiles.deleteFile(Paths.join([root, "kit/src/Other.hx"]));

		workspace(root,
			'[lint.excludeFilesByRule]\nshadowed-local = ["Mixed.hx"]\nno-dynamic = ["kit/**"]\nno-unsafe-cast = ["*.hx"]\n');
		status([], 0, "each rule excluded");
		status(["--only", rules], 0, "each named rule excluded");

		// Beside excludeFiles, which leaves its files out of every rule.
		write(root, "kit/src/Whole.hx", MIXED);
		workspace(root,
			'[lint]\nexcludeFiles = ["Whole.hx"]\n\n[lint.excludeFilesByRule]\nshadowed-local = ["Mixed.hx"]\n');
		each(1, 1, 0, "both kinds");
		workspace(root,
			'[lint]\nexcludeFiles = ["Mixed.hx"]\n\n[lint.excludeFilesByRule]\nshadowed-local = ["Whole.hx"]\n');
		each(1, 1, 0, "both kinds, swapped");
		workspace(root, '[lint]\nexcludeFiles = ["Mixed.hx", "Whole.hx"]\n');
		each(0, 0, 0, "excludeFiles alone");

		// The [lint] section of a policy file stands for the workspace's.
		workspace(root, "");
		write(root, "policy.toml", '[lint.excludeFilesByRule]\nshadowed-local = ["kit/**"]\n');
		status(["--only", "shadowed-local", "--layering", Paths.join([root, "policy.toml"])], 0, "a policy file");
		status(["--only", "no-dynamic", "--layering", Paths.join([root, "policy.toml"])], 1,
			"another rule and a policy file");

		// The formatter has no lint rules, so it still reads the file.
		workspace(root, '[lint.excludeFilesByRule]\nall = ["Mixed.hx"]\n');
		write(root, "kit/src/Mixed.hx", "function  spaced( ):Void {}\n");
		equal(ValueText.of(CliDocAndFormatCommands.fmt(["--check", "--workspace", file(root)])), "1", "fmt --check");
	}

	/** `--fix` applies the other rules' fixes to the file, and none of the excluded rule. */
	static function checkFix(root:String):Void {
		var source = "function first(left:Int):Int\n\treturn left;\n\nfunction second(left:Int, all:Array<Int>):Int {\n"
			+ "\tall.resize(0);\n\treturn first(left: left);\n}\n";
		write(root, "kit/haxeon.toml", 'version = 1\n[package]\nname = "kit"\n');
		write(root, "kit/src/Fixed.hx", source);
		workspace(root, '[lint.excludeFilesByRule]\nredundant-argument-name = ["Fixed.hx"]\n');
		equal(ValueText.of(LintCommand.run(["--fix", "--workspace", file(root)])), "0", "the status of --fix");
		equal(HostFiles.readText(Paths.join([root, "kit/src/Fixed.hx"])),
			source.replace("resize(0)", "truncate(0)"),
			"the fixed file");
	}

	/** A typed rule a manifest enables is given the files it is not excluded from. */
	static function checkTypedFileRules(root:String):Void {
		write(root, "kit/haxeon.toml",
			'version = 1\n[package]\nname = "kit"\n\n[lint]\nenable = ["mutex-defer-release", "discarded-result"]\n');
		write(root, "kit/src/One.hx", "class One {}\n");
		write(root, "kit/src/Two.hx", "class Two {}\n");
		workspace(root, '[lint.excludeFilesByRule]\nmutex-defer-release = ["One.hx"]\n');
		var calls:Array<String> = [];
		LintCommand.run(["--workspace", file(root)], null, (rule, files, fix) -> {
			calls.push('$rule ${[for (path in files) Paths.withoutDirectory(path)].join(",")}');
			return 0;
		});
		equal(calls.join("; "), "discarded-result One.hx,Two.hx; mutex-defer-release Two.hx", "the typed runs");
	}

	/** `haxeon lint --only mutex-defer-release --workspace FILE`, which types whole projects. */
	static function checkTypedWorkspace(root:String):Void {
		write(root, "kit/haxeon.toml",
			'version = 1\nentry = "Main"\nscopeSourceRoots = false\n\n[package]\nname = "kit"\n');
		write(root, "kit/src/Main.hx",
			"import std.thread.Mutex;\n\nfunction main():Void {\n\tfinal mutex = new Mutex();\n\tOne.hold(mutex);\n\tTwo.hold(mutex);\n"
			+ "\tvar unbound;\n}\n");
		write(root, "kit/src/One.hx", LOCKING);
		write(root, "kit/src/Two.hx", LOCKING);
		function found(rule:String):String {
			var report = TypedLint.findWorkspace(rule, file(root), [], root);
			if (report.failed)
				throw 'The workspace does not type: ${report.lines.join("\n")}';
			// Up to the extension, not the first colon: a Windows path has one after its drive.
			return [for (line in report.lines) Paths.withoutDirectory(Needed.present(line.splitOnce(".hx:"),
				line).before + ".hx")]
				.join(",");
		}
		workspace(root, "");
		equal(found("mutex-defer-release"), "One.hx,Two.hx", "the files reported without an exclusion");
		workspace(root,
			'[lint.excludeFilesByRule]\nmutex-defer-release = ["kit/src/One.hx"]\ndiscarded-result = ["*.hx"]\n');
		equal(found("mutex-defer-release"), "Two.hx", "the files reported with one excluded");
		workspace(root, '[lint.excludeFilesByRule]\nmutex-defer-release = ["*.hx"]\n');
		equal(found("mutex-defer-release"), "", "the files reported with all excluded");
		equal(found("unbound-local"), "Main.hx", "the files another rule reports");
		workspace(root,
			'[lint]\nexcludeFiles = ["Two.hx"]\n\n[lint.excludeFilesByRule]\nmutex-defer-release = ["One.hx"]\n');
		equal(found("mutex-defer-release"), "", "the files reported with excludeFiles too");
	}

	static function file(root:String):String
		return Paths.join([root, "demo.workspace.toml"]);

	static function workspace(root:String, lint:String):Void
		write(root, "demo.workspace.toml", 'version = 1\n\n[[projects]]\npath = "kit/haxeon.toml"\n\n$lint');

	static function equal(actual:String, expected:String, what:String):Void
		if (actual != expected)
			throw 'Expected $what to be "$expected", got "$actual"';

	static function write(root:String, relative:String, text:String):Void {
		var path = Paths.join([root, relative]);
		HostFiles.createDirectory(Paths.directory(path));
		HostFiles.writeText(path, text);
	}
}
