import BuildSystemTestSupport.temporaryDirectory;
import build.execution.CompilerClient;
import cli.dev.AotBuild;
import cli.dev.ReleasePackage;
import cli.dev.StdlibStoreBuild;
import compiler.core.Paths;
import compiler.driver.CompilerArguments;
import compiler.driver.CompilerDriver;
import compiler.driver.CompilerSession;
import driver.NamedMains;
import platform.HostFiles;
import platform.ProcessStatus;
import platform.UserCache;
import runtime.SystemRandom;
import std.fs.FileTree;
import std.process.Environment;

/**
 * A one-shot build with a query store keeps its result (`BuildResults`, ADR 0025 F3 d): the same build in a later process is
 * answered from it, with the warnings the build gave and the files it wrote left as they are, and is built again when one of
 * its output files, a source or the output it writes to is another. The store keeps the last build's result only.
 */
class StoredBuildResultMain {
	static final MAIN = "class Main { public static function main():Int { var unused = 0; "
		+ "return Lib.value(); } }";

	static function main():Void {
		var root = HostFiles.fullPath(".") + "/out/stored-build-result-" + SystemRandom.next(0x3fffffff);
		HostFiles.createDirectory(root);
		HostFiles.writeText(root + "/Main.hx", MAIN);
		HostFiles.writeText(root + "/Lib.hx", "class Lib { public static function value():Int return 1; }");

		var cold = build(root, "main.hl");
		expect(!cold.answered, "the first build is built");
		expect(cold.warnings != "", "the first build warns");
		var built = HostFiles.readBytes(root + "/main.hl");

		var again = build(root, "main.hl");
		expect(again.answered, "the same build in a new session is answered by the store");
		expect(again.warnings == cold.warnings, "the stored result warns as the build did:\n" + again.warnings);
		expect(HostFiles.readBytes(root + "/main.hl").compare(built) == 0,
			"the stored result leaves the output as it was");

		// The store keeps the last build's result: one to another output takes its place.
		expect(!build(root, "other.hl").answered, "a build to another output is built");
		expect(!build(root, "main.hl").answered, "the build of the first output is built again after another output's");
		expect(build(root, "main.hl").answered, "the build after it is answered");

		HostFiles.writeText(root + "/main.hl.functions", "edited");
		expect(!build(root, "main.hl").answered, "a build whose output was edited is built");
		expect(build(root, "main.hl").answered, "the build after it is answered");

		HostFiles.writeText(root + "/Lib.hx", "class Lib { public static function value():Int return 2; }");
		var edited = build(root, "main.hl");
		expect(!edited.answered, "a build whose source was edited is built");
		expect(ProcessStatus.run(Environment.variable("HAXEON_SDK") + "/bin/hl", [root + "/main.hl"]) == 2,
			"the edited build runs");
		expect(build(root, "main.hl").answered, "the build after the edit is answered");
		expect(!build(root, "main.hl", ["--session=fresh"]).answered,
			"a fresh-session build is not answered from the store");
		testWithQueryStoreAutoDetection(root);
		testStdlibStoreBuildSeeding(root);
		testReleasePackageStdlibCache();
		testPublishSymbols();
		println("PASS: a query store answers an unchanged one-shot build, and builds again once an input or output changed");
	}

	/**
	 * `CompilerClient.withQueryStore` resolves the build cache and unit cache with precedence:
	 * - build cache: explicit `--build-cache=` > `HAXEON_BUILD_CACHE` > `HAXEON_QUERY_STORE` > `UserCache.directory("queries")`
	 * - unit cache: explicit `--unit-cache=` > `HAXEON_UNIT_CACHE` > `UserCache.directory("unit-cache")`
	 */
	static function testWithQueryStoreAutoDetection(root:String):Void {
		var buildRoot = Paths.join([root, "client-build"]),
			sdkDir = Paths.join([root, "sdk-dir"]),
			restoreEnv = NamedMains.keeping(["HAXEON_BUILD_CACHE", "HAXEON_QUERY_STORE", "HAXEON_UNIT_CACHE"]);
		HostFiles.createDirectory(sdkDir);
		function cacheFlags(args:Array<String>):Array<String>
			return [for (arg in args) if (arg.startsWith("--build-cache=")) arg];
		function unitFlags(args:Array<String>):Array<String>
			return [for (arg in args) if (arg.startsWith("--unit-cache=")) arg];
		function clearEnv():Void {
			Environment.setVariable("HAXEON_BUILD_CACHE", "");
			Environment.setVariable("HAXEON_QUERY_STORE", "");
			Environment.setVariable("HAXEON_UNIT_CACHE", "");
		}
		try {
			clearEnv();
			// Default build cache path + unit cache path in shared UserCache.
			var defaultResult = CompilerClient.withQueryStore(["--target=hl"], buildRoot, sdkDir);
			var defaultCache = cacheFlags(defaultResult);
			expect(defaultCache.length == 1 && defaultCache[0] == "--build-cache="
				+ UserCache.directory("queries"),
				"defaults to UserCache queries directory: " + defaultCache.join(", "));
			var defaultUnit = unitFlags(defaultResult);
			expect(defaultUnit.length == 1 && defaultUnit[0] == "--unit-cache="
				+ UserCache.directory("unit-cache"),
				"defaults to UserCache unit-cache directory: " + defaultUnit.join(", "));

			// Build cache env vars: HAXEON_BUILD_CACHE > HAXEON_QUERY_STORE.
			Environment.setVariable("HAXEON_QUERY_STORE", "/legacy/env/cache");
			var fromLegacyStoreEnv = cacheFlags(CompilerClient.withQueryStore(["--target=hl"], buildRoot, sdkDir));
			expect(fromLegacyStoreEnv.length == 1 && fromLegacyStoreEnv[0] == "--build-cache=/legacy/env/cache",
				"HAXEON_QUERY_STORE sets build cache when HAXEON_BUILD_CACHE is unset: "
				+ fromLegacyStoreEnv.join(", "));

			Environment.setVariable("HAXEON_BUILD_CACHE", "/primary/env/cache");
			var fromPrimaryStoreEnv = cacheFlags(CompilerClient.withQueryStore(["--target=hl"], buildRoot, sdkDir));
			expect(fromPrimaryStoreEnv.length == 1 && fromPrimaryStoreEnv[0] == "--build-cache=/primary/env/cache",
				"HAXEON_BUILD_CACHE takes precedence over HAXEON_QUERY_STORE: " + fromPrimaryStoreEnv.join(", "));

			var explicitCache = cacheFlags(CompilerClient.withQueryStore([
				"--target=hl",
				"--build-cache=off"
			], buildRoot, sdkDir));
			expect(explicitCache.length == 1 && explicitCache[0] == "--build-cache=off",
				"explicit --build-cache=off takes precedence over env: " + explicitCache.join(", "));

			var explicitCacheDir = cacheFlags(CompilerClient.withQueryStore([
				"--target=hl",
				"--build-cache=/explicit/cache"
			], buildRoot, sdkDir));
			expect(explicitCacheDir.length == 1 && explicitCacheDir[0] == "--build-cache=/explicit/cache",
				"explicit --build-cache=<dir> takes precedence over env: " + explicitCacheDir.join(", "));

			// Unit cache env var and explicit flag.
			Environment.setVariable("HAXEON_UNIT_CACHE", "/env/unit-cache");
			var fromUnitEnv = unitFlags(CompilerClient.withQueryStore(["--target=hl"], buildRoot, sdkDir));
			expect(fromUnitEnv.length == 1 && fromUnitEnv[0] == "--unit-cache=/env/unit-cache",
				"HAXEON_UNIT_CACHE sets unit cache: " + fromUnitEnv.join(", "));

			var explicitUnitOff = unitFlags(CompilerClient.withQueryStore([
				"--target=hl",
				"--unit-cache=off"
			], buildRoot, sdkDir));
			expect(explicitUnitOff.length == 1 && explicitUnitOff[0] == "--unit-cache=off",
				"explicit --unit-cache=off takes precedence over env: " + explicitUnitOff.join(", "));

			var explicitUnitDir = unitFlags(CompilerClient.withQueryStore([
				"--target=hl",
				"--unit-cache=/explicit/unit-cache"
			], buildRoot, sdkDir));
			expect(explicitUnitDir.length == 1 && explicitUnitDir[0] == "--unit-cache=/explicit/unit-cache",
				"explicit --unit-cache=<dir> takes precedence over env: " + explicitUnitDir.join(", "));

			// CompilerArguments.parse accepts --build-cache and --unit-cache, and rejects retired --base-cache / --query-store* flags.
			var parsedPrimary = CompilerArguments.parse([
				"--target=hl", "--entry=Main", "--root=" + root,
				"--build-cache=" + root + "/c1", "--unit-cache=" + root + "/u1",
				root + "/Main.hx"
			]);
			expect(parsedPrimary.queryStore.match(ReadWrite(_)) && parsedPrimary.unitCache == root + "/u1",
				"CompilerArguments.parse accepts --build-cache and --unit-cache");
			var parsedPrimaryOff = CompilerArguments.parse([
				"--target=hl", "--entry=Main", "--root=" + root,
				"--build-cache=off", "--unit-cache=off",
				root + "/Main.hx"
			]);
			expect(parsedPrimaryOff.queryStore.match(Off) && parsedPrimaryOff.unitCache == null,
				"CompilerArguments.parse accepts --build-cache=off and --unit-cache=off");
			for (retired in [
				"--base-cache=" + root + "/b1",
				"--base-cache=off",
				"--query-store=" + root + "/c2",
				"--query-store-read=" + root + "/c2",
				"--query-store-base=" + root + "/b2"
			]) {
				var rejected = false;
				try {
					CompilerArguments.parse([
						"--target=hl",
						"--entry=Main",
						"--root=" + root,
						retired,
						root + "/Main.hx"
					]);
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
			&& defaultOptions.buildModes.join(",") == "development,release",
			"StdlibStoreBuild defaults to <sdk>/unit-cache, target=hl and both build modes");
		var allOptions = StdlibStoreBuild.parseArguments(["--all-targets", "--build-mode=all"], "/sdk/unit-cache");
		expect(allOptions.targets.join(",") == "hl,hlc,wasm32,wasm-gc"
			&& allOptions.buildModes.join(",") == "development,release",
			"StdlibStoreBuild parses --all-targets and --build-mode=all");
		var normalizedOptions = StdlibStoreBuild.parseArguments(["--targets=hl,wasmgc,hl", "--build-mode=development"],
			"/sdk/unit-cache");
		expect(normalizedOptions.targets.join(",") == "hl,wasm-gc"
			&& normalizedOptions.buildModes.join(",") == "development",
			"StdlibStoreBuild normalizes wasmgc and deduplicates targets");

		var seedDir = Paths.join([root, "stdlib-seed"]),
			unitCache = Paths.join([root, "stdlib-unit-cache"]),
			seedSource = Paths.join([seedDir, "StdlibSeed.hx"]),
			coldAppDir = Paths.join([root, "cold-seeded-app"]),
			coldAppSource = Paths.join([coldAppDir, "ColdApp.hx"]);
		HostFiles.createDirectory(seedDir);
		HostFiles.createDirectory(unitCache);
		HostFiles.createDirectory(coldAppDir);
		HostFiles.writeText(seedSource, StdlibStoreBuild.SEED_SOURCE);
		HostFiles.writeText(coldAppSource,
			"class ColdApp { public static function main():Int { var text = \"  ok  \".trim(); "
			+ "var map = new Map<String, Int>(); map.set(text, text.byteLength()); return (map.get(text) ?? 0) + 5; } }\n");

		var previousSdk = Environment.variable("HAXEON_SDK"),
			restoreEnv = NamedMains.keeping(["HAXEON_SDK", "HAXEON_UNIT_CACHE_READONLY"]);
		try {
			Environment.setVariable("HAXEON_SDK", "");
			Environment.setVariable("HAXEON_UNIT_CACHE_READONLY", "");
			for (target in StdlibStoreBuild.ALL_TARGETS) {
				var seedArgs = StdlibStoreBuild.seedCompileArguments(target, "release", seedDir, "stdlib", unitCache,
					seedSource);
				expect(seedArgs.indexOf("--build-cache=off") >= 0
					&& seedArgs.indexOf("--unit-cache=" + unitCache) >= 0,
					'seedCompileArguments for $target disables build cache and targets unit-cache: '
					+ seedArgs.join(" "));
				var seedRequest = CompilerArguments.parse(seedArgs);
				var seedSession = new CompilerSession();
				CompilerDriver.compileOnce(seedRequest, _ -> {}, seedSession, _ -> {});
				seedSession.saveUnitCache(seedRequest);
			}
			var stdlibUnitDir = Paths.join([unitCache, "stdlib"]);
			expect(HostFiles.exists(stdlibUnitDir) && HostFiles.isDirectory(stdlibUnitDir),
				"multi-target stdlib unit cache writes stdlib/ unit directory");
			var unitFiles = [
				for (entry in HostFiles.readDirectory(stdlibUnitDir))
					if (entry.endsWith(".hxcu")) entry
			];
			expect(unitFiles.length == StdlibStoreBuild.ALL_TARGETS.length,
				'multi-target stdlib unit cache keeps one stdlib .hxcu per target (expected ${StdlibStoreBuild.ALL_TARGETS.length}, got ${unitFiles.length})');

			var relocatedStdlib = HostFiles.fullPath("stdlib");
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
				var coldOutput = Paths.join([coldAppDir, 'cold-$target$suffix']),
					seededOutput = Paths.join([coldAppDir, 'seeded-$target$suffix']);
				var coldLines = compileColdApp(target, coldOutput, [
					"--build-cache=off",
					"--unit-cache=off"
				]);
				var coldJoined = coldLines.join("\n");
				expect(!coldJoined.contains("stored bodies decoded:")
					&& !coldJoined.contains("stored modules restored:"),
					'cold $target build does not read any cache:\n' + coldJoined);
				var seededLines = compileColdApp(target, seededOutput, [
					"--build-cache=off",
					"--unit-cache=" + unitCache
				]);
				var joined = seededLines.join("\n");
				var reusedModules = joined.contains("stored modules restored:")
					&& !joined.contains("stored modules restored: 0 of");
				var reusedBodies = joined.contains("stored bodies decoded:")
					&& !joined.contains("stored bodies decoded: 0 of");
				expect(reusedModules || reusedBodies,
					'cold $target project seeds from StdlibStoreBuild unit cache:\n' + joined);
				if (target == "hlc") {
					var coldDir = coldOutput + ".c", seededDir = seededOutput + ".c";
					var coldFiles = HostFiles.readDirectory(coldDir),
						seededFiles = HostFiles.readDirectory(seededDir);
					std.Comparison.sort(coldFiles);
					std.Comparison.sort(seededFiles);
					expect(coldFiles.join("\n") == seededFiles.join("\n") && coldFiles.length > 0,
						'seeded hlc build emits the same C file set as a cold build');
					for (name in coldFiles)
						expect(HostFiles.readBytes(Paths.join([seededDir, name]))
							.compare(HostFiles.readBytes(Paths.join([coldDir, name]))) == 0,
							'seeded hlc build C file $name is byte-identical to a cold build');
				} else {
					expect(HostFiles.readBytes(seededOutput).compare(HostFiles.readBytes(coldOutput)) == 0,
						'seeded $target build output is byte-identical to a cold build');
					if (target == "hl")
						expect(ProcessStatus.run((previousSdk ?? "") + "/bin/hl", [seededOutput]) == 7,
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
		expect(defaults.output == Paths.join([home, "out", "release"])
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
		expect(cacheOptions.output == Paths.join([releaseRoot, "unit-cache"])
			&& cacheOptions.targets.join(",") == StdlibStoreBuild.ALL_TARGETS.join(",")
			&& cacheOptions.buildModes.join(",") == StdlibStoreBuild.ALL_BUILD_MODES.join(","),
			"ReleasePackage stdlibCacheArguments builds <release>/unit-cache for all targets and build modes");
	}

	/** `haxeon dev aot` publishes the dSYM the link wrote beside the executable, and no earlier build's stays. */
	static function testPublishSymbols():Void {
		var root = temporaryDirectory("publish-symbols"),
			built = Paths.join([root, "built.dSYM"]),
			published = Paths.join([root, "published.dSYM"]),
			dwarf = ["Contents", "Resources", "DWARF", "haxeon-aot"];
		HostFiles.createDirectory(Paths.join([built].concat(dwarf.slice(0, 3))));
		HostFiles.writeText(Paths.join([built].concat(dwarf)), "new");
		HostFiles.createDirectory(published);
		HostFiles.writeText(Paths.join([published, "stale"]), "old");
		AotBuild.publishSymbols(built, published);
		expect(HostFiles.readText(Paths.join([published].concat(dwarf))) == "new"
			&& !HostFiles.exists(Paths.join([published, "stale"])),
			"publishSymbols replaces the published dSYM with the built one");
		AotBuild.publishSymbols(Paths.join([root, "none.dSYM"]), published);
		expect(!HostFiles.exists(published), "publishSymbols removes the published dSYM of a build without one");
		FileTree.removeAll(root).unwrap();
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
		var lines:Array<String> = [], warnings = new std.text.StringBuilder(), session = new CompilerSession();
		CompilerDriver.compileOnce(request, line -> lines.push(line), session, text -> warnings.append(text));
		session.saveOneShotQueryStore(request);
		return {
			answered: [for (line in lines) if (line.endsWith("(stored result)")) line].length > 0,
			warnings: warnings.toString()
		};
	}

	static function expect(value:Bool, message:String):Void
		if (!value)
			throw "StoredBuildResultMain: " + message;
}
