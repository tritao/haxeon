import compiler.core.Paths;
import driver.NamedMains;
import platform.HostFiles;
import platform.HostSystem;
import platform.ProcessStatus;
import runtime.SystemRandom;
import std.fs.FileTree;
import std.fs.Files;
import std.fs.Path;
import std.process.Environment;
import std.regex.Regex;

/**
 * `haxeon check --workspace FILE --libraries` checks every library below a workspace file, listed among its projects or not, and
 * skips a package without sources. Without `--libraries` the command is `haxeon workspace check`.
 */
class CheckWorkspaceLibrariesMain {
	static final BAD = "class Bad {\n\tstatic function text():Int\n\t\treturn \"text\";\n}\n";

	static var root = "";

	static function main():Void {
		var restore = NamedMains.keeping(["HAXEON_COMPILER_SERVER"]);
		root = Paths.join([HostFiles.absolutePath("out"), "check-libraries-" + SystemRandom.next(0x7fffffff)]);
		var file = Paths.join([root, "demo.workspace.toml"]), all = ["--workspace", file, "--libraries"];
		workspace('exclude = ["legacy"]\n');
		write("app/haxeon.toml",
			'version = 1\nentry = "Main"\n\n[package]\nname = "app"\n\n[dependencies]\nbase = { path = "../base" }\n');
		write("app/src/Main.hx", 'import base.Base;\n\nfunction main():Void\n\tprintln(Base.one());\n');
		library("base");
		write("base/src/Base.hx",
			"package base;\n\nclass Base {\n\tpublic static function one():Int\n\t\treturn 1;\n}\n");
		// Depends on another library, and is in no project of the workspace.
		library("shapes", 'defines = ["round"]\n', '[dependencies]\nbase = { path = "../base" }\n');
		write("shapes/src/Circle.hx",
			"import base.Base;\n\nclass Circle {\n\tstatic function radius():Int\n\t\treturn #if round Base.one() #else \"flat\" #end;\n}\n");
		// Two libraries of one directory, told apart by their manifests.
		write("shapes/haxeon.flat.toml", 'version = 1\nsourceRoots = ["flat"]\n\n[package]\nname = "flat"\n');
		write("shapes/flat/Slab.hx", "class Slab {}\n");
		// Packages without sources: a missing source root, and one that holds no .hx file.
		library("meta", '', '[dependencies]\nbase = { path = "../base" }\n');
		library("schemas", 'sourceRoots = ["files"]\n');
		write("schemas/files/README.md", "No code.\n");
		// Left out: excluded and default-excluded directories, and a file that is no manifest.
		library("legacy");
		write("legacy/src/Bad.hx", BAD);
		library("vendor/other");
		write("vendor/other/src/Bad.hx", BAD);
		write("haxeon-sdk.toml", 'version = "1.0"\n');

		var output = expect(all, 0, [
			"Checking 5 libraries", "pass  base (base/haxeon.toml)", "pass  shapes (shapes/haxeon.toml)",
			"pass  flat (shapes/haxeon.flat.toml)", "skip  meta (meta/haxeon.toml)  (no .hx file in src)",
			"skip  schemas (schemas/haxeon.toml)  (no .hx file in files)", "3 passed, 0 failed, 2 skipped"
		]);
		for (absent in ["legacy", "vendor", "app (", "haxeon-sdk", "Failed"])
			if (output.contains(absent))
				throw 'Expected no "$absent" in:\n$output';
		for (jobs in [["-j", "1"], ["--jobs", "2"], ["--jobs=4"]])
			expect(all.concat(jobs), 0, [
				'${Regex.compile("[^0-9]").unwrap().replace(jobs.join(""), "")} at once',
				"3 passed"
			]);
		// The workspace file of the directory the command runs in.
		var previous = Files.workingDirectory().toString();
		_ = Files.setWorkingDirectory(Path.of(root)).unwrap();
		expect(["--libraries"], 0, ["3 passed"]);
		_ = Files.setWorkingDirectory(Path.of(previous)).unwrap();

		// A type error in a library no project reaches fails it alone; the check of the workspace's projects does not see it.
		library("broken");
		write("broken/src/Bad.hx", BAD);
		var failing = [
			"FAIL  broken (broken/haxeon.toml)",
			"Bad.hx:3:",
			"pass  base",
			"pass  shapes",
			"3 passed, 1 failed, 2 skipped",
			"Failed: broken (broken/haxeon.toml)"
		];
		expect(all, 1, failing);
		expect(all.concat(["-j", "1"]), 1, failing);
		expect(["--workspace", file], 0, ["Workspace check: 1 projects", "OK"]);
		expect(['--workspace=$file', "--only", "app", "-j", "2"], 0, ["1 projects", "2 jobs"]);
		FileTree.removeAll(Paths.join([root, "broken"])).unwrap();

		// A manifest that does not parse, and one that does not resolve, fail in their own names too.
		write("invalid/haxeon.toml", 'version = 1\nnullSafety = "maybe"\n\n[package]\nname = "invalid"\n');
		library("unresolved", '', '[dependencies]\nabsent = { path = "../absent" }\n');
		write("unresolved/src/A.hx", "class A {}\n");
		expect(all, 1, [
			"FAIL  invalid/haxeon.toml",
			"nullSafety",
			"FAIL  unresolved (unresolved/haxeon.toml)",
			"3 passed, 2 failed, 2 skipped"
		]);
		FileTree.removeAll(Paths.join([root, "invalid"])).unwrap();
		FileTree.removeAll(Paths.join([root, "unresolved"])).unwrap();

		// The options of a check reach each library's.
		write("base/src/Unused.hx", "package base;\n\nfunction side():Void {\n\tvar unused = 1;\n}\n");
		expect(all, 0, ["pass  base", "W1005", "3 passed"]);
		expect(all.concat(["--warnings-as-errors"]), 1, ["FAIL  base", "2 passed, 1 failed"]);
		expect(all.concat(["-W", "error"]), 1, ["FAIL  base"]);
		HostFiles.deleteFile(Paths.join([root, "base/src/Unused.hx"]));

		// Libraries that name one outputDir are checked in turn, not over each other.
		for (name in ["one", "two"]) {
			library(name, 'outputDir = "../shared"\n');
			write('$name/src/$name.hx', 'function $name():Void {}\n');
		}
		expect(all.concat(["-j", "4"]), 0, ["pass  one", "pass  two", "5 passed"]);

		for (refused in [
			{arguments: all.concat(["--project", "base"]), fragment: "--project"},
			{arguments: ["--workspace", file, "--project=base"], fragment: "--project"},
			{arguments: all.concat(["--build-dir", "out"]), fragment: "--build-dir"},
			{arguments: all.concat(["--watch"]), fragment: "takes only"},
			{arguments: all.concat(["--jobs", "none"]), fragment: "positive integer"},
			{arguments: ["--libraries", "--workspace"], fragment: "requires a value"},
			{arguments: ["--workspace", file, "--define", "x"], fragment: "Unknown workspace option"}
		])
			expect(refused.arguments, 2, [refused.fragment]);
		workspace('exclude = ["base", "shapes", "meta", "schemas", "legacy", "one", "two"]\n');
		expect(all, 2, ["has no library to check"]);
		expect(["--help"], 0, ["--libraries", "--workspace FILE"]);
		FileTree.removeAll(root).unwrap();
		println("PASS: haxeon check --workspace --libraries checks each library of a workspace");
		restore();
	}

	/** Runs `haxeon check` and returns what it printed, which must hold each of `fragments`. */
	static function expect(arguments:Array<String>, status:Int, fragments:Array<String>):String {
		Environment.setVariable("HAXEON_COMPILER_SERVER", "0");
		var process = ProcessStatus.start(Paths.join([
			Needed.present(Environment.variable("HAXEON_SDK"), "HAXEON_SDK"),
			"bin",
			HostSystem.systemName() == "Windows" ? "haxeon.exe" : "haxeon"
		]), ["check"].concat(arguments)),
			output = ProcessStatus.readAll(ProcessStatus.output(process)).toString()
				+ ProcessStatus.readAll(ProcessStatus.errors(process)).toString(),
			exited = ProcessStatus.wait(process);
		process.close();
		for (fragment in fragments)
			if (exited != status || !output.contains(fragment))
				throw 'haxeon check ${arguments.join(" ")}: expected status $status and "$fragment", got $exited and:\n$output';
		return output;
	}

	static function workspace(lint:String):Void
		write("demo.workspace.toml",
			'version = 1\n\n[[projects]]\npath = "app/haxeon.toml"\nname = "app"\n\n[lint]\n$lint');

	static function library(name:String, settings:String = "", tables:String = ""):Void
		write('$name/haxeon.toml',
			'version = 1\n$settings\n[package]\nname = "${Paths.withoutDirectory(name)}"\n\n$tables');

	static function write(relative:String, text:String):Void {
		var path = Paths.join([root, relative]);
		HostFiles.createDirectory(Paths.directory(path));
		HostFiles.writeText(path, text);
	}
}
