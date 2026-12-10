import compiler.CompileOptions;
import compiler.Compiler;
import compiler.backend.BackendTargets;
import compiler.backend.c.HlcModule.HlcFile;
import compiler.query.QueryStore.StoredQueries;
import haxe.io.Bytes;

using compiler.compilation.BackendArtifact.BackendArtifacts;

/**
 * Verifies persisted per-unit backend caching (`StoredBackendUnits`) across compiler restarts for HLC (`hlc-units`) and
 * Wasm (`wasm-units`, both `wasm32` and `wasm-gc`):
 *   - Unchanged restart produces byte-identical output, reuses cached lowered units (`linkedFunctions > 0`), and writes no
 *     spurious store delta (`changedSinceSave() == false`).
 *   - Editing one function in a multi-module program invalidates only the affected unit(s), reuses the remaining lowered
 *     units, and produces output byte-identical to a fresh cold build (verified with `--check-reuse` as well).
 *   - Lazy loading ensures a HashLink restart does not eagerly deserialize `hlc-units` or `wasm-units`.
 */
class BackendUnitCacheRestartMain {
	static inline final IDENTITY = "backend-unit-cache-restart";

	static final SOURCES:Map<String, String> = [
		"MathA.hx" => "class MathA { public static function doubleAdd(a:Int, b:Int):Int return a * 2 + b; "
			+ "public static function square(x:Int):Int return x * x; }",
		"MathB.hx"
			=> "class MathB { public static function combine(x:Int, y:Int):Int return MathA.doubleAdd(x, y) + 7; "
			+ "public static function scale(v:Int):Int return v * 3; }",
		"Main.hx" => "function main():Int { var a = MathA.square(4); var b = MathB.combine(a, 5); "
			+ "return MathB.scale(b) + MathA.doubleAdd(2, 3); }"
	];

	static final EDITED_MATH_B =
		"class MathB { public static function combine(x:Int, y:Int):Int return MathA.doubleAdd(x, y) + 19; "
		+ "public static function scale(v:Int):Int return v * 3; }";

	static function main():Void {
		testHlc();
		testWasm("wasm32");
		testWasm("wasm-gc");
		testLazyLoadOnHashLink();
		Sys.println("BackendUnitCacheRestartMain: OK");
	}

	static function testHlc():Void {
		var cold = makeCompiler("hlc");
		updateAll(cold, SOURCES);
		var coldResult = cold.compile("Main");
		var coldFiles = coldResult.artifact.c().files;
		expect(coldFiles.length >= 3, "hlc: expected generated C files");
		expect(coldResult.metrics.linkedFunctions == 0, "hlc: cold build should reuse 0 lowered units");

		var store = cold.state.queries.save(IDENTITY + ":hlc", true).bytes();

		// Unchanged restart: byte-identical files, all lowered functions reused, no spurious delta.
		var restarted = makeCompiler("hlc", [store]);
		expect(restarted.storeLoaded, "hlc: store failed to load on restart");
		expect(restarted.state.storedHlcUnits.isPendingLoad(), "hlc: hlc-units should be lazy until backend runs");
		updateAll(restarted, SOURCES);
		var restartedResult = restarted.compile("Main");
		expect(!restarted.state.storedHlcUnits.isPendingLoad(), "hlc: hlc-units should load when HLC backend runs");
		expect(restarted.state.storedWasmUnits.isPendingLoad(), "hlc: wasm-units must stay deferred during HLC build");
		expectSameCFiles(coldFiles, restartedResult.artifact.c().files, "hlc unchanged restart");
		expect(restartedResult.metrics.linkedFunctions > 0,
			'hlc: restarted build reused ${restartedResult.metrics.linkedFunctions} units, expected > 0');
		expect(!restarted.state.queries.changedKinds().contains("hlc-units"),
			'hlc: unchanged restart dirtied hlc-units (changedKinds: ${restarted.state.queries.changedKinds().join(", ")})');

		// Edited restart: edit MathB.combine only.
		var editedSources = SOURCES.copy();
		editedSources.set("MathB.hx", EDITED_MATH_B);

		var coldEdited = makeCompiler("hlc");
		updateAll(coldEdited, editedSources);
		var coldEditedFiles = coldEdited.compile("Main").artifact.c().files;

		var restartedEdited = makeCompiler("hlc", [store]);
		updateAll(restartedEdited, editedSources);
		var editedResult = restartedEdited.compile("Main");
		expectSameCFiles(coldEditedFiles, editedResult.artifact.c().files, "hlc edited restart");
		expect(editedResult.metrics.linkedFunctions > 0,
			'hlc: edited restart reused ${editedResult.metrics.linkedFunctions} units, expected > 0');
		expect(editedResult.metrics.linkedFunctions < restartedResult.metrics.linkedFunctions,
			'hlc: edited restart reused ${editedResult.metrics.linkedFunctions} of ${restartedResult.metrics.linkedFunctions}, expected fewer after editing MathB.combine');

		// Verify with --check-reuse on edited restart.
		var checked = makeCompiler("hlc", [store]);
		checked.options = new CompileOptions({checkReuse: true});
		updateAll(checked, editedSources);
		var checkedResult = checked.compile("Main");
		expectSameCFiles(coldEditedFiles, checkedResult.artifact.c().files, "hlc edited --check-reuse");

		// Delta segment save after edit should be smaller than whole store and reload cleanly.
		var delta = restartedEdited.state.queries.save(IDENTITY + ":hlc", false).bytes();
		expect(delta.length < store.length,
			'hlc: delta segment (${delta.length}) should be smaller than whole store (${store.length})');
		var reloadedDelta = makeCompiler("hlc", [store, delta]);
		updateAll(reloadedDelta, editedSources);
		var deltaResult = reloadedDelta.compile("Main");
		expectSameCFiles(coldEditedFiles, deltaResult.artifact.c().files, "hlc delta restart");
		expect(deltaResult.metrics.linkedFunctions == restartedResult.metrics.linkedFunctions,
			'hlc: delta restart reused ${deltaResult.metrics.linkedFunctions}, expected ${restartedResult.metrics.linkedFunctions}');
	}

	static function testWasm(target:String):Void {
		var cold = makeCompiler(target);
		updateAll(cold, SOURCES);
		var coldResult = cold.compile("Main");
		var coldBytes = coldResult.artifact.wasm().bytes;
		expect(coldBytes.length > 0, '$target: expected non-empty wasm bytes');
		expect(coldResult.metrics.linkedFunctions == 0, '$target: cold build should reuse 0 lowered units');

		var store = cold.state.queries.save(IDENTITY + ":" + target, true).bytes();

		// Unchanged restart: byte-identical module, cached functions reused, no spurious delta.
		var restarted = makeCompiler(target, [store]);
		expect(restarted.storeLoaded, '$target: store failed to load on restart');
		expect(restarted.state.storedWasmUnits.isPendingLoad(),
			'$target: wasm-units should be lazy until backend runs');
		updateAll(restarted, SOURCES);
		var restartedResult = restarted.compile("Main");
		expect(!restarted.state.storedWasmUnits.isPendingLoad(),
			'$target: wasm-units should load when Wasm backend runs');
		expect(restarted.state.storedHlcUnits.isPendingLoad(),
			'$target: hlc-units must stay deferred during Wasm build');
		expectSameBytes(coldBytes, restartedResult.artifact.wasm().bytes, '$target unchanged restart');
		expect(restartedResult.metrics.linkedFunctions > 0,
			'$target: restarted build reused ${restartedResult.metrics.linkedFunctions} units, expected > 0');
		expect(!restarted.state.queries.changedKinds().contains("wasm-units"),
			'$target: unchanged restart dirtied wasm-units (changedKinds: ${restarted.state.queries.changedKinds().join(", ")})');

		// Edited restart: edit MathB.combine only.
		var editedSources = SOURCES.copy();
		editedSources.set("MathB.hx", EDITED_MATH_B);

		var coldEdited = makeCompiler(target);
		updateAll(coldEdited, editedSources);
		var coldEditedBytes = coldEdited.compile("Main").artifact.wasm().bytes;

		var restartedEdited = makeCompiler(target, [store]);
		updateAll(restartedEdited, editedSources);
		var editedResult = restartedEdited.compile("Main");
		expectSameBytes(coldEditedBytes, editedResult.artifact.wasm().bytes, '$target edited restart');
		expect(editedResult.metrics.linkedFunctions > 0,
			'$target: edited restart reused ${editedResult.metrics.linkedFunctions} units, expected > 0');
		expect(editedResult.metrics.linkedFunctions < restartedResult.metrics.linkedFunctions,
			'$target: edited restart reused ${editedResult.metrics.linkedFunctions} of ${restartedResult.metrics.linkedFunctions}, expected fewer after editing MathB.combine');

		// Verify with --check-reuse on edited restart.
		var checked = makeCompiler(target, [store]);
		checked.options = new CompileOptions({checkReuse: true});
		updateAll(checked, editedSources);
		var checkedResult = checked.compile("Main");
		expectSameBytes(coldEditedBytes, checkedResult.artifact.wasm().bytes, '$target edited --check-reuse');

		// Delta segment save after edit should reload cleanly and reuse all units.
		var delta = restartedEdited.state.queries.save(IDENTITY + ":" + target, false).bytes();
		expect(delta.length < store.length,
			'$target: delta segment (${delta.length}) should be smaller than whole store (${store.length})');
		var reloadedDelta = makeCompiler(target, [store, delta]);
		updateAll(reloadedDelta, editedSources);
		var deltaResult = reloadedDelta.compile("Main");
		expectSameBytes(coldEditedBytes, deltaResult.artifact.wasm().bytes, '$target delta restart');
		expect(deltaResult.metrics.linkedFunctions == restartedResult.metrics.linkedFunctions,
			'$target: delta restart reused ${deltaResult.metrics.linkedFunctions}, expected ${restartedResult.metrics.linkedFunctions}');
	}

	static function testLazyLoadOnHashLink():Void {
		var hl = new Compiler("stdlib");
		hl.livePatching = false;
		updateAll(hl, SOURCES);
		hl.compile("Main");
		var store = hl.state.queries.save(IDENTITY + ":hl", true).bytes();
		var restarted = new Compiler("stdlib", null, null, new StoredQueries(IDENTITY + ":hl", [store]));
		restarted.livePatching = false;
		expect(restarted.storeLoaded, "hl: store failed to load");
		updateAll(restarted, SOURCES);
		restarted.compile("Main");
		expect(restarted.state.storedHlcUnits.isPendingLoad(),
			"hl: hlc-units must remain deferred on HashLink restart");
		expect(restarted.state.storedWasmUnits.isPendingLoad(),
			"hl: wasm-units must remain deferred on HashLink restart");
	}

	static function makeCompiler(target:String, ?segments:Array<Bytes>):Compiler {
		var stored = segments == null ? null : new StoredQueries(IDENTITY + ":" + target, segments);
		var result = new Compiler("stdlib", null, null, stored);
		result.livePatching = false;
		result.developmentMetadata = false;
		result.configure("backend-unit-cache-" + target, "backend-unit-cache", BackendTargets.defines(target));
		return result;
	}

	static function updateAll(compiler:Compiler, sources:Map<String, String>):Void {
		var keys = [for (key in sources.keys()) key];
		keys.sort(Reflect.compare);
		for (key in keys)
			compiler.update(key, sources.get(key) ?? "");
	}

	static function expectSameCFiles(expected:Array<HlcFile>, actual:Array<HlcFile>, label:String):Void {
		expect(expected.length == actual.length, '$label: C file count ${expected.length} != ${actual.length}');
		for (index in 0...expected.length) {
			expect(expected[index].path == actual[index].path,
				'$label: C file path ${expected[index].path} != ${actual[index].path}');
			expect(expected[index].content == actual[index].content,
				'$label: C file ${actual[index].path} content differs from cold build');
		}
	}

	static function expectSameBytes(expected:Bytes, actual:Bytes, label:String):Void {
		expect(expected.compare(actual) == 0,
			'$label: Wasm bytes differ (expected ${expected.length} bytes, got ${actual.length})');
	}

	static function expect(condition:Bool, message:String):Void {
		if (!condition)
			throw "BackendUnitCacheRestartMain: " + message;
	}
}
