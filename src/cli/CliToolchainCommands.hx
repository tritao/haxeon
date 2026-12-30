package cli;

import build.AotCompiler;
import build.HashLinkPath;
import build.native.ToolchainCheck;
import compiler.core.InternalError;
import compiler.core.Paths;
import compiler.core.UsageError;
import platform.Console;
import platform.HostFiles;
import platform.HostSystem;
import platform.ProcessRunner;
import platform.ProcessStatus;
import platform.Target;
import project.PackageManifest.AppManifest;
import project.ResolvedProject;
import project.Sdk;
import std.fs.Files;
import std.process.Environment;
import std.regex.Regex;

private typedef CommandCapture = {
	final status:Int;
	final output:String;
}

/** Toolchain, environment, target-discovery and Android device/packaging commands and helpers. */
class CliToolchainCommands {
	public static function doctor(arguments:Array<String>):Int {
		if (arguments.length != 0)
			throw new UsageError('Unexpected doctor argument "${arguments[0]}"');
		var home = Cli.haxeonHome(), suffix = Cli.executableSuffix(), source = Sdk.source(home);
		var hashlinkPath = Paths.join([HashLinkPath.directory(home), "hl" + suffix]);
		var missingRequired = false;

		if (source == null)
			println('ok: Haxeon release ${Sdk.field(home, "version")} (${Sdk.field(home, "platform")}, $home)');
		// A checkout builds the compiler from its sources with its self-hosted compiler; a release ships it built. Stock
		// Haxe is only what tests and benchmarks compare with, so its absence is no failure.
		if (source != null) {
			missingRequired = reportPath("self-hosted compiler", Paths.join([source, "bootstrap", "compiler.hl"]), true)
				|| missingRequired;
			var haxe = Paths.join([source, ".tools", "haxe", "haxe" + suffix]);
			println(HostFiles.exists(haxe)
				? 'ok: pinned stock Haxe, to compare with ($haxe)' : 'optional: pinned stock Haxe, '
				+ 'for the tests and benchmarks that compare with it ($haxe; '
				+ '"cmake -DHAXEON_BOOTSTRAP_STEP=haxe -P cmake/Bootstrap.cmake" installs it)');
		} else if (AotCompiler.program(home) == null)
			missingRequired = reportPath("compiler", AotCompiler.bytecode(home), true) || missingRequired;
		missingRequired = reportPath("HashLink VM, with the Haxeon runtime", hashlinkPath, true) || missingRequired;
		if (!missingRequired && !RuntimeLibrary.skipped()) {
			var lacking = RuntimeLibrary.missing(home);
			if (lacking.length > 0) {
				println("stale: " + RuntimeLibrary.describe(home, lacking));
				missingRequired = true;
			}
		}
		var aot = AotCompiler.executable(home);
		if (HostFiles.exists(aot) && AotCompiler.current(home) == null)
			println('stale: CLI and compiler built ahead of time ($aot), not built from these sources; the VM runs them. '
				+ 'Rebuild it with "haxeon dev aot"');
		else if (source == null && !HostFiles.exists(aot))
			// A release cannot build it: `haxeon dev aot` needs the sources and the native build, which only a checkout has.
			println('not built: CLI and compiler built ahead of time ($aot); this release runs them on the VM from their '
				+ 'bytecode, which works the same with a slower start');
		else
			reportPath("CLI and compiler built ahead of time", aot, false);
		var bytecode = AotCompiler.bytecode(home);
		if (HostFiles.exists(bytecode))
			println(AotCompiler.currentShipped(home, AotCompiler.BYTECODE) != null
				? 'ok: compiler bytecode, which the VM runs without the compiler built ahead of time ($bytecode)'
				: 'stale: compiler bytecode ($bytecode), not built from these sources');
		// A program builds without them; an app, a package with C or C++ code and a build ahead of time need them. So a
		// missing tool names its install command but does not fail the check.
		if (ToolchainCheck.report()) {
			println("Apps, programs built ahead of time, and packages with C or C++ code need native build tools.");
			println(ToolchainCheck.installGuidance());
		}
		var androidSdk = androidSdkDirectory(home), ndk = androidVersion(home, "ndk");
		reportPath("Android SDK", androidSdk, false);
		if (ndk != null)
			reportPath('Android NDK $ndk', Paths.join([androidSdk, "ndk", ndk]), false);
		reportPath("Android platform tools (adb)", androidExecutable(home, "adb"), false);
		reportPath("Android host AAR", Paths.join([home, "platforms", "android", "haxeon-host.aar"]), false);
		if (missingRequired)
			Console.writeError(source != null
				? "Run the repository's setup/bootstrap tools to install missing dependencies.\n"
				: "This release is incomplete: unpack its archive again.\n");
		return missingRequired ? 1 : 0;
	}

	static function reportPath(label:String, path:String, required:Bool):Bool {
		var exists = HostFiles.exists(path);
		println('${exists ? "ok" : (required ? "missing" : "not built")}: $label ($path)');
		return required && !exists;
	}

	public static function setup(arguments:Array<String>):Int {
		if (arguments.length != 1)
			throw new UsageError("Usage: haxeon setup <android|zig>");
		var home = Cli.haxeonHome();
		switch arguments[0] {
			case "android":
				var java = javaExecutable();
				if (ProcessRunner.run(java, ["-version"], Files.workingDirectory().toString(), new Map(), false) != 0)
					throw new UsageError('Installing the Android toolchain requires a JDK ("$java" failed; install a JDK and set JAVA_HOME or put java on PATH)');
				var script = setupScript(home, "haxeon-android-toolchain.cmake");
				if (script == null)
					throw new InternalError('Android toolchain installer script is missing in $home');
				return ProcessRunner.run("cmake", ["-P", script], Files.workingDirectory().toString(), new Map(), true);
			case "zig":
				var script = setupScript(home, "haxeon-zig-toolchain.cmake");
				if (script == null)
					throw new InternalError('Zig toolchain installer script is missing in $home');
				return ProcessRunner.run("cmake", ["-P", script], Files.workingDirectory().toString(), new Map(), true);
			default:
				throw new UsageError("Usage: haxeon setup <android|zig>");
		}
	}

	static function setupScript(home:String, fileName:String):Null<String> {
		var script = Paths.join([home, "cmake", fileName]);
		if (HostFiles.exists(script))
			return script;
		var source = Sdk.source(home);
		if (source != null) {
			var fromSource = Paths.join([source, "cmake", fileName]);
			if (HostFiles.exists(fromSource))
				return fromSource;
		}
		return null;
	}

	public static function platforms(arguments:Array<String>):Int {
		if (arguments.length != 0)
			throw new UsageError('Unexpected platforms argument "${arguments[0]}"');
		println("Targets (--target, and \"target\" in haxeon.toml):");
		println('  host     this machine (${Target.detectHost().toString()}): build and run HashLink bytecode (backend hl)');
		println("  android  Android (android-arm64): build an APK, install and launch it on a device (backend hl)");
		println("  wasm32, wasm-gc  WebAssembly: build a module or bundle a web app");
		println("An explicit OS-ARCH[-ABI] (linux-x86_64, macos-arm64, windows-x86_64-msvc) names a host by its platform.");
		println("Use \"haxeon devices\" to list connected Android devices.");
		return 0;
	}

	public static function devices(arguments:Array<String>):Int {
		if (arguments.length != 0)
			throw new UsageError('Unexpected devices argument "${arguments[0]}"');
		var home = Cli.haxeonHome();
		configureAndroidEnvironment(home);
		var adb = androidExecutable(home, "adb");
		if (!HostFiles.exists(adb))
			throw new InternalError('Android adb is missing at $adb; ${androidInstallHint(home)}');
		var result = capture(adb, ["devices", "-l"]);
		print(result.output);
		return result.status;
	}

	public static function writeGradleInputs(project:ResolvedProject, app:AppManifest, home:String,
			module:String, generated:String, ?requested:String):String {
		function property(key:String, value:String):String
			return key + "=" + value.replace("\\", "\\\\").replace("\r", "\\r").replace("\n", "\\n") + "\n";
		var path = requested == null ? Paths.join([generated, "inputs.properties"]) : requested,
			assets = Paths.join([generated, "assets"]);
		Files.createDirectory(assets).unwrap();
		for (suffix in ["", ".hli", ".hcs"])
			HostFiles.copy(module + suffix, Paths.join([assets, suffix == "" ? "app.hl" : "app" + suffix]));
		Files.createDirectory(Paths.directory(path)).unwrap();
		HostFiles.writeText(path, property("generated", generated) + property("id", app.id) + property("name",
			app.name) + property("version", app.version)
			+ property("assets", assets)
			+ property("host", Paths.join([home, "platforms", "android", "haxeon-host.aar"]))
			+ property("native",
			'${project.packages.packages.any(resolved -> resolved.manifest.native != null)}'));
		return path;
	}

	public static function buildAndroid(androidDirectory:String, output:String, gradleInputs:String, home:String):Int {
		var sdk = androidSdkDirectory(home), host = Paths.join([home, "platforms", "android", "haxeon-host.aar"]);
		if (!HostFiles.exists(host))
			throw new InternalError('Android host AAR is missing at $host; use an SDK built with the Android toolchain');
		if (!HostFiles.exists(sdk))
			throw new InternalError('Android SDK is missing under $sdk; ${androidInstallHint(home)}');
		var wrapperJar = Paths.join([androidDirectory, "gradle", "wrapper", "gradle-wrapper.jar"]);
		var arguments = [
			"-classpath",
			wrapperJar,
			"org.gradle.wrapper.GradleWrapperMain",
			"-p",
			androidDirectory,
			"--max-workers=2",
			"assembleDebug",
			"-PhaxeonInputs=" + gradleInputs
		];
		var status = ProcessRunner.run(javaExecutable(), arguments, Files.workingDirectory().toString(), new Map());
		if (status != 0)
			return status;

		var generated = Paths.join([androidDirectory, "app", "build", "outputs", "apk", "debug", "app-debug.apk"]);
		if (!HostFiles.exists(generated))
			throw new InternalError('Gradle succeeded but did not create $generated');
		Files.createDirectory(Paths.directory(output)).unwrap();
		HostFiles.copy(generated, output);
		println('Built android -> $output');
		return 0;
	}

	public static function installAndLaunchAndroid(home:String, apk:String, applicationId:String,
			requestedDevice:Null<String>):Int {
		configureAndroidEnvironment(home);
		var adb = androidExecutable(home, "adb");
		if (!HostFiles.exists(adb))
			throw new InternalError('Android adb is missing at $adb; ${androidInstallHint(home)}');
		var device = selectAndroidDevice(adb, requestedDevice);

		var status = ProcessRunner.run(adb, ["-s", device, "install", "-r", apk], Files.workingDirectory().toString(),
			new Map());
		if (status != 0)
			return status;
		ProcessRunner.run(adb, ["-s", device, "shell", "am", "force-stop", applicationId],
			Files.workingDirectory().toString(), new Map());
		println('Launching $applicationId on $device');
		return ProcessRunner.run(adb, ["-s", device, "shell", "monkey", "-p", applicationId, "1"],
			Files.workingDirectory().toString(),
			new Map());
	}

	/** The device to run on: the one asked for, which must be online, or the only one online. */
	public static function selectAndroidDevice(adb:String, requestedDevice:Null<String>):String {
		var connected = onlineAndroidDevices(adb);
		if (requestedDevice == null) {
			if (connected.length == 0)
				throw new InternalError('No online Android device. Start an emulator or connect a device, then run "haxeon devices".');
			if (connected.length > 1)
				throw new InternalError('More than one Android device is connected; choose one with "--device SERIAL".');
			return connected[0].serial;
		}
		for (connectedDevice in connected)
			if (connectedDevice.serial == requestedDevice)
				return requestedDevice;
		throw new InternalError('Android device "$requestedDevice" is not online; run "haxeon devices" to inspect connected devices.');
	}

	static function onlineAndroidDevices(adb:String):Array<{serial:String, state:String}> {
		var result = capture(adb, ["devices"]);
		if (result.status != 0)
			throw new InternalError('Could not query Android devices: ${result.output}');
		var devices:Array<{serial:String, state:String}> = [];
		for (line in result.output.split("\n")) {
			var trimmed = line.trim();
			if (trimmed.isEmpty())
				continue;
			var fields = Regex.compile("\\s+").unwrap().split(trimmed);
			if (fields.length >= 2 && fields[0] != "List" && !fields[0].isEmpty())
				devices.push({serial: fields[0], state: fields[1]});
		}
		return [for (device in devices) if (device.state == "device") device];
	}

	static function capture(command:String, arguments:Array<String>):CommandCapture {
		var process = ProcessStatus.start(command, arguments);
		var stdout = ProcessStatus.readAll(ProcessStatus.output(process)).toString(),
			stderr = ProcessStatus.readAll(ProcessStatus.errors(process)).toString(),
			status = ProcessStatus.wait(process);
		process.close();
		return {status: status, output: stdout + stderr};
	}

	/** How to install the pinned Android toolchain into the SDK the CLI uses (ANDROID_HOME, or .tools/android-sdk). */
	static function androidInstallHint(home:String):String
		return "install the pinned toolchain with: haxeon setup android";

	static function androidSdkDirectory(home:String):String {
		for (variable in ["ANDROID_HOME", "ANDROID_SDK_ROOT"]) {
			var configured = Environment.variable(variable);
			if (configured != null && configured != "")
				return HostFiles.absolutePath(configured);
		}
		var source = Sdk.source(home);
		return Paths.join([source == null ? home : source, ".tools", "android-sdk"]);
	}

	public static function configureAndroidEnvironment(home:String):Void {
		var sdk = androidSdkDirectory(home);
		Environment.setVariable("ANDROID_SDK_ROOT", sdk);
		Environment.setVariable("ANDROID_HOME", sdk);
		var ndk = androidVersion(home, "ndk");
		if (ndk != null)
			Environment.setVariable("ANDROID_NDK_ROOT", Paths.join([sdk, "ndk", ndk]));
		var source = Sdk.source(home);
		if (source != null && Environment.variable("ANDROID_AVD_HOME") == null)
			Environment.setVariable("ANDROID_AVD_HOME", Paths.join([source, ".tools", "android-avd"]));
	}

	static function androidVersion(home:String, tool:String):Null<String> {
		var versions = Paths.join([home, "platforms", "android", "versions.txt"]);
		if (!HostFiles.exists(versions))
			return null;
		for (line in HostFiles.readText(versions).split("\n")) {
			var fields = line.split("=");
			if (fields.length == 2 && fields[0] == tool)
				return fields[1].trim();
		}
		return null;
	}

	public static function androidExecutable(home:String, executable:String):String
		return Paths.join([androidSdkDirectory(home), "platform-tools", executable + Cli.executableSuffix()]);

	static function javaExecutable():String {
		var javaHome = Environment.variable("JAVA_HOME"),
			executable = "java" + (HostSystem.isWindows() ? ".exe" : "");
		if (javaHome != null && !javaHome.isEmpty()) {
			var candidate = Paths.join([javaHome, "bin", executable]);
			if (HostFiles.exists(candidate))
				return candidate;
		}
		return "java";
	}
}
