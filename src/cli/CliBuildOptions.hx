package cli;

import compiler.core.UsageError;
import compiler.driver.DiagnosticFormat;
import compiler.driver.ReportStyle;
import compiler.driver.Verbosity;
import platform.Target;
import runtime.NumberText;
import std.fs.Files;
import std.process.Environment;
import std.regex.Regex;

typedef BuildOptions = {
	/** `--project`: a manifest, or a directory holding one (`.`, this directory's, by default). */
	final projectPath:String;
	final target:Null<String>;
	final buildMode:String;
	final buildModeExplicit:Bool;
	final output:Null<String>;

	/** `--build-dir PATH`: keep the build's state and outputs in PATH instead of the manifest's `outputDir`. */
	final buildDirectory:Null<String>;

	final device:Null<String>;
	final defines:Array<String>;

	/** `-W NAME=LEVEL` or `-W LEVEL` (every warning), repeatable: warning rules after the packages' own (`CompilerInputs.warnings`). */
	final warnings:Array<compiler.WarningRule>;

	/** `--warnings-as-errors`: fail when any non-suppressed warning is emitted. */
	final warningsAsErrors:Bool;

	final runtimeArguments:Array<String>;
	final debugPort:Null<Int>;
	/** Hold the program before its entry point until a profiler (hlprof-live) attaches on this port. */
	final diagnosticsPort:Null<Int>;
	final launchPlan:Null<String>;
	final plan:Bool;
	final explain:Bool;
	final timings:Bool;

	/** `-v`/`--verbosity LEVEL`: what the build prints, `minimal` (a line before and after it) by default. */
	final verbosity:Verbosity;

	/**
	 * How the compiler reports: this verbosity, and diagnostics in the full format (`--diagnostic-format=full|short`), coloured on
	 * a terminal (`--color=auto|always|never`; auto honours NO_COLOR), with paths relative to where the command was run.
	 */
	final style:ReportStyle;

	/** `--quiet`: keep the build's progress, and print it (to standard error) only if the build fails. */
	final quiet:Bool;

	final compilerOnly:Bool;

	/** `--no-inline`: compile without inlining, whatever the project's `inline` says, as a check that code does not rely on it. */
	final noInline:Bool;

	/** `--compat=haxe` / `--no-compat=haxe`: override the project's Haxe 4 compatibility setting (ADR 0047); null keeps the manifest's. */
	final compatHaxe:Null<Bool>;

	/** `--frozen-ffi`: fail fast if any declarative `[[ffi.audit]]` `.hxi` is stale instead of regenerating it. */
	final frozenFfi:Bool;

	/**
	 * `--build-cache=<dir>|off`: where the compile worker keeps its build cache, or `"off"`
	 * to disable it; null keeps the default under the build directory so a restarted worker builds on prior work (ADR 0025).
	 */
	final buildCache:Null<String>;

	final gradleInputs:Null<String>;

	/** `--standard-library` (`haxeon doc`): describe the standard library, not a project. */
	final standardLibrary:Bool;

	/**
	 * `--watch` (`haxeon run`): rebuild on each edit and patch the running app in the live host when its entry class declares
	 * the host's entry points (`LiveHostBuild.missingEntryPoints`), else relaunch it.
	 */
	final watch:Bool;

	/** `--restart`, with `--watch`: relaunch the app on each edit even when the live host could patch it. */
	final restart:Bool;

	/**
	 * `--patchable`, with `build --compiler-only`: the compiler keeps the module's history, so each later build publishes a patch
	 * of it (`.hlp`, `.live.*`) for a host that applies patches itself, a phone's say.
	 */
	final patchable:Bool;

	/** `--strict-live`: report an edit that cannot patch instead of reloading the module, so unexpected reloads show. */
	final strictLive:Bool;

	/** `--gc-concurrent-mark` (`haxeon run` on host): enable startup SATB concurrent marking in the launched app's `hl` VM. */
	final gcConcurrentMark:Bool;

	/** `--wasm-memory-stats` (wasm32): the module exports its allocator's statistics (`haxeon.memory.*`) for a page to read. */
	final wasmMemoryStats:Bool;

	/** `--wasm-gc-allocation-count` (wasm-gc): the module counts its allocations and exports the count (`__allocation_count`). */
	final wasmGcAllocationCount:Bool;

	/**
	 * `--compiler-profile-port PORT` (`haxeon build`): the compile runs in a worker on the VM that serves a profiler
	 * (`hlprof-live`) on this loopback port; null for none.
	 */
	final compilerProfilePort:Null<Int>;

	final jobs:Int;
	final selfHosted:Bool;
	final profile:Bool;
	final profileSources:Array<String>;
	final profileOutput:Null<String>;
	final profileControls:ProfileCapture.ProfileControls;
}

/** What `build` does with the project once it is resolved. */
enum BuildCommand {
	Build;
	Run;

	/** Build the project's tests (the project in `tests`) and run them. */
	Test;

	/** Type the program without writing a module. */
	Check;

	/** Describe the project's public API, as `Check` types it (docs/design/API_MODEL.md). */
	Doc;
}

/** Argument parsing and job-count defaults for `build`, `run`, `test`, `check`, `doc` and `workspace`. */
class CliBuildOptions {
	/** How many project builds the default `--jobs` expects to run at once: builds commonly run side by side. */
	static final buildsSideBySide = 4;

	/**
	 * The least default `--jobs`, also used when the processors cannot be counted: a project's compile, its FFI imports and a
	 * native build still overlap on a small machine (it was the default before the default depended on the machine).
	 */
	static final minimumBuildJobs = 4;

	/**
	 * The most default `--jobs` of a project build: a project rarely has more actions ready at once, and the native builds
	 * among them each run in parallel already.
	 */
	static final maximumBuildJobs = 8;

	/** The target `--target` names; a name that is none is a usage error that lists the valid ones. */
	public static function parseTarget(value:String):Target
		return try Target.parse(value) catch (error:Exception) throw new UsageError(error.message);

	/**
	 * Default `--jobs` of a project build: how many of its actions run at once. Every action holds one of these slots while it
	 * runs: the project's Haxe compile, FFI imports and thunk compiles, and the configure, build and publish of each native
	 * CMake tree (only a wait for another build's lock on a shared tree holds none, `Executor.runProcess`). A native build runs
	 * Ninja, which schedules its own parallel compiles, so a slot can stand for many processors, and several builds often run
	 * side by side. So the default is a share of the logical processors, `buildsSideBySide` builds' worth, kept between
	 * `minimumBuildJobs` and `maximumBuildJobs`: on a 32-thread machine four builds at 8 each stay at one action per processor.
	 */
	public static function defaultBuildJobs():Int {
		var count = logicalProcessors();
		if (count == null)
			return minimumBuildJobs;
		var share = (count / buildsSideBySide).toInt();
		return share < minimumBuildJobs ? minimumBuildJobs : share > maximumBuildJobs ? maximumBuildJobs : share;
	}

	/**
	 * Default `--jobs` of a whole-workspace build: one action per logical processor, since it is the only build running, or
	 * `minimumBuildJobs` when the processors cannot be counted.
	 */
	public static function defaultWorkspaceJobs():Int {
		var count = logicalProcessors();
		return count == null ? minimumBuildJobs : count;
	}

	/**
	 * Logical processors of this machine, or null when they cannot be found out. Only called when `--jobs` is not given, as it
	 * may start a process.
	 */
	static function logicalProcessors():Null<Int>
		return compiler.core.Parallel.logicalProcessors();

	/** A `--build-dir` value, absolute: relative to the directory the command runs in. */
	static function buildDirectoryOption(value:String):String {
		if (value.isEmpty())
			throw new UsageError('Option "--build-dir" requires a directory');
		return Cli.resolvePath(value, Files.workingDirectory().toString());
	}

	/** A `--compat` / `--no-compat` value: currently only `"haxe"`. */
	static function parseCompatOption(option:String, value:String, enabled:Bool):Bool {
		if (value != "haxe")
			throw new UsageError('Option "$option" takes haxe, not "$value"');
		return enabled;
	}

	/** A `--build-cache` value: `"off"`, `"on"` (for default build cache), or a directory path. */
	static function parseCacheOption(option:String, value:String, allowOn:Bool):Null<String> {
		if (value.isEmpty())
			throw new UsageError('Option "$option" requires a directory or "off"');
		if (value == "off")
			return "off";
		if (allowOn && value == "on")
			return null;
		return Cli.resolvePath(value, Files.workingDirectory().toString());
	}

	public static function parse(arguments:Array<String>):BuildOptions {
		var projectPath = ".",
			target:Null<String> = null,
			buildMode = "development",
			buildModeExplicit = false,
			output:Null<String> = null,
			buildDirectory:Null<String> = null,
			device:Null<String> = null,
			defines = [],
			warnings:Array<compiler.WarningRule> = [],
			warningsAsErrors = false,
			runtimeArguments = [],
			debugPort:Null<Int> = null,
			diagnosticsPort:Null<Int> = null,
			launchPlan:Null<String> = null,
			plan = false,
			explain = false,
			timings = false,
			verbosity = Verbosity.Minimal,
			diagnosticFormat = DiagnosticFormat.Full,
			color = "auto",
			quiet = false,
			compilerOnly = false,
			noInline = false,
			compatHaxe:Null<Bool> = null,
			frozenFfi = false,
			buildCache:Null<String> = null,
			gradleInputs:Null<String> = null,
			standardLibrary = false,
			projectGiven = false,
			watch = false,
			restart = false,
			patchable = false,
			strictLive = false,
			gcConcurrentMark = false,
			wasmMemoryStats = false,
			wasmGcAllocationCount = false,
			compilerProfilePort:Null<Int> = null,
			jobs:Null<Int> = null,
			selfHosted = Environment.variable("HAXEON_SELF_HOSTED") == "1",
			profile = false,
			profileSources:Null<Array<String>> = null,
			profileOutput:Null<String> = null,
			profileStart = "launch",
			profileDuration = 0,
			profileMaxSize = ProfileCapture.DEFAULT_MAX_SIZE_MIB,
			profileWindow:Null<String> = null,
			profileMinCall:Null<Float> = null;
		var index = 0;
		while (index < arguments.length) {
			var argument = arguments[index++];
			if (argument == "--") {
				runtimeArguments = arguments.slice(index);
				break;
			}
			if (argument == "--plan")
				plan = true;
			else if (argument == "--explain")
				explain = true;
			else if (argument == "--timings")
				timings = true;
			else if (argument == "--quiet")
				quiet = true;
			else if (argument == "--compiler-only")
				compilerOnly = true;
			else if (argument == "--no-inline")
				noInline = true;
			else if (argument == "--frozen-ffi")
				frozenFfi = true;
			else if (argument == "--warnings-as-errors")
				warningsAsErrors = true;
			else if (argument.startsWith("--compat="))
				compatHaxe = parseCompatOption("--compat", argument.removePrefix("--compat="), true);
			else if (argument == "--compat") {
				if (index >= arguments.length)
					throw new UsageError('Option "$argument" requires a value');
				compatHaxe = parseCompatOption(argument, arguments[index++], true);
			} else if (argument.startsWith("--no-compat="))
				compatHaxe = parseCompatOption("--no-compat", argument.removePrefix("--no-compat="), false);
			else if (argument == "--no-compat") {
				if (index >= arguments.length)
					throw new UsageError('Option "$argument" requires a value');
				compatHaxe = parseCompatOption(argument, arguments[index++], false);
			} else if (argument.startsWith("--build-cache="))
				buildCache = parseCacheOption("--build-cache", argument.removePrefix("--build-cache="), true);
			else if (argument == "--build-cache") {
				if (index >= arguments.length)
					throw new UsageError('Option "$argument" requires a value');
				buildCache = parseCacheOption(argument, arguments[index++], true);
			} else if (argument == "--standard-library")
				standardLibrary = true;
			else if (argument == "--watch")
				watch = true;
			else if (argument == "--restart")
				restart = true;
			else if (argument == "--patchable")
				patchable = true;
			else if (argument == "--live")
				throw new UsageError('Option "--live" was removed: "haxeon run --watch" patches the running app by itself when its '
					+ 'entry class has the live entry points ("--restart" relaunches it instead), and '
					+ '"haxeon build --compiler-only --patchable" builds a module later builds publish patches of');
			else if (argument == "--strict-live")
				strictLive = true;
			else if (argument == "--gc-concurrent-mark")
				gcConcurrentMark = true;
			else if (argument == "--wasm-memory-stats")
				wasmMemoryStats = true;
			else if (argument == "--wasm-gc-allocation-count")
				wasmGcAllocationCount = true;
			else if (argument == "--self-hosted")
				selfHosted = true;
			else if (argument == "--profile")
				profile = true;
			else if (argument.startsWith("--profile=")) {
				profileSources = ProfileCapture.parseSources(argument.removePrefix("--profile="));
				profile = true;
			} else if (argument == "--profile-output") {
				if (index >= arguments.length)
					throw new UsageError('Option "--profile-output" requires a value');
				profileOutput = arguments[index++];
				profile = true;
			} else if (argument == "-W" || argument == "--warning") {
				if (index >= arguments.length)
					throw new UsageError('Option "$argument" requires a value');
				warnings.push(parseWarningRule(arguments[index++]));
			} else if (argument.startsWith("--warning="))
				warnings.push(parseWarningRule(argument.removePrefix("--warning=")));
			else if (argument == "-v" || argument == "--verbosity") {
				if (index >= arguments.length)
					throw new UsageError('Option "$argument" requires a value');
				verbosity = parseVerbosity(arguments[index++]);
			} else if (argument.startsWith("--verbosity="))
				verbosity = parseVerbosity(argument.removePrefix("--verbosity="));
			else if (argument == "--color" || argument == "--diagnostic-format") {
				if (index >= arguments.length)
					throw new UsageError('Option "$argument" requires a value');
				if (argument == "--color")
					color = parseColor(arguments[index++]);
				else
					diagnosticFormat = parseDiagnosticFormat(arguments[index++]);
			} else if (argument.startsWith("--color="))
				color = parseColor(argument.removePrefix("--color="));
			else if (argument.startsWith("--diagnostic-format="))
				diagnosticFormat = parseDiagnosticFormat(argument.removePrefix("--diagnostic-format="));
			else if (argument == "--project" || argument == "--target" || argument == "--build-mode"
				|| argument == "--output" || argument == "--build-dir" || argument == "--define"
				|| argument == "--device" || argument == "--jobs" || argument == "-j" || argument == "--gradle-inputs"
				|| argument == "--debug-port" || argument == "--compiler-profile-port"
				|| argument == "--diagnostics-port" || argument == "--launch-plan") {
				if (index >= arguments.length)
					throw new UsageError('Option "$argument" requires a value');
				var value = arguments[index++];
				switch argument {
					case "--project":
						projectPath = value;
						projectGiven = true;
					case "--target":
						target = value;
					case "--build-mode":
						buildMode = value;
						buildModeExplicit = true;
					case "--output":
						output = value;
					case "--build-dir":
						buildDirectory = buildDirectoryOption(value);
					case "--define":
						defines.push(value);
					case "--device":
						device = value;
					case "--debug-port":
						debugPort = NumberText.parseIntPrefix(value);
						if (!Regex.compile("^[0-9]+$").unwrap().isMatch(value) || debugPort == null || debugPort < 1
							|| debugPort > 65535)
							throw new UsageError('Option "--debug-port" requires a port from 1 to 65535');
					case "--compiler-profile-port":
						compilerProfilePort = NumberText.parseIntPrefix(value);
						if (!Regex.compile("^[0-9]+$").unwrap().isMatch(value) || compilerProfilePort == null
							|| compilerProfilePort < 1
							|| compilerProfilePort > 65535)
							throw new UsageError('Option "--compiler-profile-port" requires a port from 1 to 65535');
					case "--diagnostics-port":
						diagnosticsPort = NumberText.parseIntPrefix(value);
						if (!Regex.compile("^[0-9]+$").unwrap().isMatch(value) || diagnosticsPort == null
							|| diagnosticsPort < 1
							|| diagnosticsPort > 65535)
							throw new UsageError('Option "--diagnostics-port" requires a port from 1 to 65535');
					case "--launch-plan":
						if (value.isEmpty())
							throw new UsageError('Option "--launch-plan" requires a file path');
						launchPlan = value;
					case "--gradle-inputs":
						gradleInputs = Cli.resolvePath(value, Files.workingDirectory().toString());
					case "--jobs" | "-j":
						var parsedJobs = NumberText.parseIntPrefix(value);
						if (parsedJobs == null || parsedJobs < 1)
							throw new UsageError('Option "--jobs" requires a positive integer');
						jobs = parsedJobs;
					case _:
				}
			} else if (argument.startsWith("--project=")) {
				projectPath = argument.removePrefix("--project=");
				projectGiven = true;
			} else if (argument.startsWith("--target="))
				target = argument.removePrefix("--target=");
			else if (argument.startsWith("--build-mode=")) {
				buildMode = argument.removePrefix("--build-mode=");
				buildModeExplicit = true;
			} else if (argument.startsWith("--output="))
				output = argument.removePrefix("--output=");
			else if (argument.startsWith("--build-dir="))
				buildDirectory = buildDirectoryOption(argument.removePrefix("--build-dir="));
			else if (argument.startsWith("--device="))
				device = argument.removePrefix("--device=");
			else if (argument.startsWith("--jobs=")) {
				var parsedJobs = NumberText.parseIntPrefix(argument.removePrefix("--jobs="));
				if (parsedJobs == null || parsedJobs < 1)
					throw new UsageError('Option "--jobs" requires a positive integer');
				jobs = parsedJobs;
			} else if (argument.startsWith("--define="))
				defines.push(argument.removePrefix("--define="));
			else if (argument.startsWith("--profile-start=")) {
				profile = true;
				profileStart = ProfileCapture.parseStart(argument.removePrefix("--profile-start="));
			} else if (argument.startsWith("--profile-duration=")) {
				profile = true;
				profileDuration = nonNegativeInteger(argument.removePrefix("--profile-duration="),
					"--profile-duration");
			} else if (argument.startsWith("--profile-max-size=")) {
				profile = true;
				profileMaxSize = nonNegativeInteger(argument.removePrefix("--profile-max-size="),
					"--profile-max-size");
			} else if (argument.startsWith("--profile-window=")) {
				profile = true;
				profileWindow = ProfileCapture.parseWindow(argument.removePrefix("--profile-window="));
			} else if (argument.startsWith("--profile-min-call=")) {
				profile = true;
				profileMinCall = ProfileCapture.parseMinCall(argument.removePrefix("--profile-min-call="));
			} else if (argument.startsWith("--profile-output=")) {
				profileOutput = argument.removePrefix("--profile-output=");
				profile = true;
			} else
				throw new UsageError('Unknown build option "$argument". See \'haxeon build --help\'.');
		}
		if (projectPath.isEmpty())
			throw new UsageError('Option "--project" requires a value');
		if (buildMode != "release" && buildMode != "development")
			throw new UsageError('Unknown build mode "$buildMode". Valid: development, release');
		if (patchable && buildModeExplicit && buildMode != "development")
			throw new UsageError("--patchable requires development build mode");
		if (standardLibrary && projectGiven)
			throw new UsageError('Option "--standard-library" describes the standard library, not a project: it takes no "--project"');
		return {
			projectPath: projectPath,
			target: target,
			buildMode: buildMode,
			buildModeExplicit: buildModeExplicit,
			output: output,
			buildDirectory: buildDirectory,
			device: device,
			defines: defines,
			warnings: warnings,
			warningsAsErrors: warningsAsErrors,
			runtimeArguments: runtimeArguments,
			debugPort: debugPort,
			diagnosticsPort: diagnosticsPort,
			launchPlan: launchPlan,
			plan: plan,
			explain: explain,
			timings: timings,
			verbosity: verbosity,
			style: new ReportStyle(verbosity, diagnosticFormat, colorDiagnostics(color), Cli.invokedFrom),
			quiet: quiet,
			compilerOnly: compilerOnly,
			noInline: noInline,
			compatHaxe: compatHaxe,
			frozenFfi: frozenFfi,
			buildCache: buildCache,
			gradleInputs: gradleInputs,
			standardLibrary: standardLibrary,
			watch: watch,
			restart: restart,
			patchable: patchable,
			strictLive: strictLive,
			gcConcurrentMark: gcConcurrentMark,
			wasmMemoryStats: wasmMemoryStats,
			wasmGcAllocationCount: wasmGcAllocationCount,
			compilerProfilePort: compilerProfilePort,
			jobs: jobs != null ? jobs : defaultBuildJobs(),
			selfHosted: selfHosted,
			profile: profile,
			profileSources: profileSources == null ? ProfileCapture.defaultSources() : profileSources,
			profileControls: {
				start: profileStart,
				durationSeconds: profileDuration,
				maxSizeMiB: profileMaxSize,
				window: profileWindow,
				minCallMicros: profileMinCall
			},
			profileOutput: profileOutput
		};
	}

	/**
	 * The options a program the CLI made a project for builds with (a script, a Haxe command line's compilation): the defaults of
	 * `haxeon build`, with these set.
	 */
	public static function programOptions(buildMode:String, verbosity:Verbosity, timings:Bool, quiet:Bool,
			runtimeArguments:Array<String>, ?compatHaxe:Bool):BuildOptions
		return {
			projectPath: ".",
			target: null,
			buildMode: buildMode,
			buildModeExplicit: true,
			output: null,
			buildDirectory: null,
			device: null,
			defines: [],
			warnings: [],
			warningsAsErrors: false,
			runtimeArguments: runtimeArguments,
			debugPort: null,
			diagnosticsPort: null,
			launchPlan: null,
			plan: false,
			explain: false,
			timings: timings,
			verbosity: verbosity,
			style: new ReportStyle(verbosity, DiagnosticFormat.Full, colorDiagnostics("auto"), Cli.invokedFrom),
			quiet: quiet,
			compilerOnly: false,
			noInline: false,
			compatHaxe: compatHaxe,
			frozenFfi: false,
			buildCache: null,
			gradleInputs: null,
			standardLibrary: false,
			watch: false,
			restart: false,
			patchable: false,
			strictLive: false,
			gcConcurrentMark: false,
			wasmMemoryStats: false,
			wasmGcAllocationCount: false,
			compilerProfilePort: null,
			jobs: defaultBuildJobs(),
			selfHosted: Environment.variable("HAXEON_SELF_HOSTED") == "1",
			profile: false,
			profileSources: ProfileCapture.defaultSources(),
			profileControls: {
				start: "launch",
				durationSeconds: 0,
				maxSizeMiB: ProfileCapture.DEFAULT_MAX_SIZE_MIB,
				window: null,
				minCallMicros: null
			},
			profileOutput: null
		};

	/** A `-W` value: `NAME=LEVEL[:PATH]` as the compiler's `--warning=` takes it, or a bare `LEVEL` for every warning. */
	static function parseWarningRule(value:String):compiler.WarningRule {
		var rule = compiler.WarningRule.parse(!value.contains("=") ? compiler.WarningRule.ALL + "=" + value : value);
		if (rule == null)
			throw new UsageError('Option "-W" takes NAME=LEVEL or LEVEL, NAME one of ${compiler.WarningRule.NAMES.join(", ")} and '
				+ 'LEVEL one of ${compiler.WarningRule.WarningLevel.NAMES.join(", ")}, not "$value"');
		return rule;
	}

	static function parseVerbosity(value:String):Verbosity {
		var level = Verbosity.parse(value);
		if (level == null)
			throw new UsageError('Unknown verbosity "$value". Valid: ${Verbosity.NAMES.join(", ")}');
		return level;
	}

	static function parseColor(value:String):String {
		if (value != "auto" && value != "always" && value != "never")
			throw new UsageError('Unknown color mode "$value". Valid: auto, always, never');
		return value;
	}

	static function parseDiagnosticFormat(value:String):DiagnosticFormat {
		var format = DiagnosticFormat.parse(value);
		if (format == null)
			throw new UsageError('Unknown diagnostic format "$value". Valid: ${DiagnosticFormat.NAMES.join(", ")}');
		return format;
	}

	/**
	 * Whether diagnostics are coloured: `auto` colours them only for a terminal (the haxeon launcher says whether standard error
	 * is one, in HAXEON_STDERR_TERMINAL) and not when NO_COLOR is set or TERM is dumb.
	 */
	static function colorDiagnostics(mode:String):Bool {
		if (mode != "auto")
			return mode == "always";
		var noColor = Environment.variable("NO_COLOR");
		return (noColor == null || noColor == "") && Environment.variable("TERM") != "dumb"
			&& Environment.variable("HAXEON_STDERR_TERMINAL") == "1";
	}

	static function nonNegativeInteger(value:String, option:String):Int {
		var parsed = NumberText.parseIntPrefix(value);
		if (parsed == null || parsed < 0 || '$parsed' != value.trim())
			throw new UsageError('Option "$option" takes a whole number of at least 0');
		return parsed;
	}
}
