import LspTestSupport.byteOf;
import compiler.backend.BackendTargets;
import compiler.core.Diagnostic.CompileError;
import compiler.core.Paths;
import compiler.driver.CompilerArguments;
import compiler.driver.CompilerDriver;
import compiler.driver.CompilerSession;
import compiler.driver.QueryStoreFiles;
import compiler.service.LanguageService;
import platform.HostFiles;
import runtime.SystemRandom;
import std.process.Environment;
import std.time.Clock;

/**
 * Verifies that `LanguageService` warm-boots read-only from a disk build cache (`<project>/.haxeon/queries`,
 * `--build-cache` / `HAXEON_BUILD_CACHE`) or compilation unit cache (`--unit-cache` / `HAXEON_UNIT_CACHE`), reuses stored
 * modules (typing significantly fewer functions than a cold `LanguageService`), never writes or locks the store directory,
 * and produces identical diagnostics, hover, go-to-definition, document symbols, references, and incremental edits.
 */
class LanguageServiceBuildCacheMain {
	static function main():Void {
		// Each step names its caches itself. The environment's come before the project's, and `scripts/test.sh` gives every suite
		// a `HAXEON_BUILD_CACHE` of its own. Restore the original values on exit so the test worker's isolation check passes.
		var restoreEnv = driver.NamedMains.keeping([
			"HAXEON_BUILD_CACHE",
			"HAXEON_QUERY_STORE",
			"HAXEON_UNIT_CACHE",
			"HAXEON_UNIT_CACHE_READONLY"
		]);
		for (variable in ["HAXEON_BUILD_CACHE", "HAXEON_QUERY_STORE", "HAXEON_UNIT_CACHE",
			"HAXEON_UNIT_CACHE_READONLY"])
			Environment.setVariable(variable, "");
		var root = Paths.join([
			HostFiles.fullPath("."),
			"out",
			"lsp-build-cache-test-" + SystemRandom.next(0x3fffffff)
		]);
		HostFiles.createDirectory(root);
		var srcDir = Paths.join([root, "src"]);
		HostFiles.createDirectory(srcDir);
		var stores = Paths.join([root, ".haxeon", "queries"]);
		var unitCache = Paths.join([root, ".haxeon", "unit-cache"]);
		var stdlib = HostFiles.fullPath("stdlib");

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
			"\t\tvar trimmed = \" 123 \".trim();",
			"\t\treturn doubled + trimmed.byteLength();",
			"\t}",
			"}"
		].join("\n") + "\n";

		var mainSource = [
			"class Main {",
			"\tpublic static function main():Void {",
			"\t\tvar total = Helper.compute(21);",
			"\t\tprintln(total);",
			"\t}",
			"}"
		].join("\n") + "\n";

		var mathPath = Paths.join([srcDir, "MathUtil.hx"]);
		var helperPath = Paths.join([srcDir, "Helper.hx"]);
		var mainPath = Paths.join([srcDir, "Main.hx"]);
		HostFiles.writeText(mathPath, mathSource);
		HostFiles.writeText(helperPath, helperSource);
		HostFiles.writeText(mainPath, mainSource);

		try {
			// 1. Build the multi-module project once with a build cache, just like `haxeon build`.
			var session = new CompilerSession();
			var request = CompilerArguments.parse([
				"--target=hl",
				"--entry=Main",
				"--stdlib=" + stdlib,
				"--root=" + srcDir,
				"--output=" + Paths.join([root, "app.hl"]),
				"--build-cache=" + stores,
				"--unit-cache=" + unitCache,
				mathPath,
				helperPath,
				mainPath
			]);
			CompilerDriver.compile(request, _ -> {}, session);
			expect(session.saveQueryStore(request), "initial build should save query store");
			session.saveUnitCache(request);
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
				"cold LanguageService with --build-cache=off --unit-cache=off must not load store");
			var coldResult = cold.analyze("Main");
			var coldTyped = coldResult.frontendTypedFunctions ?? 0;
			expect(coldTyped > 5, "cold LanguageService should type stdlib + project functions, got " + coldTyped);

			var computeCallPos = byteOf(mainSource, "compute(21)") + 2;
			var totalVarPos = byteOf(mainSource, "total =") + 1;
			var doubleCallPos = byteOf(helperSource, "doubleValue(input)") + 2;

			var coldHoverCompute = cold.hover("Main.hx", computeCallPos);
			var coldHoverTotal = cold.hover("Main.hx", totalVarPos);
			var coldDefCompute = cold.definition("Main.hx", computeCallPos);
			var coldHoverDouble = cold.hover("Helper.hx", doubleCallPos);
			var coldDefDouble = cold.definition("Helper.hx", doubleCallPos);
			var coldRefsCompute = cold.references("Main.hx", computeCallPos);
			var coldMainSymbols = cold.documentSymbols("Main.hx");
			var coldHelperSymbols = cold.documentSymbols("Helper.hx");

			expect(coldHoverCompute != null && coldHoverCompute.contains("compute"),
				"cold hover on Helper.compute failed: " + coldHoverCompute);
			expect(coldHoverTotal != null && coldHoverTotal.contains("Int"),
				"cold hover on local total failed: " + coldHoverTotal);
			expect(coldDefCompute != null && coldDefCompute.path == "Helper.hx",
				"cold definition on Helper.compute should point to Helper.hx");
			expect(coldHoverDouble != null && coldHoverDouble.contains("doubleValue"),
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
				"\t\tprintln(bad);",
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
				"\t\tprintln(extra);",
				"\t}",
				"}"
			].join("\n") + "\n";
			warm.update("Main.hx", fixedMain, mainPath);
			warm.analyze("Main");
			var fixedMainState = warm.compiler.modules.get("Main");
			expect(fixedMainState != null && fixedMainState.diagnostics.length == 0,
				"incremental fix on warm LanguageService should clear diagnostics");
			var extraPos = byteOf(fixedMain, "extra =") + 1;
			var extraHover = warm.hover("Main.hx", extraPos);
			expect(extraHover != null && extraHover.contains("Int"),
				"hover on edited local extra should report Int, got " + extraHover);

			// 5. Unit-cache fallback when project build cache is disabled (--build-cache=off --unit-cache=<dir>).
			var unitWarm = new LanguageService(stdlib, null, true, "off", unitCache);
			loadSources(unitWarm);
			unitWarm.configure("test-project", "test-scope", defines);
			expect(unitWarm.storeLoaded, "LanguageService should fall back to --unit-cache when --build-cache=off");
			var unitResult = unitWarm.analyze("Main");
			expect((unitResult.frontendTypedFunctions ?? 0) < coldTyped,
				"unit-cache warm LanguageService should type fewer functions than cold");

			// The environment's build cache stands for the project's, which is what the clearing above is for.
			Environment.setVariable("HAXEON_BUILD_CACHE", Paths.join([root, "elsewhere"]));
			var overridden = new LanguageService(stdlib, null, true, null, "off");
			loadSources(overridden);
			overridden.configure("test-project", "test-scope", defines, null, "", null, null, null, null, null, null,
				[stores]);
			expect(!overridden.storeLoaded, "HAXEON_BUILD_CACHE should override the project build cache");
			Environment.setVariable("HAXEON_BUILD_CACHE", stores);
			var named = new LanguageService(stdlib, null, true, null, "off");
			loadSources(named);
			named.configure("test-project", "test-scope", defines);
			expect(named.storeLoaded, "LanguageService should load the build cache HAXEON_BUILD_CACHE names");
			Environment.setVariable("HAXEON_BUILD_CACHE", "");

			// 6. Fast single-file body-only edit accuracy, fallback, and latency on a multi-module workspace.
			verifyFastBodyEdits(stdlib, defines);

			println('LanguageServiceBuildCacheMain ok (coldTyped=$coldTyped, warmTyped=$warmTyped, restored=${warmResult.storedModulesRestored})');
			removeTree(root);
			restoreEnv();
		} catch (error:Dynamic) {
			removeTree(root);
			restoreEnv();
			throw error;
		}
	}

	static function verifyFastBodyEdits(stdlib:String, defines:Array<String>):Void {
		var fast = new LanguageService(stdlib, null, true, "off", "off");
		// doubleIt counts its calls: a pure function's body edit retypes its callers, whose facts may rest on its purity, and
		// leaves the fast path.
		var coreSource = [
			"class Core {",
			"\tstatic var calls = 0;",
			"\tpublic static function doubleIt(n:Int):Int {",
			"\t\tcalls++;",
			"\t\tvar result = n * 2;",
			"\t\treturn result;",
			"\t}",
			"\tpublic static function keepUntouched(v:String):Int {",
			"\t\tvar len = v.byteLength();",
			"\t\treturn len;",
			"\t}",
			"}"
		].join("\n") + "\n";
		fast.update("Core.hx", coreSource);

		var modCount = 40;
		var mainCalls:Array<String> = [];
		for (i in 0...modCount) {
			var name = 'Mod$i';
			var prev = i == 0 ? "Core.doubleIt(x)" : 'Mod${i - 1}.step(x)';
			var src = [
				'class $name {',
				'\tpublic static function step(x:Int):Int {',
				'\t\treturn $prev + $i;',
				'\t}',
				'}'
			].join("\n") + "\n";
			fast.update('$name.hx', src);
			if (i == modCount - 1)
				mainCalls.push('\t\tvar last = $name.step(1);');
		}
		var appSource = [
			"class App {",
			"\tpublic static function main():Void {",
			mainCalls.join("\n"),
			"\t\tvar check = Core.keepUntouched(\"abc\");",
			"\t\tprintln(last + check);",
			"\t}",
			"}"
		].join("\n") + "\n";
		fast.update("App.hx", appSource);
		fast.configure("fast-edit-test", "fast-edit-scope", defines);

		var initial = fast.analyze("App");
		expect(initial.moduleNames.length >= modCount + 2,
			"initial analysis should reach all modules, got " + initial.moduleNames.length);

		// No-op analysis should hit the zero-work fast path.
		var noop = fast.analyze("App");
		expect(fast.lastAnalysisBodyOnly && (noop.frontendTypedFunctions ?? -1) == 0,
			"no-op analyze should reuse warm state with 0 typed functions");

		// Single-file body edit in core module (40+ dependents): must hit fast path, preserve warm SemanticProgram,
		// and keep hover/completion/definition/references 100% accurate.
		var coreEdit1 = coreSource.replace("var result = n * 2;", "var result = n * 3;");
		fast.update("Core.hx", coreEdit1);
		var tEdit = Clock.unixTime();
		var coreRes = fast.analyze("Core");
		var coreEditMs = (Clock.unixTime() - tEdit) * 1000.0;
		expect(fast.lastAnalysisBodyOnly, "body-only edit in Core.hx should take the fast path");
		expect((coreRes.frontendTypedFunctions ?? 0) == 1,
			"body-only edit should type only the 1 changed function, got " + coreRes.frontendTypedFunctions);

		// Dependent App must NOT suffer a cold retype after Core's body-only edit.
		var appAfterCore = fast.analyze("App");
		expect(fast.lastAnalysisBodyOnly && (appAfterCore.frontendTypedFunctions ?? -1) == 0,
			"dependent App should stay warm after Core body-only edit, got typed="
			+ appAfterCore.frontendTypedFunctions);

		var resultPos = byteOf(coreEdit1, "result =") + 2;
		var resultHover = fast.hover("Core.hx", resultPos);
		expect(resultHover != null && resultHover.contains("Int"),
			"hover on edited local in Core.hx failed: " + resultHover);

		// Untouched method in Core.hx (lazily indexed on demand) must still answer hover accurately.
		var lenPos = byteOf(coreEdit1, "len =") + 1;
		var lenHover = fast.hover("Core.hx", lenPos);
		expect(lenHover != null && lenHover.contains("Int"),
			"hover on lazily-indexed untouched local in Core.hx failed: " + lenHover);

		// Completion on edited local must include it.
		var comp = fast.completeResult("Core.hx", resultPos, null, true);
		expect([for (item in comp.items) item.label].indexOf("result") >= 0,
			"completion on edited body should include local 'result'");

		// Cross-module references must remain accurate after fast body edit.
		var doubleDeclPos = byteOf(coreEdit1, "doubleIt(") + 2;
		var refs = fast.references("Core.hx", doubleDeclPos);
		expect(refs.length == 2, "references for Core.doubleIt should find declaration + call, got " + refs.length);

		// Body-only type error must report accurate diagnostics and recover cleanly when fixed.
		var coreBroken = coreSource.replace("var result = n * 2;", "var result:Int = \"oops\";");
		fast.update("Core.hx", coreBroken);
		var threw = false;
		try
			fast.analyze("Core")
		catch (_:CompileError)
			threw = true;
		var brokenState = fast.compiler.modules.get("Core");
		expect(threw && brokenState != null && brokenState.diagnostics.length > 0,
			"fast body edit with type error must report diagnostics");

		var coreEdit2 = coreSource.replace("var result = n * 2;", "var result = n * 4;");
		fast.update("Core.hx", coreEdit2);
		var fixedRes = fast.analyze("Core");
		var fixedState = fast.compiler.modules.get("Core");
		// The text with the error was kept, so the function after it moved: it is typed for its new place as well.
		expect(fast.lastAnalysisBodyOnly && fixedState != null && fixedState.diagnostics.length == 0
			&& (fixedRes.frontendTypedFunctions ?? 0) <= 2,
			"fixing body-only error should hit fast path and clear diagnostics, typed "
			+ fixedRes.frontendTypedFunctions);

		// Signature edit (Int -> String) MUST fall back to full analysis and report error in dependent Mod0!
		var coreSigChange = coreEdit1.replace("doubleIt(n:Int):Int", "doubleIt(n:Int):String");
		coreSigChange = coreSigChange.replace("return result;", "return '$result';");
		fast.update("Core.hx", coreSigChange);
		var sigFailed = false;
		try
			fast.analyze("App")
		catch (_:CompileError)
			sigFailed = true;
		expect(!fast.lastAnalysisBodyOnly && sigFailed,
			"signature edit must fall back to full analysis and catch type mismatch in dependent Mod0");

		println('verifyFastBodyEdits ok (coreEditMs=${Math.round(coreEditMs * 10) / 10}ms)');
	}

	static function expect(condition:Bool, message:String):Void {
		if (!condition)
			throw message;
	}

	static function removeTree(path:String):Void {
		removeTreeInner(path);
	}

	static function removeTreeInner(path:String):Void {
		if (!HostFiles.exists(path))
			return;
		if (HostFiles.isDirectory(path)) {
			for (entry in HostFiles.readDirectory(path))
				removeTreeInner(Paths.join([path, entry]));
			try
				HostFiles.deleteDirectory(path)
			catch (_:Exception) {}
		} else {
			try
				HostFiles.deleteFile(path)
			catch (_:Exception) {}
		}
	}
}
