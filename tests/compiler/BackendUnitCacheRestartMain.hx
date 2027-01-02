import compiler.CompileOptions;
import compiler.Compiler;
import compiler.backend.BackendTargets;
import compiler.backend.c.HlcFile;
import compiler.compilation.AllBackendsRegistry.AllBackendSessionCaches;
import compiler.query.QueryStore.StoredQueries;
import std.bytes.Bytes;

using compiler.compilation.BackendArtifacts;

/**
 * Verifies persisted backend build manifests (`hlc-manifest`, `wasm-manifest`) and per-unit caches (`hlc-units`,
 * `wasm-units`) across compiler restarts for HLC, `wasm32`, and `wasm-gc`:
 *   - Unchanged (settled) restart hits the persisted manifest without touching per-unit caches, produces byte-identical
 *     output, writes 0 store delta (`changedSinceSave() == false`), and passes `--check-reuse` against full lowering.
 *   - Body edit invalidates the manifest cleanly, falls back to `StoredBackendUnits` to reuse unchanged functions, produces
 *     byte-identical output (including under `--check-reuse`), and delta segments reload cleanly into a settled manifest hit.
 *   - Signature edit invalidates the manifest cleanly and produces byte-identical output (including under `--check-reuse`).
 *   - A session's own next HLC builds, after lines move, after a body edit and after a signature edit, produce the files a cold
 *     build does: `#line`s follow the functions that only moved, and what the session keeps of its last build is not stale.
 *   - Lazy loading ensures a HashLink restart does not eagerly deserialize any HLC or Wasm manifest or unit cache.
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

	static final SIG_EDITED_SOURCES:Map<String, String> = [
		"MathA.hx" => "class MathA { public static function doubleAdd(a:Int, b:Int, c:Int):Int return a * 2 + b + c; "
			+ "public static function square(x:Int):Int return x * x; }",
		"MathB.hx"
			=> "class MathB { public static function combine(x:Int, y:Int):Int return MathA.doubleAdd(x, y, 1) + 7; "
			+ "public static function scale(v:Int):Int return v * 3; }",
		"Main.hx" => "function main():Int { var a = MathA.square(4); var b = MathB.combine(a, 5); "
			+ "return MathB.scale(b) + MathA.doubleAdd(2, 3, 4); }"
	];

	static function main():Void {
		testHlc();
		testHlcSession();
		testWasm("wasm32");
		testWasm("wasm-gc");
		testLazyLoadOnHashLink();
		testLargeIrSection();
		println("BackendUnitCacheRestartMain: OK");
	}

	static function backendCaches(compiler:Compiler):AllBackendSessionCaches
		return compiler.sessionScope.backendCaches as? AllBackendSessionCaches
			?? throw Exception("Expected AllBackendSessionCaches");

	static function testHlc():Void {
		var cold = makeCompiler("hlc");
		updateAll(cold, SOURCES);
		var coldResult = cold.compile("Main");
		var coldFiles = coldResult.artifact.c().files;
		expect(coldFiles.length >= 3, "hlc: expected generated C files");
		expect(coldResult.metrics.linkedFunctions == 0, "hlc: cold build should reuse 0 lowered units");

		var store = cold.state.queries.save(IDENTITY + ":hlc", true).bytes();

		// Settled restart: hits hlc-manifest, skips hlc-units & full lowering, byte-identical output, 0 store delta.
		var restarted = makeCompiler("hlc", [store]);
		expect(restarted.storeLoaded, "hlc: store failed to load on restart");
		expect(backendCaches(restarted).storedHlcManifest.isPendingLoad(),
			"hlc: hlc-manifest should be lazy until backend runs");
		expect(backendCaches(restarted).storedHlcUnits.isPendingLoad(),
			"hlc: hlc-units should be lazy until backend runs");
		updateAll(restarted, SOURCES);
		var restartedResult = restarted.compile("Main");
		println('hlc: cold backend=${roundMs(coldResult.metrics.backendAssemblyMs)}ms, settled-restart backend=${roundMs(restartedResult.metrics.backendAssemblyMs)}ms');
		expect(!backendCaches(restarted).storedHlcManifest.isPendingLoad(),
			"hlc: hlc-manifest should load when HLC backend runs");
		expect(backendCaches(restarted).storedHlcUnits.isPendingLoad(),
			"hlc: hlc-units must stay deferred on a settled manifest hit");
		expect(backendCaches(restarted).storedWasmManifest.isPendingLoad(),
			"hlc: wasm-manifest must stay deferred during HLC build");
		expect(backendCaches(restarted).storedWasmUnits.isPendingLoad(),
			"hlc: wasm-units must stay deferred during HLC build");
		expectSameCFiles(coldFiles, restartedResult.artifact.c().files, "hlc unchanged restart");
		expect(restartedResult.metrics.linkedFunctions > 0,
			'hlc: restarted build reused ${restartedResult.metrics.linkedFunctions} units, expected > 0');
		var changed = restarted.state.queries.changedKinds();
		expect(!changed.contains("hlc-manifest") && !changed.contains("hlc-units"),
			'hlc: settled restart dirtied backend store kinds (changedKinds: ${changed.join(", ")})');

		// Verify --check-reuse on settled restart (manifest hit compared against fresh lowering).
		var settledChecked = makeCompiler("hlc", [store]);
		settledChecked.options = new CompileOptions({checkReuse: true});
		updateAll(settledChecked, SOURCES);
		var settledCheckedResult = settledChecked.compile("Main");
		expectSameCFiles(coldFiles, settledCheckedResult.artifact.c().files, "hlc settled --check-reuse");

		// Body-edited restart: edit MathB.combine only; manifest misses cleanly and falls back to hlc-units.
		var editedSources = SOURCES.copy();
		editedSources.set("MathB.hx", EDITED_MATH_B);

		var coldEdited = makeCompiler("hlc");
		updateAll(coldEdited, editedSources);
		var coldEditedFiles = coldEdited.compile("Main").artifact.c().files;

		var restartedEdited = makeCompiler("hlc", [store]);
		updateAll(restartedEdited, editedSources);
		var editedResult = restartedEdited.compile("Main");
		expect(!backendCaches(restartedEdited).storedHlcUnits.isPendingLoad(),
			"hlc: hlc-units should load when manifest misses on body edit");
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

		// Delta segment save after edit should be smaller than whole store and reload cleanly into a settled manifest hit.
		var delta = restartedEdited.state.queries.save(IDENTITY + ":hlc", false).bytes();
		expect(delta.length < store.length,
			'hlc: delta segment (${delta.length}) should be smaller than whole store (${store.length})');
		var reloadedDelta = makeCompiler("hlc", [store, delta]);
		updateAll(reloadedDelta, editedSources);
		var deltaResult = reloadedDelta.compile("Main");
		expect(backendCaches(reloadedDelta).storedHlcUnits.isPendingLoad(),
			"hlc: delta settled restart should hit updated manifest without loading hlc-units");
		expectSameCFiles(coldEditedFiles, deltaResult.artifact.c().files, "hlc delta restart");
		expect(deltaResult.metrics.linkedFunctions == restartedResult.metrics.linkedFunctions,
			'hlc: delta restart reused ${deltaResult.metrics.linkedFunctions}, expected ${restartedResult.metrics.linkedFunctions}');
		var deltaChanged = reloadedDelta.state.queries.changedKinds();
		expect(!deltaChanged.contains("hlc-manifest") && !deltaChanged.contains("hlc-units"),
			'hlc: delta settled restart dirtied backend store kinds (changedKinds: ${deltaChanged.join(", ")})');

		// Signature-edited restart: manifest invalidates cleanly and matches cold build (including --check-reuse).
		var coldSigEdited = makeCompiler("hlc");
		updateAll(coldSigEdited, SIG_EDITED_SOURCES);
		var coldSigFiles = coldSigEdited.compile("Main").artifact.c().files;

		var restartedSig = makeCompiler("hlc", [store]);
		restartedSig.options = new CompileOptions({checkReuse: true});
		updateAll(restartedSig, SIG_EDITED_SOURCES);
		var sigResult = restartedSig.compile("Main");
		expectSameCFiles(coldSigFiles, sigResult.artifact.c().files, "hlc signature edit --check-reuse");
	}

	static function testHlcSession():Void {
		for (checkReuse in [false, true]) {
			var warm = makeCompiler("hlc");
			warm.options = new CompileOptions({checkReuse: checkReuse});
			updateAll(warm, SOURCES);
			warm.compile("Main");
			// Lines above functions whose bodies stay as they are, then body edits, String literals that change the globals, a
			// signature edit and the sources as they were. From the second build on, the session keeps C emission state and
			// layout-only HashLink metadata (without lowering HL bytecode), so the later ones reuse most units.
			var moved = SOURCES.copy(), edited = SOURCES.copy();
			moved.set("MathA.hx", "\n\n\n" + (SOURCES.get("MathA.hx") ?? ""));
			edited.set("MathA.hx", moved.get("MathA.hx") ?? "");
			edited.set("MathB.hx", EDITED_MATH_B);
			var again = edited.copy(), literal = edited.copy(), renamed = edited.copy();
			again.set("MathB.hx", EDITED_MATH_B.replace("+ 19", "+ 23"));
			literal.set("MathB.hx", EDITED_MATH_B.replace("+ 19", '+ "alpha".byteLength()'));
			renamed.set("MathB.hx", EDITED_MATH_B.replace("+ 19", '+ "be".byteLength()'));
			var reusedAny = false;
			for (sources in [moved, edited, again, edited, literal, renamed, edited, SIG_EDITED_SOURCES, SOURCES]) {
				var cold = makeCompiler("hlc");
				updateAll(cold, sources);
				updateAll(warm, sources);
				var warmResult = warm.compile("Main");
				if (warmResult.metrics.linkedFunctions > 0)
					reusedAny = true;
				expectSameCFiles(cold.compile("Main").artifact.c().files, warmResult.artifact.c().files,
					'hlc session build (checkReuse $checkReuse)');
			}
			expect(reusedAny, 'hlc: warm session reused no cached C units (checkReuse $checkReuse)');
			expect(!backendCaches(warm).hlFunctions.loweredLoaded,
				'hlc: layout-only HLC session should not lower HL bytecode (checkReuse $checkReuse)');
		}
	}

	static function testWasm(target:String):Void {
		var cold = makeCompiler(target);
		updateAll(cold, SOURCES);
		var coldResult = cold.compile("Main");
		var coldBytes = coldResult.artifact.wasm().bytes;
		expect(coldBytes.length > 0, '$target: expected non-empty wasm bytes');
		expect(coldResult.metrics.linkedFunctions == 0, '$target: cold build should reuse 0 lowered units');

		var store = cold.state.queries.save(IDENTITY + ":" + target, true).bytes();

		// Settled restart: hits wasm-manifest, skips wasm-units & full lowering, byte-identical output, 0 store delta.
		var restarted = makeCompiler(target, [store]);
		expect(restarted.storeLoaded, '$target: store failed to load on restart');
		expect(backendCaches(restarted).storedWasmManifest.isPendingLoad(),
			'$target: wasm-manifest should be lazy until backend runs');
		expect(backendCaches(restarted).storedWasmUnits.isPendingLoad(),
			'$target: wasm-units should be lazy until backend runs');
		updateAll(restarted, SOURCES);
		var restartedResult = restarted.compile("Main");
		println('$target: cold backend=${roundMs(coldResult.metrics.backendAssemblyMs)}ms, settled-restart backend=${roundMs(restartedResult.metrics.backendAssemblyMs)}ms');
		expect(!backendCaches(restarted).storedWasmManifest.isPendingLoad(),
			'$target: wasm-manifest should load when Wasm backend runs');
		expect(backendCaches(restarted).storedWasmUnits.isPendingLoad(),
			'$target: wasm-units must stay deferred on a settled manifest hit');
		expect(backendCaches(restarted).storedHlcManifest.isPendingLoad(),
			'$target: hlc-manifest must stay deferred during Wasm build');
		expect(backendCaches(restarted).storedHlcUnits.isPendingLoad(),
			'$target: hlc-units must stay deferred during Wasm build');
		expectSameBytes(coldBytes, restartedResult.artifact.wasm().bytes, '$target unchanged restart');
		expect(restartedResult.metrics.linkedFunctions > 0,
			'$target: restarted build reused ${restartedResult.metrics.linkedFunctions} units, expected > 0');
		var changed = restarted.state.queries.changedKinds();
		expect(!changed.contains("wasm-manifest") && !changed.contains("wasm-units"),
			'$target: settled restart dirtied backend store kinds (changedKinds: ${changed.join(", ")})');

		// Verify --check-reuse on settled restart (manifest hit compared against fresh lowering).
		var settledChecked = makeCompiler(target, [store]);
		settledChecked.options = new CompileOptions({checkReuse: true});
		updateAll(settledChecked, SOURCES);
		var settledCheckedResult = settledChecked.compile("Main");
		expectSameBytes(coldBytes, settledCheckedResult.artifact.wasm().bytes, '$target settled --check-reuse');

		// Body-edited restart: edit MathB.combine only; manifest misses cleanly and falls back to wasm-units.
		var editedSources = SOURCES.copy();
		editedSources.set("MathB.hx", EDITED_MATH_B);

		var coldEdited = makeCompiler(target);
		updateAll(coldEdited, editedSources);
		var coldEditedBytes = coldEdited.compile("Main").artifact.wasm().bytes;

		var restartedEdited = makeCompiler(target, [store]);
		updateAll(restartedEdited, editedSources);
		var editedResult = restartedEdited.compile("Main");
		expect(!backendCaches(restartedEdited).storedWasmUnits.isPendingLoad(),
			'$target: wasm-units should load when manifest misses on body edit');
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

		// Delta segment save after edit should reload cleanly into a settled manifest hit.
		var delta = restartedEdited.state.queries.save(IDENTITY + ":" + target, false).bytes();
		expect(delta.length < store.length,
			'$target: delta segment (${delta.length}) should be smaller than whole store (${store.length})');
		var reloadedDelta = makeCompiler(target, [store, delta]);
		updateAll(reloadedDelta, editedSources);
		var deltaResult = reloadedDelta.compile("Main");
		expect(backendCaches(reloadedDelta).storedWasmUnits.isPendingLoad(),
			'$target: delta settled restart should hit updated manifest without loading wasm-units');
		expectSameBytes(coldEditedBytes, deltaResult.artifact.wasm().bytes, '$target delta restart');
		expect(deltaResult.metrics.linkedFunctions == restartedResult.metrics.linkedFunctions,
			'$target: delta restart reused ${deltaResult.metrics.linkedFunctions}, expected ${restartedResult.metrics.linkedFunctions}');
		var deltaChanged = reloadedDelta.state.queries.changedKinds();
		expect(!deltaChanged.contains("wasm-manifest") && !deltaChanged.contains("wasm-units"),
			'$target: delta settled restart dirtied backend store kinds (changedKinds: ${deltaChanged.join(", ")})');

		// Signature-edited restart: manifest invalidates cleanly and matches cold build (including --check-reuse).
		var coldSigEdited = makeCompiler(target);
		updateAll(coldSigEdited, SIG_EDITED_SOURCES);
		var coldSigBytes = coldSigEdited.compile("Main").artifact.wasm().bytes;

		var restartedSig = makeCompiler(target, [store]);
		restartedSig.options = new CompileOptions({checkReuse: true});
		updateAll(restartedSig, SIG_EDITED_SOURCES);
		var sigResult = restartedSig.compile("Main");
		expectSameBytes(coldSigBytes, sigResult.artifact.wasm().bytes, '$target signature edit --check-reuse');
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
		expect(backendCaches(restarted).storedHlcManifest.isPendingLoad(),
			"hl: hlc-manifest must remain deferred on HashLink restart");
		expect(backendCaches(restarted).storedHlcUnits.isPendingLoad(),
			"hl: hlc-units must remain deferred on HashLink restart");
		expect(backendCaches(restarted).storedWasmManifest.isPendingLoad(),
			"hl: wasm-manifest must remain deferred on HashLink restart");
		expect(backendCaches(restarted).storedWasmUnits.isPendingLoad(),
			"hl: wasm-units must remain deferred on HashLink restart");
	}

	/**
	 * A function whose IR has a section of more than 16 million entries, here its text's bytes, is stored and restored: a large
	 * application's program table reached that, and its query store could not be written.
	 */
	static function testLargeIrSection():Void {
		var length = 0x1000000 + 4096,
			text = new std.text.StringBuilder(),
			line = "0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ-_";
		while (text.byteLength() < length)
			text.append(line);
		var sources = ["Main.hx" => 'function main():Int\n\treturn "${text.toString()}".byteLength();\n'],
			cold = makeCompiler("wasm-gc");
		updateAll(cold, sources);
		var coldBytes = cold.compile("Main").artifact.wasm().bytes;
		expect(coldBytes.length > length, "large section: the program must hold its text");
		var store = cold.state.queries.save(IDENTITY + ":wasm-gc", true).bytes();
		var restarted = makeCompiler("wasm-gc", [store]);
		expect(restarted.storeLoaded, "large section: the store failed to load");
		updateAll(restarted, sources);
		var result = restarted.compile("Main");
		expectSameBytes(coldBytes, result.artifact.wasm().bytes, "large section restart");
		expect(result.metrics.linkedFunctions > 0,
			"large section: the restarted build must take its code from the store");
	}

	static inline function roundMs(ms:Float):Float
		return Math.round(ms * 100) / 100;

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
		std.Comparison.sort(keys);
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
