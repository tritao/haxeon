import cli.CliHelp;
import compiler.core.Paths;
import driver.NamedMains;
import platform.HostFiles;
import platform.HostSystem;
import platform.ProcessStatus;
import runtime.SystemRandom;
import std.fs.FileTree;
import std.process.Environment;
import std.regex.Regex;

/**
 * `haxeon workspace check` type-checks each project of a workspace, reports each as pass, FAIL or not run, and fails when one does.
 * It takes the options of `haxeon check` that say which warnings count and how they are printed.
 */
class WorkspaceCheckMain {
	final root = Paths.join([HostFiles.absolutePath("out"), "workspace-check-" + SystemRandom.next(0x7fffffff)]);

	static function main():Void {
		var restore = NamedMains.keeping(["HAXEON_COMPILER_IDLE_SECONDS"]);
		// The projects' compile servers answer every check here after the first, as they do a user's; then they are not needed.
		Environment.setVariable("HAXEON_COMPILER_IDLE_SECONDS", "20");
		var test = new WorkspaceCheckMain();
		try {
			test.run();
		} catch (error:Exception) {
			FileTree.removeAll(test.root).unwrap();
			throw error;
		}
		FileTree.removeAll(test.root).unwrap();
		println("PASS: haxeon workspace check reports each project, its warnings and its failures");
		restore();
	}

	function new() {}

	function run():Void {
		workspace(["alpha", "gamma"]);
		write("kit/haxeon.toml", '[package]\nname = "kit"\n');
		write("kit/src/Kit.hx",
			"package kit;\n\nclass Kit {\n\tpublic static function one():Int\n\t\treturn 1;\n}\n");
		project("alpha", "import kit.Kit;\n\nfunction main():Void\n\tprintln(Kit.one());\n");
		project("gamma", "function main():Void\n\tprintln(2);\n");
		testClean();
		testWarnings();
		testBroken();
		testRefusedOptions();
		testHelp();
	}

	function testClean():Void {
		var output = expect([], 0, [
			"Workspace check: 2 projects",
			"pass  alpha",
			"pass  gamma",
			"2 passed, 0 failed",
			"OK in"
		]);
		absent(output, ["FAIL", "cached", "main.hl"]);
		for (name in ["alpha", "gamma"])
			if (HostFiles.exists(Paths.join([root, name, "build", "host", "main.hl"])))
				throw 'workspace check wrote a module of $name';
		absent(expect(["--only", "gamma"], 0, ["1 projects", "pass  gamma", "1 passed, 0 failed"]), ["alpha"]);
		absent(expect(["-v", "minimal"], 0, ["pass  alpha", "2 passed"]), ["compile-project", "Slowest"]);
		// On a machine short of memory a check says that it waits for the other compiles, however quiet it is.
		var quiet = Regex.compile("(?m)^Waiting for memory: [^\\n]*\\n").unwrap().replace(expect(["--verbosity=quiet"],
			0, []), "");
		if (quiet != "")
			throw 'Expected no output of a quiet check that passes, got:\n$quiet';
	}

	function testWarnings():Void {
		project("gamma", "function main():Void {\n\tvar unused = 1;\n\tprintln(2);\n}\n");
		expect([], 0, ["Main.hx:2:", "W1005", "2 passed, 0 failed"]);
		for (strict in [["-W", "error"], ["--warning=unused-local=error"], ["--warnings-as-errors"]])
			expect(strict, 1, ["Main.hx:2:", "W1005", "pass  alpha", "FAIL  gamma", "1 passed, 1 failed"]);
		// The last rule wins, as for haxeon check.
		absent(expect(["-W", "error", "-W", "unused-local=off"], 0, ["2 passed"]), ["W1005"]);
		project("gamma", "function main():Void\n\tprintln(2);\n");
	}

	function testBroken():Void {
		workspace(["alpha", "broken", "gamma"]);
		project("broken", "function main():Void {\n\tvar count:Int = \"text\";\n\tprintln(count);\n}\n");
		var failing = [
			"broken/src/Main.hx:2:",
			"pass  alpha",
			"FAIL  broken",
			"(does not compile)",
			"pass  gamma",
			"2 passed, 1 failed",
			"FAILED (1 actions)"
		];
		// The full format, the default, names the file from the current directory and quotes the line.
		var line = "var count:Int = \"text\";", escape = "\x1b[";
		absent(expect(["--color=never"], 1, failing.concat([line])), [escape]);
		expect(["--color", "always", "--only", "broken"], 1, [escape, "FAIL  broken", "0 passed, 1 failed"]);
		absent(expect(["--diagnostic-format=short"], 1, ["Main.hx:2:18: E1002: ", "FAIL  broken"]), [line]);
		expect(["--only", "alpha", "--only", "gamma"], 0, ["2 passed, 0 failed"]);

		// A quiet check prints the diagnostics and names what failed.
		absent(expect(["-v", "quiet"], 1, ["broken/src/Main.hx:2:", "FAIL  broken"]), [
			"alpha",
			"gamma",
			"Workspace check"
		]);
		// Projects start in the order of their names.
		expect(["--fail-fast", "--jobs", "1", "--compilers", "1"], 1, ["FAIL  broken", "not run"]);
	}

	function testRefusedOptions():Void {
		for (refused in [
			{arguments: ["--diagnostic-format=json"], fragment: "Unknown diagnostic format"},
			{arguments: ["--color", "sometimes"], fragment: "Unknown color mode"},
			{arguments: ["-v", "loud"], fragment: "Unknown verbosity"},
			{arguments: ["-W", "unused-local=loud"], fragment: "NAME=LEVEL"},
			{arguments: ["-W"], fragment: "requires a value"},
			{arguments: ["--define", "x"], fragment: "Unknown workspace option"}
		])
			expect(refused.arguments, 2, [refused.fragment]);
	}

	/** The help of the command and of each subcommand names every option the check takes. */
	static function testHelp():Void
		for (topic in ["workspace", "workspace check", "workspace test"]) {
			var help = CliHelp.command(topic) ?? "";
			for (option in [
				"--workspace", "--tag", "--exclude-tag", "--only", "--jobs", "--compilers", "--fail-fast", "-W",
				"--warnings-as-errors", "--frozen-ffi", "-v, --verbosity", "--color", "--diagnostic-format"
			])
				if (!help.contains(option))
					throw 'haxeon help $topic does not name $option:\n$help';
		}

	/** Runs `haxeon workspace check` on the workspace and returns what it printed, which must hold each of `fragments`. */
	function expect(arguments:Array<String>, status:Int, fragments:Array<String>):String {
		var process = ProcessStatus.start(Paths.join([
			Needed.present(Environment.variable("HAXEON_SDK"), "HAXEON_SDK"),
			"bin",
			HostSystem.systemName() == "Windows" ? "haxeon.exe" : "haxeon"
		]),
			["workspace", "check", "--workspace", Paths.join([root, "demo.workspace.toml"])].concat(arguments)),
			output = ProcessStatus.readAll(ProcessStatus.output(process)).toString()
				+ ProcessStatus.readAll(ProcessStatus.errors(process)).toString(),
			exited = ProcessStatus.wait(process);
		process.close();
		var missing = [for (fragment in fragments) if (!output.contains(fragment)) '"$fragment"'];
		if (exited != status || missing.length > 0)
			throw 'haxeon workspace check ${arguments.join(" ")}: expected status $status and ${missing.join(", ")}, got $exited and:\n$output';
		return output;
	}

	static function absent(output:String, fragments:Array<String>):Void
		for (fragment in fragments)
			if (output.contains(fragment))
				throw 'Expected no "$fragment" in:\n$output';

	function workspace(names:Array<String>):Void
		write("demo.workspace.toml",
			[for (name in names) '[[projects]]\nname = "$name"\npath = "$name/haxeon.toml"\n'].join("\n"));

	function project(name:String, source:String):Void {
		write('$name/haxeon.toml',
			'entry = "Main"\n\n[package]\nname = "$name"\n\n[dependencies]\nkit = { path = "../kit" }\n');
		write('$name/src/Main.hx', source);
	}

	function write(relative:String, text:String):Void {
		var path = Paths.join([root, relative]);
		HostFiles.createDirectory(Paths.directory(path));
		HostFiles.writeText(path, text);
	}
}
