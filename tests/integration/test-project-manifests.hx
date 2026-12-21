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

	// Variant manifests: `haxeon migrate --project dir/haxeon.<variant>.json` outputs `dir/haxeon.<variant>.toml`
	// even when `dir/haxeon.toml` exists, and `--dry-run` succeeds even when the target already exists.
	var liveJson =
		'{"version": 1, "package": {"name": "app-live"}, "entry": "Main", "sourceRoots": ["src"], "defines": ["live_mode"]}\n';
	write(app, "haxeon.live.json", liveJson);
	log = '$work/migrate-variant-dry.log';
	expectStatus(haxeon(["migrate", "--dry-run", "--project", '$app/haxeon.live.json'], work, log), 0, log,
		"migrate --dry-run on variant manifest");
	expectText(log, 'defines = ["live_mode"]', "variant manifest dry-run output");
	if (!exists('$app/haxeon.live.json') || exists('$app/haxeon.live.toml'))
		Script.fail("FAIL: variant migrate --dry-run modified files");

	log = '$work/migrate-variant.log';
	expectStatus(haxeon(["migrate", "--project", '$app/haxeon.live.json'], work, log), 0, log,
		"migrate on variant manifest beside haxeon.toml");
	if (exists('$app/haxeon.live.json') || !exists('$app/haxeon.live.toml') || !exists('$app/haxeon.toml'))
		Script.fail("FAIL: variant migrate did not write haxeon.live.toml while keeping haxeon.toml");
	// Recreate haxeon.live.json beside haxeon.live.toml: --dry-run still prints, non-dry-run refuses both.
	write(app, "haxeon.live.json", liveJson);
	log = '$work/migrate-variant-existing-dry.log';
	expectStatus(haxeon(["migrate", "--dry-run", "--project", '$app/haxeon.live.json'], work, log), 0, log,
		"variant migrate --dry-run when target already exists");
	expectText(log, 'defines = ["live_mode"]', "variant migrate --dry-run output when target exists");
	log = '$work/migrate-variant-existing.log';
	expectStatus(haxeon(["migrate", "--project", '$app/haxeon.live.json'], work, log), 2, log,
		"variant migrate when target already exists");
	expectText(log, "has both haxeon.live.toml and haxeon.live.json", "error naming both variant files");
	Files.delete('$app/haxeon.live.json').unwrap();

	// Workspace migration: --workspace PATH (with --dry-run and real migration) and auto-detection in cwd.
	var wsDir = '$work/ws';
	Files.createDirectory('$wsDir/sub/src').unwrap();
	write(wsDir, "sub/haxeon.toml", 'version = 1\nentry = "Main"\nsourceRoots = ["src"]\n\n[package]\nname = "sub"\n');
	write(wsDir, "sub/src/Main.hx", "function main() {}\n");
	var wsJson = '{\n\t"version": 1,\n\t"buildDir": "build/ws",\n'
		+ '\t"format": {"indent": "spaces", "indentWidth": 3},\n'
		+ '\t"layering": {"layers": [["sub"]]},\n'
		+ '\t"projects": [{"path": "sub/haxeon.toml", "name": "sub", "tags": ["fast"], "shards": 2}]\n}\n';
	write(wsDir, "demo.workspace.json", wsJson);
	log = '$work/migrate-ws-dry.log';
	expectStatus(haxeon(["migrate", "--dry-run", "--workspace", '$wsDir/demo.workspace.json'], work, log), 0, log,
		"migrate --dry-run --workspace");
	for (line in [
		"version = 1",
		"buildDir = \"build/ws\"",
		"[format]\nindent = \"spaces\"\nindentWidth = 3",
		"[layering]\nlayers = [\n  [\"sub\"],\n]",
		"[[projects]]\npath = \"sub/haxeon.toml\"\nname = \"sub\"\ntags = [\"fast\"]\nshards = 2",
	])
		expectText(log, line, "the migrated workspace manifest");
	if (!exists('$wsDir/demo.workspace.json') || exists('$wsDir/demo.workspace.toml'))
		Script.fail("FAIL: migrate --dry-run --workspace modified files");

	// Auto-detect *.workspace.json when running `haxeon migrate` in the workspace directory.
	log = '$work/migrate-ws.log';
	expectStatus(haxeon(["migrate"], wsDir, log), 0, log, "migrate auto-detecting *.workspace.json");
	if (exists('$wsDir/demo.workspace.json') || !exists('$wsDir/demo.workspace.toml'))
		Script.fail("FAIL: migrate did not replace demo.workspace.json with demo.workspace.toml");
	// Migrating again refuses an already-TOML workspace.
	log = '$work/migrate-ws-again.log';
	expectStatus(haxeon(["migrate"], wsDir, log), 2, log, "migrate on already-TOML workspace");
	expectText(log, "is already TOML", "already-TOML workspace error");
	// Recreating .workspace.json beside .workspace.toml: --dry-run succeeds, real migrate refuses both.
	write(wsDir, "demo.workspace.json", wsJson);
	log = '$work/migrate-ws-existing-dry.log';
	expectStatus(haxeon(["migrate", "--dry-run", "--workspace", '$wsDir/demo.workspace.json'], work, log), 0, log,
		"migrate --dry-run --workspace when target already exists");
	log = '$work/migrate-ws-existing.log';
	expectStatus(haxeon(["migrate", "--workspace", '$wsDir/demo.workspace.json'], work, log), 2, log,
		"migrate --workspace when target already exists");
	expectText(log, "has both demo.workspace.toml and demo.workspace.json", "error naming both workspace files");
	Files.delete('$wsDir/demo.workspace.json').unwrap();

	// Migrated demo.workspace.toml works with workspace plan, fmt, and lint --only layering!
	log = '$work/ws-plan.log';
	expectStatus(haxeon(["workspace", "plan"], wsDir, log), 0, log,
		"workspace plan auto-discovering demo.workspace.toml");
	expectText(log, "demo.workspace.toml: 1 projects", "workspace plan output");
	log = '$work/ws-layering.log';
	expectStatus(haxeon(["lint", "--only", "layering", "--workspace", '$wsDir/demo.workspace.toml'], wsDir, log), 0,
		log,
		"lint --only layering on demo.workspace.toml");
	write(wsDir, "Loose.hx", "class Loose {\nfunction f() {}\n}\n");
	log = '$work/ws-fmt.log';
	expectStatus(haxeon(["fmt", "Loose.hx"], wsDir, log), 0, log, "fmt using demo.workspace.toml");
	if (Files.readText('$wsDir/Loose.hx').unwrap() != "class Loose {\n   function f() {}\n}\n")
		Script.fail('FAIL: fmt did not use demo.workspace.toml format:\n${Files.readText('$wsDir/Loose.hx').unwrap()}');

	println("PASS: create writes TOML, migrate converts JSON/variants/workspaces, both manifests are refused, add keeps comments and adds registry packages");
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
