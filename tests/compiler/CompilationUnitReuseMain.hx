import build.execution.CompilerClient;
import compiler.Compiler;
import compiler.compilation.BackendArtifact.BackendArtifacts;
import compiler.core.InternalError;
import compiler.driver.CompilationUnitSession;
import compiler.driver.CompilerArguments;
import compiler.driver.CompilerDriver;
import compiler.driver.CompilerSession;
import compiler.ir.inspect.IrInterpreter;
import compiler.modules.CodeIdentityTable;
import compiler.modules.CompilationUnitArtifact;
import compiler.modules.CompilationUnitArtifact.UnitDependencyInterface;
import compiler.modules.CompilationUnitBuilder;
import compiler.modules.CompilationUnitCache;
import compiler.modules.CompilationUnitLoader;
import haxe.io.Bytes;
import haxe.io.Path;
import platform.UserCache;
import std.fs.FileTree;
import sys.FileSystem;
import sys.io.File;

/**
 * End-to-end tests for ADR 0005 Migration Step 2 (`CompilationUnitBuilder`, `CompilationUnitLoader`,
 * `CompilationUnitCache`, and `--unit-cache=` driver integration):
 *
 * 1. Cold build populates `CompilationUnitCache` for `"stdlib"` and package units.
 * 2. Second fresh `Compiler` session hits the cache, skips re-typing cached modules,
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

	static final CORELIB_BASE = "package corelib;\n\n"
		+ "class BaseMath {\n"
		+ "\tpublic static function double(x:Int):Int {\n"
		+ "\t\treturn x * 2;\n"
		+ "\t}\n"
		+ "}\n";

	static final MATHLIB_CALC_V1 = "package mathlib;\n\n"
		+ "import corelib.BaseMath;\n\n"
		+ "class Calc {\n"
		+ "\tpublic static function score(a:Int, b:Int):Int {\n"
		+ "\t\treturn BaseMath.double(a) + b;\n"
		+ "\t}\n"
		+ "}\n";

	static final MATHLIB_CALC_V2 = "package mathlib;\n\n"
		+ "import corelib.BaseMath;\n\n"
		+ "class Calc {\n"
		+ "\tpublic static function score(a:Int, b:Int):Int {\n"
		+ "\t\treturn BaseMath.double(a) + b + 100;\n"
		+ "\t}\n"
		+ "}\n";

	static final MULTI_APP_ONE = "package app1;\n\n"
		+ "import corelib.BaseMath;\n"
		+ "import mathlib.Calc;\n"
		+ "class AppOne {\n"
		+ "\tpublic static function main():Int {\n"
		+ "\t\treturn Calc.score(10, BaseMath.double(5));\n"
		+ "\t}\n"
		+ "}\n";

	static final MULTI_APP_ONE_V2 = "package app1;\n\n"
		+ "import corelib.BaseMath;\n"
		+ "import mathlib.Calc;\n"
		+ "class AppOne {\n"
		+ "\tpublic static function main():Int {\n"
		+ "\t\treturn Calc.score(12, BaseMath.double(6));\n"
		+ "\t}\n"
		+ "}\n";

	static final MULTI_APP_TWO = "package app2;\n\n"
		+ "import corelib.BaseMath;\n"
		+ "import mathlib.Calc;\n"
		+ "class AppTwo {\n"
		+ "\tpublic static function main():Int {\n"
		+ "\t\treturn Calc.score(7, 3) + BaseMath.double(11);\n"
		+ "\t}\n"
		+ "}\n";

	static final SHAPES_COLOR = "package shapes;\n\n"
		+ "struct Color {\n"
		+ "\tpublic final r:Float;\n"
		+ "\tpublic final g:Float;\n"
		+ "\tpublic function new(r:Float, g:Float) {\n"
		+ "\t\tthis.r = r;\n"
		+ "\t\tthis.g = g;\n"
		+ "\t}\n"
		+ "}\n";

	static final PAINT_PAINT = "package paint;\n\n"
		+ "import shapes.Color;\n\n"
		+ "struct Paint {\n"
		+ "\tpublic final color:Color;\n"
		+ "\tpublic final width:Float;\n"
		+ "\tpublic function new(color:Color, width:Float) {\n"
		+ "\t\tthis.color = color;\n"
		+ "\t\tthis.width = width;\n"
		+ "\t}\n"
		+ "\tpublic function scaled(factor:Float = 2.0):Float return width * factor;\n"
		+ "}\n";

	static final PAINT_APP = "package app;\n\n"
		+ "import paint.Paint;\n"
		+ "import shapes.Color;\n"
		+ "class Main {\n"
		+ "\tpublic static function main():Int {\n"
		+ "\t\tvar paint = new Paint(new Color(0.5, 0.25), 2.0);\n"
		+ "\t\treturn paint.color.g * 4 + paint.scaled() == 5.0 ? 5 : 1;\n"
		+ "\t}\n"
		+ "}\n";

	/** What saving one small package's unit may allocate (`testUnitsHoldOwnPackage`). */
	static inline final SAVED_PACKAGE_BYTES = 1500000;

	/** How large its unit may be. */
	static inline final UNIT_BYTES = 350000;

	static function main():Void {
		var tmpRoot = Path.join([
			Sys.getEnv("TMPDIR") ?? "/tmp",
			'haxeon-cu-reuse-${Std.int(Sys.time() * 1000)}-${Std.random(1000000)}'
		]);
		FileSystem.createDirectory(tmpRoot);
		try {
			testSourceDigest(Path.join([tmpRoot, "digest"]));
			testUnitExportBetweenProjectSaves(Path.join([tmpRoot, "both-stores"]));
			testUnitsSavedWhenLibrariesChange(Path.join([tmpRoot, "save-again"]));
			testStdlibUnitReuse(Path.join([tmpRoot, "stdlib-cache"]));
			testInitializerOwnership(Path.join([tmpRoot, "initializers"]));
			testPackageUnitReuseAndInvalidation(Path.join([tmpRoot, "pkg-work"]));
			testDriverUnitCacheFlag(Path.join([tmpRoot, "driver-work"]));
			testDriverMultiPackageUnitCache(Path.join([tmpRoot, "driver-multi-pkg"]));
			testDependencyStructInPackageStruct(Path.join([tmpRoot, "dependency-struct"]));
			testUnitHoldsCalledMethodClass(Path.join([tmpRoot, "called-method-class"]));
			testUnitsFoundWithGeneratedText(Path.join([tmpRoot, "generated-text"]));
			testSessionsOptimizeAsOneBuildDoes(Path.join([tmpRoot, "one-build"]));
			testUnitsServeProgramsWithOtherExtensions(Path.join([tmpRoot, "other-extensions"]));
			testUnitsHoldOwnPackage(Path.join([tmpRoot, "own-package"]));
			testParallelMultiPackageDiscoveryDeterminism(Path.join([tmpRoot, "parallel-discovery"]));
			testBuildLayerUnitCacheFlags(Path.join([tmpRoot, "build-layer"]));
			testUnitsCompiledApart(Path.join([tmpRoot, "apart"]));
			testCheckedUnitsAnswer(Path.join([tmpRoot, "checked"]));
			testReadOnlyFallbackCache(Path.join([tmpRoot, "readonly-cache"]));
			testNullSafetyRulesKeyUnits(Path.join([tmpRoot, "null-safety-rules"]));
			testWireMetadataPreservedAcrossUnitReuse(Path.join([tmpRoot, "wire-metadata"]));
			testStoredFieldInitializerHydration(Path.join([tmpRoot, "stored-field-inits"]));
			testCrossPackageFfiCacheReuse(Path.join([tmpRoot, "ffi-scope"]));
			testFfiFilesKeyOwnersUnits(Path.join([tmpRoot, "ffi-owners"]));
			testUnscopedSourcePackageNaming(Path.join([tmpRoot, "unscoped-name"]));
			testUnitsServeOtherPrograms(Path.join([tmpRoot, "other-programs"]));
			testSavedUnitsStayWithinCap(Path.join([tmpRoot, "cap"]));
			testWarmCacheKeepsClosureTargets(Path.join([tmpRoot, "closures"]));
		} catch (error:Dynamic) {
			if (FileSystem.exists(tmpRoot))
				FileTree.removeAll(tmpRoot).unwrap();
			throw error;
		}
		if (FileSystem.exists(tmpRoot))
			FileTree.removeAll(tmpRoot).unwrap();
		trace("ok: compilation unit reuse tests passed");
	}

	static function testSourceDigest(root:String):Void {
		FileSystem.createDirectory(root);
		var block = StringTools.lpad("", "x", 16384);
		var text = block.substr(1) + "🐝" + block + " mylib.Type";
		var entries = [{name: "A", text: text}, {name: "B", text: ""}, {name: "C", text: block}];
		for (entry in entries)
			File.saveContent(Path.join([root, entry.name + ".hx"]), entry.text);
		var expected = CompilationUnitBuilder.computeSourceDigestFromTexts(entries);
		assert(CompilationUnitBuilder.computeSourceDigestFromDirectory(root).equals(expected),
			"empty files, exact blocks and split UTF-8 bytes must hash like complete sources");
		var scan = CompilationUnitBuilder.scanPackageUnit([root], null, ["mylib" => true]);
		assert(scan.sourceDigest.equals(expected) && scan.dependencies.join(",") == "mylib",
			"dependency discovery and digest-only scans must agree");
		File.saveContent(Path.join([root, "A.hx"]), text.substr(0, text.length - 1) + "X");
		assert(!CompilationUnitBuilder.computeSourceDigestFromDirectory(root).equals(expected),
			"a same-size edit in the last block must change the digest");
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

		var storedBytes = File.getBytes(cache.artifactPath("stdlib", stdArtifact.header.cacheKey));
		assert(stdArtifact.implementation.irPayloads.length == 1, "captured unit must expose its query segment");
		assert(storedBytes.compare(compiler.modules.CompilationUnitCodec.encode(stdArtifact)) == 0,
			"segmented and materialized query payloads must encode identically");

		// Verify outline round-trip from exported interface.
		var firstExported = stdArtifact.unitInterface.modules[0];
		var decodedOutline = CompilationUnitLoader.decodeOutlineSummary(firstExported);
		assert(decodedOutline != null, "exported module outlineBytes must decode cleanly");

		// 2. Second fresh Compiler session hits the cache, skips re-typing stdlib, and is byte-identical.
		var loaded = CompilationUnitLoader.loadStoredQueries(cache, "stdlib", COMPILER_VERSION, TARGET_PROFILE,
			optionsKey, stdDigest, [], true);
		if (loaded == null)
			throw new InternalError("CompilationUnitReuseMain failed: second fresh session must hit the stdlib unit cache");
		var warm = new Compiler("stdlib", null, null, loaded.stored);
		warm.livePatching = false;
		assert(warm.storeLoaded, "warm Compiler must load stored queries from compilation unit artifact");
		warm.update("Main.hx", STDLIB_APP_V1);
		var warmResult = warm.compile("Main", null, false);

		assert(warm.state.declarationFacts.prints.validationOf("Main") == null,
			"validated source must retire its hint");
		assert(warm.state.declarationFacts.prints.of("Main") != null, "validated source must own its prints");
		assert(restoredModules(warmResult) > 0, "warm build must restore cached stdlib modules");
		// It parses them: a unit says nothing of which program saved it, so the build follows what its own program reaches.
		assert(warmResult.metrics.retypedFunctions == 0,
			'warm build must not type cached stdlib functions (${warmResult.metrics.retypedFunctions} vs ${coldResult.metrics.retypedFunctions})');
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
		assert(warmV2Result.metrics.retypedFunctions < freshV2Result.metrics.retypedFunctions,
			'edited app must type fewer functions than a fresh uncached build (${warmV2Result.metrics.retypedFunctions} vs ${freshV2Result.metrics.retypedFunctions})');
		assert(sameBytes(freshV2Result, warmV2Result),
			"cached stdlib build of edited Main.hx must be byte-identical to fresh uncached build");
		assert(runIr(warmV2Result) == 47, "edited app must evaluate to 47");

		// 4. Corrupted .hxcu file falls back cleanly to null without throwing.
		var artifactPath = cache.artifactPath("stdlib", stdArtifact.header.cacheKey);
		File.saveBytes(artifactPath, Bytes.ofString("corrupted-hxcu-payload"));
		assert(CompilationUnitLoader.loadStoredQueries(cache, "stdlib", COMPILER_VERSION, TARGET_PROFILE,
			optionsKey, stdDigest, []) == null, "corrupted .hxcu must return null cleanly");
	}

	static function testInitializerOwnership(root:String):Void {
		FileSystem.createDirectory(Path.join([root, "lib"]));
		File.saveContent(Path.join([root, "lib", "Settings.hx"]),
			"package lib; class Settings { public static var packageValue:Int = 20 + 1; }");
		function app(value:Int):String
			return 'import lib.Settings; class Local { public static var appValue:Int = $value + 1; } '
				+ "function main():Int return Settings.packageValue + Local.appValue;";
		var cold = new Compiler("stdlib");
		cold.livePatching = false;
		cold.addSourceRoot(root, true);
		cold.update("Main.hx", app(10));
		cold.compile("Main", null, false);
		var artifact = CompilationUnitBuilder.capture(cold.state, {
			unitName: "lib", compilerVersion: COMPILER_VERSION, targetProfileKey: TARGET_PROFILE,
			optionsKey: cold.options.key(), dependencyInterfaces: [],
			moduleFilter: CompilationUnitBuilder.packagePrefixFilter("lib")
		});
		var stored = CompilationUnitLoader.toStoredQueries(artifact, true);
		assert(stored != null, "expected package snapshot");
		var warm = new Compiler("stdlib", null, null, stored);
		assert(warm.storeLoaded, "initializer snapshot must load");
		var types = cold.state.typedDeclarations;
		var checked = 0;
		if (types != null)
			for (cls in types.classes)
				for (field in cls.fields)
					if (field.name == "packageValue" || field.name == "appValue") {
						var name = "__init$probe:" + cls.name + "." + field.name;
						var key = compiler.ir.IrSymbol.of(name).id;
						assert(cold.state.irGeneration.kept(key) != null, 'missing source probe $name');
						assert((warm.state.irGeneration.kept(key) != null) == (field.name == "packageValue"),
							'wrong initializer ownership for $name');
						checked++;
					}
		assert(checked == 2, "exercise both application and package probes");
		var part = compiler.ir.IrSymbol.of("__init$part0").id;
		assert(cold.state.irGeneration.kept(part) != null && warm.state.irGeneration.kept(part) == null,
			"the package must not keep mixed initialization code");
		var fresh = new Compiler("stdlib");
		for (session in [warm, fresh]) {
			session.livePatching = false;
			session.addSourceRoot(root, true);
			session.update("Main.hx", app(20));
		}
		var result = warm.compile("Main", null, false);
		assert(sameBytes(result, fresh.compile("Main", null, false)),
			"changed application initializer after package reuse");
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
		assert(warm.storeLoaded, "package snapshot must load");
		assert(warm.sessionScope.storedPipelineSnapshot.snapshot() == null,
			"a reusable package must not seed the application pipeline");
		var loadedFacts = warm.state.declarationFacts;
		assert(loadedFacts.prints.of("mylib.MathUtil") != null, "package must restore its own declarations");
		assert(loadedFacts.prints.of("Main") == null, "external prints must not restore application declarations");
		assert(loadedFacts.prints.validationOf("Main") != null, "restart must retain application comparison data");
		assert(cold.state.declarationFacts.unitCandidates("Main").length > 0, "source must have application reads");
		assert(loadedFacts.unitCandidates("Main").length == 0, "application reads leaked into the package");
		assert(loadedFacts.unitCandidates("mylib.MathUtil").length > 0, "package reads must survive export");
		var included = 0, excluded = 0;
		for (name => module in cold.state.modules)
			if (name == "Main" || StringTools.startsWith(name, "mylib."))
				for (symbol => entry in module.units.all) {
					if (entry.ir == null || entry.typed == null || entry.irPending)
						continue;
					var key = compiler.ir.IrSymbol.of(symbol).id;
					if (name == "Main") {
						assert(warm.state.irGeneration.kept(key) == null,
							'application IR leaked into package: $symbol');
						excluded++;
					} else {
						assert(warm.state.irGeneration.kept(key) != null, 'missing package IR: $symbol');
						included++;
					}
				}
		assert(included > 0 && excluded > 0, "exercise both package and application functions");
		warm.addSourceRoot(pkgRoot, true);
		warm.update("Main.hx", PKG_MAIN_V1);
		var warmResult = warm.compile("Main", null, false);

		assert(restoredModules(warmResult) >= 2,
			'expected at least 2 restored mylib modules, got ${restoredModules(warmResult)}');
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
		assert(warmRes.metrics.retypedFunctions < coldRes.metrics.retypedFunctions,
			'driver warm build must skip typing cached functions (${warmRes.metrics.retypedFunctions} vs ${coldRes.metrics.retypedFunctions})');
		assert(File.getBytes(outUncached).compare(File.getBytes(outWarm)) == 0,
			"driver --unit-cache output must be byte-identical to uncached build");
		assert(File.getBytes(outUncached).compare(File.getBytes(outCold)) == 0,
			"driver --unit-cache cold output must be byte-identical to uncached build");
	}

	static function testUnitExportBetweenProjectSaves(workDir:String):Void {
		FileSystem.createDirectory(workDir);
		var main = Path.join([workDir, "Main.hx"]),
			store = Path.join([workDir, "store"]),
			cache = Path.join([workDir, "units"]),
			output = Path.join([workDir, "main.hl"]);
		var request = CompilerArguments.parse([
			"--stdlib=stdlib", '--root=$workDir', "--entry=Main", '--output=$output',
			'--unit-cache=$cache', '--build-cache=$store', main
		]);
		var session = new CompilerSession(COMPILER_VERSION);
		File.saveContent(main, STDLIB_APP_V1);
		CompilerDriver.compile(request, _ -> {}, session);
		assert(session.saveQueryStore(request), "initial project save failed");
		var directory = Path.join([store, FileSystem.readDirectory(store)[0]]);
		var first = compiler.driver.QueryStoreFiles.read(directory);

		// A cache miss exports a filtered snapshot and renumbers objects while the project store still has the old numbers.
		FileTree.removeAll(cache).unwrap();
		File.saveContent(main, STDLIB_APP_V2);
		CompilerDriver.compile(request, _ -> {}, session);
		var edited = File.getBytes(output);
		assert(FileSystem.exists(Path.join([cache, "stdlib"])), "edit must repopulate the unit cache");
		assert(session.saveQueryStore(request), "edited project save failed");
		var next = compiler.driver.QueryStoreFiles.read(directory);
		assert(next.tip != first.tip && next.segments.length == 1, "unit export must force a fresh project baseline");

		FileTree.removeAll(cache).unwrap();
		var restarted = CompilerDriver.compile(request, _ -> {}, new CompilerSession(COMPILER_VERSION));
		assert(restoredModules(restarted) > 0, "project baseline must restore without a unit cache");
		assert(edited.compare(File.getBytes(output)) == 0, "project restart after unit export changed the output");
	}

	/** A session saves its units again once a library module changed or the cache lost them, and not after an edit of its own code. */
	static function testUnitsSavedWhenLibrariesChange(workDir:String):Void {
		var app = Path.join([workDir, "app"]),
			lib = Path.join([workDir, "lib"]),
			cache = Path.join([workDir, "units"]),
			main = Path.join([app, "Main.hx"]),
			math = Path.join([lib, "BaseMath.hx"]);
		for (directory in [workDir, app, lib])
			FileSystem.createDirectory(directory);
		function saveMain(added:Int):Void
			File.saveContent(main,
				'import corelib.BaseMath;\nfunction main():Int {\n\treturn BaseMath.double(20) + $added;\n}\n');
		saveMain(1);
		File.saveContent(math, CORELIB_BASE);
		var request = CompilerArguments.parse([
			"--stdlib=stdlib", '--root=$app', '--package-root=corelib=$lib', '--dependency-root=$lib', "--entry=Main",
			'--output=${Path.join([workDir, "main.hl"])}', '--unit-cache=$cache', main
		]);
		var session = new CompilerSession(COMPILER_VERSION);
		function build():Null<compiler.driver.CompilationUnitSession.SavedUnits> {
			CompilerDriver.compile(request, _ -> {}, session);
			return session.savedUnits;
		}
		function coreUnits():Int
			return FileSystem.readDirectory(Path.join([cache, "corelib"])).length;
		var first = build();
		assert(first != null && coreUnits() == 1, "the first build must save the package's unit");

		saveMain(2);
		assert(build() == first, "an edit of the program's own code must not save the units again");

		File.saveContent(math, StringTools.replace(CORELIB_BASE, "x * 2", "x + x"));
		var second = build();
		assert(second != first && coreUnits() == 2, "an edited package module must save its unit again");

		FileTree.removeAll(cache).unwrap();
		saveMain(3);
		assert(build() != second && coreUnits() == 1, "units gone from the cache must be saved again");
	}

	static function testDriverMultiPackageUnitCache(workDir:String):Void {
		var appOneDir = Path.join([workDir, "app1"]);
		var appTwoDir = Path.join([workDir, "app2"]);
		var appOnePkgDir = Path.join([appOneDir, "app1"]);
		var appTwoPkgDir = Path.join([appTwoDir, "app2"]);
		var coreDir = Path.join([workDir, "packages", "corelib"]);
		var mathDir = Path.join([workDir, "packages", "mathlib"]);
		var cacheDir = Path.join([workDir, "unit-cache"]);
		FileSystem.createDirectory(workDir);
		FileSystem.createDirectory(appOneDir);
		FileSystem.createDirectory(appTwoDir);
		FileSystem.createDirectory(appOnePkgDir);
		FileSystem.createDirectory(appTwoPkgDir);
		FileSystem.createDirectory(Path.join([workDir, "packages"]));
		FileSystem.createDirectory(coreDir);
		FileSystem.createDirectory(mathDir);

		var corePath = Path.join([coreDir, "BaseMath.hx"]);
		var mathPath = Path.join([mathDir, "Calc.hx"]);
		var appOnePath = Path.join([appOnePkgDir, "AppOne.hx"]);
		var appTwoPath = Path.join([appTwoPkgDir, "AppTwo.hx"]);
		File.saveContent(corePath, CORELIB_BASE);
		File.saveContent(mathPath, MATHLIB_CALC_V1);
		File.saveContent(appOnePath, MULTI_APP_ONE);
		File.saveContent(appTwoPath, MULTI_APP_TWO);

		// Pass --package-root in reverse dependency order (mathlib before corelib) to verify topological sorting.
		var appOneReq = CompilerArguments.parse([
			"--stdlib=stdlib",
			'--root=$appOneDir',
			'--package-root=mathlib=$mathDir',
			'--package-root=corelib=$coreDir',
			'--dependency-root=$mathDir',
			'--dependency-root=$coreDir',
			"--entry=app1.AppOne",
			'--output=${Path.join([workDir, "app1-cold.hl"])}',
			'--unit-cache=$cacheDir',
			appOnePath
		]);
		var discovered = CompilationUnitSession.discoverDependencyPackages(appOneReq);
		assert(discovered.length == 2 && discovered[0].unitName == "corelib" && discovered[1].unitName == "mathlib",
			'expected topological order [corelib, mathlib], got ${[for (d in discovered) d.unitName].join(", ")}');

		// 1. Cold build of AppOne populates stdlib, corelib and mathlib .hxcu artifacts.
		var appOneColdRes = CompilerDriver.compile(appOneReq, _ -> {}, new CompilerSession(COMPILER_VERSION));
		assert(FileSystem.exists(Path.join([cacheDir, "stdlib"])), "multi-pkg build must populate stdlib unit");
		assert(FileSystem.exists(Path.join([cacheDir, "corelib"])), "multi-pkg build must populate corelib unit");
		assert(FileSystem.exists(Path.join([cacheDir, "mathlib"])), "multi-pkg build must populate mathlib unit");

		// 1b. Second fresh session of AppOne (edited body) hits cached stdlib + packages, skipping BOTH parsing & typing.
		File.saveContent(appOnePath, MULTI_APP_ONE_V2);
		var outAppOneV2Uncached = Path.join([workDir, "app1-v2-uncached.hl"]);
		var outAppOneV2Cached = Path.join([workDir, "app1-v2-cached.hl"]);
		var appOneV2UncachedReq = CompilerArguments.parse([
			"--stdlib=stdlib",
			'--root=$appOneDir',
			'--package-root=mathlib=$mathDir',
			'--package-root=corelib=$coreDir',
			'--dependency-root=$mathDir',
			'--dependency-root=$coreDir',
			"--entry=app1.AppOne",
			'--output=$outAppOneV2Uncached',
			"--unit-cache=off",
			appOnePath
		]);
		CompilerDriver.compile(appOneV2UncachedReq, _ -> {}, new CompilerSession(COMPILER_VERSION));
		var appOneV2CachedReq = CompilerArguments.parse([
			"--stdlib=stdlib",
			'--root=$appOneDir',
			'--package-root=mathlib=$mathDir',
			'--package-root=corelib=$coreDir',
			'--dependency-root=$mathDir',
			'--dependency-root=$coreDir',
			"--entry=app1.AppOne",
			'--output=$outAppOneV2Cached',
			'--unit-cache=$cacheDir',
			appOnePath
		]);
		var appOneV2CachedRes = CompilerDriver.compile(appOneV2CachedReq, _ -> {},
			new CompilerSession(COMPILER_VERSION));
		assert(restoredModules(appOneV2CachedRes) >= 2,
			'AppOne v2 cached build must restore stdlib + dependency packages (got ${restoredModules(appOneV2CachedRes)})');
		assert(appOneV2CachedRes.metrics.retypedFunctions < appOneColdRes.metrics.retypedFunctions,
			'AppOne v2 cached build must skip typing cached stdlib & packages (typed ${appOneV2CachedRes.metrics.retypedFunctions} vs cold ${appOneColdRes.metrics.retypedFunctions})');
		assert(appOneV2CachedRes.metrics.retypedFunctions < appOneColdRes.metrics.retypedFunctions,
			"AppOne v2 cached build must skip re-typing cached stdlib & package functions");
		assert(File.getBytes(outAppOneV2Uncached).compare(File.getBytes(outAppOneV2Cached)) == 0,
			"AppOne v2 cached build must be byte-identical to --unit-cache=off");

		// 2. Fresh CompilerSession with a DIFFERENT app entry point (AppTwo) hits cached stdlib + packages,
		//    restores all cached modules, skips re-typing them, and produces byte-identical .hl output vs --unit-cache=off.
		var outAppTwoUncached = Path.join([workDir, "app2-uncached.hl"]);
		var outAppTwoCached = Path.join([workDir, "app2-cached.hl"]);
		var appTwoUncachedReq = CompilerArguments.parse([
			"--stdlib=stdlib",
			'--root=$appTwoDir',
			'--package-root=mathlib=$mathDir',
			'--package-root=corelib=$coreDir',
			'--dependency-root=$mathDir',
			'--dependency-root=$coreDir',
			"--entry=app2.AppTwo",
			'--output=$outAppTwoUncached',
			"--unit-cache=off",
			appTwoPath
		]);
		var appTwoUncachedRes = CompilerDriver.compile(appTwoUncachedReq, _ -> {},
			new CompilerSession(COMPILER_VERSION));

		var appTwoCachedReq = CompilerArguments.parse([
			"--stdlib=stdlib",
			'--root=$appTwoDir',
			'--package-root=mathlib=$mathDir',
			'--package-root=corelib=$coreDir',
			'--dependency-root=$mathDir',
			'--dependency-root=$coreDir',
			"--entry=app2.AppTwo",
			'--output=$outAppTwoCached',
			'--unit-cache=$cacheDir',
			appTwoPath
		]);
		var appTwoCachedRes = CompilerDriver.compile(appTwoCachedReq, _ -> {}, new CompilerSession(COMPILER_VERSION));

		assert(restoredModules(appTwoCachedRes) >= 2,
			'AppTwo cached build must restore stdlib + dependency package modules (got ${restoredModules(appTwoCachedRes)})');
		assert(appTwoCachedRes.metrics.retypedFunctions < appTwoUncachedRes.metrics.retypedFunctions,
			'AppTwo cached build must skip re-typing cached package functions (${appTwoCachedRes.metrics.retypedFunctions} vs ${appTwoUncachedRes.metrics.retypedFunctions})');
		assert(File.getBytes(outAppTwoUncached).compare(File.getBytes(outAppTwoCached)) == 0,
			"AppTwo cached build must be byte-identical to --unit-cache=off");

		// 3. Editing mathlib invalidates its .hxcu key and rebuilds cleanly, matching --unit-cache=off byte-for-byte.
		var mathEntriesBefore = FileSystem.readDirectory(Path.join([cacheDir, "mathlib"])).length;
		File.saveContent(mathPath, MATHLIB_CALC_V2);
		var outAppTwoEditedUncached = Path.join([workDir, "app2-edited-uncached.hl"]);
		var outAppTwoEditedCached = Path.join([workDir, "app2-edited-cached.hl"]);

		var editedUncachedReq = CompilerArguments.parse([
			"--stdlib=stdlib",
			'--root=$appTwoDir',
			'--package-root=mathlib=$mathDir',
			'--package-root=corelib=$coreDir',
			'--dependency-root=$mathDir',
			'--dependency-root=$coreDir',
			"--entry=app2.AppTwo",
			'--output=$outAppTwoEditedUncached',
			"--unit-cache=off",
			appTwoPath
		]);
		CompilerDriver.compile(editedUncachedReq, _ -> {}, new CompilerSession(COMPILER_VERSION));

		var editedCachedReq = CompilerArguments.parse([
			"--stdlib=stdlib",
			'--root=$appTwoDir',
			'--package-root=mathlib=$mathDir',
			'--package-root=corelib=$coreDir',
			'--dependency-root=$mathDir',
			'--dependency-root=$coreDir',
			"--entry=app2.AppTwo",
			'--output=$outAppTwoEditedCached',
			'--unit-cache=$cacheDir',
			appTwoPath
		]);
		var editedCachedRes = CompilerDriver.compile(editedCachedReq, _ -> {}, new CompilerSession(COMPILER_VERSION));
		var mathEntriesAfter = FileSystem.readDirectory(Path.join([cacheDir, "mathlib"])).length;
		assert(mathEntriesAfter > mathEntriesBefore,
			"editing mathlib must invalidate its previous cache key and store a new .hxcu artifact");
		assert(restoredModules(editedCachedRes) > 0,
			"editing mathlib must still reuse unchanged cached units (stdlib / corelib)");
		assert(File.getBytes(outAppTwoEditedUncached).compare(File.getBytes(outAppTwoEditedCached)) == 0,
			"edited package build with --unit-cache must be byte-identical to --unit-cache=off");
	}

	/**
	 * A package's struct holding a struct of the package below it, built with the unit cache: the lower package's unit is restored,
	 * and its struct's layout comes from the module's own restored declarations, on a fresh build and after an edit that moves the
	 * declarations of the struct holding it.
	 */
	static function testDependencyStructInPackageStruct(workDir:String):Void {
		var appDir = Path.join([workDir, "app"]),
			shapesDir = Path.join([workDir, "packages", "shapes"]),
			paintDir = Path.join([workDir, "packages", "paint"]),
			cacheDir = Path.join([workDir, "unit-cache"]);
		for (directory in [Path.join([appDir, "app"]), shapesDir, paintDir])
			FileSystem.createDirectory(directory);
		var paintPath = Path.join([paintDir, "Paint.hx"]), appPath = Path.join([appDir, "app", "Main.hx"]);
		File.saveContent(Path.join([shapesDir, "Color.hx"]), SHAPES_COLOR);
		File.saveContent(paintPath, PAINT_PAINT);
		File.saveContent(appPath, PAINT_APP);
		function build(output:String, unitCache:String):Void
			CompilerDriver.compile(CompilerArguments.parse([
				"--stdlib=stdlib",
				'--root=$appDir',
				'--package-root=paint=$paintDir',
				'--package-root=shapes=$shapesDir',
				'--dependency-root=$paintDir',
				'--dependency-root=$shapesDir',
				"--entry=app.Main",
				'--output=${Path.join([workDir, output])}',
				'--unit-cache=$unitCache',
				appPath
			]), _ -> {}, new CompilerSession(COMPILER_VERSION));
		function same(left:String, right:String):Bool
			return File.getBytes(Path.join([workDir, left])).compare(File.getBytes(Path.join([workDir, right]))) == 0;
		build("uncached.hl", "off");
		build("cached.hl", cacheDir);
		assert(same("uncached.hl", "cached.hl"),
			"a struct of a restored unit's struct must build as without the unit cache");
		// A default argument's lines are part of its declaration: moving them types the struct holding the other again.
		File.saveContent(paintPath,
			StringTools.replace(PAINT_PAINT, "package paint;\n", "package paint;\n\n// moved\n"));
		build("moved-uncached.hl", "off");
		build("moved-cached.hl", cacheDir);
		assert(same("moved-uncached.hl", "moved-cached.hl"),
			"moving the declarations of a struct holding a restored unit's struct must build as without the unit cache");
	}

	/**
	 * A unit holds the class a function it keeps calls a method of. Here one session only imports `support.Effect`, so its
	 * `support` unit keeps the module untyped, while the `app` unit of a session that runs it keeps `support.Runtime.flush`,
	 * whose call to `run` goes through the class. No function makes an effect, so nothing the build types reaches `run`.
	 * Loaded together, the units must not keep `flush` without `run`.
	 */
	static function testUnitHoldsCalledMethodClass(root:String):Void {
		for (directory in ["support", "app"])
			FileSystem.createDirectory(Path.join([root, directory]));
		File.saveContent(Path.join([root, "support", "Source.hx"]), "package support;\n\nclass Source {\n"
			+ "\tpublic function new() {}\n\n\tpublic function stale():Int\n\t\treturn 0;\n}\n");
		File.saveContent(Path.join([root, "support", "Effect.hx"]),
			"package support;\n\nclass Effect extends Source {\n"
			+ "\tvar runs = 0;\n\n\tpublic function new()\n\t\tsuper();\n\n"
			+ "\toverride public function stale():Int\n\t\treturn runs;\n\n"
			+ "\tpublic function run():Int {\n\t\truns++;\n\t\treturn runs;\n\t}\n}\n");
		File.saveContent(Path.join([root, "support", "Runtime.hx"]), "package support;\n\nclass Runtime {\n"
			+ "\tpublic static function flush(effects:Array<Effect>):Int {\n\t\tvar total = 0;\n"
			+ "\t\tfor (effect in effects)\n\t\t\ttotal += effect.run();\n\t\treturn total;\n\t}\n}\n");
		File.saveContent(Path.join([root, "app", "Use.hx"]), "package app;\n\nclass Use {\n"
			+ "\tpublic static function go(effects:Array<support.Effect>):Int\n\t\treturn support.Runtime.flush(effects);\n}\n");
		var named = "import support.Effect;\n\nfunction main():Int\n\treturn 1;\n",
			runs = "function main():Int\n\treturn app.Use.go([]);\n";
		function session(?stored:compiler.query.QueryStore.StoredQueries):Compiler {
			var created = new Compiler("stdlib", null, null, stored);
			created.livePatching = false;
			created.addSourceRoot(root, true);
			return created;
		}
		function unit(compiled:Compiler, name:String):CompilationUnitArtifact
			return CompilationUnitBuilder.capture(compiled.state, {
				unitName: name, compilerVersion: COMPILER_VERSION, targetProfileKey: TARGET_PROFILE,
				optionsKey: compiled.options.key(), dependencyInterfaces: [],
				moduleFilter: CompilationUnitBuilder.packagePrefixFilter(name)
			});
		var naming = session(), running = session(), fresh = session();
		naming.update("Main.hx", named);
		naming.compile("Main", null, false);
		for (compiled in [running, fresh])
			compiled.update("Main.hx", runs);
		var expected = fresh.compile("Main", null, false);
		running.compile("Main", null, false);
		var warm = session(CompilationUnitLoader.seed([unit(naming, "support"), unit(running, "app")], true));
		assert(warm.storeLoaded, "the two units must load together");
		warm.update("Main.hx", runs);
		var result = warm.compile("Main", null, false);
		assert(restoredModules(result) > 0, "the build must restore the units' modules");
		assert(runIr(result) == 0 && sameBytes(result, expected),
			"a unit keeping a method call must build as without the units");
	}

	static function testParallelMultiPackageDiscoveryDeterminism(workDir:String):Void {
		var alphaDir = Path.join([workDir, "alpha"]);
		var betaDir = Path.join([workDir, "beta"]);
		var gammaDir = Path.join([workDir, "gamma"]);
		var deltaDir = Path.join([workDir, "delta"]);
		FileSystem.createDirectory(workDir);
		for (dir in [alphaDir, betaDir, gammaDir, deltaDir])
			FileSystem.createDirectory(dir);

		File.saveContent(Path.join([alphaDir, "Core.hx"]),
			"package alpha;\nclass Core {\n\tpublic static function base(x:Int):Int return x + 1;\n}\n");
		File.saveContent(Path.join([betaDir, "Left.hx"]),
			"package beta;\nimport alpha.Core;\nclass Left {\n\tpublic static function f(x:Int):Int return Core.base(x) * 2;\n}\n");
		File.saveContent(Path.join([gammaDir, "Right.hx"]),
			"package gamma;\nimport alpha.Core;\nclass Right {\n\tpublic static function g(x:Int):Int return Core.base(x) + 3;\n}\n");
		var topPath = Path.join([deltaDir, "Top.hx"]);
		File.saveContent(topPath,
			"package delta;\nimport beta.Left;\nimport gamma.Right;\nclass Top {\n\tpublic static function run(x:Int):Int return Left.f(x) + Right.g(x);\n}\n");

		// Scramble input flags to verify parallel scanning + topological sorting are 100% deterministic.
		var req = CompilerArguments.parse([
			"--stdlib=stdlib",
			'--package-root=delta=$deltaDir',
			'--package-root=gamma=$gammaDir',
			'--package-root=beta=$betaDir',
			'--package-root=alpha=$alphaDir',
			'--dependency-root=$deltaDir',
			'--dependency-root=$gammaDir',
			'--dependency-root=$betaDir',
			'--dependency-root=$alphaDir',
			"--entry=delta.Top",
			topPath
		]);

		var seq = CompilationUnitSession.discoverDependencyPackages(req, 1);
		assert(seq.length == 4, 'expected 4 discovered packages, got ${seq.length}');
		var seqNames = [for (u in seq) u.unitName].join(",");
		assert(seqNames == "alpha,beta,gamma,delta",
			'expected deterministic topological order alpha,beta,gamma,delta, got $seqNames');

		for (round in 0...4) {
			var par = CompilationUnitSession.discoverDependencyPackages(req, 4);
			assert(par.length == seq.length,
				'parallel discovery round $round length mismatch (${par.length} vs ${seq.length})');
			for (i in 0...seq.length) {
				assert(par[i].unitName == seq[i].unitName,
					'parallel discovery round $round unit[$i] mismatch: ${par[i].unitName} vs ${seq[i].unitName}');
				assert(par[i].sourceDigest.equals(seq[i].sourceDigest),
					'parallel discovery round $round sourceDigest mismatch for ${seq[i].unitName}');
				assert(par[i].moduleNames.join(",") == seq[i].moduleNames.join(","),
					'parallel discovery round $round moduleNames mismatch for ${seq[i].unitName}');
				assert(par[i].dependencies.join(",") == seq[i].dependencies.join(","),
					'parallel discovery round $round dependencies mismatch for ${seq[i].unitName}');
			}
		}
	}

	static function testBuildLayerUnitCacheFlags(workDir:String):Void {
		var previousUnitEnv = Sys.getEnv("HAXEON_UNIT_CACHE");
		function unitFlags(args:Array<String>):Array<String>
			return [for (arg in args) if (StringTools.startsWith(arg, "--unit-cache=")) arg];
		try {
			Sys.putEnv("HAXEON_UNIT_CACHE", "");
			var defaultFlags = unitFlags(CompilerClient.withQueryStore(["--target=hl"], workDir));
			var expectedDefault = "--unit-cache=" + UserCache.directory("unit-cache");
			assert(defaultFlags.length == 1 && defaultFlags[0] == expectedDefault,
				'expected default unit cache flag $expectedDefault, got ${defaultFlags.join(", ")}');

			Sys.putEnv("HAXEON_UNIT_CACHE", "off");
			var envOffFlags = unitFlags(CompilerClient.withQueryStore(["--target=hl"], workDir));
			assert(envOffFlags.length == 1 && envOffFlags[0] == "--unit-cache=off",
				'HAXEON_UNIT_CACHE=off must disable unit cache, got ${envOffFlags.join(", ")}');

			Sys.putEnv("HAXEON_UNIT_CACHE", "/custom/unit-cache");
			var envCustomFlags = unitFlags(CompilerClient.withQueryStore(["--target=hl"], workDir));
			assert(envCustomFlags.length == 1 && envCustomFlags[0] == "--unit-cache=/custom/unit-cache",
				'HAXEON_UNIT_CACHE path must be propagated, got ${envCustomFlags.join(", ")}');

			var explicitOff = unitFlags(CompilerClient.withQueryStore(["--target=hl", "--unit-cache=off"], workDir));
			assert(explicitOff.length == 1 && explicitOff[0] == "--unit-cache=off",
				'explicit --unit-cache=off must override env, got ${explicitOff.join(", ")}');

			var liveFlags = unitFlags(CompilerClient.withQueryStore(["--target=hl", "--live"], workDir));
			assert(liveFlags.length == 0, "--live must not inject --unit-cache");
		} catch (error:Dynamic) {
			Sys.putEnv("HAXEON_UNIT_CACHE", previousUnitEnv ?? "");
			throw error;
		}
		Sys.putEnv("HAXEON_UNIT_CACHE", previousUnitEnv ?? "");
	}

	static function testUnitsCompiledApart(workDir:String):Void {
		var appTwoDir = Path.join([workDir, "app2"]);
		var appTwoPkgDir = Path.join([appTwoDir, "app2"]);
		var coreDir = Path.join([workDir, "packages", "corelib"]);
		var mathDir = Path.join([workDir, "packages", "mathlib"]);
		var cacheDir = Path.join([workDir, "unit-cache"]);
		FileSystem.createDirectory(workDir);
		FileSystem.createDirectory(appTwoDir);
		FileSystem.createDirectory(appTwoPkgDir);
		FileSystem.createDirectory(Path.join([workDir, "packages"]));
		FileSystem.createDirectory(coreDir);
		FileSystem.createDirectory(mathDir);

		var corePath = Path.join([coreDir, "BaseMath.hx"]);
		var mathPath = Path.join([mathDir, "Calc.hx"]);
		var appTwoPath = Path.join([appTwoPkgDir, "AppTwo.hx"]);
		File.saveContent(corePath, CORELIB_BASE);
		File.saveContent(mathPath, MATHLIB_CALC_V1);
		File.saveContent(appTwoPath, MULTI_APP_TWO);

		// 1. Compile corelib and mathlib standalone with --compile-unit=<name> (no backend binary).
		var unusedOut = Path.join([workDir, "should-not-exist.hl"]);
		var coreStamp = Path.join([workDir, "corelib.stamp"]);
		var mathStamp = Path.join([workDir, "mathlib.stamp"]);
		var coreReq = CompilerArguments.parse([
			"--stdlib=stdlib",
			"--compile-unit=corelib",
			'--unit-cache=$cacheDir',
			'--unit-stamp=$coreStamp',
			'--output=$unusedOut',
			'--package-root=corelib=$coreDir',
			'--dependency-root=$coreDir',
			corePath
		]);
		assert(coreReq.compileUnit == "corelib" && coreReq.noOutput,
			"--compile-unit must set compileUnit and noOutput");
		CompilerDriver.compileUnit(coreReq, _ -> {}, new CompilerSession(COMPILER_VERSION));
		assert(!FileSystem.exists(unusedOut), "--compile-unit must not emit a backend binary");
		assert(FileSystem.exists(Path.join([cacheDir, "stdlib"])),
			"--compile-unit must populate stdlib in unit cache");
		assert(FileSystem.exists(Path.join([cacheDir, "corelib"])),
			"--compile-unit=corelib must populate corelib in unit cache");
		assert(FileSystem.exists(coreStamp)
			&& StringTools.endsWith(StringTools.trim(File.getContent(coreStamp)), ".hxcu"),
			"--unit-stamp must record the resolved .hxcu path for corelib");

		var mathReq = CompilerArguments.parse([
			"--stdlib=stdlib",
			"--compile-unit=mathlib",
			'--unit-cache=$cacheDir',
			'--unit-stamp=$mathStamp',
			'--output=$unusedOut',
			'--package-root=corelib=$coreDir',
			'--package-root=mathlib=$mathDir',
			'--dependency-root=$coreDir',
			'--dependency-root=$mathDir',
			corePath,
			mathPath
		]);
		CompilerDriver.compileUnit(mathReq, _ -> {}, new CompilerSession(COMPILER_VERSION));
		assert(!FileSystem.exists(unusedOut), "--compile-unit=mathlib must not emit a backend binary");
		assert(FileSystem.exists(Path.join([cacheDir, "mathlib"])),
			"--compile-unit=mathlib must populate mathlib in unit cache");
		assert(FileSystem.exists(mathStamp)
			&& StringTools.endsWith(StringTools.trim(File.getContent(mathStamp)), ".hxcu"),
			"--unit-stamp must record the resolved .hxcu path for mathlib");

		// 2. Compile AppTwo from the cache, passing pre-resolved --unit-input stamps.
		var outUncached = Path.join([workDir, "app2-uncached.hl"]);
		var outCached = Path.join([workDir, "app2-cached.hl"]);
		var uncachedReq = CompilerArguments.parse([
			"--stdlib=stdlib",
			'--root=$appTwoDir',
			'--package-root=corelib=$coreDir',
			'--package-root=mathlib=$mathDir',
			'--dependency-root=$coreDir',
			'--dependency-root=$mathDir',
			"--entry=app2.AppTwo",
			'--output=$outUncached',
			"--unit-cache=off",
			appTwoPath
		]);
		CompilerDriver.compile(uncachedReq, _ -> {}, new CompilerSession(COMPILER_VERSION));

		var cachedReq = CompilerArguments.parse([
			"--stdlib=stdlib",
			'--root=$appTwoDir',
			'--package-root=corelib=$coreDir',
			'--package-root=mathlib=$mathDir',
			'--dependency-root=$coreDir',
			'--dependency-root=$mathDir',
			"--entry=app2.AppTwo",
			'--output=$outCached',
			'--unit-cache=$cacheDir',
			'--unit-input=$coreStamp',
			'--unit-input=$mathStamp',
			appTwoPath
		]);
		var cachedRes = CompilerDriver.compile(cachedReq, _ -> {}, new CompilerSession(COMPILER_VERSION));
		assert(restoredModules(cachedRes) > 0,
			"units compiled apart must still restore cached modules");
		assert(File.getBytes(outUncached).compare(File.getBytes(outCached)) == 0,
			"units compiled apart must produce byte-identical .hl output");
	}

	/**
	 * A build that saves units keeps its functions for the next build and edits copies of them, where a build that saves none edits
	 * them in place: both must give the same program, here one whose struct has a constructor that branches.
	 */
	static function testSessionsOptimizeAsOneBuildDoes(workDir:String):Void {
		FileSystem.createDirectory(workDir);
		var main = Path.join([workDir, "Main.hx"]);
		File.saveContent(main,
			"struct Vector {\n\tpublic final x:Float;\n\tpublic final y:Float;\n\n"
			+ "\tpublic function new(x:Float, y:Float) {\n\t\tif (!Math.isFinite(x) || !Math.isFinite(y)) throw \"finite\";\n"
			+ "\t\tthis.x = x;\n\t\tthis.y = y;\n\t}\n\n"
			+ "\tpublic function length():Float\n\t\treturn Math.sqrt(x * x + y * y);\n\n"
			+ "\tpublic function normalized():Vector {\n\t\tfinal size = length();\n\t\treturn new Vector(x / size, y / size);\n\t}\n}\n\n"
			+ "function resolve(values:Array<Float>):Vector {\n\tif (values.length != 2) throw \"two\";\n"
			+ "\tfinal made = new Vector(values[0], values[1]);\n\tif (made.length() < 1e-12) throw \"zero\";\n"
			+ "\treturn made.normalized();\n}\n\n"
			+ "function main():Int\n\treturn resolve([3.0, 4.0]).x > 0.5 ? 1 : 0;\n");
		function build(name:String, keepSession:Bool):Bytes {
			var output = Path.join([workDir, name]);
			var arguments = [
				"--stdlib=stdlib", '--root=$workDir', "--entry=Main", '--output=$output',
				'--unit-cache=${keepSession ? Path.join([workDir, "units"]) : "off"}', main
			];
			if (!keepSession)
				arguments.push(compiler.CompileOptions.NO_KEEP_SESSION);
			CompilerDriver.compile(CompilerArguments.parse(arguments), _ -> {}, new CompilerSession(COMPILER_VERSION));
			return File.getBytes(output);
		}
		assert(build("one.hl", false).compare(build("session.hl", true)) == 0,
			"a build that saves units must give the program a build that saves none gives");
	}

	/**
	 * A package's units serve a program whose own types have a `@:using` the program that saved them knew nothing of: the package's
	 * bodies are not typed again.
	 */
	static function testUnitsServeProgramsWithOtherExtensions(workDir:String):Void {
		var lib = Path.join([workDir, "corelib"]),
			app = Path.join([workDir, "app"]),
			cache = Path.join([
				workDir,
				"units"
			]);
		for (directory in [workDir, lib, app])
			FileSystem.createDirectory(directory);
		var values = Path.join([lib, "Values.hx"]), main = Path.join([app, "Main.hx"]), bodies = 40;
		File.saveContent(values, "package corelib;\nclass Values {\n" + [
			for (index in 0...bodies)
				'\tpublic static function value$index(n:Int):Int\n\t\treturn n + '
				+ (index == 0 ? "1" : 'value${index - 1}(n)') + ";"
		].join("\n") + "\n}\n");
		function build(name:String, cache:String):compiler.Compiler.CompileResult
			return CompilerDriver.compile(CompilerArguments.parse([
				"--stdlib=stdlib", '--root=$app', '--package-root=corelib=$lib', '--dependency-root=$lib',
				"--entry=Main",
				'--output=${Path.join([workDir, name])}', '--unit-cache=$cache', main, values
			]), _ -> {}, new CompilerSession(COMPILER_VERSION));
		var call = 'corelib.Values.value${bodies - 1}(2)';
		File.saveContent(main, 'function main():Int\n\treturn $call;\n');
		build("plain.hl", cache);
		File.saveContent(main,
			"class Doubles {\n\tpublic static function doubled(box:Box):Int\n\t\treturn box.held * 2;\n}\n"
			+ "@:using(Main.Doubles) class Box {\n\tpublic final held:Int;\n\n\tpublic function new(held:Int)\n\t\tthis.held = held;\n}\n"
			+ 'function main():Int\n\treturn new Box($call).doubled();\n');
		build("uncached.hl", "off");
		var retyped = build("extended.hl", cache).metrics.retypedFunctions;
		assert(retyped < bodies,
			'a program with a @:using of its own must keep the units\' bodies, but typed $retyped');
		assert(File.getBytes(Path.join([workDir, "uncached.hl"])).compare(File.getBytes(Path.join([
			workDir,
			"extended.hl"
		]))) == 0,
			"a program with a @:using of its own must build the same from units");
	}

	/**
	 * A program that reads its code identities compiles a standard library module whose text the build makes. The units its build
	 * saves are found by the next one, which looks them up by the library's files.
	 */
	static function testUnitsFoundWithGeneratedText(workDir:String):Void {
		FileSystem.createDirectory(workDir);
		var main = Path.join([workDir, "Main.hx"]), cache = Path.join([workDir, "units"]);
		File.saveContent(main,
			'function main():Int\n\treturn std.build.CodeIdentity.ofModule("Main") == null ? 1 : 0;\n');
		function build(name:String, cache:String):compiler.Compiler.CompileResult
			return CompilerDriver.compile(CompilerArguments.parse([
				"--stdlib=stdlib", '--root=$workDir', "--entry=Main", '--output=${Path.join([workDir, name])}',
				'--unit-cache=$cache', main
			]), _ -> {}, new CompilerSession(COMPILER_VERSION));
		build("uncached.hl", "off");
		build("first.hl", cache);
		assert(restoredModules(build("second.hl", cache)) > 0,
			"a program reading its code identities must restore the units its last build saved");
		assert(File.getBytes(Path.join([workDir, "uncached.hl"]))
			.compare(File.getBytes(Path.join([workDir, "second.hl"]))) == 0,
			"a program reading its code identities must build the same from units");
	}

	/**
	 * In a chain of packages, each using the one before, every unit holds its own package alone: units stay small and
	 * cost the same to save however long the chain is, so a save's memory does not grow with what a package depends on. The
	 * standard library's unit names no package, though its generic functions were made for their types. A build that finds a unit
	 * gone makes the package again and builds what an uncached one does.
	 */
	static function testUnitsHoldOwnPackage(workDir:String):Void {
		FileSystem.createDirectory(workDir);
		var short = saveChain(Path.join([workDir, "short"]), 3), long = saveChain(Path.join([workDir, "long"]), 9);
		var perPackage = (long.saveBytes - short.saveBytes) / 6;
		assert(perPackage < SAVED_PACKAGE_BYTES,
			'saving one more package must allocate less than $SAVED_PACKAGE_BYTES bytes, not $perPackage');
		var last = unitBytes(long.cache, "chain8");
		assert(last < UNIT_BYTES,
			'the last package of a chain must not hold the ones before it: its unit has $last bytes, over $UNIT_BYTES');

		var libraries = FileSystem.readDirectory(Path.join([long.cache, "stdlib"]));
		assert(libraries.length == 1, "the chain must save one standard library unit");
		var library = compiler.modules.CompilationUnitCodec.decode(File.getBytes(Path.join([
			long.cache,
			"stdlib",
			libraries[0]
		])));
		for (needed in library.tables.requiredFunctions)
			assert(!StringTools.startsWith(needed.module, "chain"),
				'the standard library unit must not need the program\'s ${needed.module}');

		FileTree.removeAll(Path.join([long.cache, "chain4"])).unwrap();
		var result = long.build(long.cache);
		assert(restoredModules(result) > 0, "a build that lacks one unit must restore the others");
		assert(long.output(long.cache).compare(long.output("off")) == 0,
			"a build that lacks one unit must build what an uncached one does");
		assert(FileSystem.exists(Path.join([long.cache, "chain4"])), "the unit made again must be saved");
		assert(Lambda.count(long.build(long.cache).retyped, (name:String) -> StringTools.startsWith(name, "chain"))
			== 0,
			"a build that finds every unit must not type the packages again");
	}

	/** Builds a program over `count` chained packages without units and with, for what saving them allocates. */
	static function saveChain(workDir:String, count:Int) {
		FileSystem.createDirectory(workDir);
		var paths:Array<String> = [], flags:Array<String> = [];
		for (index in 0...count) {
			var root = Path.join([workDir, 'chain$index']), path = Path.join([root, "Link.hx"]);
			FileSystem.createDirectory(root);
			var methods = [
				for (method in 0...40)
					'\tpublic static function step$method(value:Int):Int\n\t\treturn '
					+ (index == 0 ? 'value + $method' : 'chain${index - 1}.Link.step$method(value) + $method') + ";\n"
			];
			File.saveContent(path, 'package chain$index;\n\nclass Key {\n\tpublic final id:Int;\n'
				+ "\tpublic function new(id:Int)\n\t\tthis.id = id;\n}\n\nclass Link {\n"
				+ methods.join("")
				+ "\tpublic static function keys(value:Int):Int {\n"
				+ '\t\tvar keys = [for (id in 0...value) new Key(id)], names = [for (key in keys) \'k\' + key.id => key];\n'
				+ "\t\treturn keys.length + (names.exists(\'k1\') ? 1 : 0)"
				+ (index == 0 ? "" : ' + chain${index - 1}.Link.keys(value)') + ";\n\t}\n}\n");
			paths.push(path);
			flags.push('--package-root=chain$index=$root');
			flags.push('--dependency-root=$root');
		}
		var main = Path.join([workDir, "Main.hx"]), last = 'chain${count - 1}.Link';
		File.saveContent(main, 'function main():Int\n\treturn $last.keys(4) + $last.step1(2);\n');
		function outputPath(cache:String):String
			return Path.join([workDir, cache == "off" ? "uncached.hl" : "cached.hl"]);
		function build(cache:String):compiler.Compiler.CompileResult
			return CompilerDriver.compile(CompilerArguments.parse([
				"--stdlib=stdlib",
				'--root=$workDir',
				"--entry=Main",
				'--output=${outputPath(cache)}',
				'--unit-cache=$cache'
			].concat(flags).concat([main]).concat(paths)), _ -> {}, new CompilerSession(COMPILER_VERSION));
		function allocated(cache:String):Float {
			var before = std.memory.Collector.allocatedBytes();
			build(cache);
			return (std.memory.Collector.allocatedBytes() - before).toFloat();
		}
		var cache = Path.join([workDir, "units"]);
		// The first build of a process fills its shared tables.
		build("off");
		var uncached = allocated("off"), saving = allocated(cache);
		return {
			cache: cache,
			build: build,
			output: (which: String) -> File.getBytes(outputPath(which)),
			saveBytes: saving - uncached
		};
	}

	/** The size of the unit of package `name` in `cache`, which holds one of it. */
	static function unitBytes(cache:String, name:String):Int {
		var directory = Path.join([cache, name]), files = FileSystem.readDirectory(directory);
		assert(files.length == 1, 'the cache must hold one unit of $name');
		return FileSystem.stat(Path.join([directory, files[0]])).size;
	}

	static function testReadOnlyFallbackCache(workDir:String):Void {
		var srcDir = Path.join([workDir, "src"]);
		var roCacheDir = Path.join([workDir, "ro-cache"]);
		var localCacheDir = Path.join([workDir, "local-cache"]);
		var outSeed = Path.join([workDir, "seed.hl"]);
		var outFallback = Path.join([workDir, "fallback.hl"]);
		FileSystem.createDirectory(workDir);
		FileSystem.createDirectory(srcDir);
		var mainPath = Path.join([srcDir, "Main.hx"]);
		File.saveContent(mainPath, STDLIB_APP_V1);

		// 1. Populate the read-only seed cache.
		var seedReq = CompilerArguments.parse([
			"--stdlib=stdlib",
			'--root=$srcDir',
			"--entry=Main",
			'--output=$outSeed',
			'--unit-cache=$roCacheDir',
			mainPath
		]);
		CompilerDriver.compile(seedReq, _ -> {}, new CompilerSession(COMPILER_VERSION));
		assert(FileSystem.exists(Path.join([roCacheDir, "stdlib"])), "seed build must populate roCacheDir");

		// 2. Verify HAXEON_UNIT_CACHE_READONLY parsing and read-through hit from an empty local writable cache.
		var previousRo = Sys.getEnv(CompilationUnitCache.READONLY_ENV);
		try {
			var sep = Sys.systemName() == "Windows" ? ";" : ":";
			var parsed = CompilationUnitCache.parseReadOnlyRoots(roCacheDir + sep + " " + sep + roCacheDir,
				localCacheDir);
			assert(parsed.length == 1 && parsed[0] == roCacheDir,
				'parseReadOnlyRoots must trim and deduplicate entries, got ${parsed.join(",")}');

			Sys.putEnv(CompilationUnitCache.READONLY_ENV, roCacheDir);
			var layered = new CompilationUnitCache(localCacheDir);
			assert(layered.hasUnitDirectory("stdlib"),
				"layered cache must report stdlib directory from read-only fallback");

			var fallbackReq = CompilerArguments.parse([
				"--stdlib=stdlib",
				'--root=$srcDir',
				"--entry=Main",
				'--output=$outFallback',
				'--unit-cache=$localCacheDir',
				mainPath
			]);
			var fallbackRes = CompilerDriver.compile(fallbackReq, _ -> {}, new CompilerSession(COMPILER_VERSION));
			assert(restoredModules(fallbackRes) > 0,
				"read-only fallback cache must restore stdlib modules into fresh session");
			assert(File.getBytes(outSeed).compare(File.getBytes(outFallback)) == 0,
				"read-only fallback cache build must be byte-identical to seed build");

			// 3. Verify <HAXEON_SDK>/unit-cache is auto-discovered by defaultReadOnlyRoots when present.
			var fakeSdk = Path.join([workDir, "fake-sdk"]);
			var fakeSdkUnits = Path.join([fakeSdk, "unit-cache"]);
			FileSystem.createDirectory(fakeSdk);
			FileSystem.createDirectory(fakeSdkUnits);
			var prevSdk = Sys.getEnv("HAXEON_SDK");
			try {
				Sys.putEnv(CompilationUnitCache.READONLY_ENV, "");
				Sys.putEnv("HAXEON_SDK", fakeSdk);
				var autoRoots = CompilationUnitCache.defaultReadOnlyRoots(localCacheDir);
				assert(autoRoots.indexOf(fakeSdkUnits) >= 0,
					'defaultReadOnlyRoots must auto-include <HAXEON_SDK>/unit-cache, got ${autoRoots.join(",")}');
			} catch (error:Dynamic) {
				Sys.putEnv("HAXEON_SDK", prevSdk ?? "");
				throw error;
			}
			Sys.putEnv("HAXEON_SDK", prevSdk ?? "");
		} catch (error:Dynamic) {
			Sys.putEnv(CompilationUnitCache.READONLY_ENV, previousRo ?? "");
			throw error;
		}
		Sys.putEnv(CompilationUnitCache.READONLY_ENV, previousRo ?? "");
	}

	/**
	 * A unit holds its modules as typed, with what null safety found in them, so the null-safety rules that may reach its modules
	 * are in its key: a dependency built under "off" is not reused once its package is strict again, as a unit compile, a seed
	 * or a `--unit-input`, and is reused while the rules stay. A rule on another package keeps it from no unit.
	 */
	static function testNullSafetyRulesKeyUnits(workDir:String):Void {
		var appDir = Path.join([workDir, "app"]),
			libDir = Path.join([workDir, "nullkit"]),
			cacheDir = Path.join([workDir, "unit-cache"]),
			stamp = Path.join([workDir, "nullkit.hxcu.stamp"]),
			unusedOut = Path.join([workDir, "unit-unused.hl"]);
		FileSystem.createDirectory(appDir);
		FileSystem.createDirectory(libDir);
		var valuePath = Path.join([libDir, "Value.hx"]), mainPath = Path.join([appDir, "Main.hx"]);
		File.saveContent(valuePath, "package nullkit;\n\nclass Value {\n"
			+ "\tpublic static function size():Int {\n"
			+ "\t\tvar text:String = maybe();\n"
			+ "\t\treturn text.length;\n"
			+ "\t}\n"
			+ "\tstatic function maybe():Null<String>\n"
			+ "\t\treturn null;\n"
			+ "}\n");
		File.saveContent(mainPath, "function main():Int\n\treturn nullkit.Value.size();\n");
		var packageFlags = ['--root=$libDir', '--package-root=nullkit=$libDir', '--dependency-root=$libDir'];
		function unitCompile(rules:Array<String>):Void
			CompilerDriver.compileUnit(CompilerArguments.parse([
				"--stdlib=stdlib",
				"--compile-unit=nullkit",
				'--unit-cache=$cacheDir',
				'--unit-stamp=$stamp',
				'--output=$unusedOut'
			].concat(packageFlags)
				.concat(rules).concat([valuePath])), _ -> {}, new CompilerSession(COMPILER_VERSION));
		// As a build does, the app's request lists its packages' sources: a unit's bodies hold for the file names they were typed by.
		function appCompile(rules:Array<String>, unitInput:Bool):compiler.Compiler.CompileResult
			return CompilerDriver.compile(CompilerArguments.parse([
				"--stdlib=stdlib",
				'--root=$appDir',
				"--entry=Main",
				'--output=${Path.join([workDir, "app.hl"])}',
				'--unit-cache=$cacheDir'
			].concat(packageFlags)
				.concat(unitInput ? ['--unit-input=$stamp'] : []).concat(rules).concat([mainPath, valuePath])), _ -> {},
				new CompilerSession(COMPILER_VERSION));
		function reusesUnit(result:compiler.Compiler.CompileResult):Bool
			return restoredModules(result) > 0 && result.retyped.indexOf("nullkit.Value.size") < 0;
		function nullSafetyError(compile:() -> Void):Bool
			return try {
				compile();
				false;
			} catch (error:compiler.core.Diagnostic.CompileError) {
				StringTools.startsWith(error.diagnostic.message, "Null safety:");
			};
		var off = ["--null-safety=off:nullkit", "--null-safety=strict-threaded:elsewhere"];
		unitCompile(off);
		appCompile(off, true);
		assert(reusesUnit(appCompile(off, true)), "the app reuses the unit built under the rules it has");
		assert(reusesUnit(appCompile(off, false)), "a fresh session seeds from the unit under the same rules");
		assert(reusesUnit(appCompile(["--null-safety=off:nullkit"], true)),
			"a rule that reaches none of the unit's modules does not keep it from being reused");
		assert(nullSafetyError(() -> unitCompile([])),
			"a unit compile under strict rules checks the unit again, not reusing the one built under off");
		assert(nullSafetyError(() -> appCompile([], false)),
			"a build under strict rules does not seed from the unit built under off");
		assert(nullSafetyError(() -> appCompile([], true)),
			"a build under strict rules does not load the unit built under off from its stamp");
		unitCompile(off);
		assert(reusesUnit(appCompile(off, true)), "the unit built under off again is reused under off");
	}

	/**
	 * A `@:wire` class or enum with parameterized metadata (`@:id(1)`, `@:rename("...")`) stored in a compilation unit or
	 * query store must keep its metadata arguments and spans when reused by downstream projects, and a `--no-keep-session`
	 * request on a `CompilerSession` must not mutate a retained session's AST metadata in place.
	 */
	static function testWireMetadataPreservedAcrossUnitReuse(workDir:String):Void {
		var libDir = Path.join([workDir, "wirelib"]),
			appADir = Path.join([workDir, "appA"]),
			appBDir = Path.join([workDir, "appB"]),
			cacheDir = Path.join([workDir, "cache"]),
			stamp = Path.join([workDir, "wirelib.hxcu.stamp"]),
			unusedOut = Path.join([workDir, "unused.hl"]);
		for (dir in [workDir, libDir, appADir, appBDir])
			FileSystem.createDirectory(dir);
		var msgPath = Path.join([libDir, "WireMsg.hx"]),
			appAPath = Path.join([appADir, "MainA.hx"]),
			appBPath = Path.join([appBDir, "MainB.hx"]);
		File.saveContent(msgPath, "package wirelib;\n"
			+ "@:wire class WireMsg {\n"
			+ "\t@:id(1) public var code:Int;\n"
			+ "\t@:id(2) @:rename(\"msg\") public var text:String;\n"
			+ "\tpublic function new(code:Int, text:String) {\n"
			+ "\t\tthis.code = code;\n"
			+ "\t\tthis.text = text;\n"
			+ "\t}\n"
			+ "}\n"
			+ "@:wire enum WireEvt {\n"
			+ "\t@:id(1) Ping(v:Int);\n"
			+ "\t@:id(2) @:rename(\"p\") Pong(s:String);\n"
			+ "}\n");
		File.saveContent(appAPath, "import wirelib.WireMsg;\n"
			+ "class MainA {\n"
			+ "\tpublic static function main():Int {\n"
			+ "\t\tvar m = new WireMsg(1, \"a\");\n"
			+ "\t\treturn m.code;\n"
			+ "\t}\n"
			+ "}\n");
		File.saveContent(appBPath, "import wirelib.WireMsg;\n"
			+ "import wirelib.WireMsg.WireEvt;\n"
			+ "import std.wire.MessagePack;\n"
			+ "import std.wire.JsonWire;\n"
			+ "class MainB {\n"
			+ "\tpublic static function main():Int {\n"
			+ "\t\tvar m = new WireMsg(42, \"hi\");\n"
			+ "\t\tvar dm = MessagePack.decode<WireMsg>(MessagePack.encode(m)).unwrap();\n"
			+ "\t\tvar jm = JsonWire.decode<WireMsg>(JsonWire.encode(m)).unwrap();\n"
			+ "\t\tvar e:WireEvt = Pong(\"ok\");\n"
			+ "\t\tvar je = JsonWire.encode(e);\n"
			+ "\t\treturn dm.code == 42 && jm.text == \"hi\" && je.indexOf(\"2:p\") >= 0 ? 42 : 1;\n"
			+ "\t}\n"
			+ "}\n");
		var packageFlags = [
			"--build-mode=development",
			'--root=$libDir',
			'--package-root=wirelib=$libDir',
			'--dependency-root=$libDir'
		];
		CompilerDriver.compileUnit(CompilerArguments.parse([
			"--stdlib=stdlib",
			"--compile-unit=wirelib",
			'--unit-cache=$cacheDir',
			'--unit-stamp=$stamp',
			'--output=$unusedOut'
		].concat(packageFlags).concat([msgPath])), _ -> {}, new CompilerSession(COMPILER_VERSION));

		var resultA = CompilerDriver.compile(CompilerArguments.parse([
			"--stdlib=stdlib",
			'--root=$appADir',
			"--entry=MainA",
			'--output=${Path.join([workDir, "appA.hl"])}',
			'--unit-cache=$cacheDir',
			'--unit-input=$stamp'
		].concat(packageFlags).concat([appAPath])), _ -> {}, new CompilerSession(COMPILER_VERSION));
		assert(restoredModules(resultA) > 0, "appA must seed wirelib from unit cache");

		function hasWireString(result:compiler.Compiler.CompileResult, needle:String):Bool {
			for (fn in result.ir.functions) {
				var body = fn.encodedBody();
				for (block in 0...body.blockCount()) {
					var row = body.firstRow(block);
					while (row >= 0) {
						if (body.opcode(row) == compiler.ir.IrOpcode.ConstString
							&& body.string(row) == needle)
							return true;
						row = body.nextRow(row);
					}
				}
			}
			return false;
		}

		var freshOut = Path.join([workDir, "appB-fresh.hl"]),
			cachedOut = Path.join([workDir, "appB.hl"]),
			sessionOut = Path.join([workDir, "appB-session.hl"]);
		var freshB = CompilerDriver.compile(CompilerArguments.parse([
			"--stdlib=stdlib",
			'--root=$appBDir',
			"--entry=MainB",
			'--output=$freshOut',
			"--unit-cache=off"
		].concat(packageFlags).concat([
			msgPath,
			appBPath
		])), _ -> {}, new CompilerSession(COMPILER_VERSION));
		var resultB = CompilerDriver.compile(CompilerArguments.parse([
			"--stdlib=stdlib",
			'--root=$appBDir',
			"--entry=MainB",
			'--output=$cachedOut',
			'--unit-cache=$cacheDir',
			'--unit-input=$stamp'
		].concat(packageFlags).concat([
			msgPath,
			appBPath
		])), _ -> {}, new CompilerSession(COMPILER_VERSION));
		assert(restoredModules(resultB) > 0, "appB must seed wirelib from unit cache");
		assert(File.getContent(freshOut + ".descriptors.json") == File.getContent(cachedOut + ".descriptors.json"),
			"appB descriptors must match fresh build");
		assert(hasWireString(resultB, "msg") && hasWireString(resultB, "2:p"),
			"appB must preserve @:id and @:rename metadata from cached wirelib unit");
		assert(hasWireString(freshB, "msg") && hasWireString(freshB, "2:p"),
			"fresh appB must emit @:id and @:rename wire keys");

		// Mixing a --no-keep-session request on the same CompilerSession must not strip metadata on cached ASTs.
		var sharedSession = new CompilerSession(COMPILER_VERSION);
		var baseArgs = [
			"--stdlib=stdlib",
			'--root=$appBDir',
			"--entry=MainB",
			'--output=$sessionOut',
			"--unit-cache=off"
		].concat(packageFlags).concat([
			msgPath,
			appBPath
		]);
		CompilerDriver.compile(CompilerArguments.parse(baseArgs), _ -> {}, sharedSession);
		CompilerDriver.compile(CompilerArguments.parse(baseArgs.concat([compiler.CompileOptions.NO_KEEP_SESSION])),
			_ -> {}, sharedSession);
		var afterNoKeep = CompilerDriver.compile(CompilerArguments.parse(baseArgs), _ -> {}, sharedSession);
		assert(hasWireString(afterNoKeep, "msg") && hasWireString(afterNoKeep, "2:p"),
			"warm compile after --no-keep-session on the same session must preserve @:id and @:rename metadata");
	}

	/**
	 * Restoring a class from a stored compilation unit strips its field initializer bodies (`hasStoredInitializer = true`,
	 * `initializer = null`) and seeds unannotated fields as `Known(type)`. When a downstream project types that class's
	 * constructor, both annotated and unannotated stripped field initializers must hydrate cleanly and run at construction.
	 */
	static function testStoredFieldInitializerHydration(workDir:String):Void {
		var libDir = Path.join([workDir, "initlib"]),
			appDir = Path.join([workDir, "app"]),
			cacheDir = Path.join([workDir, "cache"]),
			stamp = Path.join([workDir, "initlib.hxcu.stamp"]),
			unusedOut = Path.join([workDir, "unused.hl"]);
		for (dir in [workDir, libDir, appDir])
			FileSystem.createDirectory(dir);
		var libPath = Path.join([libDir, "Cursor.hx"]),
			appPath = Path.join([appDir, "Main.hx"]);
		File.saveContent(libPath,
			"package initlib;\n\n"
			+ "class Cursor {\n"
			+ "\tpublic var low:Int = -1;\n"
			+ "\tpublic var pos = 43;\n"
			+ "\tpublic final tag:Int;\n"
			+ "\tpublic function new(tag:Int) {\n"
			+ "\t\tthis.tag = tag;\n"
			+ "\t}\n"
			+ "}\n");
		File.saveContent(appPath,
			"import initlib.Cursor;\n"
			+ "class Main {\n"
			+ "\tpublic static function main():Int {\n"
			+ "\t\tvar c = new Cursor(0);\n"
			+ "\t\treturn c.low + c.pos + c.tag;\n"
			+ "\t}\n"
			+ "}\n");
		var packageFlags = [
			"--build-mode=development",
			'--root=$libDir',
			'--package-root=initlib=$libDir',
			'--dependency-root=$libDir'
		];
		CompilerDriver.compileUnit(CompilerArguments.parse([
			"--stdlib=stdlib",
			"--compile-unit=initlib",
			'--unit-cache=$cacheDir',
			'--unit-stamp=$stamp',
			'--output=$unusedOut'
		].concat(packageFlags).concat([libPath])), _ -> {}, new CompilerSession(COMPILER_VERSION));

		var result = CompilerDriver.compile(CompilerArguments.parse([
			"--stdlib=stdlib",
			'--root=$appDir',
			"--entry=Main",
			'--output=${Path.join([workDir, "app.hl"])}',
			'--unit-cache=$cacheDir',
			'--unit-input=$stamp'
		].concat(packageFlags).concat([
			libPath,
			appPath
		])), _ -> {}, new CompilerSession(COMPILER_VERSION));
		assert(restoredModules(result) > 0, "app must restore initlib from unit cache");
		assert(runIr(result) == 42,
			"hydrating annotated (low=-1) and unannotated (pos=43) stored field initializers must produce 42");
	}

	/**
	 * A dependency unit's cache key must hash only its own (and transitive deps') FFI files,
	 * not unrelated packages' `.hxi` interfaces passed in a downstream app compile.
	 */
	static function testCrossPackageFfiCacheReuse(workDir:String):Void {
		var coreDir = Path.join([workDir, "corelib", "src"]);
		var otherDir = Path.join([workDir, "otherpkg"]);
		var appDir = Path.join([workDir, "app", "src"]);
		var ffiOtherDir = Path.join([workDir, "build", "ffi", "otherpkg"]);
		var ffiCoreDir = Path.join([workDir, "build", "ffi", "corelib"]);
		var cacheDir = Path.join([workDir, "cache"]);
		FileSystem.createDirectory(workDir);
		FileSystem.createDirectory(Path.join([workDir, "corelib"]));
		FileSystem.createDirectory(coreDir);
		FileSystem.createDirectory(otherDir);
		FileSystem.createDirectory(Path.join([workDir, "app"]));
		FileSystem.createDirectory(appDir);
		FileSystem.createDirectory(Path.join([workDir, "build"]));
		FileSystem.createDirectory(Path.join([workDir, "build", "ffi"]));
		FileSystem.createDirectory(ffiOtherDir);
		FileSystem.createDirectory(ffiCoreDir);

		var corePath = Path.join([coreDir, "BaseMath.hx"]);
		var appPath = Path.join([appDir, "Main.hx"]);
		var otherHxi = Path.join([ffiOtherDir, "other.hxi"]);
		var coreHxi = Path.join([ffiCoreDir, "core.hxi"]);
		File.saveContent(corePath, CORELIB_BASE);
		File.saveContent(appPath,
			"import corelib.BaseMath;\nclass Main { public static function main():Int return BaseMath.double(20) + 2; }\n");
		File.saveContent(otherHxi, 'interface OtherNative @target("portable-abi64") @library("other") {}\n');
		File.saveContent(coreHxi, 'interface CoreNative @target("portable-abi64") @library("core") {}\n');

		var unusedOut = Path.join([workDir, "unused.hl"]);
		var coreStamp = Path.join([workDir, "corelib.stamp"]);
		var coreReq = CompilerArguments.parse([
			"--stdlib=stdlib",
			"--compile-unit=corelib",
			'--unit-cache=$cacheDir',
			'--unit-stamp=$coreStamp',
			'--output=$unusedOut',
			'--source-package=corelib=${Path.join([workDir, "corelib"])}',
			'--root=$coreDir',
			'--package-root=corelib=$coreDir',
			'--dependency-root=$coreDir',
			corePath
		]);
		CompilerDriver.compileUnit(coreReq, _ -> {}, new CompilerSession(COMPILER_VERSION));

		// Downstream app carries an unrelated `otherpkg` `.hxi` interface; `corelib` must still hit the cache!
		var appOut = Path.join([workDir, "app.hl"]);
		var appReq = CompilerArguments.parse([
			"--stdlib=stdlib",
			'--root=$appDir',
			'--root=$coreDir',
			'--source-package=corelib=${Path.join([workDir, "corelib"])}',
			'--source-package=otherpkg=$otherDir',
			'--package-root=corelib=$coreDir',
			'--dependency-root=$coreDir',
			'--ffi-interface=$otherHxi',
			"--entry=Main",
			'--output=$appOut',
			'--unit-cache=$cacheDir',
			'--unit-input=$coreStamp',
			corePath,
			appPath
		]);
		var appRes = CompilerDriver.compile(appReq, _ -> {}, new CompilerSession(COMPILER_VERSION));
		assert(restoredModules(appRes) > 0,
			"downstream app with unrelated otherpkg .hxi must still reuse cached corelib unit");
		assert(!Lambda.exists(appRes.retyped, fn -> StringTools.startsWith(fn, "corelib.BaseMath.")),
			'downstream app with unrelated otherpkg .hxi must not retype corelib.BaseMath (retyped=${appRes.retyped})');
		assert(runIr(appRes) == 42, "reused corelib unit must compute 42");

		// When corelib itself has an `.hxi` interface, adding it to the downstream request must invalidate the unit key.
		var appWithCoreHxi = CompilerArguments.parse([
			"--stdlib=stdlib",
			'--root=$appDir',
			'--root=$coreDir',
			'--source-package=corelib=${Path.join([workDir, "corelib"])}',
			'--source-package=otherpkg=$otherDir',
			'--package-root=corelib=$coreDir',
			'--dependency-root=$coreDir',
			'--ffi-interface=$coreHxi',
			'--ffi-interface=$otherHxi',
			"--entry=Main",
			'--output=${Path.join([workDir, "app-core-hxi.hl"])}',
			'--unit-cache=$cacheDir',
			'--unit-input=$coreStamp',
			corePath,
			appPath
		]);
		var resCoreHxi = CompilerDriver.compile(appWithCoreHxi, _ -> {}, new CompilerSession(COMPILER_VERSION));
		assert(restoredModules(resCoreHxi) < restoredModules(appRes),
			'adding corelib\'s own .hxi must invalidate corelib\'s cached unit key (with=${resCoreHxi.metrics.storedModulesRestored}, without=${appRes.metrics.storedModulesRestored})');
		assert(runIr(resCoreHxi) == 42, "cold fallback after corelib .hxi change must still compute 42");
	}

	/**
	 * A package may declare an interface outside its directory (`--ffi-owner`), and its unit may have another name than it: the
	 * file keys that package's unit, by which the program and the package's own compile agree on the units of all others. Prose that
	 * names a package makes it no dependency. A constant of the interface that changes is built anew wherever it is used.
	 */
	static function testFfiFilesKeyOwnersUnits(workDir:String):Void {
		var leaf = Path.join([workDir, "leaf"]),
			native = Path.join([workDir, "native-kit"]),
			app = Path.join([
				workDir,
				"app"
			]),
			bindings = Path.join([workDir, "bindings"]),
			cache = Path.join([workDir, "units"]),
			stamp = Path.join([
				workDir,
				"stamp"
			]),
			hxi = Path.join([bindings, "native.hxi"]);
		for (directory in [workDir, leaf, native, app, bindings])
			FileSystem.createDirectory(directory);
		var leafSource = Path.join([leaf, "Leaf.hx"]),
			nativeSource = Path.join([native, "Wrap.hx"]),
			main = Path.join([
				app,
				"Main.hx"
			]);
		File.saveContent(leafSource,
			"package leaf;\n/** Used by `nativeroot.Wrap`. */\nclass Leaf {\n\t// See nativeroot.Wrap.\n\tpublic static function twice(n:Int):Int\n\t\treturn n * 2;\n}\n");
		File.saveContent(nativeSource,
			"package nativeroot;\nimport NativeKit;\nclass Wrap {\n\tpublic static function level():Int\n\t\treturn NativeKitConstants.LEVEL;\n}\n");
		File.saveContent(main,
			"import NativeKit;\nfunction main():Int\n\treturn leaf.Leaf.twice(nativeroot.Wrap.level()) + NativeKitConstants.LEVEL;\n");
		function level(value:Int):Void
			File.saveContent(hxi,
				'interface NativeKit @target("portable") @library("native") {\n\tconst LEVEL = $value;\n}\n');
		final leafFlags = [
			"--stdlib=stdlib",
			'--source-package=leaf=$leaf',
			'--package-root=leaf=$leaf',
			'--dependency-root=$leaf'
		];
		final nativeFlags = [
			'--source-package=native-kit=$native',
			'--package-root=nativeroot=$native',
			'--dependency-root=$native',
			'--ffi-interface=$hxi',
			'--ffi-owner=native-kit=$hxi'
		];
		function unit(name:String, flags:Array<String>, sources:Array<String>):Void
			CompilerDriver.compileUnit(CompilerArguments.parse(flags.concat([
				'--compile-unit=$name',
				'--unit-cache=$cache',
				'--unit-stamp=$stamp',
				'--output=' + Path.join([workDir, "none.hl"])
			]).concat(sources)), _ -> {}, new CompilerSession(COMPILER_VERSION));
		function build(cache:String):{result:compiler.Compiler.CompileResult, bytes:Bytes} {
			var output = Path.join([workDir, "main.hl"]),
				result = CompilerDriver.compile(CompilerArguments.parse(leafFlags.concat(nativeFlags).concat([
					'--root=$app',
					"--entry=Main",
					'--output=$output',
					'--unit-cache=$cache',
					leafSource,
					nativeSource,
					main
				])), _ -> {}, new CompilerSession(COMPILER_VERSION));
			return {result: result, bytes: File.getBytes(output)};
		}
		function units(name:String):Int
			return Lambda.count(FileSystem.readDirectory(Path.join([cache, name])),
				file -> StringTools.endsWith(file, ".hxcu"));
		level(7);
		unit("leaf", leafFlags, [leafSource]);
		unit("nativeroot", leafFlags.concat(nativeFlags), [leafSource, nativeSource]);
		var first = build(cache);
		assert(units("leaf") == 1 && units("nativeroot") == 1,
			'the program must find the units of its packages\' own compiles (${units("leaf")} and ${units("nativeroot")} held)');
		assert(runIr(first.result) == 21, "the program must read the interface's constant");
		assert(first.bytes.compare(build("off").bytes) == 0, "the units must build the same program");
		level(8);
		var changed = build(cache);
		assert(runIr(changed.result) == 24, "a changed interface must reach every use of it");
		assert(changed.bytes.compare(build("off").bytes) == 0, "and build what a compile without units does");
		assert(units("leaf") == 1 && units("nativeroot") == 2, "it must key only its owner's unit anew");
	}

	/**
	 * When `scopeSourceRoots = false` (no `--package-root` flag), `CompilationUnitSession` must name the
	 * unit from its owning `--source-package` rather than guessing `shared` or `dep_src` and falling back
	 * to dumping every module in the build.
	 */
	static function testUnscopedSourcePackageNaming(workDir:String):Void {
		var kitDir = Path.join([workDir, "mykit"]);
		var kitSrc = Path.join([kitDir, "src"]);
		var sharedDir = Path.join([kitSrc, "shared"]);
		var appDir = Path.join([workDir, "app", "src"]);
		var cacheDir = Path.join([workDir, "cache"]);
		FileSystem.createDirectory(workDir);
		FileSystem.createDirectory(kitDir);
		FileSystem.createDirectory(kitSrc);
		FileSystem.createDirectory(sharedDir);
		FileSystem.createDirectory(Path.join([workDir, "app"]));
		FileSystem.createDirectory(appDir);

		var kitFile = Path.join([sharedDir, "Answer.hx"]);
		var appFile = Path.join([appDir, "Main.hx"]);
		File.saveContent(kitFile,
			"package shared;\nclass Answer { public static function value():Int return 42; }\n");
		File.saveContent(appFile,
			"import shared.Answer;\nclass Main { public static function main():Int return Answer.value(); }\n");

		var unusedOut = Path.join([workDir, "unused.hl"]);
		var kitStamp = Path.join([workDir, "mykit.stamp"]);
		var kitReq = CompilerArguments.parse([
			"--stdlib=stdlib",
			"--compile-unit=mykit",
			'--unit-cache=$cacheDir',
			'--unit-stamp=$kitStamp',
			'--output=$unusedOut',
			'--source-package=mykit=$kitDir',
			'--root=$kitSrc',
			'--dependency-root=$kitSrc',
			kitFile
		]);
		var discovered = CompilationUnitSession.discoverDependencyPackages(kitReq);
		assert(discovered.length == 1 && discovered[0].unitName == "mykit",
			'unscoped source root must use source-package name "mykit" (got ${[for (p in discovered) p.unitName]})');
		CompilerDriver.compileUnit(kitReq, _ -> {}, new CompilerSession(COMPILER_VERSION));
		assert(FileSystem.exists(Path.join([cacheDir, "mykit"])),
			"unscoped unit must be stored under cacheDir/mykit");
		assert(!FileSystem.exists(Path.join([cacheDir, "shared"])),
			"unscoped unit must not be stored under inferred module prefix shared/");
		assert(FileSystem.exists(kitStamp)
			&& StringTools.trim(File.getContent(kitStamp)).indexOf("/mykit/") >= 0,
			"--unit-stamp for unscoped package must point into mykit/");

		var appReq = CompilerArguments.parse([
			"--stdlib=stdlib",
			'--root=$appDir',
			'--root=$kitSrc',
			'--source-package=mykit=$kitDir',
			'--dependency-root=$kitSrc',
			"--entry=Main",
			'--output=${Path.join([workDir, "app.hl"])}',
			'--unit-cache=$cacheDir',
			'--unit-input=$kitStamp',
			kitFile,
			appFile
		]);
		var appRes = CompilerDriver.compile(appReq, _ -> {}, new CompilerSession(COMPILER_VERSION));
		assert(restoredModules(appRes) > 0, "downstream app must restore unscoped unit mykit from cache");
		assert(runIr(appRes) == 42, "restored unscoped unit mykit must compute 42");
	}

	/**
	 * A standard library unit serves programs that reach another part of the library than the one that saved it: what only the other
	 * program reached (bodies, the functions they call, the enum specializations they name) is left out, and what this one reaches
	 * through a stored body comes along, so each builds what it does without units.
	 */
	static function testUnitsServeOtherPrograms(workDir:String):Void {
		FileSystem.createDirectory(workDir);
		var programs = [
			// Reads the enum of a held value, which tests for every enum the program has: a specialization of `std.Result` only the
			// other program made added functions.
			"HeldEnum" => "enum Shade {\n\tDark;\n\tLight(level:Int);\n}\n"
				+ "function main():Int {\n\tvar held:Dynamic = Light(3);\n"
				+ "\treturn Type.enumIndex(held) + Type.enumParameters(held).length;\n}\n",
			// Reaches the service dispatcher's stored bodies through typing alone.
			"Dispatch" => "import std.rpc.ServiceDispatch;\ninterface Counter {\n\tfunction count(from:Int):Int;\n}\n"
				+ "class Shop implements Counter {\n\tpublic function new() {}\n\tpublic function count(from:Int):Int\n"
				+ "\t\treturn from + 1;\n}\n"
				+ "function main():Int\n\treturn ServiceDispatch.of<Counter>(new Shop()).length;\n",
			"Structures" => "typedef Place = {x:Float, y:Float, name:String};\n"
				+ "class Box {\n\tpublic var held:Place;\n\tpublic var list:Array<Place> = [];\n\n"
				+ "\tpublic function new(held:Place)\n\t\tthis.held = held;\n}\n"
				+ "function make(i:Int):Place\n\treturn {x: i * 1.0, y: 2.0, name: \"n\" + i};\n"
				+ "function main():Int {\n\tvar box = new Box(make(3)), places = new Map<String, Place>(), sum = 0.0;\n"
				+ "\tfor (i in 0...5)\n\t\tbox.list.push(make(i));\n"
				+ "\tfor (place in box.list)\n\t\tplaces.set(place.name, place);\n"
				+ "\tfor (name => place in places)\n\t\tsum += place.x + name.length;\n"
				+ "\tvar held:Dynamic = box.held;\n\treturn Std.int(sum) + Std.string(held.name).length;\n}\n"
		];
		function request(name:String, output:String, cache:String, ?unit:String):compiler.driver.CompilerRequest
			return CompilerArguments.parse([
				"--stdlib=stdlib",
				"--compat=haxe",
				'--root=$workDir',
				'--entry=$name',
				'--output=${Path.join([workDir, output])}',
				'--unit-cache=$cache'
			].concat(unit == null ? [] : ['--compile-unit=$unit']).concat([Path.join([
				workDir,
				'$name.hx'
			])]));
		function build(name:String, output:String, cache:String):compiler.Compiler.CompileResult
			return CompilerDriver.compile(request(name, output, cache), _ -> {}, new CompilerSession(COMPILER_VERSION));
		File.saveContent(Path.join([workDir, "StdlibSeed.hx"]), cli.dev.StdlibStoreBuild.SEED_SOURCE);
		File.saveContent(Path.join([workDir, "Empty.hx"]), "function main():Int\n\treturn 0;\n");
		var ofProgram = Path.join([workDir, "of-program"]), ofLibrary = Path.join([workDir, "of-library"]);
		build("StdlibSeed", "seed.hl", ofProgram);
		CompilerDriver.compileUnit(request("Empty", "empty.hl", ofLibrary, "stdlib"), _ -> {},
			new CompilerSession(COMPILER_VERSION));
		for (name => source in programs) {
			File.saveContent(Path.join([workDir, '$name.hx']), source);
			build(name, "uncached.hl", "off");
			var uncached = File.getBytes(Path.join([workDir, "uncached.hl"]));
			for (cache in [ofProgram, ofLibrary]) {
				var result = build(name, "cached.hl", cache);
				assert(restoredModules(result) > 0,
					'$name must restore library modules from ${Path.withoutDirectory(cache)}');
				assert(uncached.compare(File.getBytes(Path.join([workDir, "cached.hl"]))) == 0,
					'$name must build the same from the unit ${Path.withoutDirectory(cache)}');
			}
		}
	}

	/**
	 * The units one build saves stay within the cache's byte limit together, though the build keeps every key it used: those that do
	 * not fit are not saved, and a later build types them.
	 */
	static function testSavedUnitsStayWithinCap(workDir:String):Void {
		var chain = saveChain(workDir, 5), session = new CompilerSession(COMPILER_VERSION);
		function size(cache:String):Int {
			var bytes = 0;
			if (FileSystem.exists(cache))
				for (unit in FileSystem.readDirectory(cache))
					for (file in FileSystem.readDirectory(Path.join([cache, unit])))
						bytes += FileSystem.stat(Path.join([cache, unit, file])).size;
			return bytes;
		}
		var paths = [for (index in 0...5) Path.join([workDir, 'chain$index'])],
			request = CompilerArguments.parse([
				"--stdlib=stdlib",
				'--root=$workDir',
				"--entry=Main",
				'--output=${Path.join([workDir, "session.hl"])}',
				'--unit-cache=${Path.join([workDir, "session-units"])}'
			].concat([for (index => root in paths) '--package-root=chain$index=$root'])
				.concat([for (root in paths) '--dependency-root=$root'])
				.concat([Path.join([workDir, "Main.hx"])])
				.concat([for (root in paths) Path.join([root, "Link.hx"])]));
		CompilerDriver.compile(request, _ -> {}, session);
		var active = @:privateAccess session.compiler;
		if (active == null)
			throw new InternalError("CompilationUnitReuseMain failed: the session must keep its compiler");
		var whole = size(chain.cache), library = unitBytes(chain.cache, "stdlib");
		// Room for the library and one or two of the packages.
		var limit = library + Std.int((whole - library) / 2), capped = Path.join([workDir, "capped"]);
		var saved = CompilationUnitSession.saveUnits(request, active.state, capped, COMPILER_VERSION, [],
			message -> assert(false, message), limit);
		assert(saved != null, "a save that does not fit its limit must not fail");
		assert(size(capped) > library && size(capped) <= limit,
			'units must be saved up to the limit: ${size(capped)} bytes of $limit, $whole without one');
		var result = chain.build(capped);
		assert(restoredModules(result) > 0, "a build must restore the units that fit");
		assert(chain.output(capped).compare(chain.output("off")) == 0,
			"a build that finds some units must build the same");
		var none = Path.join([workDir, "none"]);
		CompilationUnitSession.saveUnits(request, active.state, none, COMPILER_VERSION, [], null, 1024);
		assert(size(none) <= 1024, 'no unit fits 1024 bytes, but the cache holds ${size(none)}');
	}

	/**
	 * A unit whose package compiled whole without a warning answers the next `--compile-unit` of it, stamp and all, with nothing
	 * compiled; a changed source or warning level compiles again, and so does a package that has warnings to report, or a unit
	 * that only a program's build saved.
	 */
	static function testCheckedUnitsAnswer(workDir:String):Void {
		var lib = Path.join([workDir, "lib"]),
			app = Path.join([workDir, "app"]),
			stamp = Path.join([
				workDir,
				"lib.stamp"
			]),
			source = Path.join([lib, "Sum.hx"]),
			main = Path.join([app, "Main.hx"]);
		for (directory in [workDir, lib, app])
			FileSystem.createDirectory(directory);
		function sum(body:String):Void
			File.saveContent(source,
				'package sums;\nclass Sum {\n\tpublic static function of(a:Int, b:Int):Int {\n\t\t$body\n\t}\n}\n');
		final common = ["--stdlib=stdlib", '--package-root=sums=$lib', '--dependency-root=$lib'];
		function unit(cache:String, ?rule:String):{compiled:Int, warned:Int} {
			if (FileSystem.exists(stamp))
				FileSystem.deleteFile(stamp);
			var warned = 0;
			var result = CompilerDriver.compileUnit(CompilerArguments.parse(common.concat([
				"--compile-unit=sums",
				'--unit-cache=$cache',
				'--unit-stamp=$stamp',
				'--output=' + Path.join([workDir, "none.hl"])
			]).concat(rule == null ? [] : [rule]).concat([source])), _ -> {}, new CompilerSession(COMPILER_VERSION),
				null, _ -> warned++);
			var held = StringTools.trim(File.getContent(stamp));
			assert(StringTools.endsWith(held, ".hxcu") && FileSystem.exists(held), "a unit's stamp must name its file");
			return {compiled: result.moduleNames.length, warned: warned};
		}
		var cache = Path.join([workDir, "units"]);
		sum("return a + b;");
		assert(unit(cache).compiled > 0, "a unit no cache holds must compile");
		assert(unit(cache).compiled == 0, "a checked unit must answer from the cache");
		assert(unit(cache, "--warning=unused-local=error").compiled > 0,
			"other warning levels must check the package again");
		sum("return b + a + 1;");
		assert(unit(cache).compiled > 0, "a changed package must compile");
		assert(unit(cache).compiled == 0, "the changed unit must answer from the cache");
		sum("var unused = a;\n\t\treturn b;");
		for (repeat in 0...2) {
			var warns = unit(cache);
			assert(warns.compiled > 0 && warns.warned > 0,
				'compile $repeat of a package with warnings must report them');
		}
		sum("return a * b;");
		File.saveContent(main, "function main():Int\n\treturn sums.Sum.of(2, 3);\n");
		var shared = Path.join([workDir, "of-program"]);
		CompilerDriver.compile(CompilerArguments.parse(common.concat([
			'--root=$app',
			"--entry=Main",
			'--output=' + Path.join([workDir, "main.hl"]),
			'--unit-cache=$shared',
			main,
			source
		])), _ -> {}, new CompilerSession(COMPILER_VERSION));
		assert(FileSystem.exists(Path.join([shared, "sums"])), "a program's build must save the package's unit");
		assert(unit(shared).compiled > 0, "a unit a program saved must not count as a checked package");
		assert(unit(shared).compiled == 0, "once checked, it must");
	}

	/**
	 * Builds repeated with unchanged sources: static and bound closures of library functions, and ones passed through a package, name
	 * their targets by function, which each warm build must find.
	 */
	static function testWarmCacheKeepsClosureTargets(workDir:String):Void {
		var app = Path.join([workDir, "app"]), lib = Path.join([workDir, "lib"]), cache = Path.join([workDir, "units"]);
		for (directory in [workDir, app, lib])
			FileSystem.createDirectory(directory);
		var hooks = Path.join([lib, "Hooks.hx"]), main = Path.join([app, "Main.hx"]);
		File.saveContent(hooks, "package hooks;\n\nimport std.regex.Regex;\n\nclass Hooks {\n"
			+ "\tstatic final parse:String->Bool = matches;\n\n"
			+ "\tstatic function matches(text:String):Bool\n\t\treturn Regex.compile(\"^[a-z]+$\").unwrap().isMatch(text);\n\n"
			+ "\tpublic static function each<T>(values:Array<T>, step:T->Int):Int {\n\t\tvar sum = 0;\n"
			+ "\t\tfor (value in values)\n\t\t\tsum += step(value);\n\t\treturn sum;\n\t}\n\n"
			+ "\tpublic static function length(text:String):Int\n\t\treturn parse(text) ? text.length : 0;\n}\n");
		File.saveContent(main,
			"import hooks.Hooks;\nclass Counter {\n\tvar total = 0;\n\n\tpublic function new() {}\n\n"
			+ "\tpublic function add(value:Int):Int\n\t\treturn total += value;\n}\n"
			+ "function main():Int {\n\tvar counter = new Counter(), format:Int->String = value -> \"n\" + value;\n"
			+ "\treturn Hooks.each([\"ab\", \"cde\"], Hooks.length) + Hooks.each([1, 2], counter.add) + format(12).length;\n}\n");
		function build(cache:String):{result:compiler.Compiler.CompileResult, bytes:Bytes} {
			var output = Path.join([workDir, "main.hl"]),
				result = CompilerDriver.compile(CompilerArguments.parse([
					"--stdlib=stdlib",
					'--root=$app',
					'--package-root=hooks=$lib',
					'--dependency-root=$lib',
					"--entry=Main",
					'--output=$output',
					'--unit-cache=$cache',
					main,
					hooks
				]), _ -> {}, new CompilerSession(COMPILER_VERSION));
			return {result: result, bytes: File.getBytes(output)};
		}
		var uncached = build("off").bytes;
		assert(build(cache).bytes.compare(uncached) == 0, "the build that saves the units must build the same");
		for (repeat in 1...3) {
			var warm = build(cache);
			assert(restoredModules(warm.result) > 0, 'warm build $repeat must restore units');
			assert(warm.bytes.compare(uncached) == 0, 'warm build $repeat must build the same');
		}
	}

	static function restoredModules(result:compiler.Compiler.CompileResult):Int {
		var report = result.metrics.storedModulesRestored;
		return report == null ? 0 : Std.parseInt(report.split(" ")[0]) ?? 0;
	}

	static function sameBytes(left:compiler.Compiler.CompileResult, right:compiler.Compiler.CompileResult):Bool
		return BackendArtifacts.hashLinkBytes(BackendArtifacts.hashLink(left.artifact))
			.sameBytes(BackendArtifacts.hashLinkBytes(BackendArtifacts.hashLink(right.artifact)));

	static function runIr(result:compiler.Compiler.CompileResult):Int
		return new IrInterpreter(result.ir).run("Main.main");

	static function assert(condition:Bool, message:String):Void {
		if (!condition)
			throw new InternalError("CompilationUnitReuseMain failed: " + message);
	}
}
