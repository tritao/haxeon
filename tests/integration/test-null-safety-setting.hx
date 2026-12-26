#!/usr/bin/env haxeon
/**
 * A project's `nullSafety` setting, end to end: `haxeon create` relies on the default strict null safety; a project that assigns
 * null to a `String` fails to build under "strict" or when absent, rejects retired "warn", and builds clean when the setting is
 * "off". A Haxe command line's `--macro nullSafety(...)` checks as a project's setting does, and a command line without it is
 * off.
 */
import std.fs.Files;
import std.fs.Path;
import std.process.Environment;
import std.script.Script;

function main() {
	var root = Files.canonical(Path.of(Script.directory()).join("../..")).unwrap().toString(),
		suiteOut = Environment.variable("HAXEON_SUITE_OUT"),
		out = suiteOut == null || suiteOut == "" ? '$root/out' : suiteOut,
		work = '$out/test-null-safety-setting';
	Files.removeTree(work).unwrap();
	Files.createDirectory('$work/fresh').unwrap();

	var fresh = '$work/fresh', log = '$work/create.log';
	expectStatus(haxeon(["create", ".", "--template", "console"], fresh, log), 0, log, "create");
	if (Files.readText('$fresh/haxeon.toml').unwrap().indexOf("nullSafety") >= 0)
		Script.fail("FAIL: haxeon create should not emit redundant nullSafety setting");

	var source = "function main():Int {\n\tvar s:String = null;\n\treturn 0;\n}\n";
	for (setting in ["strict", "warn", "off", null]) {
		var name = setting == null ? "absent" : setting, project = '$work/$name';
		Files.createDirectory('$project/src').unwrap();
		write(project, "haxeon.toml",
			'version = 1\nentry = "Main"\nsourceRoots = ["src"]\n'
			+ (setting == null ? "" : 'nullSafety = "$setting"\n')
			+ '\n[package]\nname = "$name"\n');
		write(project, "src/Main.hx", source);
		log = '$work/$name.log';
		var status = haxeon(["build"], project, log),
			reported = Files.readText(log).unwrap().indexOf("Null safety") >= 0;
		switch setting {
			case "strict", null:
				expectFailure(status, log, 'a $name build of a null String');
				expectText(log, "Null safety", 'a $name build\'s error');
			case "warn":
				expectFailure(status, log, "a build with retired warn nullSafety");
				expectText(log, '"nullSafety" must be one of', "a retired warn manifest error");
			case _:
				expectStatus(status, 0, log, 'a build with the setting $name');
				if (reported)
					Script.fail('FAIL: a build with the setting $name reported null safety:\n${Files.readText(log).unwrap()}');
		}
	}

	// A Haxe command line is off unless a --macro nullSafety(...) turns the checker on for a path.
	var command = '$work/command';
	Files.createDirectory('$command/src').unwrap();
	write(command, "src/Main.hx", "class Main {\n\tstatic function main() {\n\tvar s:String = null;\n\t}\n}\n");
	log = '$work/command-off.log';
	expectStatus(haxeon(["-cp", "src", "-main", "Main"], command, log), 0, log, "a command line without the macro");
	log = '$work/command-strict.log';
	expectFailure(haxeon(["-cp", "src", "-main", "Main", "--macro", "nullSafety('Main', Strict)"], command, log), log,
		"a command line with --macro nullSafety('Main', Strict)");
	expectText(log, "Null safety", "the command line's error");
	println("PASS: nullSafety in haxeon.toml and --macro nullSafety(...) check, reject warn, and stay off as set");
}

function haxeon(arguments:Array<String>, directory:String, log:String):Int
	return Script.run(Script.haxeon(), arguments, {cwd: directory, log: log});

function expectStatus(status:Int, expected:Int, log:String, what:String):Void
	if (status != expected)
		Script.fail('FAIL: $what exited with $status, expected $expected; its log:\n${Files.readText(log).unwrap()}');

function expectFailure(status:Int, log:String, what:String):Void
	if (status == 0)
		Script.fail('FAIL: $what succeeded; its log:\n${Files.readText(log).unwrap()}');

function expectText(log:String, text:String, what:String):Void
	if (Files.readText(log).unwrap().indexOf(text) < 0)
		Script.fail('FAIL: $what lacks "$text"; the log:\n${Files.readText(log).unwrap()}');

function write(directory:String, path:String, content:String):Void
	Files.writeText('$directory/$path', content).unwrap();
