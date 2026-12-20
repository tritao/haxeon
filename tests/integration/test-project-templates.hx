#!/usr/bin/env haxeon
/**
 * `haxeon create` and its templates (templates/README.md): each template makes a project that builds and runs as created; the
 * app builds through this machine's runner (linux/, macos/ or windows/; docs/design/PROJECT_BUILDS.md) into an executable that
 * runs alone, also built by plain cmake and ahead of time, and opens its window for a few frames and writes a capture
 * (`--frames`, `--capture`, under xvfb-run when there is one); an app for a platform without a runner cannot be made;
 * `create .` restores a deleted file and keeps the others; an unknown template, platform or option is a usage error.
 */
import std.fs.Files;
import std.fs.Path;
import std.json.Json;
import std.process.Environment;
import std.script.Script;

function main() {
	var root = Files.canonical(Path.of(Script.directory()).join("../..")).unwrap().toString(),
		suiteOut = Environment.variable("HAXEON_SUITE_OUT"),
		out = suiteOut == null || suiteOut == "" ? '$root/out' : suiteOut,
		work = '$out/test-project-templates';
	Files.removeTree(work).unwrap();
	Files.createDirectory(work).unwrap();

	// console: a console program that prints and exits 0.
	var log = '$work/create-console.log';
	expectStatus(haxeon(["create", "tool", "-t", "console"], work, log), 0, log, "create a console program");
	var tool = '$work/tool';
	log = '$work/run-console.log';
	expectStatus(haxeon(["run"], tool, log), 0, log, "running the console program");
	expectText(log, "Hello from tool", "the console program's output");

	for (bad in [
		["create", "x", "--template", "web"],
		["create", "y", "--platforms", "tv"],
		["create", "z", "--template", "console", "--platforms", "linux"]
	]) {
		log = '$work/usage.log';
		expectStatus(haxeon(bad, work, log), 2, log, bad.join(" "));
	}

	// An app for a platform whose runner the template does not have yet cannot be made.
	log = '$work/create-ios.log';
	expectStatus(haxeon(["create", "w", "--platforms", "ios"], work, log), 2, log,
		"create an app without a runner");
	expectText(log, "The app template has no ios runner", "create an app without a runner");

	// app: an [app] section for every platform with a runner, built through this machine's, and a window that runs for a few frames and
	// is captured.
	log = '$work/create-app.log';
	expectStatus(haxeon(["create", "hello-app", "--org", "org.example"], work, log), 0, log, "create an app");
	var app = '$work/hello-app',
		manifest = Files.readText('$app/haxeon.toml').unwrap();
	for (text in [
		'name = "Hello App"',
		'id = "org.example.hello_app"',
		"[app]",
		'platforms = ["android", "linux", "macos", "web", "windows"]'
	])
		if (manifest.indexOf(text) < 0)
			Script.fail('FAIL: the app manifest lacks $text:\n$manifest');
	// Apps use SDK-managed runners by default: no platform runner directories are committed until --eject.
	for (dir in ["android", "linux", "macos", "web", "windows"])
		if (exists('$app/$dir'))
			Script.fail('FAIL: haxeon create wrote $dir/ by default instead of using an SDK-managed runner');
	// Both web targets use the same page, the SDK loader and the SDK's prebuilt native host, which has the UI's packages.
	var webSdk = '$root/out/sdk/platforms/web/host';
	for (target in exists(webSdk) ? ["wasm32", "wasm-gc"] : []) {
		log = '$work/$target.log';
		expectStatus(haxeon(["build", "--target", target], app, log), 0, log, 'building the $target web bundle');
		var bundle = '$app/build/web/$target';
		for (file in [
			"index.html",
			"haxeon-host.js",
			"haxeon-build.js",
			"main.wasm",
			"host/host.js",
			"host/host.wasm"
		])
			if (!exists('$bundle/$file'))
				Script.fail('FAIL: the web bundle lacks $file');
	}
	log = '$work/android-plan.log';
	expectStatus(haxeon(["build", "--target", "android", "--plan"], app, log), 0, log, "planning the Android app");
	expectText(log, "app.hl.hcs", "the Android build's live baseline");
	var capture = '$work/capture';
	log = '$work/run-app.log';
	expectStatus(headless(Script.haxeon(), ["run", "--", "--frames=10", '--capture=$capture'], app, log), 0, log,
		"running the app for ten frames");
	expectRendered(capture, log, "the app");

	// The app is its runner's executable, with its module and native libraries where it finds them, and plain cmake builds it.
	var platform = switch Environment.operatingSystem() {
		case Windows: "windows";
		case MacOs: "macos";
		case _: "linux";
	}, built = appFiles('$app/build/$platform/app', platform);
	for (file in [built.executable, built.module, built.library])
		if (!exists(file))
			Script.fail('FAIL: the runner did not make $file');
	// Eject this platform's runner, verify plain cmake builds it, and verify --update-runner preserves user edits in place.
	log = '$work/eject.log';
	expectStatus(haxeon(["create", ".", "--eject", platform], app, log), 0, log, 'ejecting the $platform runner');
	for (file in ["CMakeLists.txt", ".haxeon-runner-version", ".haxeon-runner-manifest"])
		if (!exists('$app/$platform/$file'))
			Script.fail('FAIL: --eject $platform did not write $platform/$file');
	// Ninja from PATH where the bootstrap pins none (on Windows, Visual Studio's).
	var plain = '$work/plain-cmake',
		ninja = '$root/.tools/ninja/ninja';
	log = '$work/plain-cmake.log';
	expectStatus(Script.run("cmake", ["-S", '$app/$platform', "-B", plain, "-G", "Ninja"]
		.concat(exists(ninja) ? ['-DCMAKE_MAKE_PROGRAM=$ninja'] : []), {log: log}), 0, log,
		"configuring the runner with cmake alone");
	log = '$work/plain-cmake-build.log';
	expectStatus(Script.run("cmake", ["--build", plain], {log: log}), 0, log, "building the runner with cmake alone");
	if (!exists(appFiles('$plain/app', platform).executable))
		Script.fail("FAIL: cmake alone did not make the app's executable");

	// Outdated runner version fails with --update-runner hint; --update-runner preserves customized files without .new dirs.
	var cmakePath = '$app/$platform/CMakeLists.txt',
		versionPath = '$app/$platform/.haxeon-runner-version';
	Files.writeText(versionPath, "0\n").unwrap();
	log = '$work/outdated-runner.log';
	expectStatus(haxeon(["build"], app, log), 2, log, "building with an outdated ejected runner");
	expectText(log, "--update-runner", "outdated runner hint");
	Files.writeText(cmakePath, Files.readText(cmakePath).unwrap() + "# user customization\n").unwrap();
	log = '$work/update-runner.log';
	expectStatus(haxeon(["create", ".", "--update-runner", "--platforms", platform], app, log), 0, log,
		"updating the ejected runner in place");
	if (Files.readText(cmakePath).unwrap().indexOf("# user customization") < 0)
		Script.fail("FAIL: --update-runner overwrote a user-modified runner file");
	if (exists('$app/$platform.new'))
		Script.fail('FAIL: --update-runner left a $platform.new directory behind');
	if (Files.readText(versionPath).unwrap().trim() != "1")
		Script.fail("FAIL: --update-runner did not update .haxeon-runner-version");

	// A release build compiles the program ahead of time into the runner's executable: no module beside it, and it runs.
	log = '$work/release.log';
	expectStatus(haxeon(["build", "--build-mode=release"], app, log), 0, log, "building the app in release mode");
	if (exists(built.module))
		Script.fail("FAIL: the release build left a module beside the app compiled ahead of time");
	var releaseCapture = '$work/capture-release';
	log = '$work/run-release.log';
	expectStatus(headless(built.executable, ["--frames=3", '--capture=$releaseCapture'], null, log), 0, log,
		"running the app compiled ahead of time");
	expectRendered(releaseCapture, log, "the app compiled ahead of time");
	log = '$work/release-watch.log';
	expectStatus(haxeon(["run", "--build-mode=release", "--watch"], app, log), 2, log, "watching a release build");
	expectText(log, "compiled ahead of time and cannot be watched", "watching a release build");

	// create . puts back what is missing and leaves the rest.
	write(app, "haxeon.toml", manifest + "# edited\n");
	Files.delete('$app/src/Main.hx').unwrap();
	log = '$work/restore.log';
	expectStatus(haxeon(["create", "."], app, log), 0, log, "create . in the app");
	expectText(log, "src/Main.hx", "the restored file");
	if (!exists('$app/src/Main.hx'))
		Script.fail("FAIL: create . did not restore src/Main.hx");
	if (Files.readText('$app/haxeon.toml').unwrap().indexOf("# edited") < 0)
		Script.fail("FAIL: create . changed haxeon.toml");

	println("PASS: create makes a console program and an app that build (through its runner, also ahead of time) and run, restores missing files, and rejects bad options");
}

function haxeon(arguments:Array<String>, directory:String, log:String):Int
	return Script.run(Script.haxeon(), arguments, {cwd: directory, log: log});

/** Runs a program that opens a window: under xvfb-run on Linux when there is one, as it is elsewhere. */
function headless(program:String, arguments:Array<String>, directory:Null<String>, log:String):Int
	return Environment.operatingSystem() == Linux && Script.run("sh", ["-c", "command -v xvfb-run"], {log: log}) == 0
		? Script.run("xvfb-run", ["-a", program].concat(arguments), {cwd: directory, log: log})
		: Script.run(program, arguments, {cwd: directory, log: log});

/**
 * Where a runner's build puts the executable, the module and the UI package's library, in its `directory` (app/): together on
 * Linux and Windows, in a bundle on macOS.
 */
function appFiles(directory:String, platform:String):{executable:String, module:String, library:String} {
	var name = "hello-app";
	return switch platform {
		case "windows": {
			executable: '$directory/$name.exe',
			module: '$directory/$name.hl',
			library: '$directory/nativekit_ui.dll'
		};
		case "macos": {
			executable: '$directory/$name.app/Contents/MacOS/$name',
			module: '$directory/$name.app/Contents/Resources/$name.hl',
			library: '$directory/$name.app/Contents/Frameworks/libnativekit_ui.dylib'
		};
		case _: {
			executable: '$directory/$name',
			module: '$directory/$name.hl',
			library: '$directory/libnativekit_ui.so'
		};
	};
}

function expectStatus(status:Int, expected:Int, log:String, what:String):Void
	if (status != expected)
		Script.fail('FAIL: $what exited with $status, expected $expected; its log:\n${Files.readText(log).unwrap()}');

/**
 * The capture `--capture` wrote: the frames the app rendered, and on Linux the window's image, which ImageMagick's `import`
 * takes from the X server.
 */
function expectRendered(capture:String, log:String, what:String):Void {
	var metrics = '$capture/frame-metrics.json';
	if (!exists(metrics))
		Script.fail('FAIL: $what wrote no frame-metrics.json to $capture; its log:\n${Files.readText(log).unwrap()}');
	var rendered = Json.parse(Files.readText(metrics).unwrap()).unwrap().field("renderedFrames")?.asInteger();
	if (rendered == null || rendered < 1)
		Script.fail('FAIL: $what rendered no frame ($metrics); its log:\n${Files.readText(log).unwrap()}');
	if (Environment.operatingSystem() == Linux && !exists('$capture/frame.png'))
		Script.fail('FAIL: $what wrote no frame.png to $capture; its log:\n${Files.readText(log).unwrap()}');
}

function expectText(log:String, text:String, what:String):Void
	if (Files.readText(log).unwrap().indexOf(text) < 0)
		Script.fail('FAIL: $what lacks "$text"; the log:\n${Files.readText(log).unwrap()}');

function write(directory:String, path:String, content:String):Void
	Files.writeText('$directory/$path', content).unwrap();

/** Whether something is at `path`. */
function exists(path:String):Bool
	return Files.metadata(path).isOk();
