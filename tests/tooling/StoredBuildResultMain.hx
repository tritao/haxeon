import build.execution.CompilerClient;
import compiler.driver.CompilerArguments;
import compiler.driver.CompilerDriver;
import compiler.driver.CompilerSession;
import haxe.io.Path;
import sys.FileSystem;
import sys.io.File;
import cli.dev.ReleasePackage;
import cli.dev.StdlibStoreBuild;

/**
 * A one-shot build with a query store keeps its result (`BuildResults`, ADR 0025 F3 d): the same build in a later process is
 * answered from it, with the warnings the build gave and the files it wrote left as they are, and is built again when one of
 * its output files, a source or the output it writes to is another. The store keeps the last build's result only.
 */
class StoredBuildResultMain {
	static final MAIN = "class Main { public static function main():Int { var unused = 0; "
		+ "return Lib.value(); } }";

	static function main():Void {
		var root = FileSystem.fullPath(".") + "/out/stored-build-result-" + Std.random(0x3fffffff);
		FileSystem.createDirectory(root);
		File.saveContent(root + "/Main.hx", MAIN);
		File.saveContent(root + "/Lib.hx", "class Lib { public static function value():Int return 1; }");

		var cold = build(root, "main.hl");
		expect(!cold.answered, "the first build is built");
		expect(cold.warnings != "", "the first build warns");
		var built = File.getBytes(root + "/main.hl");

		var again = build(root, "main.hl");
		expect(again.answered, "the same build in a new session is answered by the store");
		expect(again.warnings == cold.warnings, "the stored result warns as the build did:\n" + again.warnings);
		expect(File.getBytes(root + "/main.hl").compare(built) == 0, "the stored result leaves the output as it was");

		// The store keeps the last build's result: one to another output takes its place.
		expect(!build(root, "other.hl").answered, "a build to another output is built");
		expect(!build(root, "main.hl").answered, "the build of the first output is built again after another output's");
		expect(build(root, "main.hl").answered, "the build after it is answered");

		File.saveContent(root + "/main.hl.functions", "edited");
		expect(!build(root, "main.hl").answered, "a build whose output was edited is built");
		expect(build(root, "main.hl").answered, "the build after it is answered");

		File.saveContent(root + "/Lib.hx", "class Lib { public static function value():Int return 2; }");
		var edited = build(root, "main.hl");
		expect(!edited.answered, "a build whose source was edited is built");
		expect(Sys.command(Sys.getEnv("HAXEON_SDK") + "/bin/hl", [root + "/main.hl"]) == 2, "the edited build runs");
		expect(build(root, "main.hl").answered, "the build after the edit is answered");
		expect(!build(root, "main.hl", ["--session=fresh"]).answered,
			"a fresh-session build is not answered from the store");
		testLayeredBaseStore(root);
		testWithQueryStoreAutoDetection(root);
		testStdlibStoreBuildSeeding(root);
		testReleasePackageStdlibCache();
		Sys.println("PASS: a query store answers an unchanged one-shot build, and builds again once an input or output changed");
	}

	/**
	 * A new project seeded from a read-only `--base-cache` (ADR 0025 / ADR 0005) restores
	 * unchanged shared/stdlib modules from the base cache, writes byte-identical output to a cold build, and saves a
	 * self-contained project cache.
	 */
	static function testLayeredBaseStore(root:String):Void {
		var appRoot = root + "/app";
		FileSystem.createDirectory(appRoot);
		File.saveContent(appRoot + "/App.hx",
			"class App { public static function main():Int { var m = new Map<String, Int>(); m.set(\"k\", Lib.value()); return (m.get(\"k\") ?? 0) + 1; } }");
		function runApp(output:String, extra:Array<String>):Array<String> {
			var args = [
				"--target=hl",
				"--entry=App",
				"--root=" + appRoot,
				"--root=" + root,
				"--root=stdlib",
				"--verbosity=diagnostic",
				"--output=" + appRoot + "/" + output
			];
			for (arg in extra)
				args.push(arg);
			args.push(appRoot + "/App.hx");
			args.push(root + "/Lib.hx");
			var request = CompilerArguments.parse(args), lines:Array<String> = [], session = new CompilerSession();
			CompilerDriver.compileOnce(request, line -> lines.push(line), session, _ -> {});
			session.saveOneShotQueryStore(request);
			return lines;
		}
		runApp("cold.hl", ["--build-cache=off"]);
		var coldBytes = File.getBytes(appRoot + "/cold.hl");
		var layeredLines = runApp("layered.hl", [
			"--base-cache=" + root + "/store",
			"--build-cache=" + appRoot + "/app-store"
		]);
		var joined = layeredLines.join("\n");
		expect(joined.indexOf("stored modules restored:") >= 0 && joined.indexOf("stored modules restored: 0 of") < 0,
			"layered build restores shared/stdlib modules from --base-cache:\n" + joined);
		expect(File.getBytes(appRoot + "/layered.hl").compare(coldBytes) == 0,
			"layered build output is byte-identical to a cold build");
		expect(Sys.command(Sys.getEnv("HAXEON_SDK") + "/bin/hl", [appRoot + "/layered.hl"]) == 3,
			"layered build runs with expected exit code");
		var selfContained = runApp("layered.hl", ["--build-cache=" + appRoot + "/app-store"]);
		expect([for (line in selfContained) if (StringTools.endsWith(line, "(stored result)")) line].length > 0,
			"project cache written after seeding from --base-cache is self-contained");
	}

	/**
	 * `CompilerClient.withQueryStore` resolves the build cache and read-only base cache with precedence:
	 * - build cache: explicit `--build-cache=` > `HAXEON_BUILD_CACHE` > `HAXEON_QUERY_STORE` > `<buildRoot>/.haxeon/queries`
	 * - base cache: explicit `--base-cache=` > `HAXEON_BASE_CACHE` > `HAXEON_QUERY_STORE_BASE` > `<home>/build-cache`
	 */
	static function testWithQueryStoreAutoDetection(root:String):Void {
		var buildRoot = Path.join([root, "client-build"]),
			sdkWithCache = Path.join([root, "sdk-with-cache"]),
			sdkBuildCache = Path.join([sdkWithCache, "build-cache"]),
			sdkWithLegacyOnly = Path.join([root, "sdk-with-queries"]),
			sdkLegacyQueries = Path.join([sdkWithLegacyOnly, "queries"]),
			sdkWithoutCache = Path.join([root, "sdk-without-cache"]),
			previousBuildCache = Sys.getEnv("HAXEON_BUILD_CACHE"),
			previousQueryStore = Sys.getEnv("HAXEON_QUERY_STORE"),
			previousBaseCache = Sys.getEnv("HAXEON_BASE_CACHE"),
			previousQueryStoreBase = Sys.getEnv("HAXEON_QUERY_STORE_BASE");
		FileSystem.createDirectory(sdkWithCache);
		FileSystem.createDirectory(sdkBuildCache);
		FileSystem.createDirectory(sdkWithLegacyOnly);
		FileSystem.createDirectory(sdkLegacyQueries);
		FileSystem.createDirectory(sdkWithoutCache);
		function cacheFlags(args:Array<String>):Array<String>
			return [for (arg in args) if (StringTools.startsWith(arg, "--build-cache=")) arg];
		function baseFlags(args:Array<String>):Array<String>
			return [for (arg in args) if (StringTools.startsWith(arg, "--base-cache=")) arg];
		function clearEnv():Void {
			Sys.putEnv("HAXEON_BUILD_CACHE", "");
			Sys.putEnv("HAXEON_QUERY_STORE", "");
			Sys.putEnv("HAXEON_BASE_CACHE", "");
			Sys.putEnv("HAXEON_QUERY_STORE_BASE", "");
		}
		function restoreEnv():Void {
			Sys.putEnv("HAXEON_BUILD_CACHE", previousBuildCache ?? "");
			Sys.putEnv("HAXEON_QUERY_STORE", previousQueryStore ?? "");
			Sys.putEnv("HAXEON_BASE_CACHE", previousBaseCache ?? "");
			Sys.putEnv("HAXEON_QUERY_STORE_BASE", previousQueryStoreBase ?? "");
		}
		try {
			clearEnv();
			// Default build cache path + <home>/build-cache auto-detection.
			var defaultResult = CompilerClient.withQueryStore(["--target=hl"], buildRoot, sdkWithCache);
			var defaultCache = cacheFlags(defaultResult);
			expect(defaultCache.length == 1 && defaultCache[0] == "--build-cache=" + Path.join([
				buildRoot,
				".haxeon",
				"queries"
			]),
				"defaults to <buildRoot>/.haxeon/queries: " + defaultCache.join(", "));
			var autoDetected = baseFlags(defaultResult);
			expect(autoDetected.length == 1 && autoDetected[0] == "--base-cache=" + sdkBuildCache,
				"auto-detects <home>/build-cache: " + autoDetected.join(", "));

			// Does not fall back to retired <home>/queries when <home>/build-cache is absent.
			var legacyIgnored = baseFlags(CompilerClient.withQueryStore(["--target=hl"], buildRoot,
				sdkWithLegacyOnly));
			expect(legacyIgnored.length == 0,
				"ignores retired <home>/queries when <home>/build-cache is absent: " + legacyIgnored.join(", "));

			var missingSdk = baseFlags(CompilerClient.withQueryStore(["--target=hl"], buildRoot, sdkWithoutCache));
			expect(missingSdk.length == 0,
				"does not add --base-cache when <home>/build-cache does not exist: " + missingSdk.join(", "));

			// Build cache env vars: HAXEON_BUILD_CACHE > HAXEON_QUERY_STORE.
			Sys.putEnv("HAXEON_QUERY_STORE", "/legacy/env/cache");
			var fromLegacyStoreEnv = cacheFlags(CompilerClient.withQueryStore(["--target=hl"], buildRoot,
				sdkWithoutCache));
			expect(fromLegacyStoreEnv.length == 1 && fromLegacyStoreEnv[0] == "--build-cache=/legacy/env/cache",
				"HAXEON_QUERY_STORE sets build cache when HAXEON_BUILD_CACHE is unset: "
				+ fromLegacyStoreEnv.join(", "));

			Sys.putEnv("HAXEON_BUILD_CACHE", "/primary/env/cache");
			var fromPrimaryStoreEnv = cacheFlags(CompilerClient.withQueryStore(["--target=hl"], buildRoot,
				sdkWithoutCache));
			expect(fromPrimaryStoreEnv.length == 1 && fromPrimaryStoreEnv[0] == "--build-cache=/primary/env/cache",
				"HAXEON_BUILD_CACHE takes precedence over HAXEON_QUERY_STORE: " + fromPrimaryStoreEnv.join(", "));

			var explicitCache = cacheFlags(CompilerClient.withQueryStore([
				"--target=hl",
				"--build-cache=off"
			], buildRoot, sdkWithoutCache));
			expect(explicitCache.length == 1 && explicitCache[0] == "--build-cache=off",
				"explicit --build-cache=off takes precedence over env: " + explicitCache.join(", "));

			// Base cache env vars: HAXEON_BASE_CACHE > HAXEON_QUERY_STORE_BASE > SDK dir.
			Sys.putEnv("HAXEON_QUERY_STORE_BASE", "/legacy/env/base");
			var fromLegacyBaseEnv = baseFlags(CompilerClient.withQueryStore(["--target=hl"], buildRoot, sdkWithCache));
			expect(fromLegacyBaseEnv.length == 1 && fromLegacyBaseEnv[0] == "--base-cache=/legacy/env/base",
				"HAXEON_QUERY_STORE_BASE takes precedence over SDK dir: " + fromLegacyBaseEnv.join(", "));

			Sys.putEnv("HAXEON_BASE_CACHE", "/primary/env/base");
			var fromPrimaryBaseEnv = baseFlags(CompilerClient.withQueryStore(["--target=hl"], buildRoot, sdkWithCache));
			expect(fromPrimaryBaseEnv.length == 1 && fromPrimaryBaseEnv[0] == "--base-cache=/primary/env/base",
				"HAXEON_BASE_CACHE takes precedence over HAXEON_QUERY_STORE_BASE and SDK dir: "
				+ fromPrimaryBaseEnv.join(", "));

			var explicitBase = baseFlags(CompilerClient.withQueryStore([
				"--target=hl",
				"--base-cache=/explicit/base"
			], buildRoot, sdkWithCache));
			expect(explicitBase.length == 1 && explicitBase[0] == "--base-cache=/explicit/base",
				"explicit --base-cache= takes precedence over env and SDK dir: " + explicitBase.join(", "));

			var explicitBaseOff = baseFlags(CompilerClient.withQueryStore([
				"--target=hl",
				"--base-cache=off"
			], buildRoot, sdkWithCache));
			expect(explicitBaseOff.length == 1 && explicitBaseOff[0] == "--base-cache=off",
				"explicit --base-cache=off is preserved: " + explicitBaseOff.join(", "));

			// CompilerArguments.parse accepts --build-cache and --base-cache, and rejects retired --query-store* flags.
			var parsedPrimary = CompilerArguments.parse([
				"--target=hl", "--entry=Main", "--root=" + root,
				"--build-cache=" + root + "/c1", "--base-cache=" + root + "/b1",
				root + "/Main.hx"
			]);
			expect(parsedPrimary.queryStore.match(ReadWrite(_)) && parsedPrimary.queryStoreBase == root + "/b1",
				"CompilerArguments.parse accepts --build-cache and --base-cache");
			var parsedPrimaryOff = CompilerArguments.parse([
				"--target=hl", "--entry=Main", "--root=" + root,
				"--build-cache=off", "--base-cache=off",
				root + "/Main.hx"
			]);
			expect(parsedPrimaryOff.queryStore.match(Off) && parsedPrimaryOff.queryStoreBase == null,
				"CompilerArguments.parse accepts --build-cache=off and --base-cache=off");
			for (retired in ["--query-store=" + root + "/c2", "--query-store-read=" + root + "/c2",
				"--query-store-base=" + root + "/b2"]) {
				var rejected = false;
				try {
					CompilerArguments.parse(["--target=hl", "--entry=Main", "--root=" + root, retired,
						root + "/Main.hx"]);
				} catch (_:compiler.core.UsageError) {
					rejected = true;
				}
				expect(rejected, 'CompilerArguments.parse rejects retired flag $retired');
			}
		} catch (error:Dynamic) {
			restoreEnv();
			throw error;
		}
		restoreEnv();
	}

	/**
	 * A shared stdlib unit cache built with `StdlibStoreBuild` across HL, HLC, Wasm32, and Wasm-GC seeds fresh cold projects
	 * for every target via `<unit-cache>/stdlib/*.hxcu` and produces byte-identical output to cold builds.
	 */
	static function testStdlibStoreBuildSeeding(root:String):Void {
		var defaultOptions = StdlibStoreBuild.parseArguments([], "/sdk/unit-cache");
		expect(defaultOptions.output == "/sdk/unit-cache"
			&& defaultOptions.targets.join(",") == "hl"
			&& defaultOptions.buildModes.join(",") == "release",
			"StdlibStoreBuild defaults to <sdk>/unit-cache, target=hl, build-mode=release");
		var allOptions = StdlibStoreBuild.parseArguments(["--all-targets", "--build-mode=all"], "/sdk/unit-cache");
		expect(allOptions.targets.join(",") == "hl,hlc,wasm32,wasm-gc"
			&& allOptions.buildModes.join(",") == "development,release",
			"StdlibStoreBuild parses --all-targets and --build-mode=all");
		var normalizedOptions = StdlibStoreBuild.parseArguments(["--targets=hl,wasmgc,hl", "--build-mode=development"],
			"/sdk/unit-cache");
		expect(normalizedOptions.targets.join(",") == "hl,wasm-gc"
			&& normalizedOptions.buildModes.join(",") == "development",
			"StdlibStoreBuild normalizes wasmgc and deduplicates targets");

		var seedDir = Path.join([root, "stdlib-seed"]),
			unitCache = Path.join([root, "stdlib-unit-cache"]),
			seedSource = Path.join([seedDir, "StdlibSeed.hx"]),
			coldAppDir = Path.join([root, "cold-seeded-app"]),
			coldAppSource = Path.join([coldAppDir, "ColdApp.hx"]);
		FileSystem.createDirectory(seedDir);
		FileSystem.createDirectory(unitCache);
		FileSystem.createDirectory(coldAppDir);
		File.saveContent(seedSource, StdlibStoreBuild.SEED_SOURCE);
		File.saveContent(coldAppSource,
			"class ColdApp { public static function main():Int { var text = StringTools.trim(\"  ok  \"); "
			+ "var map = new Map<String, Int>(); map.set(text, text.length); return (map.get(text) ?? 0) + 5; } }\n");

		var previousSdk = Sys.getEnv("HAXEON_SDK"),
			previousReadOnly = Sys.getEnv("HAXEON_UNIT_CACHE_READONLY");
		function restoreEnv():Void {
			Sys.putEnv("HAXEON_SDK", previousSdk ?? "");
			Sys.putEnv("HAXEON_UNIT_CACHE_READONLY", previousReadOnly ?? "");
		}
		try {
			Sys.putEnv("HAXEON_SDK", "");
			Sys.putEnv("HAXEON_UNIT_CACHE_READONLY", "");
			for (target in StdlibStoreBuild.ALL_TARGETS) {
				var seedArgs = StdlibStoreBuild.seedCompileArguments(target, "release", seedDir, "stdlib", unitCache,
					seedSource);
				expect(seedArgs.indexOf("--build-cache=off") >= 0
					&& seedArgs.indexOf("--base-cache=off") >= 0
					&& seedArgs.indexOf("--unit-cache=" + unitCache) >= 0,
					'seedCompileArguments for $target disables build/base cache and targets unit-cache: '
					+ seedArgs.join(" "));
				var seedRequest = CompilerArguments.parse(seedArgs);
				var seedSession = new CompilerSession();
				CompilerDriver.compileOnce(seedRequest, _ -> {}, seedSession, _ -> {});
				seedSession.saveUnitCache(seedRequest);
			}
			var stdlibUnitDir = Path.join([unitCache, "stdlib"]);
			expect(FileSystem.exists(stdlibUnitDir) && FileSystem.isDirectory(stdlibUnitDir),
				"multi-target stdlib unit cache writes stdlib/ unit directory");
			var unitFiles = [
				for (entry in FileSystem.readDirectory(stdlibUnitDir))
					if (StringTools.endsWith(entry, ".hxcu")) entry
			];
			expect(unitFiles.length == StdlibStoreBuild.ALL_TARGETS.length,
				'multi-target stdlib unit cache keeps one stdlib .hxcu per target (expected ${StdlibStoreBuild.ALL_TARGETS.length}, got ${unitFiles.length})');

			var relocatedStdlib = FileSystem.fullPath("stdlib");
			function compileColdApp(target:String, output:String, extra:Array<String>):Array<String> {
				var args = [
					"--target=" + target,
					"--build-mode=release",
					"--entry=ColdApp",
					"--root=" + coldAppDir,
					"--stdlib=" + relocatedStdlib,
					"--verbosity=diagnostic",
					"--output=" + output
				];
				for (arg in extra)
					args.push(arg);
				args.push(coldAppSource);
				var request = CompilerArguments.parse(args), lines:Array<String> = [], session = new CompilerSession();
				CompilerDriver.compileOnce(request, line -> lines.push(line), session, _ -> {});
				session.saveOneShotQueryStore(request);
				return lines;
			}

			for (target in StdlibStoreBuild.ALL_TARGETS) {
				var suffix = switch target {
					case "hl": ".hl";
					case "hlc": "";
					default: ".wasm";
				};
				var coldOutput = Path.join([coldAppDir, 'cold-$target$suffix']),
					seededOutput = Path.join([coldAppDir, 'seeded-$target$suffix']);
				var coldLines = compileColdApp(target, coldOutput, [
					"--build-cache=off",
					"--base-cache=off",
					"--unit-cache=off"
				]);
				var coldJoined = coldLines.join("\n");
				expect(coldJoined.indexOf("stored bodies decoded:") < 0
					&& coldJoined.indexOf("stored modules restored:") < 0,
					'cold $target build does not read any cache:\n' + coldJoined);
				var seededLines = compileColdApp(target, seededOutput, [
					"--build-cache=off",
					"--base-cache=off",
					"--unit-cache=" + unitCache
				]);
				var joined = seededLines.join("\n");
				var reusedModules = joined.indexOf("stored modules restored:") >= 0
					&& joined.indexOf("stored modules restored: 0 of") < 0;
				var reusedBodies = joined.indexOf("stored bodies decoded:") >= 0
					&& joined.indexOf("stored bodies decoded: 0 of") < 0;
				expect(reusedModules || reusedBodies,
					'cold $target project seeds from StdlibStoreBuild unit cache:\n' + joined);
				if (target == "hlc") {
					var coldDir = coldOutput + ".c", seededDir = seededOutput + ".c";
					var coldFiles = FileSystem.readDirectory(coldDir),
						seededFiles = FileSystem.readDirectory(seededDir);
					coldFiles.sort(Reflect.compare);
					seededFiles.sort(Reflect.compare);
					expect(coldFiles.join("\n") == seededFiles.join("\n") && coldFiles.length > 0,
						'seeded hlc build emits the same C file set as a cold build');
					for (name in coldFiles)
						expect(File.getBytes(Path.join([seededDir, name]))
							.compare(File.getBytes(Path.join([coldDir, name]))) == 0,
							'seeded hlc build C file $name is byte-identical to a cold build');
				} else {
					expect(File.getBytes(seededOutput).compare(File.getBytes(coldOutput)) == 0,
						'seeded $target build output is byte-identical to a cold build');
					if (target == "hl")
						expect(Sys.command((previousSdk ?? "") + "/bin/hl", [seededOutput]) == 7,
							"seeded hl build runs with expected exit code");
				}
			}
		} catch (error:Dynamic) {
			restoreEnv();
			throw error;
		}
		restoreEnv();
	}

	/**
	 * `ReleasePackage` pre-warms `<release>/unit-cache` by default for all targets and build modes, supports opting out via
	 * `--no-stdlib-cache`, and excludes any checkout-local `build-cache` / `unit-cache` / `queries` from the copied `out/sdk` entries.
	 */
	static function testReleasePackageStdlibCache():Void {
		var home = "/checkout/haxeon";
		var defaults = ReleasePackage.parseArguments([], home);
		expect(defaults.output == Path.join([home, "out", "release"])
			&& defaults.archive
			&& defaults.stdlibCache,
			"ReleasePackage defaults to archiving and building stdlib unit-cache");

		var optOut = ReleasePackage.parseArguments([
			"--output=/tmp/rel",
			"--version=0.4.0-rc.1",
			"--no-archive",
			"--no-stdlib-cache"
		], home);
		expect(optOut.output == "/tmp/rel"
			&& optOut.version == "0.4.0-rc.1"
			&& !optOut.archive
			&& !optOut.stdlibCache,
			"ReleasePackage parses --output, --version, --no-archive, and --no-stdlib-cache");

		var rejected = false;
		try {
			ReleasePackage.parseArguments(["--unknown-flag"], home);
		} catch (_:Dynamic) {
			rejected = true;
		}
		expect(rejected, "ReleasePackage rejects unknown flags");

		expect(!ReleasePackage.shouldCopySdkEntry("haxeon-sdk.toml")
			&& !ReleasePackage.shouldCopySdkEntry("registry")
			&& !ReleasePackage.shouldCopySdkEntry("build-cache")
			&& !ReleasePackage.shouldCopySdkEntry("unit-cache")
			&& !ReleasePackage.shouldCopySdkEntry("queries"),
			"ReleasePackage skips checkout manifest, live registry, and checkout-local build-cache/unit-cache/queries");
		expect(ReleasePackage.shouldCopySdkEntry("bin")
			&& ReleasePackage.shouldCopySdkEntry("lib")
			&& ReleasePackage.shouldCopySdkEntry("include")
			&& ReleasePackage.shouldCopySdkEntry("cmake")
			&& ReleasePackage.shouldCopySdkEntry("platforms"),
			"ReleasePackage copies staged SDK payload directories");

		var releaseRoot = "/tmp/rel/haxeon-0.4.0-linux-x86_64";
		var cacheArgs = ReleasePackage.stdlibCacheArguments(releaseRoot);
		var cacheOptions = StdlibStoreBuild.parseArguments(cacheArgs, "/ignored");
		expect(cacheOptions.output == Path.join([releaseRoot, "unit-cache"])
			&& cacheOptions.targets.join(",") == StdlibStoreBuild.ALL_TARGETS.join(",")
			&& cacheOptions.buildModes.join(",") == StdlibStoreBuild.ALL_BUILD_MODES.join(","),
			"ReleasePackage stdlibCacheArguments builds <release>/unit-cache for all targets and build modes");
	}

	/** One build in a session of its own, as a process of its own runs it, with the store in `root`. */
	static function build(root:String, output:String, ?extra:Array<String>):{answered:Bool, warnings:String} {
		var args = [
			"--target=hl",
			"--entry=Main",
			"--root=" + root,
			"--root=stdlib",
			"--verbosity=normal",
			"--build-cache=" + root + "/store",
			"--output=" + root + "/" + output
		];
		if (extra != null)
			for (arg in extra)
				args.push(arg);
		args.push(root + "/Main.hx");
		args.push(root + "/Lib.hx");
		var request = CompilerArguments.parse(args);
		var lines:Array<String> = [], warnings = new StringBuf(), session = new CompilerSession();
		CompilerDriver.compileOnce(request, line -> lines.push(line), session, text -> warnings.add(text));
		session.saveOneShotQueryStore(request);
		return {
			answered: [for (line in lines) if (StringTools.endsWith(line, "(stored result)")) line].length > 0,
			warnings: warnings.toString()
		};
	}

	static function expect(value:Bool, message:String):Void
		if (!value)
			throw "StoredBuildResultMain: " + message;
}
