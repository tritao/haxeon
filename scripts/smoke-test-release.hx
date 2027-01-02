#!/usr/bin/env haxeon
/**
 * Smoke test of a release archive (`haxeon dev package`, docs/DEVELOPMENT.md, Releases), as a user meets it: unpacked into a
 * directory of its own outside any checkout, with a home directory of its own so every cache starts cold, and nothing but the
 * archive's bin/haxeon. It runs --version, doctor, create (console) + build + run + check of a new project and a script,
 * checks that the compiles ran the compiler the archive is meant to run, and runs a program under `run --watch`, edits it and
 * sees the running program patched. Where the app template has a runner for this platform it then creates the app, which
 * takes its UI package from the release's haxeon registry, builds it through its runner in development and release mode (a C
 * toolchain, and on Linux GTK's development files, are needed) and runs each for a few frames, under xvfb-run when there is
 * one, patches the app running under `run --watch` (not on Windows), then builds and runs a program that uses the nativekit
 * package from the same registry and one that uses filesystem, a NativeKit module's package built on the same NativeKit.
 * Nothing may be written into the release's directory:
 *
 *   scripts/haxeon scripts/smoke-test-release.hx ARCHIVE --aot      the CLI and compiler built ahead of time (bin/haxeon-aot)
 *   scripts/haxeon scripts/smoke-test-release.hx ARCHIVE --no-aot   the compiler's bytecode on the VM (bin/haxeon-compiler.hl)
 *
 * With --aot it then times the same cold build on the VM (the archive without bin/haxeon-aot), which also checks the
 * bytecode a release falls back to. The release workflow runs it on each platform's archive, with the checkout's haxeon: the
 * release under test is only ever the program being tested, so a broken one still gets a report.
 */
import std.bytes.Bytes;
import std.bytes.BytesBuffer;
import std.fs.FileHandle;
import std.fs.Files;
import std.fs.Path;
import std.io.Stdio;
import std.process.Child;
import std.process.ChildOutput;
import std.process.Command;
import std.process.Environment;
import std.process.ExitStatus;
import std.random.Random;
import std.regex.Regex;
import std.script.Script;
import std.text.Numbers;
import std.time.Clock;
import std.time.Instant;

/** The platform as the app template names its runners (`AppRunner.hostPlatform`). */
final PLATFORM = switch Environment.operatingSystem() {
	case Windows: "windows";
	case MacOs: "macos";
	case _: "linux";
};

final WINDOWS = PLATFORM == "windows";
final SUFFIX = WINDOWS ? ".exe" : "";

/** The longest any one command may run, in seconds: a cold app build takes a few minutes, a hung one forever. */
final COMMAND_LIMIT = 900;

/** This run's scratch directory, removed at the end and on a failure. */
var work = "";

function main() {
	var arguments = Environment.arguments();
	if (arguments.length != 2 || (arguments[1] != "--aot" && arguments[1] != "--no-aot"))
		Script.fail("usage: haxeon scripts/smoke-test-release.hx ARCHIVE --aot|--no-aot", 2);
	var archive = absolute(arguments[0]), expectAot = arguments[1] == "--aot";
	work = scratchDirectory();

	var root = unpack(archive, join([work, "unpacked"])), haxeon = join([root, "bin", "haxeon" + SUFFIX]);
	isolate(join([work, "home"]));

	// The standard library compiled ahead (`haxeon dev build-stdlib-cache`), which a cold project build restores from.
	var stdlibUnits = join([root, "unit-cache", "stdlib"]);
	if (!isDirectory(stdlibUnits) || !names(stdlibUnits).any(name -> name.endsWith(".hxcu")))
		fail("the release does not include the prebuilt standard library unit cache");

	println("== haxeon --version");
	var version = stdout("haxeon --version", haxeon, ["--version"], work);
	println(version);
	var commit =
		Regex.compile('(?m)^commit = "(.*)"').unwrap().find(Files.readText(join([root, "haxeon-sdk.toml"])).unwrap());
	if (commit == null || !version.contains('compiler ${(commit.group(1) ?? "").trim()}'))
		fail("--version does not name the release's commit");

	println("== haxeon doctor");
	var doctor = execute(haxeon, ["doctor"], work);
	println(doctor.out);
	if (doctor.status != 0)
		fail("haxeon doctor");
	if (expectAot) {
		if (!matches("(?m)^ok: CLI and compiler built ahead of time", doctor.out))
			fail("doctor does not report the AOT compiler current");
	} else {
		if (!matches("(?m)^not built: CLI and compiler built ahead of time", doctor.out))
			fail("doctor does not report the AOT compiler not built");
		if (!matches("(?m)^ok: compiler bytecode", doctor.out))
			fail("doctor does not report the compiler bytecode");
	}

	println("== haxeon create (console), build, run, check, fmt, lint");
	var projects = join([work, "projects"]), console = join([projects, "hello"]);
	var aotSeconds = projectRound(root, console);
	checkCompiler(root, expectAot);
	must("haxeon fmt --check", haxeon, ["fmt", "--check", "src/Main.hx"], console);
	must("haxeon lint", haxeon, ["lint", "src/Main.hx"], console);

	println("== haxeon create (package), test, fmt, lint");
	var pkg = join([projects, "hello-pkg"]);
	Files.createDirectory(pkg).unwrap();
	must("haxeon create (package)", haxeon, ["create", ".", "--template", "package"], pkg);
	must("haxeon fmt --check (package)", haxeon, ["fmt", "--check", "src", "tests/src"], pkg);
	must("haxeon lint (package)", haxeon, ["lint", "src"], pkg);
	must("haxeon test (package)", haxeon, ["test", "--project", "tests"], pkg);

	println("== console release executable");
	must("console release build", haxeon, ["build", "--build-mode", "release"], console);
	var output = stdout("console release executable", join([console, "build", PLATFORM, "bin", "hello" + SUFFIX]),
		[], console);
	if (output != "release smoke: 1,4,9")
		fail('console release executable printed: $output');

	println("== haxeon script.hx");
	Files.writeText(join([projects, "hello-script.hx"]),
		'function main():Void {\n\tprintln("script ok " + std.process.Environment.arguments().join(" "));\n}\n')
		.unwrap();
	output = stdout("script run", haxeon, ["hello-script.hx", "a", "b"], projects);
	if (output != "script ok a b")
		fail('the script printed: $output');

	// The tools that carry the compiler, which a release runs as roles of its compiler's program.
	println("== haxeon lint (a typed rule), haxeon lsp, haxeon debug-adapter, haxeon ffi audit, and haxeon dev's refusal");
	must("haxeon lint --only unbound-local", haxeon, ["lint", "--only", "unbound-local", "src/Main.hx"], console);
	checkLsp(haxeon, console);
	checkDebugAdapter(haxeon, console);
	if (onPath("clang")) {
		var header = join([projects, "point.h"]);
		Files.writeText(header,
			"typedef struct point { int x; int y; } point;\nint point_sum(const point *p);\n").unwrap();
		var audit = execute(haxeon, [
			"ffi", "audit", "--target=x86_64-linux-gnu", "--target=arm64-apple-darwin", "--profile=portable-abi64",
			header
		], projects);
		if (audit.status != 0 || !audit.out.startsWith("PASS:"))
			fail('haxeon ffi audit printed: ${audit.out}${audit.err}');
	}
	var refusal = execute(haxeon, ["dev", "tool-build-mode"], projects);
	if (refusal.status == 0)
		fail('haxeon dev ran in a release: ${refusal.out}');
	if (!(refusal.out + refusal.err).contains("is a release"))
		fail('haxeon dev\'s refusal does not say why: ${refusal.out}${refusal.err}');

	// The live host the release ships, the compile server's patches, and the edit seen in the running program.
	println("== haxeon run --watch: an edit patches the running program");
	var live = join([projects, "live"]), liveLog = join([work, "live.log"]);
	Files.createDirectory(live).unwrap();
	must("haxeon create of the live program", haxeon, ["create", ".", "--template", "console"], live);
	writeLiveSource("one", live);
	var watch = Watch(haxeon, ["run", "--watch"], live, liveLog);
	watch.waitFor(liveLog, "(?m)^live value one", 300);
	writeLiveSource("two", live);
	watch.waitFor(liveLog, "(?m)^live value two", 120);
	if (!content(join([live, "build", "host", "main.hl.watch-events.jsonl"])).contains('"kind":"patch-applied"'))
		watch.fail("the edit reached the program, but not as a patch");
	Files.writeText(join([live, "stop"]), "").unwrap();
	var status = watch.waitExit(120);
	if (status != 0)
		watch.fail('haxeon run --watch exited with status $status');

	// `haxeon create` makes an app only for a platform the template has a runner for.
	if (isDirectory(join([root, "templates", "app", PLATFORM])))
		appRound(root, haxeon, projects);

	var manifest = Files.metadata(join([root, "haxeon-sdk.toml"])).unwrap().modified, written = [];
	walk(root,
		(file) -> if (written.length < 3 && Files.metadata(file).unwrap().modified > manifest) written.push(file));
	if (written.length > 0)
		fail('the release wrote into its own directory: ${written.join(", ")}');

	if (expectAot) {
		println("== the same cold build on the VM (without bin/haxeon-aot)");
		var jitRoot = unpack(archive, join([work, "jit"]));
		Files.delete(join([jitRoot, "bin", "haxeon-aot" + SUFFIX])).unwrap();
		isolate(join([work, "jit-home"]));
		var vmSeconds = projectRound(jitRoot, join([work, "jit-projects", "hello"]));
		checkCompiler(jitRoot, false);
		println('Cold build of a new project: ${seconds(aotSeconds)} s with the compiler built ahead of time, ${seconds(vmSeconds)} s on the VM');
	} else
		println('Cold build of a new project: ${seconds(aotSeconds)} s on the VM');
	cleanup();
	println('release smoke test passed: ${Path.of(archive).name()}');
}

/**
 * The app template from the release's templates, its UI package from the release's haxeon registry, built through its
 * runner against the release's SDK with this machine's C toolchain and run for a few frames; then programs with a native
 * package and a NativeKit module's package from the same registry.
 */
function appRound(root:String, haxeon:String, projects:String):Void {
	var headless = onPath("xvfb-run") ? ["xvfb-run", "-a"] : [];
	println("== haxeon create (app), build, run, and the same in release mode");
	var app = join([projects, "hello-app"]);
	must("haxeon create", haxeon, ["create", "hello-app"], projects);
	if (!matches('(?m)^ui = \\{ registry = "haxeon", version = "\\^',
		Files.readText(join([app, "haxeon.toml"])).unwrap()))
		fail("the app's manifest does not use the UI package from the haxeon registry");
	for (target in ["wasm32", "wasm-gc"]) {
		must('web bundle for $target', haxeon, ["build", "--target", target], app);
		var stagedHost = join([app, "build", "web", target, "haxeon-host.js"]);
		if (!exists(stagedHost) || !Files.readText(stagedHost).unwrap().contains("var HaxeonWasmHost"))
			fail("staged web loader");
	}
	if (exists(join([root, "platforms", "android", "haxeon-host.aar"]))) {
		var inputs = "build/generated/android/inputs.properties";
		must("Android asset preparation", haxeon, ["build", "--target", "android", "--gradle-inputs", inputs], app);
		if (!matches("(?m)^host=.*haxeon-host\\.aar$", Files.readText(join([app, inputs])).unwrap()))
			fail("Android runner did not find the release host");
	}

	must("haxeon build of the app", haxeon, ["build"], app);
	var capture = join([work, "capture"]);
	mustRun("haxeon run of the app", headless.concat([haxeon, "run", "--", "--frames=3", '--capture=$capture']), app);
	if (!captured(capture))
		fail("the app captured no rendered frame");
	must("haxeon install of the app", haxeon, ["install"], app);
	if (!content(join([app, "haxeon.lock"])).contains('"checksum"'))
		fail("the release wrote no checksums into the app's haxeon.lock");
	must("haxeon build --build-mode=release of the app", haxeon, ["build", "--build-mode=release"], app);
	var appDirectory = join([app, "build", PLATFORM, "app"]);
	if (exists(join([appDirectory, "hello-app.hl"])))
		fail("the release build left a module beside the app");
	// Where the runner puts the executable in its directory is the platform's (a bundle on macOS; skip sibling .dSYM bundles).
	var executable:Null<String> = null;
	walk(appDirectory,
		(file) -> if (executable == null
		&& !file.contains(".dSYM/")
		&& !file.contains(".dSYM\\")
		&& Path.of(file).name() == "hello-app" + SUFFIX) executable = file);
	final found = executable;
	if (found == null)
		fail('the release build made no hello-app$SUFFIX under $appDirectory');
	var releaseCapture = join([work, "capture-release"]);
	mustRun("the app compiled ahead of time", headless.concat([found, "--frames=3", '--capture=$releaseCapture']),
		app);
	if (!captured(releaseCapture))
		fail("the app compiled ahead of time captured no rendered frame");

	// The live host in the app's runner. The app runs until its window closes, so the test stops it once a patch applied. An
	// edit made before the watch took its first snapshot goes unseen, and one the host sees before it loaded the first module
	// is no patch but the module it loads, so it edits until one applies.
	if (!WINDOWS) {
		println("== haxeon run --watch of the app: an edit patches the running app");
		var log = join([work, "live-app.log"]),
			command = headless.concat([haxeon, "run", "--watch"]),
			watch = Watch(command[0], command.slice(1), app, log),
			events = join([app, "build", "host", "main.hl.watch-events.jsonl"]),
			source = join([app, "src", "Main.hx"]),
			patched = () -> content(events).contains('"kind":"patch-applied"');
		watch.waitFor(events, null, 300);
		for (edit in 1...7) {
			Files.writeText(source,
				Regex.compile("(You|Edit[0-9]+) clicked").unwrap().replace(Files.readText(source).unwrap(),
				'Edit$edit clicked')).unwrap();
			if (watch.waitUntil(patched, 40))
				break;
		}
		if (!patched())
			watch.fail("no edit patched the running app");
		watch.stop();
	}

	// A program, not an app, with a native package from the release's registry: its CMake build runs in the shared native
	// cache, which for a release is in the user's cache, with the SDK's CMake scripts and the Ninja on PATH.
	println("== a program with a native package (nativekit) from the release's registry");
	var native = consoleProject(haxeon, join([projects, "native-program"]), "nativekit",
		'function main():Int {\n\tprintln("native program ok");\n\treturn 0;\n}\n');
	must("haxeon build of a program with a native package", haxeon, ["build"], native);
	// The native package's up-to-date check (CMake and Ninja) prints even under --quiet; the program's line is the last.
	var output = stdout("haxeon run of a program with a native package", haxeon, ["run", "--quiet"], native);
	if (lastLines(output, 1) != "native program ok")
		fail('the program with a native package printed: $output');
	var nativeCache = join([variable("HOME"), ".haxeon", "cache", "native"]);
	if (!isDirectory(nativeCache))
		fail("the native package was not built in the user's cache");

	// A NativeKit module's package (credentials), whose CMake project builds the module on the nativekit package's build
	// that the program above left in the cache.
	println("== a program with a NativeKit module's package (credentials) from the release's registry");
	// Looking up a missing secret runs the module; a machine without a credential store (a headless runner) answers an
	// error instead, which ran it too.
	var module = consoleProject(haxeon, join([projects, "module-program"]), "credentials",
		'function main():Int {\n'
		+ '\tprintln("module program ok " + switch haxeon.credentials.Credentials.get("haxeon-release-smoke", "nobody") {\n'
		+ '\t\tcase Ok(found): found == null ? "true" : "found";\n'
		+ '\t\tcase Err(_): "store";\n'
		+ '\t});\n'
		+ '\treturn 0;\n}\n');
	must("haxeon build of a program with a NativeKit module's package", haxeon, ["build"], module);
	output = stdout("haxeon run of a program with a NativeKit module's package", haxeon, ["run", "--quiet"], module);
	final moduleResult = lastLines(output, 1);
	if (moduleResult != "module program ok true" && moduleResult != "module program ok store")
		fail('the program with credentials printed: $output');
	var trees = 0;
	for (entry in names(nativeCache)) {
		var directory = join([nativeCache, entry]);
		if (!isDirectory(directory))
			continue;
		if (entry.startsWith("nativekit-"))
			trees++;
		for (child in names(directory))
			if (child.startsWith("nativekit-") && isDirectory(join([directory, child])))
				trees++;
	}
	if (trees != 1)
		fail('NativeKit was built in $trees trees of the native cache, not one');
}

/** Starts `haxeon ROLE`, sends it `messages` in the framing LSP and DAP share, and returns what it answered once it ended. */
function converse(haxeon:String, role:String, messages:Array<String>, cwd:String) {
	var process = switch Command(haxeon).args([role]).directory(cwd).stdin(Pipe).stdout(Pipe).stderr(Pipe).group()
		.spawn() {
			case Ok(child): child;
			case Err(error):
				smokeFail('haxeon $role could not be started: ${error.describe()}');
		};
	var input = process.stdin;
	if (input != null) {
		input.writeText([for (message in messages) 'Content-Length: ${message.byteLength()}\r\n\r\n$message'].join(""))
			.unwrap();
		input.close();
	}
	var finished = switch process.waitForOutput(60) {
		case Ok(result): result;
		case Err(error):
			process.close();
			smokeFail('haxeon $role did not finish cleanly: ${error.describe()}');
	};
	process.close();
	return finished;
}

/** Verifies `haxeon lsp` starts, answers an LSP `initialize` request with server capabilities, and exits cleanly. */
function checkLsp(haxeon:String, cwd:String):Void {
	var finished = converse(haxeon, "lsp", [
		'{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"processId":null,"rootUri":null,"capabilities":{}}}',
		'{"jsonrpc":"2.0","id":2,"method":"shutdown","params":null}', '{"jsonrpc":"2.0","method":"exit","params":null}'
	], cwd);
	var status = code(finished.status);
	var out = finished.stdout.toString();
	if (status != 0 || !out.contains('"capabilities"'))
		fail('haxeon lsp failed (status $status): $out${finished.stderr.toString()}');
}

/** `haxeon debug-adapter` answers `initialize` and ends when the client disconnects. */
function checkDebugAdapter(haxeon:String, cwd:String):Void {
	var requests = [
		'{"seq":1,"type":"request","command":"initialize","arguments":{"adapterID":"haxeon"}}',
		'{"seq":2,"type":"request","command":"disconnect","arguments":{}}'
	];
	var finished = converse(haxeon, "debug-adapter", requests, cwd);
	if (code(finished.status) != 0 || !finished.stdout.toString().contains('"supportsConfigurationDoneRequest"'))
		fail('haxeon debug-adapter failed: ${finished.stdout.toString()}${finished.stderr.toString()}');
}

/** Creates a console project in `directory`, adds `dependency` and writes its Main.hx. */
function consoleProject(haxeon:String, directory:String, dependency:String, main:String):String {
	Files.createDirectory(directory).unwrap();
	must("haxeon create", haxeon, ["create", ".", "--template", "console"], directory);
	must('haxeon add $dependency', haxeon, ["add", dependency], directory);
	Files.writeText(join([directory, "src", "Main.hx"]), main).unwrap();
	return directory;
}

/** Builds, runs and checks a new project in `project` with the release at `root`; returns the cold build's time. */
function projectRound(root:String, project:String):Float {
	var haxeon = join([root, "bin", "haxeon" + SUFFIX]);
	Files.createDirectory(project).unwrap();
	must("haxeon create", haxeon, ["create", ".", "--template", "console"], project);
	Files.writeText(join([project, "src", "Main.hx"]),
		'function main():Int {\n\tprintln("release smoke: " + [for (i in 1...4) i * i].join(","));\n\treturn 0;\n}\n')
		.unwrap();
	var started = Instant.now();
	must("haxeon build", haxeon, ["build"], project);
	var buildTime = started.elapsed();
	var output = stdout("haxeon run", haxeon, ["run", "--quiet"], project);
	if (output != "release smoke: 1,4,9")
		fail('haxeon run printed: $output');
	must("haxeon check", haxeon, ["check"], project);
	return buildTime;
}

/**
 * Whether this run's compiles went through the expected compiler: nothing was built from sources into the session
 * directory (a release has no Haxe to build with), and on Linux and macOS the resident worker is that compiler.
 */
function checkCompiler(root:String, aot:Bool):Void {
	var built:Null<String> = null;
	walk(variable("HOME"),
		(file) -> if (built == null && Path.of(file).extension() == "hl"
		&& file.contains("compiler")) built = file);
	if (built != null)
		fail('the compiler was built from sources: $built');
	if (!WINDOWS) {
		var worker = aot
			? '$root/bin/haxeon-aot serve' : '$root/bin/hl --gc-full-only $root/bin/haxeon-compiler.hl serve';
		if (execute("pgrep", ["-f", worker], work).status != 0) {
			var running = [
				for (line in execute("ps", ["-ax", "-o", "command="], work).out.split("\n"))
					if (line.contains("haxeon") || line.contains(" serve")) line
			];
			// What the release's client left in its session directory: none means it never started a server.
			var sessions = join([variable("XDG_CACHE_HOME"), "haxeon", "compiler"]), left = [];
			if (exists(sessions))
				for (name in names(sessions)) {
					left.push(name);
					if (Path.of(name).extension() == "log")
						left.push(lastLines(content(join([sessions, name])), 20));
				}
			fail('no compile server of the expected compiler (AOT: $aot) is running: expected "$worker", running:\n'
				+ running.join("\n") + '\nsession directory $sessions:\n'
				+ (left.length == 0 ? "(none)" : left.join("\n")));
		}
	}
}

/**
 * A program `run --watch` patches, as its entry class declares what the live host calls: start, tick and close, and the
 * state methods a reload calls. Each tick prints `value`; the program ends when its directory holds a file `stop`.
 */
function writeLiveSource(value:String, project:String):Void
	Files.writeText(join([project, "src", "Main.hx"]), [
		'class Main {',
		'	static function value():String return "$value";',
		'	public static function start(arguments:String):Void {}',
		'	public static function tick():Int {',
		'		println("live value " + value());',
		'		std.time.Clock.sleep(0.1);',
		'		return std.fs.Files.metadata("stop").isOk() ? 0 : 1;',
		'	}',
		'	public static function close():Int return 0;',
		'	public static function saveState():String return "";',
		'	public static function restoreState(state:String):Void {}',
		'	static function main():Void {}',
		'}',
		''
	].join("\n")).unwrap();

/** What --capture wrote: the frames the app rendered, and on Linux the window's image, which ImageMagick's import takes. */
function captured(directory:String):Bool
	return matches('"renderedFrames": *[1-9]', content(join([directory, "frame-metrics.json"])))
		&& (PLATFORM != "linux" || exists(join([directory, "frame.png"])));

/**
 * Unpacks the archive into `directory` and returns the release root, the archive's one top directory, with symbolic links
 * resolved as the launcher resolves its own path (macOS's temporary directory is one). CMake unpacks both kinds of archive.
 */
function unpack(archive:String, directory:String):String {
	Files.createDirectory(directory).unwrap();
	if (!archive.endsWith(".tar.gz") && !archive.endsWith(".zip"))
		fail('unknown archive type: $archive');
	must("unpacking the archive", "cmake", ["-E", "tar", "xf", archive], directory);
	var entries = names(directory);
	if (entries.length != 1 || !exists(join([directory, entries[0], "haxeon-sdk.toml"])))
		fail("the archive does not hold one release directory");
	var root = absolute(join([directory, entries[0]]));
	if (matches("(?m)^source", Files.readText(join([root, "haxeon-sdk.toml"])).unwrap()))
		fail("the release's manifest names a checkout");
	return root;
}

/** A user's environment: no checkout's variables, and a home of its own so caches and compiler sessions start empty. */
function isolate(home:String):Void {
	for (name in [
		"HAXEON_SDK", "HAXEON_COMPILER_SOURCE", "HAXEON_COMPILER_SESSION_DIR", "HAXEON_ARTIFACT_CACHE",
		"HAXEON_SCRIPT_CACHE",
		"HAXEON_NATIVE_READY", "LD_LIBRARY_PATH", "DYLD_LIBRARY_PATH"
	])
		Environment.removeVariable(name);
	var local = join([home, "AppData", "Local"]);
	for (name => value in [
		"HOME" => home,
		"USERPROFILE" => home,
		"LOCALAPPDATA" => local,
		"XDG_CACHE_HOME" => join([home, ".cache"])
	])
		Environment.setVariable(name, value);
	Files.createDirectory(local).unwrap();
}

/** A program started in the background whose output goes to a log, as a shell's `command > log 2>&1 &` does. */
class Watch {
	final process:Child;
	final output:FileHandle;
	final log:String;
	final buffer = Bytes.alloc(65536);

	public function new(command:String, arguments:Array<String>, cwd:String, log:String) {
		this.log = log;
		output = FileHandle.open(log, Write).unwrap();
		// Its own process group, so stopping it ends the CLI, the app it launched and any xvfb-run alike.
		process = start(command, arguments, cwd);
	}

	/** Copies what the program printed so far into its log. */
	function drain():Void {
		for (stream in [process.stdout, process.stderr]) {
			var count = ready(stream, buffer);
			while (count > 0) {
				output.write(buffer, 0, count).unwrap();
				count = ready(stream, buffer);
			}
		}
		output.flush().unwrap();
	}

	/** Waits up to `seconds` for `file` to exist and, unless `pattern` is null, to match it; fails if the program exits. */
	public function waitFor(file:String, pattern:Null<String>, seconds:Float):Void {
		final accepts:String->Bool = if (pattern == null) _ -> true else {
			var regex = Regex.compile(pattern).unwrap();
			text -> regex.isMatch(text);
		};
		if (!waitUntil(() -> exists(file) && accepts(content(file)), seconds))
			fail('$file did not match ${pattern == null ? "anything" : "the expected line"} in $seconds s');
	}

	/** Waits up to `seconds` for `done`; false when the time runs out, and a failure when the program exits first. */
	public function waitUntil(done:() -> Bool, seconds:Float):Bool {
		var deadline = Instant.now().after(seconds);
		while (true) {
			drain();
			if (done())
				return true;
			if (process.exitStatus() != null)
				fail("the watch exited before what the test waited for");
			if (!Instant.now().isBefore(deadline))
				return false;
			Clock.sleep(0.2);
		}
	}

	/** Waits up to `seconds` for the program to exit and returns its status. */
	public function waitExit(seconds:Float):Int {
		var deadline = Instant.now().after(seconds);
		while (true) {
			drain();
			var status = process.exitStatus();
			if (status != null) {
				drain();
				output.close().unwrap();
				process.close();
				return code(status);
			}
			if (!Instant.now().isBefore(deadline))
				fail('the watch did not exit in $seconds s');
			Clock.sleep(0.2);
		}
	}

	/** Ends the program and everything it started. */
	public function stop():Void {
		drain();
		output.close().unwrap();
		process.close();
	}

	/** Stops the program and fails the test, showing its log. */
	public function fail(message:String):Void {
		stop();
		Stdio.stderr().writeText(content(log)).unwrap();
		smokeFail(message);
	}
}

/** What a finished program wrote to each of its pipes, and its exit status. */
typedef Finished = {status:Int, out:String, err:String};

/** Runs `command` in `cwd` to completion with no shell, as `$(...)` does: its two pipes captured apart. */
/**
 * Runs `command` to its end, with its output collected and, with `echo`, passed through as it comes. A command still
 * running after COMMAND_LIMIT is stopped and fails the test: a program waiting on input, or on a dialog nobody can see,
 * fails with its command line instead of holding the job until it times out.
 */
function execute(command:String, arguments:Array<String>, cwd:String, echo:Bool = false):Finished {
	var process = start(command, arguments, cwd),
		out = BytesBuffer(),
		err = BytesBuffer(),
		buffer = Bytes.alloc(65536),
		open = [true, true],
		deadline = Instant.now().after(COMMAND_LIMIT);
	function stopped():Void {
		process.close();
		fail('${[command].concat(arguments).join(" ")} did not finish within $COMMAND_LIMIT s; its output ended with:\n'
			+ lastLines(out.getBytes().toString() + err.getBytes().toString(), 20));
	}
	while (open[0] || open[1]) {
		var moved = false;
		for (index in 0...2) {
			if (!open[index])
				continue;
			var count = ready(index == 0 ? process.stdout : process.stderr, buffer);
			if (count > 0) {
				(index == 0 ? out : err).addBytes(buffer, 0, count);
				if (echo)
					(index == 0 ? Stdio.stdout() : Stdio.stderr()).write(buffer, 0, count).unwrap();
				moved = true;
			} else if (count == -1)
				open[index] = false;
		}
		if (!Instant.now().isBefore(deadline))
			stopped();
		if (!moved && (open[0] || open[1]))
			Clock.sleep(0.002);
	}
	var status = process.exitStatus();
	while (status == null) {
		if (!Instant.now().isBefore(deadline))
			stopped();
		Clock.sleep(0.002);
		status = process.exitStatus();
	}
	process.close();
	return {status: code(status), out: trimEnd(out.getBytes().toString()), err: err.getBytes().toString()};
}

/**
 * Starts `command` in `cwd` with no shell, its output and error piped and no input. In a process group of its own, so
 * closing it ends what it started too (the CLI, the app it launched, an xvfb-run).
 */
function start(command:String, arguments:Array<String>, cwd:String):Child
	return switch Command(command).args(arguments).directory(cwd).stdin(Discard).stdout(Pipe).stderr(Pipe).group()
		.spawn() {
			case Ok(child): child;
			case Err(error):
				smokeFail('${[command].concat(arguments).join(" ")} could not be started: ${error.describe()}');
		}

/** What `stream` has ready, read into `buffer` without waiting: how many bytes, -1 at its end, 0 when none are ready. */
function ready(stream:Null<ChildOutput>, buffer:Bytes):Int {
	if (stream == null)
		return -1;
	return switch stream.readWithin(0, buffer, 0, buffer.length) {
		case Ok(0): -1;
		case Ok(count): count;
		case Err(TimedOut): 0;
		case Err(error):
			smokeFail('reading a program\'s output failed: ${error.describe()}');
			-1;
	}
}

/** An exit status as a shell reports it: the code, or 128 plus the signal. */
function code(status:ExitStatus):Int
	return switch status {
		case Exited(code): code;
		case Signaled(signal): 128 + signal;
	}

/** Runs `command` with its output passing through, and fails with `what` unless it exits 0. */
function must(what:String, command:String, arguments:Array<String>, cwd:String):Void
	if (execute(command, arguments, cwd, true).status != 0)
		fail(what);

/** As `must`, for a command line given as one array (a headless prefix and the program). */
function mustRun(what:String, commandLine:Array<String>, cwd:String):Void
	must(what, commandLine[0], commandLine.slice(1), cwd);

/** The standard output of `command`, which must exit 0; its standard error passes through. */
function stdout(what:String, command:String, arguments:Array<String>, cwd:String):String {
	var finished = execute(command, arguments, cwd);
	Stdio.stderr().writeText(finished.err).unwrap();
	if (finished.status != 0)
		fail('$what exited with status ${finished.status}: ${finished.out}');
	return finished.out;
}

/** Whether `name` is a program on PATH, as `command -v` answers. */
function onPath(name:String):Bool {
	var path = Environment.variable("PATH");
	if (path == null)
		return false;
	for (directory in path.split(WINDOWS ? ";" : ":"))
		if (directory != "" && exists(join([directory, name + SUFFIX])))
			return true;
	return false;
}

/** Calls `visit` for every file under `directory`, which may not exist. */
function walk(directory:String, visit:String->Void):Void {
	if (!isDirectory(directory))
		return;
	for (entry in names(directory)) {
		var path = join([directory, entry]);
		if (isDirectory(path))
			walk(path, visit);
		else
			visit(path);
	}
}

/** `parts` joined into one normalized path, `/` between them. */
function join(parts:Array<String>):String {
	var path = Path.of(parts[0]);
	for (index in 1...parts.length)
		path = path.join(parts[index]);
	return path.toString();
}

/** Whether something is at `path`, a symbolic link followed. */
function exists(path:String):Bool
	return Files.metadata(path).isOk();

function isDirectory(path:String):Bool
	return switch Files.metadata(path) {
		case Ok(metadata): metadata.isDirectory();
		case Err(_): false;
	};

/** The names of the entries of the directory `path`. */
function names(path:String):Array<String>
	return [for (entry in Files.list(path).unwrap()) entry.name];

/** `path` absolute, with symbolic links resolved. */
function absolute(path:String):String
	return Files.canonical(path).unwrap().toString();

/** Whether `pattern` (std.regex) matches somewhere in `text`. */
function matches(pattern:String, text:String):Bool
	return Regex.compile(pattern).unwrap().isMatch(text);

/** The environment variable `name`, which the test's environment (`isolate`) sets. */
function variable(name:String):String {
	var value = Environment.variable(name);
	if (value == null)
		fail('$name is not set');
	return value;
}

function content(file:String):String
	return exists(file) ? Files.readText(file).unwrap() : "";

function lastLines(text:String, count:Int):String {
	var lines = text.replace("\r\n", "\n").split("\n");
	return lines.slice((lines.length - count).max(0)).join("\n");
}

function trimEnd(text:String):String {
	while (text.endsWith("\n") || text.endsWith("\r"))
		text = text.removeSuffix(text.endsWith("\n") ? "\n" : "\r");
	return text;
}

function seconds(value:Float):String
	return Numbers.fixed(value, 2);

/** A directory of its own under the system's temporary directory. */
function scratchDirectory():String {
	var directory =
		Environment.temporaryDirectory().join('haxeon-release-smoke.${Random.fromEntropy().int(0x7fffffff)}')
		.toString();
	Files.createDirectory(directory).unwrap();
	// Resolved, so the paths the test runs from are the ones it finds in process command lines: macOS's TMPDIR is under
	// /var, a link to /private/var.
	return absolute(directory);
}

/** Ends the compiler workers this test started (they idle out, but there is no reason to wait) and removes its directory. */
function cleanup():Void {
	if (!WINDOWS)
		execute("pkill", ["-f", work + "/"], "/");
	execute("cmake", ["-E", "rm", "-rf", work], (Path.of(work).parent() ?? Path.of(".")).toString());
}

@:noReturn function fail(message:String):Void
	smokeFail(message);

@:noReturn function smokeFail(message:String):Void {
	cleanup();
	Script.fail('release smoke test FAILED: $message');
}
