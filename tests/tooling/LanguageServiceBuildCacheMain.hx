import compiler.backend.BackendTargets;
import compiler.core.Diagnostic.CompileError;
import compiler.service.LanguageService;
import compiler.tools.CompilerArguments;
import compiler.tools.CompilerDriver;
import compiler.tools.CompilerSession;
import compiler.tools.QueryStoreFiles;
import haxe.io.Path;
import sys.FileSystem;
import sys.io.File;

/**
 * Verifies that `LanguageService` warm-boots read-only from a disk build cache (`<project>/.haxeon/queries`,
 * `--build-cache` / `HAXEON_BUILD_CACHE`) or base cache (`--base-cache` / `HAXEON_BASE_CACHE`), reuses stored modules
 * (typing significantly fewer functions than a cold `LanguageService`), never writes or locks the store directory,
 * and produces identical diagnostics, hover, go-to-definition, document symbols, references, and incremental edits.
 */
class LanguageServiceBuildCacheMain {
	static function main():Void {
		var root = Path.join([
			FileSystem.fullPath("."),
			"out",
			"lsp-build-cache-test-" + Std.random(0x3fffffff)
		]);
		FileSystem.createDirectory(root);
		var srcDir = Path.join([root, "src"]);
		FileSystem.createDirectory(srcDir);
		var stores = Path.join([root, ".haxeon", "queries"]);
		var stdlib = FileSystem.fullPath("stdlib");

		var mathSource = [
			"class MathUtil {",
			"\tpublic static function doubleValue(n:Int):Int {",
			"\t\treturn Math.floor(n * 2.0);",
			"\t}",
			"}"
		].join("\n") + "\n";

		var helperSource = [
			"class Helper {",
			"\tpublic static function compute(input:Int):Int {",
			"\t\tvar doubled = MathUtil.doubleValue(input);",
			"\t\tvar trimmed = StringTools.trim(\" 123 \");",
			"\t\treturn doubled + trimmed.length;",
			"\t}",
			"}"
		].join("\n") + "\n";

		var mainSource = [
			"class Main {",
			"\tpublic static function main():Void {",
			"\t\tvar total = Helper.compute(21);",
			"\t\tSys.println(Std.string(total));",
			"\t}",
			"}"
		].join("\n") + "\n";

		var mathPath = Path.join([srcDir, "MathUtil.hx"]);
		var helperPath = Path.join([srcDir, "Helper.hx"]);
		var mainPath = Path.join([srcDir, "Main.hx"]);
		File.saveContent(mathPath, mathSource);
		File.saveContent(helperPath, helperSource);
		File.saveContent(mainPath, mainSource);

		try {
			// 1. Build the multi-module project once with a build cache, just like `haxeon build`.
			var session = new CompilerSession();
			var request = CompilerArguments.parse([
				"--target=hl",
				"--entry=Main",
				"--stdlib=" + stdlib,
				"--root=" + srcDir,
				"--output=" + Path.join([root, "app.hl"]),
				"--build-cache=" + stores,
				"--base-cache=off",
				mathPath,
				helperPath,
				mainPath
			]);
			CompilerDriver.compile(request, _ -> {}, session);
			expect(session.saveQueryStore(request), "initial build should save query store");
			var storeDirs = QueryStoreFiles.stores(stores);
			expect(storeDirs.length == 1, "expected 1 store directory in " + stores);
			var storeDir = storeDirs[0];
			var segmentCountBefore = QueryStoreFiles.count(storeDir);
			expect(segmentCountBefore == 1, "expected 1 segment written by build");

			var defines = BackendTargets.defines("hl");

			function loadSources(service:LanguageService):Void {
				service.update("MathUtil.hx", mathSource, mathPath);
				service.update("Helper.hx", helperSource, helperPath);
				service.update("Main.hx", mainSource, mainPath);
			}

			// 2. Cold LanguageService (caches explicitly off).
			var cold = new LanguageService(stdlib, null, true, "off", "off");
			loadSources(cold);
			cold.configure("test-project", "test-scope", defines, null, "", null, null, null, null, null, null,
				[stores]);
			expect(!cold.storeLoaded,
				"cold LanguageService with --build-cache=off --base-cache=off must not load store");
			var coldResult = cold.analyze("Main");
			var coldTyped = coldResult.frontendTypedFunctions ?? 0;
			expect(coldTyped > 5, "cold LanguageService should type stdlib + project functions, got " + coldTyped);

			var computeCallPos = mainSource.indexOf("compute(21)") + 2;
			var totalVarPos = mainSource.indexOf("total =") + 1;
			var doubleCallPos = helperSource.indexOf("doubleValue(input)") + 2;

			var coldHoverCompute = cold.hover("Main.hx", computeCallPos);
			var coldHoverTotal = cold.hover("Main.hx", totalVarPos);
			var coldDefCompute = cold.definition("Main.hx", computeCallPos);
			var coldHoverDouble = cold.hover("Helper.hx", doubleCallPos);
			var coldDefDouble = cold.definition("Helper.hx", doubleCallPos);
			var coldRefsCompute = cold.references("Main.hx", computeCallPos);
			var coldMainSymbols = cold.documentSymbols("Main.hx");
			var coldHelperSymbols = cold.documentSymbols("Helper.hx");

			expect(coldHoverCompute != null && coldHoverCompute.indexOf("compute") >= 0,
				"cold hover on Helper.compute failed: " + coldHoverCompute);
			expect(coldHoverTotal != null && coldHoverTotal.indexOf("Int") >= 0,
				"cold hover on local total failed: " + coldHoverTotal);
			expect(coldDefCompute != null && coldDefCompute.path == "Helper.hx",
				"cold definition on Helper.compute should point to Helper.hx");
			expect(coldHoverDouble != null && coldHoverDouble.indexOf("doubleValue") >= 0,
				"cold hover on MathUtil.doubleValue failed: " + coldHoverDouble);
			expect(coldDefDouble != null && coldDefDouble.path == "MathUtil.hx",
				"cold definition on MathUtil.doubleValue should point to MathUtil.hx");
			expect(coldRefsCompute.length == 2,
				"cold references for Helper.compute should find declaration + call, got " + coldRefsCompute.length);

			// 3. Warm-booted LanguageService pointed at the project build cache via configure(..., [stores]).
			var warm = new LanguageService(stdlib, null, true, null, "off");
			loadSources(warm);
			warm.configure("test-project", "test-scope", defines, null, "", null, null, null, null, null, null,
				[stores]);
			expect(warm.storeLoaded, "warm LanguageService should load the project build cache");
			var warmResult = warm.analyze("Main");
			var warmTyped = warmResult.frontendTypedFunctions ?? 0;
			expect(warmResult.storedModulesRestored != null,
				"warm LanguageService should report restored stored modules");
			expect(warmTyped < coldTyped,
				'warm LanguageService should type fewer functions than cold (warm=$warmTyped, cold=$coldTyped)');
			expect(QueryStoreFiles.count(storeDir) == segmentCountBefore,
				"warm LanguageService must never write segments to the build cache");

			// Diagnostics, hover, go-to-definition, document symbols, and references must match cold.
			var warmMainState = warm.compiler.modules.get("Main");
			var warmHelperState = warm.compiler.modules.get("Helper");
			expect(warmMainState != null && warmMainState.diagnostics.length == 0,
				"warm Main should have no diagnostics");
			expect(warmHelperState != null && warmHelperState.diagnostics.length == 0,
				"warm Helper should have no diagnostics");
			expect(warm.hover("Main.hx", computeCallPos) == coldHoverCompute,
				'warm hover on Helper.compute differs: ${warm.hover("Main.hx", computeCallPos)} vs $coldHoverCompute');
			expect(warm.hover("Main.hx", totalVarPos) == coldHoverTotal,
				'warm hover on local total differs: ${warm.hover("Main.hx", totalVarPos)} vs $coldHoverTotal');

			var warmDefCompute = warm.definition("Main.hx", computeCallPos);
			expect(warmDefCompute != null && coldDefCompute != null && warmDefCompute.path == coldDefCompute.path
				&& warmDefCompute.span.start == coldDefCompute.span.start
				&& warmDefCompute.span.end == coldDefCompute.span.end,
				"warm definition on Helper.compute should match cold");

			// Querying inside a restored, non-entry module (Helper.hx) must hydrate its bodies accurately.
			var warmHoverDouble = warm.hover("Helper.hx", doubleCallPos);
			expect(warmHoverDouble == coldHoverDouble,
				'warm hover on MathUtil.doubleValue differs: $warmHoverDouble vs $coldHoverDouble');
			var warmDefDouble = warm.definition("Helper.hx", doubleCallPos);
			expect(warmDefDouble != null && coldDefDouble != null && warmDefDouble.path == coldDefDouble.path
				&& warmDefDouble.span.start == coldDefDouble.span.start
				&& warmDefDouble.span.end == coldDefDouble.span.end,
				"warm definition on MathUtil.doubleValue should match cold");

			var warmRefsCompute = warm.references("Main.hx", computeCallPos);
			expect(warmRefsCompute.length == coldRefsCompute.length,
				'warm references count for Helper.compute differs: ${warmRefsCompute.length} vs ${coldRefsCompute.length}');

			var warmMainSymbols = warm.documentSymbols("Main.hx");
			var warmHelperSymbols = warm.documentSymbols("Helper.hx");
			expect(warmMainSymbols.length == coldMainSymbols.length
				&& warmHelperSymbols.length == coldHelperSymbols.length,
				"warm document symbols should match cold");

			// 4. Incremental edits on the warm-booted LanguageService must work accurately.
			var brokenMain = [
				"class Main {",
				"\tpublic static function main():Void {",
				"\t\tvar bad:Int = \"not an int\";",
				"\t\tSys.println(Std.string(bad));",
				"\t}",
				"}"
			].join("\n") + "\n";
			warm.update("Main.hx", brokenMain, mainPath);
			var failedEdit = false;
			try
				warm.analyze("Main")
			catch (_:CompileError)
				failedEdit = true;
			var brokenMainState = warm.compiler.modules.get("Main");
			expect(failedEdit && brokenMainState != null && brokenMainState.diagnostics.length > 0,
				"incremental type error edit on warm LanguageService must report diagnostics");

			var fixedMain = [
				"class Main {",
				"\tpublic static function main():Void {",
				"\t\tvar extra = Helper.compute(10);",
				"\t\tSys.println(Std.string(extra));",
				"\t}",
				"}"
			].join("\n") + "\n";
			warm.update("Main.hx", fixedMain, mainPath);
			warm.analyze("Main");
			var fixedMainState = warm.compiler.modules.get("Main");
			expect(fixedMainState != null && fixedMainState.diagnostics.length == 0,
				"incremental fix on warm LanguageService should clear diagnostics");
			var extraPos = fixedMain.indexOf("extra =") + 1;
			var extraHover = warm.hover("Main.hx", extraPos);
			expect(extraHover != null && extraHover.indexOf("Int") >= 0,
				"hover on edited local extra should report Int, got " + extraHover);

			// 5. Base-cache fallback when project build cache is disabled (--build-cache=off --base-cache=<dir>).
			var baseWarm = new LanguageService(stdlib, null, true, "off", stores);
			loadSources(baseWarm);
			baseWarm.configure("test-project", "test-scope", defines);
			expect(baseWarm.storeLoaded, "LanguageService should fall back to --base-cache when --build-cache=off");
			var baseResult = baseWarm.analyze("Main");
			expect((baseResult.frontendTypedFunctions ?? 0) < coldTyped,
				"base-cache warm LanguageService should type fewer functions than cold");

			Sys.println('LanguageServiceBuildCacheMain ok (coldTyped=$coldTyped, warmTyped=$warmTyped, restored=${warmResult.storedModulesRestored})');
			removeTree(root);
		} catch (error:Dynamic) {
			removeTree(root);
			throw error;
		}
	}

	static function expect(condition:Bool, message:String):Void {
		if (!condition)
			throw message;
	}

	static function removeTree(path:String):Void {
		if (!FileSystem.exists(path))
			return;
		if (FileSystem.isDirectory(path)) {
			for (entry in FileSystem.readDirectory(path))
				removeTree(Path.join([path, entry]));
			FileSystem.deleteDirectory(path);
		} else
			FileSystem.deleteFile(path);
	}
}
