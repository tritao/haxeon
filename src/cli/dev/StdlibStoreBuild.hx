package cli.dev;

import platform.HostFiles;
import std.process.Environment;
import std.time.Clock;
import build.AotCompiler;
import build.AotCompiler.SourcesDigest;
import build.HashLinkPath;
import build.execution.CompilerClient;
import compiler.core.InternalError;
import compiler.core.Paths;
import std.fs.Files;
import std.fs.FileTree;
import project.Sdk;
import runtime.SystemRandom;
import std.text.Format;

/** Parsed options for `haxeon dev build-stdlib-cache`. */
typedef StdlibStoreBuildOptions = {
	final output:String;
	final targets:Array<String>;
	final buildModes:Array<String>;
}

/**
 * `haxeon dev build-stdlib-cache [--output=<dir>] [--target=TARGET[,...]] [--all-targets] [--build-mode=MODE[,...]]`:
 * prebuilds a read-only stdlib compilation unit cache (defaulting to `<sdk>/unit-cache`, containing `stdlib/*.hxcu`) by
 * compiling a minimal stdlib seed program with the SDK's compiler for each requested `(target, build-mode)` pair. Cold
 * project builds using this SDK auto-detect `<sdk>/unit-cache` via `CompilationUnitCache.defaultReadOnlyRoots` and restore
 * unchanged stdlib modules from it.
 */
class StdlibStoreBuild {
	/** All backend targets supported for stdlib unit cache prebuilding. */
	public static final ALL_TARGETS = ["hl", "hlc", "wasm32", "wasm-gc"];

	/** All build modes supported for stdlib unit cache prebuilding. */
	public static final ALL_BUILD_MODES = ["development", "release"];

	/**
	 * Minimal stdlib seed program compiled into the stdlib unit cache: what a new project reaches, which has Haxe 4's
	 * modules off (ADR 0047).
	 */
	public static final SEED_SOURCE = [
		"import std.bytes.Bytes;",
		"import std.fs.Path;",
		"import std.json.Json;",
		"import std.regex.Regex;",
		"",
		"class StdlibSeed {",
		"\tpublic static function main():Void {",
		"\t\tvar text = \"  haxeon  \".trim();",
		"\t\tvar bytes = Bytes.ofString(text);",
		"\t\tvar sm = new Map<String, Int>();",
		"\t\tsm.set(text, bytes.length);",
		"\t\tvar im = new Map<Int, String>();",
		"\t\tim.set(1, text);",
		"\t\tvar parsed = Json.parse('{\"a\": ${sm.get(text)}, \"b\": \"${im.get(1)}\"}').isOk();",
		"\t\tvar year = std.time.DateTime.now().year();",
		"\t\tvar value = Math.floor(Math.sqrt(Float.parse(\"16\").unwrap()));",
		"\t\tvar type:std.Class<StdlibSeed> = StdlibSeed;",
		"\t\tvar cls = type.name;",
		"\t\tvar matched = Regex.compile(\"(?i)^[a-z]+$\").unwrap().isMatch(text);",
		"\t\tvar joined = Path.of(\"a\").join(\"b\").toString();",
		"\t\t#if sys",
		"\t\tvar exists = std.fs.Files.metadata(joined).isOk();",
		"\t\tif (!parsed && year < 0 && value < 0 && cls == \"\" && !matched && !exists)",
		"\t\t\tprintln(\"\");",
		"\t\t#else",
		"\t\tif (!parsed && year < 0 && value < 0 && cls == \"\" && !matched && joined == \"\")",
		"\t\t\ttrace(\"\");",
		"\t\t#end",
		"\t}",
		"}",
		""
	].join("\n");

	public static function parseArguments(arguments:Array<String>, defaultOutput:String):StdlibStoreBuildOptions {
		var output = defaultOutput,
			targets:Array<String> = [],
			buildModes:Array<String> = [];
		function addTargets(raw:String):Void {
			var parts = raw.split(",");
			var added = false;
			for (part in parts) {
				var name = normalizeTarget(part.trim());
				if (name == null)
					throw new InternalError('Unsupported --target "$part" (expected one of: ${ALL_TARGETS.join(", ")})');
				if (targets.indexOf(name) < 0)
					targets.push(name);
				added = true;
			}
			if (!added)
				throw new InternalError("--target takes a target name");
		}
		function addBuildModes(raw:String):Void {
			var parts = raw.split(",");
			var added = false;
			for (part in parts) {
				var mode = part.trim();
				if (mode == "all") {
					for (item in ALL_BUILD_MODES)
						if (buildModes.indexOf(item) < 0)
							buildModes.push(item);
					added = true;
				} else if (mode == "release" || mode == "development") {
					if (buildModes.indexOf(mode) < 0)
						buildModes.push(mode);
					added = true;
				} else
					throw new InternalError('--build-mode takes release, development, or all, not "$part"');
			}
			if (!added)
				throw new InternalError("--build-mode takes a build mode");
		}
		for (argument in arguments)
			if (argument.startsWith("--output="))
				output = absolute(argument.removePrefix("--output="));
			else if (argument.startsWith("--target="))
				addTargets(argument.removePrefix("--target="));
			else if (argument.startsWith("--targets="))
				addTargets(argument.removePrefix("--targets="));
			else if (argument == "--all-targets") {
				for (item in ALL_TARGETS)
					if (targets.indexOf(item) < 0)
						targets.push(item);
			} else if (argument.startsWith("--build-mode="))
				addBuildModes(argument.removePrefix("--build-mode="));
			else if (argument.startsWith("--build-modes="))
				addBuildModes(argument.removePrefix("--build-modes="));
			else
				throw new InternalError('Usage: haxeon dev build-stdlib-cache [--output=DIR] [--target=TARGET[,...]] [--all-targets] [--build-mode=MODE[,...]] (unexpected "$argument")');
		if (output == "")
			throw new InternalError("--output takes a directory");
		if (targets.length == 0)
			targets.push("hl");
		// Both: a build is a development one unless it asks for `--release`, and a unit serves one mode.
		if (buildModes.length == 0)
			buildModes = ALL_BUILD_MODES.copy();
		return {output: output, targets: targets, buildModes: buildModes};
	}

	/** Output file path for compiling `StdlibSeed` for `target` and `buildMode` inside `workDir`. */
	public static function seedOutputPath(workDir:String, target:String, buildMode:String):String {
		var suffix = switch target {
			case "hl": ".hl";
			case "hlc": "";
			case "wasm32" | "wasm-gc": ".wasm";
			default: ".out";
		};
		return Paths.join([workDir, 'seed-$target-$buildMode$suffix']);
	}

	/** Compiler arguments for compiling `StdlibSeed` into `unitCacheDir` for one `(target, buildMode)` pair. */
	public static function seedCompileArguments(target:String, buildMode:String, workDir:String, stdlib:String,
			unitCacheDir:String, seedSource:String):Array<String> {
		return [
			"--target=" + target,
			"--build-mode=" + buildMode,
			"--entry=StdlibSeed",
			"--root=" + workDir,
			"--stdlib=" + stdlib,
			"--session=fresh",
			"--build-cache=off",
			"--unit-cache=" + unitCacheDir,
			"--output=" + seedOutputPath(workDir, target, buildMode),
			seedSource
		];
	}

	public static function run(arguments:Array<String>, home:String):Int {
		home = Paths.normalize(home);
		var sdk = Sdk.ofCheckout(home),
			options = parseArguments(arguments, Sdk.unitCache(sdk));

		var vm = HashLinkPath.executable(sdk);
		if (!HostFiles.exists(vm))
			throw new InternalError('Missing $vm: build the native runtime first (haxeon dev native)');

		var stdlib = Sdk.stdlib(sdk),
			compilerSource = Environment.variable("HAXEON_COMPILER_SOURCE"),
			compilerSourcePath = (compilerSource == null
				|| compilerSource == "") ? AotCompiler.sources(sdk) : compilerSource,
			sources = new SourcesDigest(sdk, compilerSourcePath, null),
			nonce = Format.hex(SystemRandom.next(0x3fffffff), 8) + "-"
				+ Format.hex(SystemRandom.next(0x3fffffff), 8),
			workDir = Paths.join([home, "out", ".stdlib-store-seed-" + nonce]),
			seedSource = Paths.join([workDir, "StdlibSeed.hx"]),
			stagingOutput = options.output + ".tmp-" + nonce,
			startedAt = Clock.unixTime();

		try {
			Files.createDirectory(workDir).unwrap();
			HostFiles.writeText(seedSource, SEED_SOURCE);
			Files.createDirectory(Paths.directory(options.output)).unwrap();
			_ = FileTree.removeAll(stagingOutput);
			Files.createDirectory(stagingOutput).unwrap();
			for (target in options.targets) {
				for (buildMode in options.buildModes) {
					var pairStartedAt = Clock.unixTime();
					// Stage each (target, buildMode) pair into its own unit cache directory before merging into
					// `stagingOutput` so per-unit cache pruning (DEFAULT_MAX_ENTRIES_PER_UNIT) never evicts earlier pairs.
					var pairUnitCache = Paths.join([workDir, 'unit-cache-$target-$buildMode']);
					_ = FileTree.removeAll(pairUnitCache);
					Files.createDirectory(pairUnitCache).unwrap();
					var compileArgs = seedCompileArguments(target, buildMode, workDir, stdlib, pairUnitCache,
						seedSource);
					var status = CompilerClient.runOneShotServer(vm, sources, compileArgs, workDir,
						() -> CompilerClient.runOneShot(vm, sources, compileArgs, workDir,
						CompilerClient.runtimeLibraryEnvironment(sdk), () -> 1),
						null, true);
					if (status != 0) {
						_ = FileTree.removeAll(stagingOutput);
						_ = FileTree.removeAll(workDir);
						return status;
					}
					mergeUnitCache(pairUnitCache, stagingOutput);
					_ = FileTree.removeAll(pairUnitCache);
					var elapsedMs = Math.round((Clock.unixTime() - pairStartedAt) * 1000);
					println('  seeded $target ($buildMode) in ${elapsedMs} ms');
				}
			}
			_ = FileTree.removeAll(options.output);
			HostFiles.rename(stagingOutput, options.output);
			_ = FileTree.removeAll(workDir);
			var totalMs = Math.round((Clock.unixTime() - startedAt) * 1000);
			println('Built stdlib unit cache in ${options.output} (targets=${options.targets.join(",")}, build-modes=${options.buildModes.join(",")}, ${totalMs} ms)');
			return 0;
		} catch (error:Exception) {
			_ = FileTree.removeAll(stagingOutput);
			_ = FileTree.removeAll(workDir);
			throw error;
		}
	}

	static function mergeUnitCache(sourceRoot:String, destinationRoot:String):Void {
		if (!HostFiles.exists(sourceRoot) || !HostFiles.isDirectory(sourceRoot))
			return;
		for (unitDir in HostFiles.readDirectory(sourceRoot)) {
			var srcUnit = Paths.join([sourceRoot, unitDir]);
			if (!HostFiles.isDirectory(srcUnit))
				continue;
			var dstUnit = Paths.join([destinationRoot, unitDir]);
			Files.createDirectory(dstUnit).unwrap();
			for (entry in HostFiles.readDirectory(srcUnit)) {
				var srcFile = Paths.join([srcUnit, entry]);
				if (HostFiles.isDirectory(srcFile))
					continue;
				HostFiles.copy(srcFile, Paths.join([dstUnit, entry]));
			}
		}
	}

	static function normalizeTarget(name:String):Null<String>
		return switch name {
			case "hl" | "hlc" | "wasm32" | "wasm-gc": name;
			case "wasmgc": "wasm-gc";
			default: null;
		};

	static function absolute(path:String):String
		return Paths.normalize(Paths.isAbsolute(path) ? path : Paths.join([Files.workingDirectory().toString(), path]));
}
