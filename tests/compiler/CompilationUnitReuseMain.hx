import compiler.Compiler;
import compiler.compilation.BackendArtifact.BackendArtifacts;
import compiler.core.InternalError;
import compiler.driver.CompilerArguments;
import compiler.driver.CompilerDriver;
import compiler.driver.CompilerSession;
import compiler.ir.inspect.IrInterpreter;
import compiler.modules.CodeIdentityTable;
import compiler.modules.CompilationUnitArtifact.UnitDependencyInterface;
import compiler.modules.CompilationUnitBuilder;
import compiler.modules.CompilationUnitCache;
import compiler.modules.CompilationUnitLoader;
import haxe.io.Bytes;
import haxe.io.Path;
import portable.io.FileTree;
import sys.FileSystem;
import sys.io.File;

/**
 * End-to-end tests for ADR 0005 Migration Step 2 (`CompilationUnitBuilder`, `CompilationUnitLoader`,
 * `CompilationUnitCache`, and `--unit-cache=` driver integration):
 *
 * 1. Cold build populates `CompilationUnitCache` for `"stdlib"` and package units.
 * 2. Second fresh `Compiler` session hits the cache, skips re-parsing/re-typing cached modules,
 *    and produces byte-identical HashLink output to a fresh uncached build (both for the same
 *    entry module and for an edited entry module).
 * 3. Editing a package invalidates its cache key and rebuilds cleanly; an implementation-only body
 *    edit preserves `interfaceDigest` (keeping dependents' cache keys valid), while a signature
 *    edit changes `interfaceDigest`.
 * 4. Corrupted `.hxcu` files fall back cleanly to cold compilation.
 * 5. `CompilerDriver` + `--unit-cache=` populates and reuses the stdlib cache across fresh sessions
 *    with byte-identical output.
 */
@:nullSafety(Strict)
class CompilationUnitReuseMain {
	static inline final COMPILER_VERSION = "0.1.0-test";
	static inline final TARGET_PROFILE = "hl:development:plain";

	static final STDLIB_APP_V1 = "function main():Int {\n"
		+ "\tvar counts = new Map<String, Int>();\n"
		+ "\tcounts.set(\"alpha\", 19);\n"
		+ "\tcounts.set(\"beta\", 23);\n"
		+ "\tvar a = counts.get(\"alpha\") ?? 0;\n"
		+ "\tvar b = counts.get(\"beta\") ?? 0;\n"
		+ "\treturn a + b;\n"
		+ "}\n";

	static final STDLIB_APP_V2 = "function main():Int {\n"
		+ "\tvar counts = new Map<String, Int>();\n"
		+ "\tcounts.set(\"x\", 10);\n"
		+ "\tcounts.set(\"y\", 32);\n"
		+ "\tvar values = [counts.get(\"x\") ?? 0, counts.get(\"y\") ?? 0];\n"
		+ "\treturn values[0] + values[1] + 5;\n"
		+ "}\n";

	static final MYLIB_MATH_V1 = "package mylib;\n\n"
		+ "class MathUtil {\n"
		+ "\tpublic static function combine(a:Int, b:Int):Int {\n"
		+ "\t\treturn a * 2 + b;\n"
		+ "\t}\n"
		+ "\tpublic static function scale(x:Int):Int {\n"
		+ "\t\treturn x + 1;\n"
		+ "\t}\n"
		+ "}\n";

	static final MYLIB_MATH_V2_IMPL_ONLY = "package mylib;\n\n"
		+ "class MathUtil {\n"
		+ "\tpublic static function combine(a:Int, b:Int):Int {\n"
		+ "\t\tvar doubled = a + a;\n"
		+ "\t\tvar adjusted = doubled + b + 10;\n"
		+ "\t\treturn adjusted;\n"
		+ "\t}\n"
		+ "\tpublic static function scale(x:Int):Int {\n"
		+ "\t\tvar result = x + 3;\n"
		+ "\t\treturn result;\n"
		+ "\t}\n"
		+ "}\n";

	static final MYLIB_MATH_V3_SIG_CHANGE = "package mylib;\n\n"
		+ "class MathUtil {\n"
		+ "\tpublic static function combine(a:Int, b:Int, c:Int):Int {\n"
		+ "\t\treturn a * 2 + b + c;\n"
		+ "\t}\n"
		+ "\tpublic static function scale(x:Int):Int {\n"
		+ "\t\treturn x + 1;\n"
		+ "\t}\n"
		+ "}\n";

	static final MYLIB_VEC2 = "package mylib;\n\n"
		+ "class Vec2 {\n"
		+ "\tpublic var x:Int;\n"
		+ "\tpublic var y:Int;\n"
		+ "\tpublic function new(x:Int, y:Int) {\n"
		+ "\t\tthis.x = x;\n"
		+ "\t\tthis.y = y;\n"
		+ "\t}\n"
		+ "\tpublic function dot(other:Vec2):Int {\n"
		+ "\t\treturn x * other.x + y * other.y;\n"
		+ "\t}\n"
		+ "}\n";

	static final PKG_MAIN_V1 = "import mylib.MathUtil;\n"
		+ "import mylib.Vec2;\n"
		+ "function main():Int {\n"
		+ "\tvar u = new Vec2(3, 4);\n"
		+ "\tvar v = new Vec2(2, 5);\n"
		+ "\treturn MathUtil.combine(u.dot(v), MathUtil.scale(5));\n"
		+ "}\n";

	static final PKG_MAIN_V3 = "import mylib.MathUtil;\n"
		+ "import mylib.Vec2;\n"
		+ "function main():Int {\n"
		+ "\tvar u = new Vec2(3, 4);\n"
		+ "\tvar v = new Vec2(2, 5);\n"
		+ "\treturn MathUtil.combine(u.dot(v), MathUtil.scale(5), 7);\n"
		+ "}\n";

	static function main():Void {
		var tmpRoot = Path.join([
			Sys.getEnv("TMPDIR") ?? "/tmp",
			'haxeon-cu-reuse-${Std.int(Sys.time() * 1000)}-${Std.random(1000000)}'
		]);
		FileSystem.createDirectory(tmpRoot);
		try {
			testStdlibUnitReuse(Path.join([tmpRoot, "stdlib-cache"]));
			testPackageUnitReuseAndInvalidation(Path.join([tmpRoot, "pkg-work"]));
			testDriverUnitCacheFlag(Path.join([tmpRoot, "driver-work"]));
		} catch (error:Dynamic) {
			if (FileSystem.exists(tmpRoot))
				FileTree.remove(tmpRoot);
			throw error;
		}
		if (FileSystem.exists(tmpRoot))
			FileTree.remove(tmpRoot);
		trace("ok: compilation unit reuse tests passed");
	}

	static function testStdlibUnitReuse(cacheDir:String):Void {
		var cache = new CompilationUnitCache(cacheDir);
		var stdDigest = CompilationUnitBuilder.computeStdlibSourceDigest("stdlib");

		// 1. Cold build populates the stdlib compilation unit artifact.
		var cold = new Compiler("stdlib");
		cold.livePatching = false;
		var optionsKey = cold.options.key();
		cold.update("Main.hx", STDLIB_APP_V1);
		var coldResult = cold.compile("Main", null, false);
		assert(runIr(coldResult) == 42, "cold stdlib build must evaluate to 42");
		assert(coldResult.metrics.modulesParsed > 1, "cold build must parse stdlib modules");

		var stdArtifact = CompilationUnitBuilder.captureAndStore(cache, cold.state, {
			unitName: "stdlib",
			compilerVersion: COMPILER_VERSION,
			targetProfileKey: TARGET_PROFILE,
			optionsKey: optionsKey,
			dependencyInterfaces: [],
			sourceDigest: stdDigest,
			moduleFilter: CompilationUnitBuilder.stdlibFilter()
		});
		assert(stdArtifact.unitInterface.modules.length > 0, "captured stdlib interface must export modules");
		assert(cache.exists("stdlib", stdArtifact.header.cacheKey), "stdlib artifact must exist in cache");

		// Verify outline round-trip from exported interface.
		var firstExported = stdArtifact.unitInterface.modules[0];
		var decodedOutline = CompilationUnitLoader.decodeOutlineSummary(firstExported);
		assert(decodedOutline != null, "exported module outlineBytes must decode cleanly");

		// 2. Second fresh Compiler session hits the cache, skips re-parsing/re-typing stdlib, and is byte-identical.
		var loaded = CompilationUnitLoader.loadStoredQueries(cache, "stdlib", COMPILER_VERSION, TARGET_PROFILE,
			optionsKey, stdDigest, [], true);
		if (loaded == null)
			throw new InternalError("CompilationUnitReuseMain failed: second fresh session must hit the stdlib unit cache");
		var warm = new Compiler("stdlib", null, null, loaded.stored);
		warm.livePatching = false;
		assert(warm.storeLoaded, "warm Compiler must load stored queries from compilation unit artifact");
		warm.update("Main.hx", STDLIB_APP_V1);
		var warmResult = warm.compile("Main", null, false);

		assert(restoredModules(warmResult) > 0, "warm build must restore cached stdlib modules");
		assert(warmResult.metrics.modulesParsed < coldResult.metrics.modulesParsed
			&& warmResult.metrics.modulesParsed <= 8,
			'warm build must skip parsing cached stdlib modules (parsed ${warmResult.metrics.modulesParsed} vs cold ${coldResult.metrics.modulesParsed})');
		assert(warmResult.metrics.retypedFunctions < coldResult.metrics.retypedFunctions,
			'warm build must skip re-typing cached stdlib functions (${warmResult.metrics.retypedFunctions} vs ${coldResult.metrics.retypedFunctions})');
		assert(sameBytes(coldResult, warmResult),
			"cached stdlib build must be byte-identical to cold uncached build");
		assert(runIr(warmResult) == 42, "cached stdlib build must evaluate to 42");

		// 3. Third fresh Compiler session with an EDITED Main.hx still reuses the cached stdlib artifact.
		var loadedForV2 = CompilationUnitLoader.loadStoredQueries(cache, "stdlib", COMPILER_VERSION, TARGET_PROFILE,
			optionsKey, stdDigest, [], true);
		if (loadedForV2 == null)
			throw new InternalError("CompilationUnitReuseMain failed: third fresh session must still hit the stdlib unit cache");
		var warmV2 = new Compiler("stdlib", null, null, loadedForV2.stored);
		warmV2.livePatching = false;
		warmV2.update("Main.hx", STDLIB_APP_V2);
		var warmV2Result = warmV2.compile("Main", null, false);

		var freshV2 = new Compiler("stdlib");
		freshV2.livePatching = false;
		freshV2.update("Main.hx", STDLIB_APP_V2);
		var freshV2Result = freshV2.compile("Main", null, false);

		assert(restoredModules(warmV2Result) > 0, "edited app must still restore cached stdlib modules");
		assert(warmV2Result.metrics.modulesParsed < freshV2Result.metrics.modulesParsed,
			"edited app must parse fewer modules than fresh uncached build");
		assert(sameBytes(freshV2Result, warmV2Result),
			"cached stdlib build of edited Main.hx must be byte-identical to fresh uncached build");
		assert(runIr(warmV2Result) == 47, "edited app must evaluate to 47");

		// 4. Corrupted .hxcu file falls back cleanly to null without throwing.
		var artifactPath = cache.artifactPath("stdlib", stdArtifact.header.cacheKey);
		File.saveBytes(artifactPath, Bytes.ofString("corrupted-hxcu-payload"));
		assert(CompilationUnitLoader.loadStoredQueries(cache, "stdlib", COMPILER_VERSION, TARGET_PROFILE,
			optionsKey, stdDigest, []) == null, "corrupted .hxcu must return null cleanly");
	}

	static function testPackageUnitReuseAndInvalidation(workDir:String):Void {
		var pkgRoot = Path.join([workDir, "deps"]);
		var mylibDir = Path.join([pkgRoot, "mylib"]);
		var cacheDir = Path.join([workDir, "cache"]);
		FileSystem.createDirectory(workDir);
		FileSystem.createDirectory(pkgRoot);
		FileSystem.createDirectory(mylibDir);

		var mathPath = Path.join([mylibDir, "MathUtil.hx"]);
		var vecPath = Path.join([mylibDir, "Vec2.hx"]);
		File.saveContent(mathPath, MYLIB_MATH_V1);
		File.saveContent(vecPath, MYLIB_VEC2);

		var cache = new CompilationUnitCache(cacheDir);
		var stdDep:Array<UnitDependencyInterface> = [
			{unitName: "stdlib", interfaceDigest: CompilationUnitBuilder.computeStdlibSourceDigest("stdlib")}
		];

		// 1. Cold build compiles mylib (packageCode = true via dependency root) + Main.hx.
		var cold = new Compiler("stdlib");
		cold.livePatching = false;
		cold.addSourceRoot(pkgRoot, true);
		var optionsKey = cold.options.key();
		cold.update("Main.hx", PKG_MAIN_V1);
		var coldResult = cold.compile("Main", null, false);
		// u.dot(v) = 3*2 + 4*5 = 26; scale(5) = 6; combine(26, 6) = 52 + 6 = 58
		assert(runIr(coldResult) == 58, 'expected 58 from cold package build, got ${runIr(coldResult)}');

		var digestV1 = CompilationUnitBuilder.computeSourceDigestFromDirectory(pkgRoot);
		var pkgArtifactV1 = CompilationUnitBuilder.captureAndStore(cache, cold.state, {
			unitName: "mylib",
			compilerVersion: COMPILER_VERSION,
			targetProfileKey: TARGET_PROFILE,
			optionsKey: optionsKey,
			dependencyInterfaces: stdDep,
			sourceDigest: digestV1,
			moduleFilter: CompilationUnitBuilder.packagePrefixFilter("mylib")
		});
		assert(pkgArtifactV1.unitInterface.modules.length == 2,
			'expected 2 exported mylib modules, got ${pkgArtifactV1.unitInterface.modules.length}');

		// 2. Second fresh session hits the mylib unit cache, skips parsing/typing mylib, and is byte-identical.
		var loadedV1 = CompilationUnitLoader.loadStoredQueries(cache, "mylib", COMPILER_VERSION, TARGET_PROFILE,
			optionsKey, digestV1, stdDep, true);
		if (loadedV1 == null)
			throw new InternalError("CompilationUnitReuseMain failed: fresh session must hit mylib compilation unit cache");
		var warm = new Compiler("stdlib", null, null, loadedV1.stored);
		warm.livePatching = false;
		warm.addSourceRoot(pkgRoot, true);
		warm.update("Main.hx", PKG_MAIN_V1);
		var warmResult = warm.compile("Main", null, false);

		assert(restoredModules(warmResult) >= 2,
			'expected at least 2 restored mylib modules, got ${restoredModules(warmResult)}');
		assert(warmResult.metrics.modulesParsed < coldResult.metrics.modulesParsed,
			'expected warm build to parse fewer modules than cold (${warmResult.metrics.modulesParsed} vs ${coldResult.metrics.modulesParsed})');
		assert(warmResult.metrics.retypedFunctions < coldResult.metrics.retypedFunctions,
			"warm build must skip re-typing cached mylib functions");
		assert(sameBytes(coldResult, warmResult),
			"cached package build must be byte-identical to cold uncached build");

		// 3. Implementation-only body edit in mylib/MathUtil.hx:
		//    - Invalidates mylib's cache key (cache miss -> rebuilds cleanly)
		//    - Preserves mylib's interfaceDigest (so dependent units' cache keys stay valid!)
		File.saveContent(mathPath, MYLIB_MATH_V2_IMPL_ONLY);
		var digestV2 = CompilationUnitBuilder.computeSourceDigestFromDirectory(pkgRoot);
		assert(!digestV1.equals(digestV2), "editing mylib body must change sourceDigest");
		assert(CompilationUnitLoader.loadStoredQueries(cache, "mylib", COMPILER_VERSION, TARGET_PROFILE,
			optionsKey, digestV2, stdDep) == null,
			"editing mylib body must miss the cache and invalidate the unit cache key");

		var rebuildV2 = new Compiler("stdlib");
		rebuildV2.livePatching = false;
		rebuildV2.addSourceRoot(pkgRoot, true);
		rebuildV2.update("Main.hx", PKG_MAIN_V1);
		var v2Result = rebuildV2.compile("Main", null, false);
		// u.dot(v) = 26; scale(5) = 8; combine(26, 8) = 52 + 8 + 10 = 70
		assert(runIr(v2Result) == 70, 'expected 70 after impl-only edit, got ${runIr(v2Result)}');

		var pkgArtifactV2 = CompilationUnitBuilder.captureAndStore(cache, rebuildV2.state, {
			unitName: "mylib",
			compilerVersion: COMPILER_VERSION,
			targetProfileKey: TARGET_PROFILE,
			optionsKey: optionsKey,
			dependencyInterfaces: stdDep,
			sourceDigest: digestV2,
			moduleFilter: CompilationUnitBuilder.packagePrefixFilter("mylib")
		});
		assert(!pkgArtifactV1.header.cacheKey.equals(pkgArtifactV2.header.cacheKey),
			"impl-only edit must produce a new cacheKey for the edited unit");
		assert(pkgArtifactV1.header.interfaceDigest.equals(pkgArtifactV2.header.interfaceDigest),
			"implementation-only body edit MUST preserve interfaceDigest");

		// Dependent unit ("app") key depends only on mylib's interfaceDigest -> stays valid!
		var appSrcDigest = CompilationUnitBuilder.computeSourceDigestFromTexts([
			{name: "Main", text: PKG_MAIN_V1}
		]);
		var appKeyV1 = CompilationUnitCache.computeKey("app", COMPILER_VERSION, TARGET_PROFILE, optionsKey,
			appSrcDigest, [{unitName: "mylib", interfaceDigest: pkgArtifactV1.header.interfaceDigest}]);
		var appKeyV2 = CompilationUnitCache.computeKey("app", COMPILER_VERSION, TARGET_PROFILE, optionsKey,
			appSrcDigest, [{unitName: "mylib", interfaceDigest: pkgArtifactV2.header.interfaceDigest}]);
		assert(appKeyV1.equals(appKeyV2),
			"implementation-only edit in mylib must NOT invalidate dependent app cache key");

		// 4. Exported signature edit in mylib/MathUtil.hx:
		//    - Invalidates BOTH cacheKey AND interfaceDigest (invalidating dependent app cache key!)
		File.saveContent(mathPath, MYLIB_MATH_V3_SIG_CHANGE);
		var digestV3 = CompilationUnitBuilder.computeSourceDigestFromDirectory(pkgRoot);
		var rebuildV3 = new Compiler("stdlib");
		rebuildV3.livePatching = false;
		rebuildV3.addSourceRoot(pkgRoot, true);
		rebuildV3.update("Main.hx", PKG_MAIN_V3);
		var v3Result = rebuildV3.compile("Main", null, false);
		assert(runIr(v3Result) == 65, 'expected 65 after signature edit, got ${runIr(v3Result)}');

		var pkgArtifactV3 = CompilationUnitBuilder.capture(rebuildV3.state, {
			unitName: "mylib",
			compilerVersion: COMPILER_VERSION,
			targetProfileKey: TARGET_PROFILE,
			optionsKey: optionsKey,
			dependencyInterfaces: stdDep,
			sourceDigest: digestV3,
			moduleFilter: CompilationUnitBuilder.packagePrefixFilter("mylib")
		});
		assert(!pkgArtifactV1.header.interfaceDigest.equals(pkgArtifactV3.header.interfaceDigest),
			"exported signature edit MUST change interfaceDigest");
		var appKeyV3 = CompilationUnitCache.computeKey("app", COMPILER_VERSION, TARGET_PROFILE, optionsKey,
			appSrcDigest, [{unitName: "mylib", interfaceDigest: pkgArtifactV3.header.interfaceDigest}]);
		assert(!appKeyV1.equals(appKeyV3),
			"exported signature edit in mylib MUST invalidate dependent app cache key");
	}

	static function testDriverUnitCacheFlag(workDir:String):Void {
		var srcDir = Path.join([workDir, "src"]);
		var cacheDir = Path.join([workDir, "unit-cache"]);
		var outCold = Path.join([workDir, "cold.hl"]);
		var outWarm = Path.join([workDir, "warm.hl"]);
		var outUncached = Path.join([workDir, "uncached.hl"]);
		FileSystem.createDirectory(workDir);
		FileSystem.createDirectory(srcDir);
		var mainPath = Path.join([srcDir, "Main.hx"]);
		File.saveContent(mainPath, STDLIB_APP_V1);

		// Baseline build without unit cache.
		var uncachedReq = CompilerArguments.parse([
			"--stdlib=stdlib",
			'--root=$srcDir',
			"--entry=Main",
			'--output=$outUncached',
			"--unit-cache=off",
			mainPath
		]);
		CompilerDriver.compile(uncachedReq, _ -> {}, new CompilerSession(COMPILER_VERSION));

		// Cold build with --unit-cache populates the stdlib artifact.
		var coldReq = CompilerArguments.parse([
			"--stdlib=stdlib",
			'--root=$srcDir',
			"--entry=Main",
			'--output=$outCold',
			'--unit-cache=$cacheDir',
			mainPath
		]);
		var coldRes = CompilerDriver.compile(coldReq, _ -> {}, new CompilerSession(COMPILER_VERSION));
		assert(FileSystem.exists(Path.join([cacheDir, "stdlib"])),
			"--unit-cache must populate stdlib directory in cache");

		// Second fresh CompilerSession with --unit-cache hits the cache and matches uncached output byte-for-byte.
		var warmReq = CompilerArguments.parse([
			"--stdlib=stdlib",
			'--root=$srcDir',
			"--entry=Main",
			'--output=$outWarm',
			'--unit-cache=$cacheDir',
			mainPath
		]);
		var warmRes = CompilerDriver.compile(warmReq, _ -> {}, new CompilerSession(COMPILER_VERSION));
		assert(restoredModules(warmRes) > 0, "driver --unit-cache second session must restore stdlib modules");
		assert(warmRes.metrics.modulesParsed < coldRes.metrics.modulesParsed,
			"driver --unit-cache second session must parse fewer modules than cold build");
		assert(File.getBytes(outUncached).compare(File.getBytes(outWarm)) == 0,
			"driver --unit-cache output must be byte-identical to uncached build");
		assert(File.getBytes(outUncached).compare(File.getBytes(outCold)) == 0,
			"driver --unit-cache cold output must be byte-identical to uncached build");
	}

	static function restoredModules(result:compiler.Compiler.CompileResult):Int {
		var report = result.metrics.storedModulesRestored;
		return report == null ? 0 : Std.parseInt(report.split(" ")[0]) ?? 0;
	}

	static function sameBytes(left:compiler.Compiler.CompileResult, right:compiler.Compiler.CompileResult):Bool
		return BackendArtifacts.hashLinkBytes(BackendArtifacts.hashLink(left.artifact))
			.equals(BackendArtifacts.hashLinkBytes(BackendArtifacts.hashLink(right.artifact)));

	static function runIr(result:compiler.Compiler.CompileResult):Int
		return new IrInterpreter(result.ir).run("main");

	static function assert(condition:Bool, message:String):Void {
		if (!condition)
			throw new InternalError("CompilationUnitReuseMain failed: " + message);
	}
}
