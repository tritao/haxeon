package cli.dev;

import build.AotCompiler;
import build.AotCompiler.SourcesDigest;
import build.HashLinkPath;
import build.Sdk;
import build.execution.CompilerClient;
import build.execution.Directories;
import compiler.core.InternalError;
import haxe.io.Path;
import sys.FileSystem;
import sys.io.File;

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

	/** Minimal stdlib seed program compiled into the stdlib unit cache. */
	public static final SEED_SOURCE = [
		"import haxe.Json;",
		"import haxe.ds.ObjectMap;",
		"import haxe.io.Bytes;",
		"import haxe.io.Path;",
		"",
		"class StdlibSeed {",
		"\tpublic static function main():Void {",
		"\t\tvar text = StringTools.trim(\"  haxeon  \");",
		"\t\tvar buf = new StringBuf();",
		"\t\tbuf.add(text);",
		"\t\tvar bytes = Bytes.ofString(buf.toString());",
		"\t\tvar sm = new Map<String, Int>();",
		"\t\tsm.set(text, bytes.length);",
		"\t\tvar im = new Map<Int, String>();",
		"\t\tim.set(1, text);",
		"\t\tvar om = new ObjectMap<Dynamic, Int>();",
		"\t\tom.set(bytes, 1);",
		"\t\tvar parsed:Dynamic = Json.parse(Json.stringify({a: sm.get(text), b: im.get(1)}));",
		"\t\tvar date = Date.now();",
		"\t\tvar value = Math.floor(Math.sqrt(Std.parseFloat(\"16\")));",
		"\t\tvar cls = Type.getClassName(StdlibSeed);",
		"\t\tvar hasField = Reflect.hasField(parsed, \"a\");",
		"\t\tvar re = new EReg(\"^[a-z]+$\", \"i\");",
		"\t\tvar matched = re.match(text);",
		"\t\tvar joined = Path.join([\"a\", \"b\"]);",
		"\t\t#if sys",
		"\t\tvar cwd = Sys.getCwd();",
		"\t\tvar exists = sys.FileSystem.exists(cwd);",
		"\t\tif (false)",
		"\t\t\tsys.io.File.getContent(joined);",
		"\t\tif (parsed == null && date == null && value < 0 && cls == \"\" && !hasField && !matched && !exists)",
		"\t\t\tSys.println(\"\");",
		"\t\t#else",
		"\t\tif (parsed == null && date == null && value < 0 && cls == \"\" && !hasField && !matched && joined == \"\")",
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
				var name = normalizeTarget(StringTools.trim(part));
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
				var mode = StringTools.trim(part);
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
			if (StringTools.startsWith(argument, "--output="))
				output = absolute(argument.substr("--output=".length));
			else if (StringTools.startsWith(argument, "--target="))
				addTargets(argument.substr("--target=".length));
			else if (StringTools.startsWith(argument, "--targets="))
				addTargets(argument.substr("--targets=".length));
			else if (argument == "--all-targets") {
				for (item in ALL_TARGETS)
					if (targets.indexOf(item) < 0)
						targets.push(item);
			} else if (StringTools.startsWith(argument, "--build-mode="))
				addBuildModes(argument.substr("--build-mode=".length));
			else if (StringTools.startsWith(argument, "--build-modes="))
				addBuildModes(argument.substr("--build-modes=".length));
			else
				throw new InternalError('Usage: haxeon dev build-stdlib-cache [--output=DIR] [--target=TARGET[,...]] [--all-targets] [--build-mode=MODE[,...]] (unexpected "$argument")');
		if (output == "")
			throw new InternalError("--output takes a directory");
		if (targets.length == 0)
			targets.push("hl");
		if (buildModes.length == 0)
			buildModes.push("release");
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
		return Path.join([workDir, 'seed-$target-$buildMode$suffix']);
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
			"--base-cache=off",
			"--unit-cache=" + unitCacheDir,
			"--output=" + seedOutputPath(workDir, target, buildMode),
			seedSource
		];
	}

	public static function run(arguments:Array<String>, home:String):Int {
		home = Path.normalize(home);
		var sdk = Sdk.ofCheckout(home),
			options = parseArguments(arguments, Sdk.unitCache(sdk));

		var vm = HashLinkPath.executable(sdk);
		if (!FileSystem.exists(vm))
			throw new InternalError('Missing $vm: build the native runtime first (haxeon dev native)');

		var stdlib = Sdk.stdlib(sdk),
			compilerSource = Sys.getEnv("HAXEON_COMPILER_SOURCE"),
			compilerSourcePath = compilerSource == null
				|| compilerSource == "" ? AotCompiler.sources(sdk) : compilerSource,
			sources = new SourcesDigest(sdk, compilerSourcePath, null),
			nonce = StringTools.hex(Std.random(0x3fffffff), 8).toLowerCase() + "-"
				+ StringTools.hex(Std.random(0x3fffffff), 8).toLowerCase(),
			workDir = Path.join([home, "out", ".stdlib-store-seed-" + nonce]),
			seedSource = Path.join([workDir, "StdlibSeed.hx"]),
			stagingOutput = options.output + ".tmp-" + nonce,
			startedAt = Sys.time();

		try {
			Directories.ensure(workDir);
			File.saveContent(seedSource, SEED_SOURCE);
			Directories.ensure(Path.directory(options.output));
			removeTree(stagingOutput);
			Directories.ensure(stagingOutput);
			for (target in options.targets) {
				for (buildMode in options.buildModes) {
					var pairStartedAt = Sys.time();
					// Stage each (target, buildMode) pair into its own unit cache directory before merging into
					// `stagingOutput` so per-unit cache pruning (DEFAULT_MAX_ENTRIES_PER_UNIT) never evicts earlier pairs.
					var pairUnitCache = Path.join([workDir, 'unit-cache-$target-$buildMode']);
					removeTree(pairUnitCache);
					Directories.ensure(pairUnitCache);
					var compileArgs = seedCompileArguments(target, buildMode, workDir, stdlib, pairUnitCache,
						seedSource);
					var status = CompilerClient.runOneShotServer(vm, sources, compileArgs, workDir,
						() -> CompilerClient.runOneShot(vm, sources, compileArgs, workDir,
						CompilerClient.runtimeLibraryEnvironment(sdk), () -> 1),
						null, true);
					if (status != 0) {
						removeTree(stagingOutput);
						removeTree(workDir);
						return status;
					}
					mergeUnitCache(pairUnitCache, stagingOutput);
					removeTree(pairUnitCache);
					var elapsedMs = Math.round((Sys.time() - pairStartedAt) * 1000);
					Sys.println('  seeded $target ($buildMode) in ${elapsedMs} ms');
				}
			}
			removeTree(options.output);
			FileSystem.rename(stagingOutput, options.output);
			removeTree(workDir);
			var totalMs = Math.round((Sys.time() - startedAt) * 1000);
			Sys.println('Built stdlib unit cache in ${options.output} (targets=${options.targets.join(",")}, build-modes=${options.buildModes.join(",")}, ${totalMs} ms)');
			return 0;
		} catch (error:Dynamic) {
			removeTree(stagingOutput);
			removeTree(workDir);
			throw error;
		}
	}

	static function mergeUnitCache(sourceRoot:String, destinationRoot:String):Void {
		if (!FileSystem.exists(sourceRoot) || !FileSystem.isDirectory(sourceRoot))
			return;
		for (unitDir in FileSystem.readDirectory(sourceRoot)) {
			var srcUnit = Path.join([sourceRoot, unitDir]);
			if (!FileSystem.isDirectory(srcUnit))
				continue;
			var dstUnit = Path.join([destinationRoot, unitDir]);
			Directories.ensure(dstUnit);
			for (entry in FileSystem.readDirectory(srcUnit)) {
				var srcFile = Path.join([srcUnit, entry]);
				if (FileSystem.isDirectory(srcFile))
					continue;
				File.copy(srcFile, Path.join([dstUnit, entry]));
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
		return Path.normalize(Path.isAbsolute(path) ? path : Path.join([Sys.getCwd(), path]));

	static function removeTree(path:String):Void {
		try {
			if (!FileSystem.exists(path))
				return;
			if (FileSystem.isDirectory(path)) {
				for (entry in FileSystem.readDirectory(path))
					removeTree(Path.join([path, entry]));
				FileSystem.deleteDirectory(path);
			} else
				FileSystem.deleteFile(path);
		} catch (_:Dynamic) {}
	}
}
