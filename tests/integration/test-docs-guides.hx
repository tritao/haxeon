#!/usr/bin/env haxeon
/**
 * Check published links and match the guides, language tour and migration pages to their examples, as described in
 * docs/DEVELOPMENT.md. Build copies of each project and check its output or open its app for a few frames.
 * `--no-build` checks the pages only. `--errors-only` builds only the error reference examples. `--only SLUG` builds only the
 * examples of that slug (`--only 02-live-editing`).
 */
import std.fs.Files;
import std.fs.Path;
import std.json.Json;
import std.process.Child;
import std.process.Command;
import std.process.Environment;
import std.process.OperatingSystem;
import std.regex.Regex;
import std.script.Script;
import std.text.StringBuilder;
import std.time.Clock;
import std.time.Instant;

private typedef Block = {
	final language:String;
	final info:String;
	final line:Int;
	final lines:Array<String>;
}

private typedef Example = {
	final section:String;
	final slug:String;
	final source:String;
	final relative:String;
}

/** The published sections also determine which pages and examples the suite checks. */
final PUBLISHED = ["guides", "learn", "coming-from", "reference"];

function main() {
	// With `/` on every system, as the links resolved against it are.
	var root = Path.of(directoryOf(directoryOf(Script.directory()))).toString(),
		failures:Array<String> = [],
		examples:Array<Example> = [],
		pages = 0,
		checked = 0;
	var args = Environment.arguments(),
		errorsOnly = args.contains("--errors-only");
	for (section in PUBLISHED) {
		var directory = joinPath([root, "docs", section]);
		var names = markdownPages(directory, "");
		names.sort(compareStrings);
		if (section == "reference")
			examples = examples.concat(referenceErrorProjects(joinPath([directory, "examples"]), failures));
		else if (!errorsOnly)
			examples = examples.concat(exampleProjects(section, joinPath([directory, "examples"])));
		for (name in names) {
			var page = joinPath([directory, name]),
				text = normalize(Files.readText(page).unwrap()),
				shown = 'docs/$section/$name';
			checkLinks(root, page, shown, text, failures);
			checkCheckoutPaths(shown, text, failures);
			pages++;
			if (section == "reference" && name == "ERRORS.md")
				checkErrorsPage(root, shown, text, failures);
			if (section == "reference")
				continue;
			if (section == "guides" && name != "README.md"
				&& !Regex.compile("^[0-9][0-9]-[a-z0-9-]+\\.md$").unwrap().isMatch(name)) {
				failures.push('$shown: a guide is named NN-slug.md (docs/DEVELOPMENT.md)');
				continue;
			}
			var example = joinPath([directory, "examples", withoutExtension(name)]),
				files = exists(example) ? exampleFiles(example, "") : [];
			for (block in fencedBlocks(text)) {
				var output = block.language == "text" && block.info.contains('title="Output"');
				if (block.language != "haxe" && block.language != "hx" && block.language != "toml" && !output)
					continue;
				checked++;
				var candidates = output
					? [for (file in files) if (Path.of(file).name() == "expected-output.txt") file] : files;
				if (candidates.length == 0) {
					failures.push('$shown:${block.line}: no example ${output ? "expected-output.txt" : "file"} under '
						+ 'docs/$section/examples/${withoutExtension(name)}/ to hold this block');
					continue;
				}
				var gap = block.language == "toml" ? "# ..." : output ? null : "// ...", found = false;
				for (file in candidates) {
					var contents = normalize(Files.readText(joinPath([example, file])).unwrap()).split("\n");
					if (contains(contents, block.lines, gap)) {
						found = true;
						break;
					}
				}
				if (!found)
					failures.push('$shown:${block.line}: this ```${block.info} block is in no file of docs/$section/examples/'
						+ '${withoutExtension(name)}/:\n${block.lines.join("\n")}');
			}
		}
	}
	if (failures.length > 0)
		Script.fail("FAIL: blocks do not match their examples, or links leave the published docs:\n\n"
			+ failures.join("\n\n"));
	var pageSummary = '$checked blocks match their examples and links in $pages published pages pass';
	if (args.contains("--no-build")) {
		println('PASS: $pageSummary');
		return;
	}

	var suiteOut = Environment.variable("HAXEON_SUITE_OUT"),
		work = joinPath([
			suiteOut == null || suiteOut == "" ? joinPath([root, "out"]) : suiteOut,
			"test-docs-guides"
		]);
	if (exists(work))
		Script.check("cmake", ["-E", "rm", "-rf", work]);
	Files.createDirectory(work).unwrap();
	var only = args.indexOf("--only");
	if (only >= 0 && only + 1 < args.length) {
		var slug = args[only + 1];
		examples = examples.filter(example -> example.slug == slug);
		if (examples.length == 0)
			Script.fail('FAIL: no example has slug "$slug"');
	}
	var built = 0, rejected = 0;
	for (example in examples) {
		// A copy, so builds write nowhere in the tree; under its own directory name, which names the package.
		var project = joinPath([work, example.section, example.slug, example.relative]);
		copyTree(example.source, project);
		if (example.section == "reference") {
			checkErrorExample(project, example.relative);
			rejected++;
			continue;
		}
		var app = isApp(project);
		println('== ${example.section}/${example.slug}/${example.relative}');
		if (app) {
			var log = joinPath([project, "create.log"]);
			expectStatus(haxeon(["create", "."], project, log), 0, log, "adding the runner with haxeon create .");
		}
		var log = joinPath([project, "build.log"]);
		expectStatus(haxeon(["build"], project, log), 0, log, '${example.slug}: haxeon build');
		if (app && WITHOUT_UI_HOST.contains(example.slug))
			presentFrames(project);
		else if (app)
			openWindow(project, ["run", "--"], "run");
		else
			runProgram(project);
		switch [example.section, example.slug] {
			case ["guides", "01-first-app"]:
				firstApp(root, project);
			case ["guides", "02-live-editing"]:
				liveEditing(root, joinPath([root, "docs", example.section, "examples", example.slug]), project);
			case ["guides", "03-ui-basics"] if (example.relative == "tasks"):
				uiBasics(joinPath([root, "docs", example.section, "examples", example.slug]), project);
			case ["coming-from", "haxe"]:
				var buildLog = joinPath([project, "release-build.log"]),
					runLog = joinPath([project, "release-run.log"]),
					executable = joinPath([
						project,
						"build",
						PLATFORM,
						"bin",
						PLATFORM == "windows" ? "haxe.exe" : "haxe"
					]);
				expectStatus(haxeon(["build", "--build-mode", "release"], project, buildLog), 0, buildLog,
					"building the Haxe migration example in release mode");
				expectStatus(Script.run(executable, [], {cwd: project, log: runLog}), 0, runLog,
					"running the Haxe migration example's executable");
				if (normalize(content(runLog)) != normalize(content(joinPath([project, "expected-output.txt"]))))
					Script.fail('FAIL: the Haxe migration executable printed:\n${Files.readText(runLog).unwrap()}');
			case ["guides", "05-shipping"]:
				shipping(project);
			case _:
		}
		built++;
	}
	println('PASS: $pageSummary, $built example projects build and run, and $rejected fail with their expected code');
}

/** "Your first app": the manifest is the one `haxeon create my_app` writes, and the release build runs on its own. */
function firstApp(root:String, project:String):Void {
	var fresh = joinPath([directoryOf(project), "fresh"]), log = joinPath([project, "fresh.log"]);
	Files.createDirectory(fresh).unwrap();
	expectStatus(haxeon(["create", "my_app"], fresh, log), 0, log,
		"haxeon create my_app");
	if (Files.readText(joinPath([fresh, "my_app", "haxeon.toml"])).unwrap() != Files.readText(joinPath([
		project,
		"haxeon.toml"
	])).unwrap())
		Script.fail("FAIL: docs/guides/examples/01-first-app/my_app/haxeon.toml is not the manifest haxeon create my_app writes; "
			+ "update the example and the guide");
	if (hasXvfb()) {
		var executable = appFiles(joinPath([project, "build", PLATFORM, "app"])).executable;
		log = joinPath([project, "idle-frames.log"]);
		var idle = Script.run("xvfb-run", ["-a", "timeout", "20", executable, "--frames=10"], {cwd: project, log: log});
		// A hang leaves an empty log, so the log becomes a second run under gdb showing where each thread waits.
		if (idle == 124 && Script.run("sh", ["-c", "command -v gdb >/dev/null"]) == 0)
			Script.run("xvfb-run", [
				"-a", "timeout", "-s", "INT", "20", "gdb", "-batch", "-ex",
				"handle SIGSEGV SIGBUS SIGFPE SIGPIPE nostop noprint pass",
				"-ex", "run", "-ex", "thread apply all bt", "--args", executable, "--frames=10"
			], {
				cwd: project,
				log: log
			});
		expectStatus(idle, 0, log, "running an idle window for ten frames without capture");

		if (Script.run("sh", ["-c", "command -v xmessage && command -v xwininfo"], {log: log}) == 0) {
			log = joinPath([project, "capture-window.log"]);
			var capture = joinPath([project, "capture-window"]);
			var decoy = "xmessage -title 'My App' -geometry 173x129+850+320 decoy & pid=$!\n"
				+ "trap 'kill $pid' EXIT\n"
				+ "for i in {1..50}; do xwininfo -name 'My App' >/dev/null 2>&1 && break; sleep 0.1; done\n"
				+ "xwininfo -name 'My App' >/dev/null || exit 1\n"
				+ 'timeout 20 "$1" --frames=10 "$2"';
			expectStatus(Script.run("xvfb-run", ["-a", "bash", "-c", decoy, "_", executable, '--capture=$capture'],
				{cwd: project, log: log}), 0, log, "capturing the app with a same-title window already open");
			var reference = Files.read(joinPath([project, "capture-run", "frame.png"])).unwrap();
			var actual = Files.read(joinPath([capture, "frame.png"])).unwrap();
			// A PNG's IHDR stores its width and height immediately after the chunk type.
			if (actual.sub(16, 8).compare(reference.sub(16, 8)) != 0)
				Script.fail("FAIL: capture dimensions changed when a same-title window was open");
		}
	}
	log = joinPath([project, "release.log"]);
	expectStatus(haxeon(["build", "--build-mode=release"], project, log), 0, log, "haxeon build --build-mode=release");
	var built = appFiles(joinPath([project, "build", PLATFORM, "app"]));
	if (!exists(built.executable) || exists(built.module))
		Script.fail('FAIL: the release build did not leave ${built.executable} alone, without a module beside it');
	openWindow(project, [], "release", built.executable);
}

/**
 * "UI basics": the reader's clicks and typing, played from the example's input/ scripts, change the app's state as the guide
 * says. Each script `NAME.json` ends in the state the app reports (`diagnosticState`) listed for it here.
 */
function uiBasics(example:String, project:String):Void {
	var expected:Map<String, String> = [
		// Select the second task, type a title in the form and click Add: the new task is added and selected.
		"add-task" => '{"tasks":4,"selected":3,"tab":"tasks","dark":false}',
		// Tick Done, open the Settings tab and turn on the dark theme.
		"dark-theme" => '{"tasks":3,"selected":0,"tab":"settings","dark":true}'
	];
	for (name => state in expected) {
		var script = joinPath([example, "input", '$name.json']),
			capture = joinPath([project, 'capture-$name']),
			log = joinPath([project, '$name.log']),
			command = [
				Script.haxeon(),
				"run",
				"--",
				"--capture-seconds=5",
				'--capture=$capture',
				'--input-script=$script'
			];
		var status = hasXvfb() ? Script.run("xvfb-run", ["-a"].concat(command),
			{cwd: project, log: log}) : Script.run(command[0], command.slice(1), {
				cwd: project,
				log: log
			});
		expectStatus(status, 0, log, 'running the task list with input/$name.json');
		var text = content(joinPath([capture, "app-state.json"])), wanted = Json.parse(state).unwrap().asObject();
		var reported = text == "" ? null : Json.parse(text).unwrap().asObject();
		if (wanted == null)
			Script.fail('FAIL: input/$name.json expects $state, which is not an object');
		for (field in wanted) {
			var value = reported?.field(field.name);
			if (value == null || Json.print(value) != Json.print(field.value))
				Script.fail('FAIL: after input/$name.json the task list reports $text, expected $state; its log:\n${content(log)}');
		}
	}
}

/**
 * "Shipping": the release build is one executable with the packages' libraries beside it and no module, the directory the
 * guide archives with tar runs from wherever it is unpacked, and a release build refuses to be watched.
 */
function shipping(project:String):Void {
	var log = joinPath([project, "release.log"]);
	expectStatus(haxeon(["build", "--build-mode=release"], project, log), 0, log, "haxeon build --build-mode=release");
	var built = appFiles(joinPath([project, "build", PLATFORM, "app"]));
	if (!exists(built.executable) || exists(built.module))
		Script.fail('FAIL: the release build did not leave ${built.executable} alone, without a module beside it');
	// The app directory, archived as the guide does on Linux, runs from wherever it is unpacked (a bundle's libraries are in it).
	var archive = joinPath([project, 'my_app-$PLATFORM.tar.gz']),
		unpacked = joinPath([directoryOf(project), "unpacked"]);
	Script.check("tar", ["-czf", archive, "-C", joinPath([project, "build", PLATFORM]), "app"]);
	Files.createDirectory(unpacked).unwrap();
	Script.check("tar", ["-xzf", archive, "-C", unpacked]);
	openWindow(project, [], "unpacked", appFiles(joinPath([unpacked, "app"])).executable);
	log = joinPath([project, "release-watch.log"]);
	expectStatus(haxeon(["run", "--build-mode=release", "--watch"], project, log), 2, log,
		"haxeon run --build-mode=release --watch");
}

/**
 * "Live editing": the app starts as "Your first app" left it, runs under `haxeon run --watch` (its entry class has the
 * live entry points, so the watch patches it), and takes the guide's
 * edits in order, each a version of src/Main.hx in the example's steps/ whose name says what it does: `-patch` patches the
 * running app, `-reload` reloads its module, `-error` fails the build while the app runs on.
 */
function liveEditing(root:String, example:String, project:String):Void {
	var main = joinPath([project, "src", "Main.hx"]), original = Files.readText(main).unwrap();
	if (original != Files.readText(joinPath([root, "docs/guides/examples/01-first-app/my_app/src/Main.hx"])).unwrap())
		Script.fail("FAIL: the live editing example does not start from the app Your first app ends with");
	var events = joinPath([project, "build", "host", "main.hl.watch-events.jsonl"]),
		log = joinPath([project, "live.log"]),
		headless = hasXvfb() ? ["xvfb-run", "-a"] : [];
	// The watch writes to a file, so it has no pipes; in a group of its own, so closing it ends the app and xvfb-run too.
	var watch = switch new Command("sh").args(["-c", 'exec "$$@" > "$log" 2>&1', "sh"].concat(headless)
		.concat([Script.haxeon(), "run", "--watch"])).directory(project).stdin(Discard).group().spawn() {
			case Ok(child): child;
			case Err(error): Script.fail('FAIL: the watch could not be started: ${error.describe()}');
				throw "unreachable";
		};
	var steps = [for (name in entryNames(joinPath([example, "steps"]))) name];
	steps.sort(compareStrings);
	waitFor(watch, log, () -> content(log).contains("haxeon: running"), 900, "the app to start");
	for (index in 0...steps.length) {
		var step = steps[index],
			expected = step.endsWith("-patch") ? '"kind":"patch-applied"' : step.endsWith("-reload")
				? "reloaded the module" : step.endsWith("-error") ? '"kind":"build-failed"' : null;
		if (expected == null) {
			stop(watch, 'FAIL: steps/$step must end in -patch, -reload or -error, which says what the edit does');
			return;
		}
		final expectedEvent = expected;
		var edit = Files.readText(joinPath([example, "steps", step, "Main.hx"])).unwrap(), applied = false, attempt = 0;
		// An edit the host sees before it has loaded the app is no patch but the module it loads. The first edit goes back and
		// forth until one patches: from then on the host runs the app.
		while (!applied) {
			var before = lines(events).length;
			Files.writeText(main, edit).unwrap();
			applied = waitFor(watch, log, () -> {
				var added = lines(events).slice(before);
				for (line in added)
					if (line.contains(expectedEvent))
						return true;
				for (line in added)
					if (line.contains('"kind":"patch-rejected"')
						|| (expected != '"kind":"build-failed"' && line.contains('"kind":"build-failed"'))
						|| (step.endsWith("-patch") && line.contains('"kind":"reload"')))
						stop(watch,
							'FAIL: steps/$step: expected $expected, got $line; the watch log:\n${content(log)}');
				return false;
			}, index == 0 ? 60 : 300, 'steps/$step to be applied ($expected)', index == 0 && attempt < 4);
			if (!applied) {
				attempt++;
				before = lines(events).length;
				Files.writeText(main, original).unwrap();
				waitFor(watch, log,
					() -> lines(events).slice(before).filter(line -> line.contains('"kind":"build-ok"'))
					.length > 0, 300, "the first version to build again");
				waitFor(watch, log,
					() -> lines(events).slice(before).any(line -> line.contains('"kind":"patch-applied"')
					|| line.contains('"kind":"reload"')),
					5, "the live host to apply the restored version", true);
			}
		}
		println('ok: steps/$step');
	}
	stop(watch, null);
	// What the guide shows the terminal printing, but the revision numbers, which a retried first edit moves.
	for (text in [
		"haxeon: source changed; rebuilding Haxe code",
		"haxeon: patched live module to revision ",
		"(the build requires a reload: global_layout_changed Main.step); reloading module",
		"haxeon: reloaded live module to revision ",
		'error[E1005]: Unknown static field "Main.stpe"',
		"haxeon: build failed; keeping the current app open"
	])
		if (!content(log).contains(text))
			Script.fail('FAIL: the live session did not print "$text", which docs/guides/02-live-editing.md shows; its log:\n'
				+ content(log));
}

/**
 * Waits up to `seconds` for `done`, while the watch runs; false on time out when `mayTimeOut`, else the test fails, as it does
 * when the watch exits.
 */
function waitFor(watch:Child, log:String, done:() -> Bool, seconds:Float, what:String,
		mayTimeOut:Bool = false):Bool {
	var deadline = Instant.now().after(seconds);
	while (!done()) {
		if (watch.exitStatus() != null)
			stop(watch, 'FAIL: the watch exited while waiting for $what; its log:\n${content(log)}');
		if (!Instant.now().isBefore(deadline)) {
			if (mayTimeOut)
				return false;
			stop(watch, 'FAIL: waited $seconds s for $what; the watch log:\n${content(log)}');
		}
		Clock.sleep(0.2);
	}
	return true;
}

/** Ends the watch, its app and its xvfb-run, and with `failure` the test. */
function stop(watch:Child, failure:Null<String>):Void {
	watch.close();
	if (failure != null)
		Script.fail(failure);
}

/** Runs the app (`haxeon` with `arguments`, or `executable`) for ten frames with a capture, headless where it can be. */
function openWindow(project:String, arguments:Array<String>, name:String, ?executable:String):Void {
	var capture = joinPath([project, 'capture-$name']),
		log = joinPath([project, '$name.log']),
		command = (executable == null ? [Script.haxeon()].concat(arguments) : [executable]).concat([
			"--frames=10",
			'--capture=$capture'
		]);
	var status = hasXvfb() ? Script.run("xvfb-run", ["-a"].concat(command),
		{cwd: project, log: log}) : Script.run(command[0],
		command.slice(1), {cwd: project, log: log});
	expectStatus(status, 0, log, 'running ${Path.of(project).name()} ($name) for ten frames');
	// The frames it rendered, and on Linux the window's image, which ImageMagick's import takes from the X server.
	var metrics = content(joinPath([capture, "frame-metrics.json"])),
		rendered = metrics == "" ? null : Json.parse(metrics).unwrap().field("renderedFrames")?.asNumber();
	if (rendered == null || rendered < 1)
		Script.fail('FAIL: ${Path.of(project).name()} ($name) rendered no frame; its log:\n${Files.readText(log).unwrap()}');
	if (PLATFORM == "linux" && !exists(joinPath([capture, "frame.png"])))
		Script.fail('FAIL: ${Path.of(project).name()} ($name) wrote no frame.png; its log:\n${Files.readText(log).unwrap()}');
}

/** Guides whose apps run on Runtime.launch without the UI host: they take `--frames` but not `--capture`. */
final WITHOUT_UI_HOST = ["06-gpu-basics"];

function presentFrames(project:String):Void {
	// The app exits by itself after ten frames; the timeout only turns a hang into a failure (status 124).
	var log = joinPath([project, "run.log"]), seconds = "60";
	var command = [Script.haxeon(), "run", "--", "--frames=10"];
	var status = hasXvfb() ? Script.run("xvfb-run", ["-a", "timeout", seconds].concat(command),
		{cwd: project, log: log}) : Script.run(command[0], command.slice(1), {
			cwd: project,
			log: log,
			timeout: Float.parse(seconds).unwrap()
		});
	expectStatus(status, 0, log, 'running ${Path.of(project).name()} for ten frames');
}

/** This machine's platform, as `[app].platforms` and the runners name it. */
final PLATFORM = switch Environment.operatingSystem() {
	case Windows: "windows";
	case MacOs: "macos";
	case _: "linux";
};

/** Where a runner's build in `directory` (its app/) puts my_app's executable and module: in a bundle on macOS. */
function appFiles(directory:String):{executable:String, module:String} {
	return switch PLATFORM {
		case "windows": {executable: joinPath([directory, "my_app.exe"]), module: joinPath([directory, "my_app.hl"])};
		case "macos": {
			executable: joinPath([directory, "my_app.app", "Contents", "MacOS", "my_app"]),
			module: joinPath([directory, "my_app.app", "Contents", "Resources", "my_app.hl"])
		};
		case _: {executable: joinPath([directory, "my_app"]), module: joinPath([directory, "my_app.hl"])};
	};
}

/** A program runs, and prints its `expected-output.txt` when it has one. */
function runProgram(project:String):Void {
	var expected = joinPath([project, "expected-output.txt"]);
	if (!exists(expected))
		return;
	var log = joinPath([project, "run.log"]);
	expectStatus(haxeon(["run", "--quiet"], project, log), 0, log, 'running ${Path.of(project).name()}');
	if (normalize(Files.readText(log).unwrap()) != normalize(Files.readText(expected).unwrap()))
		Script.fail('FAIL: ${Path.of(project).name()} printed:\n${Files.readText(log).unwrap()}\nand its expected-output.txt holds:\n'
			+ Files.readText(expected).unwrap());
}

/** The section's pages, in subdirectories too, by path relative to it; example projects are not pages. */
function markdownPages(directory:String, relative:String):Array<String> {
	var result:Array<String> = [];
	for (name in entryNames(joinPath([directory, relative]))) {
		var path = relative == "" ? name : '$relative/$name';
		if (isDirectory(joinPath([directory, path]))) {
			if (name != "examples")
				result = result.concat(markdownPages(directory, path));
		} else if (name.endsWith(".md"))
			result.push(path);
	}
	result.sort(compareStrings);
	return result;
}

/**
 * Published pages are read by people with a release, not a checkout: they name the installed `haxeon`, and never the
 * checkout's scripts, tools, sources, tests, vendored code or unpublished documentation, by path or as an ADR's number.
 */
function checkCheckoutPaths(shown:String, text:String, failures:Array<String>):Void {
	var checkout =
		Regex.compile("\\bADR[ -]?[0-9]{4}|scripts[/\\\\]haxeon|scripts/[a-z0-9-]+\\.(sh|py|ps1|cmd)|\\bvendor/|docs/(design|internals|reports|adr)/|\\btests/(integration|programs|runtime|tooling|native|fixtures|compiler)/|\\bsrc/(compiler|tools|build|editor)/|\\.tools/|\\bout/(sdk|tools)/")
		.unwrap();
	var lines = text.split("\n");
	for (index in 0...lines.length) {
		var found = checkout.find(lines[index]);
		if (found != null)
			failures.push('$shown:${index + 1}: "${found.value()}" points into a Haxeon checkout; published pages describe a release');
	}
}

/**
 * The error reference has one `## CODE: title` section per DiagnosticCode, in code order, and a section's Haxe block is
 * the whole `src/Main.hx` of that code's example project, which must fail with that code.
 */
function checkErrorsPage(root:String, shown:String, text:String, failures:Array<String>):Void {
	var registry = content(joinPath([root, "src/compiler/core/DiagnosticCode.hx"])),
		value = Regex.compile("= \"([EW][0-9]{4})\";").unwrap(),
		codes = [for (found in value.findAll(registry)) found.group(1) ?? ""];
	codes.sort(compareStrings);
	var sections = text.split("\n## "),
		documented:Array<String> = [],
		heading = Regex.compile("^([EW][0-9]{4}): \\S").unwrap();
	for (section in sections.slice(1)) {
		var found = heading.find(section);
		if (found == null) {
			failures.push('$shown: a section is headed "## CODE: title", not "## ${section.split("\n")[0]}"');
			continue;
		}
		var code = found.group(1) ?? "";
		documented.push(code);
		var example = joinPath([root, "docs/reference/examples/errors", code, "src/Main.hx"]),
			blocks = [for (block in fencedBlocks(section)) if (block.language == "haxe") block];
		if (blocks.length > 1)
			failures.push('$shown: $code shows more than one Haxe block');
		else if (blocks.length == 1 && !exists(example))
			failures.push('$shown: $code shows a program, but docs/reference/examples/errors/$code/src/Main.hx does not exist');
		else if (blocks.length == 1 && blocks[0].lines.join("\n") != normalize(content(example)).trimEnd())
			failures.push('$shown: $code shows a program that differs from docs/reference/examples/errors/$code/src/Main.hx');
		else if (blocks.length == 0 && exists(example))
			failures.push('$shown: $code has an example project but does not show its src/Main.hx');
	}
	if (documented.join(",") != codes.join(","))
		failures.push('$shown: its sections must be the codes in src/compiler/core/DiagnosticCode.hx, in order; documented '
			+ documented.join(" ") + ', defined ' + codes.join(" "));
}

/** The projects under docs/reference/examples/errors, one per code, each holding its code in expected-error.txt. */
function referenceErrorProjects(examples:String, failures:Array<String>):Array<Example> {
	var projects = exampleProjects("reference", examples, "errors");
	var root = joinPath([examples, "errors"]);
	var codes = [for (name in entryNames(root))
		if (isDirectory(joinPath([root, name]))) name];
	for (code in codes) {
		var project = joinPath([root, code]);
		var source = joinPath([project, "src/Main.hx"]);
		if (!Regex.compile("^E[0-9]{4}$").unwrap().isMatch(code) || !exists(joinPath([project, "haxeon.toml"]))
			|| content(source).trim() == "" || content(joinPath([
				project,
				"expected-error.txt"
			])).trim() != code)
			failures.push('docs/reference/examples/errors/$code must contain haxeon.toml, src/Main.hx, and its code in expected-error.txt');
	}
	return projects;
}

/** A failed build must print exactly one diagnostic, with the code named by the example. */
function checkErrorExample(project:String, code:String):Void {
	var expected = content(joinPath([project, "expected-error.txt"])).trim();
	var log = joinPath([project, "build.log"]);
	var status = haxeon(["build", "--color=never", "--diagnostic-format=short"], project, log);
	var location = Regex.compile("^.+:[0-9]+:[0-9]+: ([EW][0-9]{4}): ").unwrap();
	var actual:Array<String> = [];
	for (line in lines(log)) {
		var found = location.find(line);
		if (found != null)
			actual.push(found.group(1) ?? "");
	}
	if (status == 0 || actual.length != 1 || actual[0] != expected)
		Script.fail('FAIL: $code expected one diagnostic ($expected) and a failed build; exit $status, log:\n${content(log)}');
}

/** Each project under a section's `examples` directory, grouped by page; a project's local dependencies are its own. */
function exampleProjects(section:String, examples:String, ?only:String):Array<Example> {
	var result:Array<Example> = [];
	var slugs = [for (name in entryNames(examples))
		if ((only == null || name == only) && isDirectory(joinPath([examples, name]))) name];
	slugs.sort(compareStrings);
	for (slug in slugs) {
		var manifests = [
			for (file in exampleFiles(joinPath([examples, slug]), ""))
				if (Path.of(file).name() == "haxeon.toml") directoryOf(file)
		];
		for (directory in manifests) {
			// A manifest inside another example's directory is that example's local dependency, not an example of its own.
			var nested = manifests.any(outer -> outer != directory
				&& directory.startsWith(outer == "" ? "" : outer + "/"));
			if (!nested)
				result.push({
					section: section,
					slug: slug,
					source: joinPath([examples, slug, directory]),
					relative: directory
				});
		}
	}
	return result;
}

/** The files under `directory`, relative to it with `/`, sorted. */
function exampleFiles(directory:String, prefix:String):Array<String> {
	var result:Array<String> = [];
	var names = entryNames(joinPath([directory, prefix]));
	names.sort(compareStrings);
	for (name in names) {
		var relative = prefix == "" ? name : '$prefix/$name';
		if (isDirectory(joinPath([directory, relative]))) {
			// What a build of an example left there, were one built in place.
			if (name != "build")
				result = result.concat(exampleFiles(directory, relative));
		} else
			result.push(relative);
	}
	return result;
}

/** The fenced code blocks of a Markdown page, their lines without the fence's indentation. */
function fencedBlocks(text:String):Array<Block> {
	var result:Array<Block> = [], lines = text.split("\n"), index = 0;
	var opening = Regex.compile("^( {0,3})(```+|~~~+)\\s*([^\\s`]*)(.*)$").unwrap();
	while (index < lines.length) {
		var found = opening.find(lines[index]);
		if (found == null) {
			index++;
			continue;
		}
		var indent = (found.group(1) ?? "").byteLength(),
			fence = found.group(2) ?? "",
			language = (found.group(3) ?? "").toLowerCase(),
			info = ((found.group(3) ?? "") + (found.group(4) ?? "")).trim(),
			start = index + 1,
			body:Array<String> = [];
		index++;
		while (index < lines.length) {
			var trimmed = lines[index].trim();
			if (trimmed.startsWith(fence)
				&& trimmed.replace(fence.slice(fence.startIndex(), fence.indexAfter(fence.startIndex())),
				"").trim() == "")
				break;
			var line = lines[index], at = line.startIndex(), cut = 0;
			while (cut < indent && at.isBefore(line.endIndex()) && line.codePointAt(at) == " ".code) {
				at = line.indexAfter(at);
				cut++;
			}
			body.push(line.slice(at));
			index++;
		}
		index++;
		result.push({
			language: language,
			info: info,
			line: start,
			lines: dedent(trimBlank(body))
		});
	}
	return result;
}

/**
 * Whether `block` appears in `file`: each part between `gap` lines as consecutive lines, after the common indentation of
 * both, and the parts in order.
 */
function contains(file:Array<String>, block:Array<String>, gap:Null<String>):Bool {
	var parts:Array<Array<String>> = [[]];
	for (line in block)
		if (gap != null && line.trim() == gap)
			parts.push([]);
		else
			parts[parts.length - 1].push(line);
	var from = 0;
	for (part in parts) {
		var wanted = dedent(trimBlank(part));
		if (wanted.length == 0)
			continue;
		var at = find(file, wanted, from);
		if (at < 0)
			return false;
		from = at + wanted.length;
	}
	return true;
}

function find(file:Array<String>, wanted:Array<String>, from:Int):Int {
	var first = wanted[0].trim(), last = file.length - wanted.length;
	var index = from;
	while (index <= last) {
		if (file[index].trim() == first) {
			var window = dedent(file.slice(index, index + wanted.length)), same = true;
			for (offset in 0...wanted.length)
				if (window[offset] != wanted[offset]) {
					same = false;
					break;
				}
			if (same)
				return index;
		}
		index++;
	}
	return -1;
}

/** The lines without the leading whitespace all non-blank ones share, and without trailing whitespace. */
function dedent(lines:Array<String>):Array<String> {
	var trimmed = [for (line in lines) line.trimEnd()], common:Null<String> = null;
	for (line in trimmed) {
		if (line == "")
			continue;
		var end = line.startIndex();
		while (end.isBefore(line.endIndex())
			&& (line.codePointAt(end) == " ".code || line.codePointAt(end) == "\t".code))
			end = line.indexAfter(end);
		var lead = line.slice(line.startIndex(), end);
		if (common == null)
			common = lead;
		else {
			var shared:String = common;
			while (!lead.startsWith(shared))
				shared = shared.slice(shared.startIndex(), shared.indexBefore(shared.endIndex()));
			common = shared;
		}
	}
	var indent = common ?? "";
	return [for (line in trimmed) line == "" ? "" : line.removePrefix(indent)];
}

function trimBlank(lines:Array<String>):Array<String> {
	var start = 0, end = lines.length;
	while (start < end && lines[start].trim() == "")
		start++;
	while (end > start && lines[end - 1].trim() == "")
		end--;
	return lines.slice(start, end);
}

/** Links outside fenced blocks: each relative one must exist and stay in what the site publishes. */
function checkLinks(root:String, page:String, shown:String, text:String, failures:Array<String>):Void {
	var prose = new StringBuilder(), inFence = false, fence = "";
	for (line in text.split("\n")) {
		var trimmed = line.trim();
		if (!inFence && (trimmed.startsWith("```") || trimmed.startsWith("~~~"))) {
			inFence = true;
			fence = trimmed.startsWith("```") ? "```" : "~~~";
			continue;
		}
		if (inFence) {
			if (trimmed.startsWith(fence))
				inFence = false;
			continue;
		}
		prose.append(line + "\n");
	}
	var targets:Array<String> = [], body = prose.toString();
	var inlineLink = Regex.compile("\\]\\(\\s*<?([^)\\s>]+)>?(\\s+\"[^\"]*\")?\\s*\\)").unwrap();
	for (found in inlineLink.findAll(body))
		targets.push(found.group(1) ?? "");
	var definition = Regex.compile("^\\s{0,3}\\[[^\\]]+\\]:\\s*<?([^\\s>]+)>?").unwrap();
	for (line in body.split("\n")) {
		var found = definition.find(line);
		if (found != null)
			targets.push(found.group(1) ?? "");
	}
	var scheme = Regex.compile("(?i)^[a-z][a-z0-9+.-]*:").unwrap();
	for (target in targets) {
		if (scheme.isMatch(target) || target.startsWith("#"))
			continue;
		var sitePath = target.split("#")[0].split("?")[0];
		if (sitePath == "/playground" || sitePath == "/playground/")
			continue;
		var path = target.split("#")[0];
		var resolved = collapsedPath(joinPath([directoryOf(page), path])),
			relative = resolved.removePrefix(root + "/");
		var published = false;
		for (section in PUBLISHED)
			if ((relative + (exists(resolved) && isDirectory(resolved) ? "/" : "")).startsWith('docs/$section/'))
				published = true;
		if (!resolved.startsWith(root + "/") || !published)
			failures.push('$shown: links to $target, outside the published docs');
		else if (!exists(resolved))
			failures.push('$shown: links to $target, which does not exist');
	}
}

function copyTree(source:String, target:String):Void {
	Files.createDirectory(target).unwrap();
	for (name in entryNames(source)) {
		var from = joinPath([source, name]), to = joinPath([target, name]);
		if (isDirectory(from)) {
			if (name != "build")
				copyTree(from, to);
		} else
			Files.copy(from, to).unwrap();
	}
}

function isApp(project:String):Bool {
	for (line in normalize(Files.readText(joinPath([project, "haxeon.toml"])).unwrap()).split("\n"))
		if (line.trim() == "[app]")
			return true;
	return false;
}

function hasXvfb():Bool
	return Environment.operatingSystem() == OperatingSystem.Linux
		&& Script.run("sh", ["-c", "command -v xvfb-run >/dev/null"]) == 0;

function haxeon(arguments:Array<String>, directory:String, log:String):Int
	return Script.run(Script.haxeon(), arguments, {cwd: directory, log: log});

function expectStatus(status:Int, expected:Int, log:String, what:String):Void
	if (status != expected)
		Script.fail('FAIL: $what exited with $status, expected $expected; its log:\n${content(log)}');

function lines(file:String):Array<String>
	return exists(file)
		? [for (line in normalize(Files.readText(file).unwrap()).split("\n")) if (line != "") line] : [];

function content(file:String):String
	return exists(file) ? Files.readText(file).unwrap() : "";

function normalize(text:String):String
	return text.replace("\r\n", "\n");
function compareStrings(left:String, right:String):Int
	return left < right ? -1 : left > right ? 1 : 0;

/** `parts` joined into one path, as text. */
function joinPath(parts:Array<String>):String {
	var path = Path.of(parts[0]);
	for (index in 1...parts.length)
		path = path.join(parts[index]);
	return path.toString();
}

/** The directory holding `path`, or `.` for a bare name. */
function directoryOf(path:String):String
	return (Path.of(path).parent() ?? Path.of(".")).toString();

/** `path` without its name's extension. */
function withoutExtension(path:String):String {
	var extension = Path.of(path).extension();
	return extension == "" ? path : path.removeSuffix("." + extension);
}

/** Whether something is at `path`. */
function exists(path:String):Bool
	return Files.metadata(path).isOk();

/** Whether `path` is a directory. */
function isDirectory(path:String):Bool
	return switch Files.metadata(path) {
		case Ok(metadata): metadata.isDirectory();
		case Err(_): false;
	};

/** The names of what the directory `path` holds. */
function entryNames(path:String):Array<String>
	return [for (entry in Files.list(path).unwrap()) entry.name];

/**
 * `path` with each `name/..` taken out by its text, as the link check compares paths as text. `std.fs.Path` keeps `..`
 * as written, since what it reaches depends on links; the docs tree has none.
 */
function collapsedPath(path:String):String {
	var parts:Array<String> = [];
	for (part in Path.of(path).toString().split("/"))
		if (part == ".." && parts.length > 0 && parts[parts.length - 1] != ".." && parts[parts.length - 1] != "")
			parts.pop();
		else
			parts.push(part);
	return parts.join("/");
}
