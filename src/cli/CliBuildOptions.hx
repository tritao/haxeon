package cli;

import build.Target;
import compiler.core.UsageError;
import compiler.driver.DiagnosticFormat;
import compiler.driver.ReportStyle;
import compiler.driver.Verbosity;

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
		return try Target.parse(value) catch (error:haxe.Exception) throw new UsageError(error.message);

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
		var share = Std.int(count / buildsSideBySide);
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
	 * Logical processors of this machine, or null when they cannot be found out: NUMBER_OF_PROCESSORS on Windows (and wherever
	 * it is set), otherwise `nproc`, or `sysctl` on macOS. Only called when `--jobs` is not given, as it may start a process.
	 */
	static function logicalProcessors():Null<Int>
		return compiler.core.Parallel.logicalProcessors();

	/** A `--build-dir` value, absolute: relative to the directory the command runs in. */
	static function buildDirectoryOption(value:String):String {
		if (value.length == 0)
			throw new UsageError('Option "--build-dir" requires a directory');
		return Cli.resolvePath(value, Sys.getCwd());
	}

	/** A `--compat` / `--no-compat` value: currently only `"haxe"`. */
	static function parseCompatOption(option:String, value:String, enabled:Bool):Bool {
		if (value != "haxe")
			throw new UsageError('Option "$option" takes haxe, not "$value"');
		return enabled;
	}

	/** A `--build-cache` value: `"off"`, `"on"` (for default build cache), or a directory path. */
	static function parseCacheOption(option:String, value:String, allowOn:Bool):Null<String> {
		if (value.length == 0)
			throw new UsageError('Option "$option" requires a directory or "off"');
		if (value == "off")
			return "off";
		if (allowOn && value == "on")
			return null;
		return Cli.resolvePath(value, Sys.getCwd());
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
			selfHosted = Sys.getEnv("HAXEON_SELF_HOSTED") == "1",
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
			else if (StringTools.startsWith(argument, "--compat="))
				compatHaxe = parseCompatOption("--compat", argument.substr("--compat=".length), true);
			else if (argument == "--compat") {
				if (index >= arguments.length)
					throw new UsageError('Option "$argument" requires a value');
				compatHaxe = parseCompatOption(argument, arguments[index++], true);
			} else if (StringTools.startsWith(argument, "--no-compat="))
				compatHaxe = parseCompatOption("--no-compat", argument.substr("--no-compat=".length), false);
			else if (argument == "--no-compat") {
				if (index >= arguments.length)
					throw new UsageError('Option "$argument" requires a value');
				compatHaxe = parseCompatOption(argument, arguments[index++], false);
			} else if (StringTools.startsWith(argument, "--build-cache="))
				buildCache = parseCacheOption("--build-cache", argument.substr("--build-cache=".length), true);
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
			else if (StringTools.startsWith(argument, "--profile=")) {
				profileSources = ProfileCapture.parseSources(argument.substr("--profile=".length));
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
			} else if (StringTools.startsWith(argument, "--warning="))
				warnings.push(parseWarningRule(argument.substr("--warning=".length)));
			else if (argument == "-v" || argument == "--verbosity") {
				if (index >= arguments.length)
					throw new UsageError('Option "$argument" requires a value');
				verbosity = parseVerbosity(arguments[index++]);
			} else if (StringTools.startsWith(argument, "--verbosity="))
				verbosity = parseVerbosity(argument.substr("--verbosity=".length));
			else if (argument == "--color" || argument == "--diagnostic-format") {
				if (index >= arguments.length)
					throw new UsageError('Option "$argument" requires a value');
				if (argument == "--color")
					color = parseColor(arguments[index++]);
				else
					diagnosticFormat = parseDiagnosticFormat(arguments[index++]);
			} else if (StringTools.startsWith(argument, "--color="))
				color = parseColor(argument.substr("--color=".length));
			else if (StringTools.startsWith(argument, "--diagnostic-format="))
				diagnosticFormat = parseDiagnosticFormat(argument.substr("--diagnostic-format=".length));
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
						debugPort = Std.parseInt(value);
						if (!~/^[0-9]+$/.match(value) || debugPort == null || debugPort < 1 || debugPort > 65535)
							throw new UsageError('Option "--debug-port" requires a port from 1 to 65535');
					case "--compiler-profile-port":
						compilerProfilePort = Std.parseInt(value);
						if (!~/^[0-9]+$/.match(value) || compilerProfilePort == null || compilerProfilePort < 1
							|| compilerProfilePort > 65535)
							throw new UsageError('Option "--compiler-profile-port" requires a port from 1 to 65535');
					case "--diagnostics-port":
						diagnosticsPort = Std.parseInt(value);
						if (!~/^[0-9]+$/.match(value) || diagnosticsPort == null || diagnosticsPort < 1
							|| diagnosticsPort > 65535)
							throw new UsageError('Option "--diagnostics-port" requires a port from 1 to 65535');
					case "--launch-plan":
						if (value.length == 0)
							throw new UsageError('Option "--launch-plan" requires a file path');
						launchPlan = value;
					case "--gradle-inputs":
						gradleInputs = Cli.resolvePath(value, Sys.getCwd());
					case "--jobs" | "-j":
						var parsedJobs = Std.parseInt(value);
						if (parsedJobs == null || parsedJobs < 1)
							throw new UsageError('Option "--jobs" requires a positive integer');
						jobs = parsedJobs;
					case _:
				}
			} else if (StringTools.startsWith(argument, "--project=")) {
				projectPath = argument.substr("--project=".length);
				projectGiven = true;
			} else if (StringTools.startsWith(argument, "--target="))
				target = argument.substr("--target=".length);
			else if (StringTools.startsWith(argument, "--build-mode=")) {
				buildMode = argument.substr("--build-mode=".length);
				buildModeExplicit = true;
			} else if (StringTools.startsWith(argument, "--output="))
				output = argument.substr("--output=".length);
			else if (StringTools.startsWith(argument, "--build-dir="))
				buildDirectory = buildDirectoryOption(argument.substr("--build-dir=".length));
			else if (StringTools.startsWith(argument, "--device="))
				device = argument.substr("--device=".length);
			else if (StringTools.startsWith(argument, "--jobs=")) {
				var parsedJobs = Std.parseInt(argument.substr("--jobs=".length));
				if (parsedJobs == null || parsedJobs < 1)
					throw new UsageError('Option "--jobs" requires a positive integer');
				jobs = parsedJobs;
			} else if (StringTools.startsWith(argument, "--define="))
				defines.push(argument.substr("--define=".length));
			else if (StringTools.startsWith(argument, "--profile-start=")) {
				profile = true;
				profileStart = ProfileCapture.parseStart(argument.substr("--profile-start=".length));
			} else if (StringTools.startsWith(argument, "--profile-duration=")) {
				profile = true;
				profileDuration = nonNegativeInteger(argument.substr("--profile-duration=".length),
					"--profile-duration");
			} else if (StringTools.startsWith(argument, "--profile-max-size=")) {
				profile = true;
				profileMaxSize = nonNegativeInteger(argument.substr("--profile-max-size=".length),
					"--profile-max-size");
			} else if (StringTools.startsWith(argument, "--profile-window=")) {
				profile = true;
				profileWindow = ProfileCapture.parseWindow(argument.substr("--profile-window=".length));
			} else if (StringTools.startsWith(argument, "--profile-min-call=")) {
				profile = true;
				profileMinCall = ProfileCapture.parseMinCall(argument.substr("--profile-min-call=".length));
			} else if (StringTools.startsWith(argument, "--profile-output=")) {
				profileOutput = argument.substr("--profile-output=".length);
				profile = true;
			} else
				throw new UsageError('Unknown build option "$argument". See \'haxeon build --help\'.');
		}
		if (projectPath.length == 0)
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
			runtimeArguments:Array<String>, ?compatHaxe:Null<Bool>):BuildOptions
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
			selfHosted: Sys.getEnv("HAXEON_SELF_HOSTED") == "1",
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
		var rule = compiler.WarningRule.parse(value.indexOf("=") < 0 ? compiler.WarningRule.ALL + "=" + value : value);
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
		var noColor = Sys.getEnv("NO_COLOR");
		return (noColor == null || noColor == "") && Sys.getEnv("TERM") != "dumb"
			&& Sys.getEnv("HAXEON_STDERR_TERMINAL") == "1";
	}

	static function nonNegativeInteger(value:String, option:String):Int {
		var parsed = Std.parseInt(value);
		if (parsed == null || parsed < 0 || Std.string(parsed) != StringTools.trim(value))
			throw new UsageError('Option "$option" takes a whole number of at least 0');
		return parsed;
	}
}
