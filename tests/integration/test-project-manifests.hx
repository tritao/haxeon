#!/usr/bin/env haxeon
/**
 * Project manifests in TOML and JSON: `haxeon create` writes a haxeon.toml that builds and runs; `haxeon migrate --dry-run`
 * prints the TOML and changes nothing, `haxeon migrate` replaces haxeon.json with it (dependency, format and dependency sections
 * included) and the project still builds; a directory with both files is a usage error naming both; `haxeon add` keeps a
 * haxeon.toml's comments, and `haxeon add NAME` writes the latest release of the haxeon registry as `NAME = "^VERSION"`. Each command has its own help.
 */
import std.bytes.Bytes;
import std.crypto.Sha256;
import std.fs.Files;
import std.fs.Path;
import std.process.Environment;
import std.script.Script;

function main() {
	var root = Files.canonical(Path.of(Script.directory()).join("../..")).unwrap().toString(),
		suiteOut = Environment.variable("HAXEON_SUITE_OUT"),
		out = suiteOut == null || suiteOut == "" ? '$root/out' : suiteOut,
		work = '$out/test-project-manifests';
	Files.removeTree(work).unwrap();
	for (directory in ["fresh", "app/src", "lib/src/greet"])
		Files.createDirectory('$work/$directory').unwrap();

	for (command in ["create", "migrate"]) {
		var help = '$work/$command-help.log';
		expectStatus(haxeon([command, "--help"], work, help), 0, help, 'haxeon $command --help');
		if (Files.readText(help).unwrap().indexOf('Usage: haxeon $command') < 0)
			Script.fail('FAIL: haxeon $command --help printed:\n${Files.readText(help).unwrap()}');
	}

	// create writes TOML, which builds and runs.
	var fresh = '$work/fresh', log = '$work/create.log';
	expectStatus(haxeon(["create", ".", "--template", "console"], fresh, log), 0, log, "create");
	if (!exists('$fresh/haxeon.toml') || exists('$fresh/haxeon.json'))
		Script.fail('FAIL: create did not write haxeon.toml alone');
	write(fresh, "src/Main.hx", "function main():Int {\n\tprintln(\"fresh ran\");\n\treturn 0;\n}\n");
	log = '$work/fresh-run.log';
	expectStatus(haxeon(["run"], fresh, log), 0, log, "running the fresh project");
	expectText(log, "fresh ran", "the fresh project's output");


	// A JSON project with a path dependency on a JSON package, migrated.
	var app = '$work/app', lib = '$work/lib';
	write(lib, "haxeon.json", '{"version": 1, "package": {"name": "greet"}, "sourceRoots": ["src"]}\n');
	write(lib, "src/greet/Greeting.hx", "package greet;\n\nfunction text():String\n\treturn \"migrated ran\";\n");
	var json = '{\n\t"version": 1,\n\t"package": {"name": "app"},\n\t"entry": "Main",\n\t"sourceRoots": ["src"],\n'
		+ '\t"defines": ["app_define"],\n\t"dependencies": {"greet": {"path": "../lib"}},\n'
		+ '\t"format": {"indent": "spaces", "indentWidth": 2}\n}\n';
	write(app, "haxeon.json", json);
	write(app, "src/Main.hx",
		"function main():Int {\n\t#if app_define\n\tprintln(greet.Greeting.text());\n\t#end\n\treturn 0;\n}\n");
	log = '$work/migrate-dry.log';
	expectStatus(haxeon(["migrate", "--dry-run"], app, log), 0, log, "migrate --dry-run");
	for (line in [
		"version = 1",
		"entry = \"Main\"",
		"defines = [\"app_define\"]",
		"[package]\nname = \"app\"",
		"[dependencies]\ngreet = { path = \"../lib\" }",
		"[format]\nindent = \"spaces\"\nindentWidth = 2",
	])
		expectText(log, line, "the migrated manifest");
	if (Files.readText('$app/haxeon.json').unwrap() != json || exists('$app/haxeon.toml'))
		Script.fail("FAIL: migrate --dry-run changed the project");

	log = '$work/migrate.log';
	expectStatus(haxeon(["migrate"], app, log), 0, log, "migrate");
	if (exists('$app/haxeon.json') || !exists('$app/haxeon.toml'))
		Script.fail("FAIL: migrate did not replace haxeon.json with haxeon.toml");
	log = '$work/unmigrated-dep-run.log';
	expectStatus(haxeon(["run"], app, log), 2, log, "running with an unmigrated JSON dependency");
	expectText(log, "haxeon.json is no longer supported directly", "the error for an unmigrated JSON dependency");
	expectText(log, "haxeon migrate", "the migration hint for an unmigrated JSON dependency");

	log = '$work/migrate-lib.log';
	expectStatus(haxeon(["migrate"], lib, log), 0, log, "migrate lib");
	if (exists('$lib/haxeon.json') || !exists('$lib/haxeon.toml'))
		Script.fail("FAIL: migrate did not replace lib/haxeon.json with lib/haxeon.toml");
	log = '$work/migrated-run.log';
	expectStatus(haxeon(["run"], app, log), 0, log, "running the migrated project");
	expectText(log, "migrated ran", "the migrated project's output");
	// The format section reaches the formatter.
	write(app, "src/Formatted.hx", "class Formatted {\nfunction f() {}\n}\n");
	log = '$work/fmt.log';
	expectStatus(haxeon(["fmt", "src/Formatted.hx"], app, log), 0, log, "fmt in the migrated project");
	if (Files.readText('$app/src/Formatted.hx').unwrap() != "class Formatted {\n  function f() {}\n}\n")
		Script.fail('FAIL: fmt did not indent with two spaces:\n${Files.readText('$app/src/Formatted.hx').unwrap()}');
	log = '$work/migrate-toml.log';
	expectStatus(haxeon(["migrate"], app, log), 2, log, "migrate of a TOML project");

	// Both files: a usage error that names both, for a build and for a dependency's directory.
	write(app, "haxeon.json", json);
	log = '$work/both.log';
	expectStatus(haxeon(["build"], app, log), 2, log, "a build beside both manifests");
	expectText(log, "has both haxeon.toml and haxeon.json", "the error for both manifests");
	Files.delete('$app/haxeon.json').unwrap();
	write(lib, "haxeon.json", '{"version": 1, "package": {"name": "greet"}, "sourceRoots": ["src"]}\n');
	log = '$work/both-dependency.log';
	expectStatus(haxeon(["build"], app, log), 2, log, "a dependency with both manifests");
	expectText(log, "lib has both haxeon.toml and haxeon.json",
		"the dependency's error for both manifests");
	Files.delete('$lib/haxeon.json').unwrap();

	// add keeps the file as it was around the new entry.
	write(app, "haxeon.toml", "# The app.\n" + Files.readText('$app/haxeon.toml').unwrap());
	log = '$work/add.log';
	expectStatus(haxeon(["add", "--git", "https://example.org/extra.git", "--rev", "v1", "extra"], app, log), 0, log,
		"add");
	var manifest = Files.readText('$app/haxeon.toml').unwrap();
	if (!manifest.startsWith("# The app.\n")
		|| manifest.indexOf("greet = { path = \"../lib\" }\nextra = { git = \"https://example.org/extra.git\", rev = \"v1\" }\n")
		< 0)
		Script.fail('FAIL: add did not insert the dependency into [dependencies]:\n$manifest');

	// add NAME takes the latest release that is not yanked from the haxeon registry, written as its version range alone: the SDK's
	// registry for the packages it has (a checkout's lists packages/ at Haxeon's version), the source cache's for the others.
	var cache = '$work/source-cache',
		registry = '$cache/registry/${Sha256.digest(Bytes.ofString("haxeon")).toHex()}';
	Files.createDirectory(registry).unwrap();
	write(registry, "index.json",
		'{"version":1,"packages":{"widgets":{"versions":[{"version":"1.3.1","checksum":"a"},{"version":"1.4.0","checksum":"b","yanked":true}]}}}\n');
	Environment.setVariable("HAXEON_SOURCE_CACHE", cache);
	for (added in [{key: "ui", value: "^"}, {key: "widgets", value: "^1.3.1\""}]) {
		log = '$work/add-${added.key}.log';
		expectStatus(haxeon(["add", added.key], app, log), 0, log, 'add ${added.key}');
		if (Files.readText('$app/haxeon.toml').unwrap().indexOf('\n${added.key} = "${added.value}') < 0)
			Script.fail('FAIL: add ${added.key} did not write ${added.key} = "${added.value}...:\n${Files.readText('$app/haxeon.toml').unwrap()}');
	}
	log = '$work/add-missing.log';
	expectStatus(haxeon(["add", "missing"], app, log), 2, log, "add of a package the registry lacks");
	expectText(log, 'The registry has no package "missing"', "the error for a package the registry lacks");
	println("PASS: create writes TOML, migrate converts JSON, both manifests are refused, add keeps comments and adds registry packages");
}

function haxeon(arguments:Array<String>, directory:String, log:String):Int
	return Script.run(Script.haxeon(), arguments, {cwd: directory, log: log});

function expectStatus(status:Int, expected:Int, log:String, what:String):Void
	if (status != expected)
		Script.fail('FAIL: $what exited with $status, expected $expected; its log:\n${Files.readText(log).unwrap()}');

function expectText(log:String, text:String, what:String):Void
	if (Files.readText(log).unwrap().indexOf(text) < 0)
		Script.fail('FAIL: $what lacks "$text"; the log:\n${Files.readText(log).unwrap()}');

function write(directory:String, path:String, content:String):Void
	Files.writeText('$directory/$path', content).unwrap();

/** Whether something is at `path`. */
function exists(path:String):Bool
	return Files.metadata(path).isOk();
