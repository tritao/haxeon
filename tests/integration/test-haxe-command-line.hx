#!/usr/bin/env haxeon
/**
 * Haxe command lines (`haxeon build.hxml`, `haxeon -cp src -main Main --hl out.hl`; cli.HaxeArguments): an .hxml file read as Haxe
 * reads it (comments, a value with spaces, a nested .hxml relative to the working directory), `--each` and `--next`, `--debug`,
 * `--cmd`, the last class path winning and the working directory searched last, `--cwd` for the rest of the run, a check when no
 * target is given, the help when there is nothing to compile, Haxe's "Type not found", a failing compilation stopping the rest,
 * and one usage error (status 2) that lists every unsupported option. Each built program prints what the same command line built
 * by the pinned stock Haxe prints, and the builds keep their state in the CLI's cache, not in the working directory.
 */
import std.fs.Files;
import std.fs.Path;
import std.json.Json;
import std.json.JsonValue;
import std.process.Environment;
import std.process.OperatingSystem;
import std.script.Script;

/** What the programs below print through: the one call that differs between Haxeon and stock Haxe. */
final SAY = "\tstatic function say(line:String) { #if haxeon println(line); #else Sys.println(line); #end }\n";

function main() {
	var root = Files.canonical(Path.of(Script.directory()).join("../..")).unwrap().toString(),
		suiteOut = Environment.variable("HAXEON_SUITE_OUT"),
		out = suiteOut == null || suiteOut == "" ? '$root/out' : suiteOut,
		work = '$out/test-haxe-command-line';
	for (directory in [work, cache(work)])
		Files.removeTree(directory).unwrap();
	for (directory in ["src", "other/src", "first", "second", "haxe"])
		Files.createDirectory('$work/$directory').unwrap();
	write(work, "src/Main.hx", "class Main {\n" + SAY + "\tstatic function main() {\n"
		+ "\t\t#if (greeting == \"hello world\") say(\"greeting: hello world\"); #else say(\"no greeting\"); #end\n"
		+ "\t\t#if debug say(\"debug\"); #end\n"
		+ "\t\tsay(\"helper \" + Helper.twice(21));\n\t}\n}\n");
	write(work, "src/Helper.hx", "class Helper {\n\tpublic static function twice(n:Int):Int return n * 2;\n}\n");
	write(work, "other/src/Other.hx", "class Other {\n" + SAY + "\tstatic function main() say(\"other\");\n}\n");
	write(work, "first/Pick.hx", "class Pick {\n" + SAY + "\tstatic function main() say(\"first\");\n}\n");
	write(work, "second/Pick.hx", "class Pick {\n" + SAY + "\tstatic function main() say(\"second\");\n}\n");
	write(work, "Root.hx", "class Root {\n" + SAY + "\tstatic function main() say(\"root\");\n}\n");
	write(work, "Broken.hx", "class Broken {\n\tstatic function main() {\n\t\tvar x:Int = \"text\";\n\t}\n}\n");
	// A comment line, indentation, a value with a space, and a `#` that is part of a line, not a comment, as in Haxe.
	write(work, "classes.hxml", "# the class paths\n-cp src\n  -cp other/src  \n");
	write(work, "build.hxml", "other/../classes.hxml\n-D greeting=hello world\n--each\n\n-main Main\n--hl out/main.hl\n"
		+ "--cmd echo ran > out/cmd.txt\n--next\n-main Other\n--debug\n--hl out/other.hl\n");

	// Each output of build.hxml, run by the VM, prints what stock Haxe's build of the same file prints.
	var log = '$work/build.log';
	expectStatus(haxeon(["build.hxml"], work, log), 0, log, "build.hxml");
	if (Files.readText('$work/out/cmd.txt').unwrap().trim() != "ran")
		Script.fail("FAIL: --cmd did not run after the first compilation");
	var stock = '$root/.tools/haxe/haxe' + (Environment.operatingSystem() == Windows ? ".exe" : "");
	var stockBuild = Files.readText('$work/build.hxml').unwrap().split("out/").join("haxe/");
	write(work, "stock.hxml", stockBuild);
	Script.check(stock, ["stock.hxml"], {cwd: work});
	for (name in ["main", "other"]) {
		var ours = Script.output(Script.vm(), ['$work/out/$name.hl']),
			theirs = Script.output(Script.vm(), ['$work/haxe/$name.hl']);
		if (ours != theirs)
			Script.fail('FAIL: $name.hl printed ${Json.print(JsonValue.Text(ours))}, stock Haxe\'s ${Json.print(JsonValue.Text(theirs))}');
	}
	if (Script.output(Script.vm(), ['$work/out/other.hl']) != "other")
		Script.fail("FAIL: the compilation after --next did not build Other");
	// Only the module is written beside the user's output; the build's state stays in the CLI's cache.
	if (exists('$work/out/main.hl.hli')
		|| exists('$work/.haxeon-hxml')
		|| !exists(cache(work)) || Files.list(cache(work)).unwrap().length != 2)
		Script.fail("FAIL: the builds did not keep their state, one directory each, in the CLI's hxml cache");

	// The working directory is a class path, looked in last; --cwd moves it for the rest of the run, so every path of the
	// compilation, the class path given before it too, is relative to the new one.
	log = '$work/root.log';
	expectStatus(haxeon(["-cp", "src", "-main", "Root", "--hl", "out/root.hl"], work, log), 0, log,
		"an entry in the working directory");
	if (Script.output(Script.vm(), ['$work/out/root.hl']) != "root")
		Script.fail("FAIL: the entry in the working directory did not build");
	log = '$work/cwd.log';
	expectStatus(haxeon(["-cp", "src", "--cwd", "other", "-main", "Other", "--hl", "../out/cwd.hl"], work, log), 0, log,
		"a compilation after --cwd");
	if (Script.output(Script.vm(), ['$work/out/cwd.hl']) != "other")
		Script.fail("FAIL: --cwd did not make the class path given before it relative to the new directory");

	// Nothing to compile prints the help and succeeds, as Haxe does; a missing entry is Haxe's "Type not found", status 1.
	log = '$work/nothing.log';
	expectStatus(haxeon(["-cp", "src", "--hl", "out/nothing.hl"], work, log), 0, log,
		"a command line with nothing to compile");
	if (!Files.readText(log).unwrap().contains("Usage: haxeon"))
		Script.fail('FAIL: nothing to compile did not print the help; it printed:\n${Files.readText(log).unwrap()}');
	log = '$work/missing.log';
	expectStatus(haxeon(["-main", "Missing", "--hl", "out/missing.hl"], work, log), 1, log, "a missing entry");
	if (Files.readText(log).unwrap().trim() != "Type not found : Missing")
		Script.fail('FAIL: a missing entry printed:\n${Files.readText(log).unwrap()}');

	// Arguments on the command line, Haxe's way: the class path given last is looked in first.
	log = '$work/pick.log';
	expectStatus(haxeon(["-cp", "first", "-cp", "second", "-main", "Pick", "--hl", "out/pick.hl"], work, log), 0, log,
		"the Haxe arguments");
	if (Script.output(Script.vm(), ['$work/out/pick.hl']) != "second")
		Script.fail("FAIL: the class path given last did not win, as it does in Haxe");

	// No target: the program is only type-checked, so a type error fails and nothing is written.
	log = '$work/check.log';
	expectStatus(haxeon(["-main", "Broken"], work, log), 1, log, "a check of a program with a type error");
	if (!Files.readText(log).unwrap().contains("Broken.hx:3:"))
		Script.fail('FAIL: the check did not report the type error; its log:\n${Files.readText(log).unwrap()}');

	// A compilation that fails stops the ones after it, as in Haxe.
	write(work, "stops.hxml", "-main Broken\n--hl out/broken.hl\n--next\n-cp src\n-main Main\n--hl out/after.hl\n");
	log = '$work/stops.log';
	expectStatus(haxeon(["stops.hxml"], work, log), 1, log, "stops.hxml");
	if (exists('$work/out/after.hl'))
		Script.fail("FAIL: the compilation after a failed one was built");

	// What Haxeon does not build is one usage error listing each option, and nothing is built.
	log = '$work/unsupported.log';
	expectStatus(haxeon(["build.hxml", "--js", "out/main.js", "--macro", "include('pack')", "-lib", "heaps",
		"--interp"], work, log),
		2, log, "unsupported options");
	var message = Files.readText(log).unwrap();
	for (expected in ["--js out/main.js", "--macro include('pack')", "-lib heaps", "--interp"])
		if (!message.contains(expected))
			Script.fail('FAIL: the usage error does not name "$expected"; it says:\n$message');
	println("PASS: .hxml files and Haxe arguments build as stock Haxe builds them; unsupported options are one usage error");
}

/** The CLI's hxml cache for this test, so it never reuses or disturbs the user's. */
function cache(work:String):String
	return work + "-cache";

function haxeon(arguments:Array<String>, directory:String, log:String):Int
	return Script.run(Script.haxeon(), arguments, {
		cwd: directory,
		env: ["HAXEON_HXML_CACHE" => cache(directory)],
		log: log
	});

function expectStatus(status:Int, expected:Int, log:String, what:String):Void
	if (status != expected)
		Script.fail('FAIL: $what exited with $status, expected $expected; its log:\n${Files.readText(log).unwrap()}');

function write(directory:String, path:String, content:String):Void
	Files.writeText('$directory/$path', content).unwrap();

/** Whether something is at `path`. */
function exists(path:String):Bool
	return Files.metadata(path).isOk();
