import compiler.CompileOptions;
import compiler.core.Paths;
import compiler.driver.CompilerArguments;
import compiler.driver.CompilerDriver;
import compiler.driver.CompilerSession;
import compiler.ir.inspect.IrInterpreter;
import compiler.query.QueryStoreFiles;
import platform.HostFiles;
import platform.HostSystem;
import runtime.SystemRandom;
import std.bytes.Bytes;

/**
 * ADR 0025 §8 multi-edit restart replay & server ↔ disk handoff gate.
 *
 * Verifies byte-identical HashLink output against fresh cold compiles across a full sequence of varied edits, each across a
 * process restart (a fresh `CompilerSession` loaded from the disk query store):
 *   1. Cold build -> save store
 *   2. Settled restart (0 edits) -> byte-identical, 0 parsed, 0 retyped, 0 stage rewrites, no spurious delta
 *   3. Body edit (edit 1 function body) -> byte-identical, minimal parsed (1) & retyped (1), save delta
 *   4. Signature edit (change parameter + return type and update caller) -> byte-identical, save delta
 *   5. Add a new module & call it -> byte-identical, save delta
 *   6. Remove that module & revert caller -> byte-identical, save delta
 *   7. Enum / generic specialization edit (new enum constructor + new generic type argument) -> byte-identical, save delta
 *   8. Settled restart after all 5 edits (6 segments) -> byte-identical, 0 parsed, 0 retyped, 0 stage rewrites
 *   9. Server ↔ disk handoff: warm session compiles edit A -> saves store -> fresh session loads store -> compiles settled
 *      (0 parsed, 0 retyped) -> compiles edit B -> saves delta -> third session loads store -> compiles settled (0 parsed,
 *      0 retyped), all byte-identical to fresh cold builds
 *  10. Full multi-edit replay under `--shift-store-ids --check-reuse`
 *  11. One session whose IR bodies leave its memory for the store at each pause, over the same kinds of edit
 */
class MultiEditRestartReplayMain {
	static final INITIAL_MATH_OPS = "class MathOps {\n"
		+ "  public static function helper(x:Int):Int return x * 2;\n"
		+ "  public static function compute(x:Int):Int return helper(x) + 1;\n"
		+ "  public static function untouched(x:Int):Int return x + 100;\n"
		+ "}\n";

	static final INITIAL_MODEL = "enum Shape {\n"
		+ "  Circle(r:Int);\n"
		+ "  Rect(w:Int, h:Int);\n"
		+ "}\n"
		+ "class Box<T> {\n"
		+ "  public var value:T;\n"
		+ "  public function new(value:T) {\n"
		+ "    this.value = value;\n"
		+ "  }\n"
		+ "  public function get():T return value;\n"
		+ "}\n"
		+ "class Model {\n"
		+ "  public static function area(s:Shape):Int {\n"
		+ "    return switch s {\n"
		+ "      case Circle(r): r * r * 3;\n"
		+ "      case Rect(w, h): w * h;\n"
		+ "    };\n"
		+ "  }\n"
		+ "}\n";

	static final INITIAL_EXTRA1 = "class Extra1 {\n" + "  public static function value():Int return 10;\n" + "}\n";

	static final INITIAL_EXTRA2 = "class Extra2 {\n" + "  public static function value():Int return 20;\n" + "}\n";

	static final INITIAL_MAIN = "import Model;\n"
		+ "class Main {\n"
		+ "  public static function run():Int {\n"
		+ "    var box = new Box<Int>(MathOps.compute(4));\n"
		+ "    var a = Model.area(Circle(3));\n"
		+ "    return box.get() + a + MathOps.untouched(1) + Extra1.value() + Extra2.value();\n"
		+ "  }\n"
		+ "  public static function main():Void {\n"
		+ "    println(run());\n"
		+ "  }\n"
		+ "}\n";

	static function checkFunctionMap():Void {
		var cache = new compiler.driver.IndexText();
		var encode = @:privateAccess CompilerDriver.functionMap;
		var initial = cache.of(["café" => 1, "alpha" => 2], encode);
		expect(initial.toString() == "2\talpha\n1\tcafé\n", "sorted UTF-8 function map");
		expect(cache.of(["alpha" => 2, "café" => 1], encode) == initial, "equal indices reuse encoded bytes");
		var changed = cache.of(["alpha" => 1, "café" => 2], encode);
		expect(changed.toString() == "1\talpha\n2\tcafé\n", "changed indices replace encoded bytes");
		expect(cache.of(["alpha" => 1], encode).toString() == "1\talpha\n", "removed function leaves the map");
	}

	static function main():Void {
		checkFunctionMap();
		var baseRoot = HostFiles.fullPath(".") + "/out/multi-edit-restart-replay-" + SystemRandom.next(0x3fffffff);
		HostFiles.createDirectory(baseRoot);
		try {
			runMultiEditSequence(baseRoot + "/plain", false);
			runServerDiskHandoff(baseRoot + "/handoff");
			runEvictedSession(baseRoot + "/evicted", []);
			runEvictedSession(baseRoot + "/evicted-checked", [CompileOptions.CHECK_REUSE]);
			runRetiredSourceSpecialization(baseRoot + "/retired-source");
			runRestartedClassIds(baseRoot + "/class-ids");
			runRestartedValueLayout(baseRoot + "/value-layout");
			runRestartedDroppedSpecialization(baseRoot + "/dropped-specialization");
			runRestartedClosures(baseRoot + "/closures");
			runMultiEditSequence(baseRoot + "/checked-shifted", true);
			println("PASS: MultiEditRestartReplayMain");
		} catch (error) {
			removeTree(baseRoot);
			throw error;
		}
		removeTree(baseRoot);
	}

	static function runMultiEditSequence(root:String, checkAndShift:Bool):Void {
		var label = checkAndShift ? "checked+shifted" : "plain";
		var src = root + "/src";
		var stores = root + "/stores";
		HostFiles.createDirectory(root);
		HostFiles.createDirectory(src);

		var mathOpsPath = src + "/MathOps.hx";
		var modelPath = src + "/Model.hx";
		var extra1Path = src + "/Extra1.hx";
		var extra2Path = src + "/Extra2.hx";
		var bonusPath = src + "/Bonus.hx";
		var mainPath = src + "/Main.hx";
		var warmOut = root + "/warm.hl";
		var coldOut = root + "/cold.hl";

		HostFiles.writeText(mathOpsPath, INITIAL_MATH_OPS);
		HostFiles.writeText(modelPath, INITIAL_MODEL);
		HostFiles.writeText(extra1Path, INITIAL_EXTRA1);
		HostFiles.writeText(extra2Path, INITIAL_EXTRA2);
		HostFiles.writeText(mainPath, INITIAL_MAIN);

		function buildCold(step:String, expectedValue:Int):Bytes {
			var args = [
				"--target=hl",
				"--entry=Main",
				"--root=" + src,
				"--output=" + coldOut,
				"--build-cache=off",
				"--keep-ir",
				mainPath
			];
			var request = CompilerArguments.parse(args);
			var result = CompilerDriver.compile(request, _ -> {}, new CompilerSession());
			var actual = runIr(result);
			expect(actual == expectedValue, '$label/$step (cold): expected $expectedValue, got $actual');
			return HostFiles.readBytes(coldOut);
		}

		function buildRestarted(step:String, save:Bool, expectedValue:Int,
				useCheckAndShift:Bool):{
					result:compiler.Compiler.CompileResult,
					bytes:Bytes
				} {
			var args = [
				"--target=hl",
				"--entry=Main",
				"--root=" + src,
				"--output=" + warmOut,
				"--build-cache=" + stores,
				"--keep-ir"
			];
			if (useCheckAndShift) {
				args.push(CompileOptions.CHECK_REUSE);
				args.push(CompileOptions.SHIFT_STORE_IDS);
			}
			args.push(mainPath);
			var request = CompilerArguments.parse(args);
			var session = new CompilerSession();
			var result = CompilerDriver.compile(request, _ -> {}, session);
			var actual = runIr(result);
			expect(actual == expectedValue, '$label/$step (warm): expected $expectedValue, got $actual');
			if (save)
				expect(session.saveQueryStore(request), '$label/$step: saveQueryStore failed');
			return {result: result, bytes: HostFiles.readBytes(warmOut)};
		}

		// 1. Cold build -> save store.
		// MathOps.compute(4) = 9, area(Circle(3)) = 27, untouched(1) = 101, Extra1 = 10, Extra2 = 20 => 167.
		var cold0 = buildCold("cold", 167);
		var warm0 = buildRestarted("cold-save", true, 167, false);
		expectSameBytes(cold0, warm0.bytes, '$label/cold');
		var storeDirs = QueryStoreFiles.stores(stores);
		expect(storeDirs.length == 1, '$label/cold: expected 1 store, got ${storeDirs.length}');
		var store = storeDirs[0];
		expect(QueryStoreFiles.count(store) == 1,
			'$label/cold: expected 1 segment, got ${QueryStoreFiles.count(store)}');

		// 2. Settled restart (0 edits) -> byte-identical, 0 parsed (in plain mode), 0 retyped, 0 stage rewrites.
		var settled1 = buildRestarted("settled-1", true, 167, checkAndShift);
		expectSameBytes(cold0, settled1.bytes, '$label/settled-1');
		expect(settled1.result.metrics.retypedFunctions == 0,
			'$label/settled-1: expected 0 retyped, got ${settled1.result.metrics.retypedFunctions}');
		expect(settled1.result.metrics.stageRewrites == 0,
			'$label/settled-1: expected 0 stageRewrites, got ${settled1.result.metrics.stageRewrites}');
		expect(settled1.result.metrics.linkedFunctions > 0,
			'$label/settled-1: expected linkedFunctions > 0, got ${settled1.result.metrics.linkedFunctions}');
		if (!checkAndShift) {
			expect(settled1.result.metrics.modulesParsed == 0,
				'$label/settled-1: expected 0 modulesParsed, got ${settled1.result.metrics.modulesParsed}');
			expect(QueryStoreFiles.count(store) == 1,
				'$label/settled-1: settled restart should write no segment, got ${QueryStoreFiles.count(store)}');
		}

		// 3. Body edit (edit 1 function body in MathOps.hx) -> byte-identical, minimal retyped & parsed, save delta.
		var bodyEditedMath = INITIAL_MATH_OPS.replace("helper(x) + 1", "helper(x) + 15");
		HostFiles.writeText(mathOpsPath, bodyEditedMath);
		// 167 + 14 = 181.
		var coldBody = buildCold("body-edit", 181);
		var warmBody = buildRestarted("body-edit", true, 181, checkAndShift);
		expectSameBytes(coldBody, warmBody.bytes, '$label/body-edit');
		if (!checkAndShift) {
			expect(warmBody.result.metrics.modulesParsed == 1,
				'$label/body-edit: expected 1 moduleParsed, got ${warmBody.result.metrics.modulesParsed}');
			expect(warmBody.result.metrics.retypedFunctions == 1,
				'$label/body-edit: expected 1 retypedFunction, got ${warmBody.result.metrics.retypedFunctions}');
		}
		var segmentsAfterBody = QueryStoreFiles.count(store);
		expect(segmentsAfterBody >= 2, '$label/body-edit: expected delta segment, got $segmentsAfterBody');

		// 4. Signature edit (change MathOps.compute parameter + return type and update caller in Main.hx) -> save delta.
		var sigEditedMath = bodyEditedMath.replace("public static function compute(x:Int):Int return helper(x) + 15;",
			"public static function compute(x:Int, bonus:Int):Float return (helper(x) + bonus) * 1.5;");
		var sigEditedMain = INITIAL_MAIN.replace("MathOps.compute(4)", "Math.trunc(MathOps.compute(4, 4))");
		HostFiles.writeText(mathOpsPath, sigEditedMath);
		HostFiles.writeText(mainPath, sigEditedMain);
		// compute(4, 4) = (8 + 4) * 1.5 = 18.0 -> 18; 18 + 27 + 101 + 10 + 20 = 176.
		var coldSig = buildCold("signature-edit", 176);
		var warmSig = buildRestarted("signature-edit", true, 176, checkAndShift);
		expectSameBytes(coldSig, warmSig.bytes, '$label/signature-edit');
		var segmentsAfterSig = QueryStoreFiles.count(store);
		expect(segmentsAfterSig == segmentsAfterBody + 1,
			'$label/signature-edit: expected segment ${segmentsAfterBody + 1}, got $segmentsAfterSig');

		// 5. Add a new module (Bonus.hx) & call it from Main.hx -> byte-identical, save delta.
		var bonusSource = "class Bonus {\n" + "  public static function extra(n:Int):Int return n * 5 + 2;\n" + "}\n";
		var addModMain = sigEditedMain.replace("Extra2.value();", "Extra2.value() + Bonus.extra(3);");
		HostFiles.writeText(bonusPath, bonusSource);
		HostFiles.writeText(mainPath, addModMain);
		// 176 + 17 = 193.
		var coldAdd = buildCold("add-module", 193);
		var warmAdd = buildRestarted("add-module", true, 193, checkAndShift);
		expectSameBytes(coldAdd, warmAdd.bytes, '$label/add-module');
		var segmentsAfterAdd = QueryStoreFiles.count(store);
		expect(segmentsAfterAdd == segmentsAfterSig + 1,
			'$label/add-module: expected segment ${segmentsAfterSig + 1}, got $segmentsAfterAdd');

		// 6. Remove Bonus.hx & revert caller in Main.hx -> byte-identical, save delta.
		HostFiles.deleteFile(bonusPath);
		HostFiles.writeText(mainPath, sigEditedMain);
		// Back to 176.
		var coldRemove = buildCold("remove-module", 176);
		var warmRemove = buildRestarted("remove-module", true, 176, checkAndShift);
		expectSameBytes(coldRemove, warmRemove.bytes, '$label/remove-module');
		var segmentsAfterRemove = QueryStoreFiles.count(store);
		expect(segmentsAfterRemove == segmentsAfterAdd + 1,
			'$label/remove-module: expected segment ${segmentsAfterAdd + 1}, got $segmentsAfterRemove');

		// 7. Enum + generic specialization edit (new enum constructor Triangle + new Box<String> specialization) -> save delta.
		var enumEditedModel = (INITIAL_MODEL.replace("  Rect(w:Int, h:Int);\n",
			"  Rect(w:Int, h:Int);\n  Triangle(b:Int, h:Int);\n")).replace("      case Rect(w, h): w * h;\n",
			"      case Rect(w, h): w * h;\n      case Triangle(b, h): Math.trunc(b * h / 2);\n");
		var enumEditedMain = sigEditedMain.replace("var a = Model.area(Circle(3));",
			"var a = Model.area(Circle(3)) + Model.area(Triangle(4, 5));\n"
			+ "    var tag = new Box<String>(\"haxeon\");\n"
			+ "    a += tag.get().byteLength();");
		HostFiles.writeText(modelPath, enumEditedModel);
		HostFiles.writeText(mainPath, enumEditedMain);
		// 176 + 10 (Triangle) + 6 ("haxeon".length) = 192.
		var coldEnum = buildCold("enum-generic-edit", 192);
		var warmEnum = buildRestarted("enum-generic-edit", true, 192, checkAndShift);
		expectSameBytes(coldEnum, warmEnum.bytes, '$label/enum-generic-edit');
		var segmentsAfterEnum = QueryStoreFiles.count(store);
		expect(segmentsAfterEnum == segmentsAfterRemove + 1,
			'$label/enum-generic-edit: expected segment ${segmentsAfterRemove + 1}, got $segmentsAfterEnum');

		// 8. Settled restart after all 5 edits across 6 segments -> byte-identical, 0 parsed, 0 retyped, 0 stage rewrites.
		var settledFinal = buildRestarted("settled-final", false, 192, checkAndShift);
		expectSameBytes(coldEnum, settledFinal.bytes, '$label/settled-final');
		expect(settledFinal.result.metrics.retypedFunctions == 0,
			'$label/settled-final: expected 0 retyped, got ${settledFinal.result.metrics.retypedFunctions}');
		expect(settledFinal.result.metrics.stageRewrites == 0,
			'$label/settled-final: expected 0 stageRewrites, got ${settledFinal.result.metrics.stageRewrites}');
		if (!checkAndShift) {
			expect(settledFinal.result.metrics.modulesParsed == 0,
				'$label/settled-final: expected 0 modulesParsed, got ${settledFinal.result.metrics.modulesParsed}');
		}
	}

	/**
	 * Server ↔ disk handoff:
	 *   - Warm server session compiles initial build + edit A in memory -> saves store to disk
	 *   - Fresh session 2 loads store from disk -> compiles settled (0 parsed, 0 retyped) -> compiles edit B -> saves delta
	 *   - Fresh session 3 loads store from disk -> compiles settled (0 parsed, 0 retyped)
	 *   All outputs must be byte-identical to fresh cold builds.
	 */
	static function runServerDiskHandoff(root:String):Void {
		var src = root + "/src";
		var stores = root + "/stores";
		HostFiles.createDirectory(root);
		HostFiles.createDirectory(src);

		var mathOpsPath = src + "/MathOps.hx";
		var modelPath = src + "/Model.hx";
		var extra1Path = src + "/Extra1.hx";
		var extra2Path = src + "/Extra2.hx";
		var mainPath = src + "/Main.hx";
		var warmOut = root + "/warm.hl";
		var coldOut = root + "/cold.hl";

		HostFiles.writeText(mathOpsPath, INITIAL_MATH_OPS);
		HostFiles.writeText(modelPath, INITIAL_MODEL);
		HostFiles.writeText(extra1Path, INITIAL_EXTRA1);
		HostFiles.writeText(extra2Path, INITIAL_EXTRA2);
		HostFiles.writeText(mainPath, INITIAL_MAIN);

		function makeRequest(outPath:String, useStore:Bool) {
			var args = [
				"--target=hl",
				"--entry=Main",
				"--root=" + src,
				"--output=" + outPath,
				useStore ? "--build-cache=" + stores : "--build-cache=off",
				"--keep-ir",
				mainPath
			];
			return CompilerArguments.parse(args);
		}

		function buildCold(step:String, expectedValue:Int):Bytes {
			var request = makeRequest(coldOut, false);
			var result = CompilerDriver.compile(request, _ -> {}, new CompilerSession());
			var actual = runIr(result);
			expect(actual == expectedValue, 'handoff/$step (cold): expected $expectedValue, got $actual');
			return HostFiles.readBytes(coldOut);
		}

		// Warm server session: initial build, then edit A in memory, then save store to disk.
		var server1 = new CompilerSession();
		var req0 = makeRequest(warmOut, true);
		var res0 = CompilerDriver.compile(req0, _ -> {}, server1);
		expect(runIr(res0) == 167, 'handoff/initial: expected 167, got ${runIr(res0)}');

		// The server packs the cold build before the first edit, even if it has no pause to write the store.
		server1.betweenBuilds(root);
		#if haxeon
		if (HostSystem.systemName() != "Windows")
			expect(server1.coldBytes > 0, "handoff/initial: no cold storage left the heap");
		#end

		// An unchanged function map must still be written when the output is rebuilt.
		HostFiles.deleteFile(warmOut + ".functions");
		// Edit A: change Extra1.value() from 10 to 105 (different byte length so FileStamp always detects it).
		HostFiles.writeText(extra1Path,
			"class Extra1 {\n" + "  public static function value():Int return 105;\n" + "}\n");
		var reqA = makeRequest(warmOut, true);
		var resA = CompilerDriver.compile(reqA, _ -> {}, server1);
		expect(runIr(resA) == 262, 'handoff/edit-A: expected 262, got ${runIr(resA)}');
		expect(server1.saveQueryStore(reqA), "handoff/edit-A: saveQueryStore failed");
		var coldA = buildCold("edit-A", 262);
		expectSameBytes(HostFiles.readBytes(coldOut + ".functions"), HostFiles.readBytes(warmOut + ".functions"),
			"handoff/edit-A function map");
		expectSameBytes(coldA, HostFiles.readBytes(warmOut), "handoff/edit-A");

		// Fresh session 2 loads store from disk -> settled compile (0 parsed, 0 retyped).
		var session2 = new CompilerSession();
		var reqS2Settled = makeRequest(warmOut, true);
		var resS2Settled = CompilerDriver.compile(reqS2Settled, _ -> {}, session2);
		expect(runIr(resS2Settled) == 262, 'handoff/session2-settled: expected 262, got ${runIr(resS2Settled)}');
		expect(resS2Settled.metrics.modulesParsed == 0,
			'handoff/session2-settled: expected 0 modulesParsed, got ${resS2Settled.metrics.modulesParsed}');
		expect(resS2Settled.metrics.retypedFunctions == 0,
			'handoff/session2-settled: expected 0 retypedFunctions, got ${resS2Settled.metrics.retypedFunctions}');
		expectSameBytes(coldA, HostFiles.readBytes(warmOut), "handoff/session2-settled");

		// Session 2 compiles edit B (signature change in Extra2 + caller in Main) -> saves delta.
		HostFiles.writeText(extra2Path,
			"class Extra2 {\n" + "  public static function value(mult:Int):Int return 20 * mult;\n" + "}\n");
		HostFiles.writeText(mainPath, INITIAL_MAIN.replace("Extra2.value()", "Extra2.value(3)"));
		// 262 - 20 + 60 = 302.
		var reqB = makeRequest(warmOut, true);
		var resB = CompilerDriver.compile(reqB, _ -> {}, session2);
		expect(runIr(resB) == 302, 'handoff/edit-B: expected 302, got ${runIr(resB)}');
		expect(session2.saveQueryStore(reqB), "handoff/edit-B: saveQueryStore failed");
		var coldB = buildCold("edit-B", 302);
		expectSameBytes(coldB, HostFiles.readBytes(warmOut), "handoff/edit-B");

		var storeDirs = QueryStoreFiles.stores(stores);
		expect(storeDirs.length == 1 && QueryStoreFiles.count(storeDirs[0]) == 2,
			'handoff/edit-B: expected 1 store with 2 segments, got ${storeDirs.length} stores');

		// Third session loads store (base + delta) -> settled compile (0 parsed, 0 retyped).
		var session3 = new CompilerSession();
		var reqS3Settled = makeRequest(warmOut, true);
		var resS3Settled = CompilerDriver.compile(reqS3Settled, _ -> {}, session3);
		expect(runIr(resS3Settled) == 302, 'handoff/session3-settled: expected 302, got ${runIr(resS3Settled)}');
		expect(resS3Settled.metrics.modulesParsed == 0,
			'handoff/session3-settled: expected 0 modulesParsed, got ${resS3Settled.metrics.modulesParsed}');
		expect(resS3Settled.metrics.retypedFunctions == 0,
			'handoff/session3-settled: expected 0 retypedFunctions, got ${resS3Settled.metrics.retypedFunctions}');
		expectSameBytes(coldB, HostFiles.readBytes(warmOut), "handoff/session3-settled");
	}

	/**
	 * A compile server's session across pauses (`CompilerSession.saveAndEvictDeferred`): after each, the IR bodies it wrote are read from
	 * the segment, and every build made from them, of a body, a signature, a new module and the first text again, is the fresh one. More
	 * pauses than a store has segments write it whole again from evicted bodies; the store must stay one a process starts from.
	 */
	static function runEvictedSession(root:String, options:Array<String>):Void {
		var src = root + "/src", stores = root + "/stores", warmOut = root + "/warm.hl", coldOut = root + "/cold.hl";
		HostFiles.createDirectory(root);
		HostFiles.createDirectory(src);
		var mathPath = src + "/MathOps.hx", extraPath = src + "/Extra2.hx", mainPath = src + "/Main.hx";
		HostFiles.writeText(mathPath, INITIAL_MATH_OPS);
		HostFiles.writeText(src + "/Model.hx", INITIAL_MODEL);
		HostFiles.writeText(src + "/Extra1.hx", INITIAL_EXTRA1);
		HostFiles.writeText(extraPath, INITIAL_EXTRA2);
		HostFiles.writeText(mainPath, INITIAL_MAIN);
		function request(output:String, cache:String, options:Array<String>)
			return CompilerArguments.parse([
				"--target=hl",
				"--entry=Main",
				"--root=" + src,
				"--output=" + output,
				"--build-cache=" + cache,
				"--keep-ir"
			].concat(options)
				.concat([mainPath]));
		function buildCold(step:String, expected:Int):Bytes {
			var actual = runIr(CompilerDriver.compile(request(coldOut, "off", []), _ -> {}, new CompilerSession()));
			expect(actual == expected, 'evicted/$step (cold): expected $expected, got $actual');
			return HostFiles.readBytes(coldOut);
		}
		var session = new CompilerSession(), retyped = 0;
		function build(step:String, expected:Int, pauses:Bool):Void {
			var warm = request(warmOut, stores, options),
				result = CompilerDriver.compile(warm, _ -> {}, session),
				actual = runIr(result);
			retyped = result.metrics.retypedFunctions;
			expect(actual == expected, 'evicted/$step (warm): expected $expected, got $actual');
			expectSameBytes(buildCold(step, expected), HostFiles.readBytes(warmOut), 'evicted/$step');
			session.deferQueryStore(warm);
			session.betweenBuilds(step == "cold" ? root : null);
			if (pauses) {
				var moved = session.coldBytes, unwritten = session.saveAndEvictDeferred();
				expect(unwritten == null, 'evicted/$step: the store was not written: $unwritten');
				#if haxeon
				expect(session.evictedBodies > 0, 'evicted/$step: no body left the session for the store');
				if (HostSystem.systemName() != "Windows")
					expect(session.coldBytes > moved, 'evicted/$step: nothing else left the heap');
				#end
			}
		}
		build("cold", 167, true);
		// A pause lets go of tables that only spare lookups (`DeclarationFacts.releaseLookups`) and moves names out of the heap:
		// what the session typed is still reused.
		build("idle-noop", 167, false);
		expect(retyped == 0, 'evicted/idle-noop: a no-op after a pause typed $retyped functions');
		HostFiles.writeText(mathPath, INITIAL_MATH_OPS.replace("helper(x) + 1", "helper(x) + 15"));
		build("body", 181, true);
		expect(retyped == 1, 'evicted/body: a body edit after a pause typed $retyped functions');
		// An edit between pauses leaves its bodies packed beside the evicted ones.
		HostFiles.writeText(mathPath, INITIAL_MATH_OPS.replace("helper(x) + 1", "helper(x) + 135"));
		build("body-unpaused", 301, false);
		HostFiles.writeText(extraPath,
			"class Extra2 {\n  public static function value(mult:Int):Int return 20 * mult;\n}\n");
		HostFiles.writeText(mainPath, INITIAL_MAIN.replace("Extra2.value()", "Extra2.value(3)"));
		build("signature", 341, true);
		HostFiles.writeText(src + "/Bonus.hx", "class Bonus {\n  public static function value():Int return 5;\n}\n");
		HostFiles.writeText(mainPath,
			INITIAL_MAIN.replace("Extra2.value()", "Extra2.value(3) + Bonus.value()"));
		build("new-module", 346, true);
		for (round in 0...14) {
			HostFiles.writeText(mathPath,
				INITIAL_MATH_OPS.replace("helper(x) + 1", "helper(x) + " + (1000 + round)));
			build('round-$round', 1211 + round, true);
		}
		var restarted = runIr(CompilerDriver.compile(request(warmOut, stores, options), _ -> {},
			new CompilerSession()));
		expect(restarted == 1224, 'evicted/restarted: expected 1224, got $restarted');
		expectSameBytes(buildCold("restarted", 1224), HostFiles.readBytes(warmOut), "evicted/restarted");
	}

	/**
	 * A function kept across a restart that tests a value against a class: the test compares the value's class id with the class's
	 * range, which a stage wrote into it from facts of the program. The session loaded from the store verifies that function's memo
	 * at its first edit, which reads no fact that changed; a later edit in the same session that numbers the classes anew must make
	 * it again. A memo held there only because no fact marked it, though this process never registered what it read, keeps the old
	 * range, so the test fails for a value of the class.
	 */
	static function runRestartedClassIds(root:String):Void {
		var src = root + "/src";
		HostFiles.createDirectory(root);
		HostFiles.createDirectory(src);
		var shapesPath = src + "/Shapes.hx",
			probePath = src + "/Probe.hx",
			extraPath = src + "/Extra.hx",
			mainPath = src + "/Main.hx";
		var shapes = "class Shape {\n  public function new() {}\n}\n"
			+ "class Square extends Shape {\n  public function new() super();\n}\n";
		HostFiles.writeText(shapesPath, shapes);
		HostFiles.writeText(probePath,
			"import Shapes;\nclass Probe {\n  public static function isSquare(value:Dynamic):Bool return value is Square;\n}\n");
		HostFiles.writeText(extraPath, "class Extra {\n  public static function value():Int return 1;\n}\n");
		var main = "import Shapes;\nclass Main {\n"
			+ "  public static function run():Int {\n"
			+ "    var shapes:Array<Shape> = [new Shape(), new Square()];\n"
			+ "    return (Probe.isSquare(shapes[1]) ? 100 : 0) + (Probe.isSquare(shapes[0]) ? 10 : 0) + Extra.value();\n"
			+ "  }\n"
			+ "  public static function main():Void {\n"
			+ "    println(run());\n"
			+ "  }\n"
			+ "}\n";
		HostFiles.writeText(mainPath, main);
		var server1 = new CompilerSession();
		restartedWarm(root, "initial", server1, 101);
		expect(server1.saveQueryStore(restartedRequest(root, true)), "class-ids/initial: saveQueryStore failed");

		// The restarted session's first build edits a body: the class ids hold, so `Probe.isSquare` is verified and kept.
		var session2 = new CompilerSession();
		HostFiles.writeText(extraPath, "class Extra {\n  public static function value():Int return 2;\n}\n");
		restartedWarm(root, "restarted body edit", session2, 102);

		// Its next build adds classes, which number `Square` and its range anew.
		HostFiles.writeText(shapesPath, "class Circle extends Shape {\n  public function new() super();\n}\n"
			+ "class Arc extends Circle {\n  public function new() super();\n}\n" + shapes);
		HostFiles.writeText(mainPath,
			main.replace("[new Shape(), new Square()]", "[new Shape(), new Square(), new Circle(), new Arc()]"));
		restartedWarm(root, "classes added", session2, 102);
	}

	/**
	 * The same of a function kept across a restart that reads a structure held by value in another: its form names every field
	 * of the inner one, by a fact of the inner one's layout. An edit of the inner structure's fields in the restarted session's
	 * second build must make the function again; kept, it names fields the structure no longer has.
	 */
	static function runRestartedValueLayout(root:String):Void {
		var src = root + "/src";
		HostFiles.createDirectory(root);
		HostFiles.createDirectory(src);
		var layoutsPath = src + "/Layouts.hx", extraPath = src + "/Extra.hx";
		function layouts(fields:String, made:String):String
			return "struct Inner {\n  " + fields + "\n  public var p:Int;\n  public function new() { " + made
				+ " p = 3; }\n}\n"
				+ "struct Big {\n  public final style:Inner;\n  public final e:Int;\n"
				+ "  public function new() { style = new Inner(); e = 4; }\n"
				+ "  public function size():Int return e + style.p;\n}\n";
		HostFiles.writeText(layoutsPath, layouts("public var a:Float;\n  public var b:Float;", "a = 1; b = 2;"));
		HostFiles.writeText(extraPath, "class Extra {\n  public static function value():Int return 1;\n}\n");
		HostFiles.writeText(src + "/Main.hx", "import Layouts;\nclass Main {\n"
			+ "  @:keep public static function run():Int return new Big().size() + Extra.value();\n"
			+ "  public static function main():Void {\n    println(run());\n  }\n}\n");

		var server1 = new CompilerSession();
		restartedWarm(root, "initial", server1, 8);
		expect(server1.saveQueryStore(restartedRequest(root, true)), "value-layout/initial: saveQueryStore failed");

		// The restarted session's first build edits a body: the layouts hold, so `Big.size` is verified and kept.
		var session2 = new CompilerSession();
		HostFiles.writeText(extraPath, "class Extra {\n  public static function value():Int return 2;\n}\n");
		restartedWarm(root, "restarted body edit", session2, 9);

		// Its next build gives the inner structure other fields.
		HostFiles.writeText(layoutsPath,
			layouts("public var x:Float;\n  public var y:Float;\n  public var z:Float;", "x = 1; y = 2; z = 3;"));
		restartedWarm(root, "fields changed", session2, 9);
	}

	/**
	 * A specialization outlives edits of its module elsewhere, and keeps its span in the text it was typed from, whose bytes the
	 * session lets go of once it holds a later one. Each pause must still write the store, and a process started from it must build
	 * what a fresh one does: with the generic function where it was, moved, and changed in place.
	 */
	static function runRetiredSourceSpecialization(root:String):Void {
		var src = root + "/src";
		HostFiles.createDirectory(root);
		HostFiles.createDirectory(src);
		function generics(before:String, picked:String, plain:Int):String
			return before + "class Generics {\n  public static function pick<T>(left:T, right:T, first:Bool):T {\n"
				+ "    return first ? " + picked + ";\n  }\n"
				+ "  public static function plain():Int return " + plain + ";\n}\n";
		HostFiles.writeText(src + "/Main.hx",
			"class Main {\n  @:keep public static function run():Int return Generics.pick(40, 7, true) + Generics.plain();\n"
			+ "  public static function main():Void {\n    println(run());\n  }\n}\n");
		var session = new CompilerSession();
		for (edit in [
			{step: "initial", text: generics("", "left : right", 1), expected: 41},
			{step: "after it", text: generics("", "left : right", 2), expected: 42},
			{step: "after it again", text: generics("", "left : right", 30), expected: 70},
			{step: "moved", text: generics("// moved\n", "left : right", 30), expected: 70},
			{step: "after the move", text: generics("// moved\n", "left : right", 4), expected: 44},
			{step: "changed in place", text: generics("// moved\n", "right : left", 4), expected: 11},
			{step: "after the change", text: generics("// moved\n", "right : left", 5), expected: 12}
		]) {
			HostFiles.writeText(src + "/Generics.hx", edit.text);
			restartedWarm(root, edit.step, session, edit.expected);
			session.deferQueryStore(restartedRequest(root, true));
			session.betweenBuilds();
			var unwritten = session.saveAndEvictDeferred();
			expect(unwritten == null, 'retired-source/${edit.step}: the store was not written: $unwritten');
			var restarted = restartedWarm(root, edit.step + ", restarted", new CompilerSession(), edit.expected);
			expect(restarted.metrics.retypedFunctions == 0,
				'retired-source/${edit.step}: a restart typed ${restarted.metrics.retypedFunctions} functions the store holds');
			// The restarted process's first build is of another text of the module: what it takes of it is checked against that.
			HostFiles.writeText(src + "/Generics.hx",
				edit.text.replace("plain():Int return ", "plain():Int return 100 + "));
			restartedWarm(root, edit.step + ", restarted and edited", new CompilerSession(), edit.expected + 100);
		}
	}

	/**
	 * A restarted session's first build changes the structure a generic class is made for. A method of the class made for the
	 * old structure asked for specializations of its own: it is reached by nothing now, so they leave the typed program with
	 * it, although the restarted session has not loaded the method's typed function. The written bytes do not tell: what
	 * nothing reaches is not written.
	 */
	static function runRestartedDroppedSpecialization(root:String):Void {
		var src = root + "/src";
		HostFiles.createDirectory(root);
		HostFiles.createDirectory(src);
		var cachesPath = src + "/Caches.hx";
		// The class and the function the method asks for are another module's, which the edit leaves as it was.
		HostFiles.writeText(src + "/Kinds.hx", "class KindBase {\n  public var slot = 0;\n  public function new() {}\n"
			+ "  public function count():Int return 0;\n}\n"
			+ "@:generic\nclass Kind<V> extends KindBase {\n  var values:Array<Null<V>> = [];\n"
			+ "  public function write(value:V):Void values.push(value);\n"
			+ "  override public function count():Int return values.length;\n}\n"
			+ "class Registry {\n  public var kinds:Array<KindBase> = [];\n  public function new() {}\n"
			+ "  public function register<K:KindBase>(kind:K):K {\n    kind.slot = kinds.length;\n    kinds.push(kind);\n"
			+ "    return kind;\n  }\n}\n");
		function caches(fields:String, made:String):String
			return "import Kinds;\ntypedef Entry = {" + fields + "}\n"
				+ "@:generic\nclass Cache<T> {\n  public final kind:Kind<T>;\n"
				+ "  public function new() {\n    kind = new Kind<T>();\n  }\n"
				+ "  public function register(registry:Registry):Void registry.register(kind);\n}\n"
				+ "class Caches {\n  public static function count():Int {\n    var cache = new Cache<Entry>(), registry = new Registry();\n"
				+ "    cache.register(registry);\n    cache.kind.write(" + made + ");\n"
				+ "    var counted = 0;\n    for (kind in registry.kinds)\n      counted += kind.count();\n"
				+ "    return counted + registry.kinds.length;\n  }\n}\n";
		HostFiles.writeText(cachesPath, caches("final a:Int;", "{a: 1}"));
		HostFiles.writeText(src + "/Main.hx", "import Caches;\nclass Main {\n"
			+ "  @:keep public static function run():Int return Caches.count();\n"
			+ "  public static function main():Void {\n    println(run());\n  }\n}\n");

		var server1 = new CompilerSession();
		restartedWarm(root, "initial", server1, 2);
		expect(server1.saveQueryStore(restartedRequest(root, true)),
			"dropped-specialization/initial: saveQueryStore failed");

		var session2 = new CompilerSession();
		HostFiles.writeText(cachesPath, caches("final a:Int; final b:Int;", "{a: 1, b: 2}"));
		restartedWarm(root, "structure changed", session2, 2);
		var fresh = new CompilerSession();
		CompilerDriver.compile(restartedRequest(root, false), _ -> {}, fresh);
		var kept = specializedClasses(session2), made = specializedClasses(fresh);
		expect(kept.join(" ") == made.join(" "),
			'dropped-specialization: the restarted session holds the generic classes $kept, a fresh one $made');
	}

	/**
	 * Each edit of a generic class, in a session of its own, types a function of another module again, which the session holds as
	 * the store had it. What that function's closures and their adapters capture stays in the program with them.
	 */
	static function runRestartedClosures(root:String):Void {
		var src = root + "/src";
		HostFiles.createDirectory(root);
		HostFiles.createDirectory(src);
		function holder(before:String, fields:String):String
			return before + "class Holder<T> {\n  public var value:T;\n" + fields
				+ "  public function new(value:T) {\n    this.value = value;\n  }\n"
				+ "  public function map<U>(f:T->U):Holder<U> return new Holder(f(value));\n}\n";
		HostFiles.writeText(src + "/Uses.hx",
			"class Slot<T> {\n  public final value:T;\n  final next:Int->Int = x -> x + 1;\n"
			+ "  public function new(value:T) this.value = value;\n  public function after(x:Int):Int return next(x);\n}\n"
			+ "class Uses {\n  final twice:Int->Int = x -> x * 2;\n  final less:Int->Int = x -> x - 1;\n  function new() {}\n"
			+ "  public static function count(seed:Int):Int {\n    var k = seed;\n"
			+ "    var moved = new Holder(seed).map(x -> x + k), listed = moved.map(x -> [x, k]);\n"
			+ "    return moved.value + listed.value.length + new Uses().twice(k) + new Uses().less(k) + new Slot(\"s\").after(k);\n  }\n}\n");
		HostFiles.writeText(src + "/Main.hx",
			"class Main {\n  @:keep public static function run():Int return Uses.count(2);\n"
			+ "  public static function main():Void {\n    println(run());\n  }\n}\n");
		var field = "  public var revision:Int = 0;\n";
		for (edit in [
			{step: "initial", text: holder("", "")},
			{step: "line moved", text: holder("// moved\n", "")},
			{step: "field added", text: holder("// moved\n", field)},
			{step: "line moved after it", text: holder("// moved\n// again\n", field)},
			{step: "line moved again", text: holder("// moved\n// again\n\n", field)},
			{step: "nothing changed", text: holder("// moved\n// again\n\n", field)}
		]) {
			HostFiles.writeText(src + "/Holder.hx", edit.text);
			var session = new CompilerSession();
			restartedWarm(root, edit.step, session, 14);
			session.saveQueryStore(restartedRequest(root, true));
		}
	}

	/** The generic classes made for their arguments that `session`'s typed program holds, in order of name. */
	static function specializedClasses(session:CompilerSession):Array<String> {
		var held = @:privateAccess session.compiler,
			typed = held == null ? null : held.state.typedDeclarations;
		var names = typed == null ? [] : [
			for (made in typed.classes)
				if (compiler.semantic.GeneratedNames.isOwnerSpecialization(made.name))
				made.name
		];
		names.sort((left, right) -> left < right ? -1 : left > right ? 1 : 0);
		return names;
	}

	/** The request of a restart case's build of `root/src/Main.hx`: with the query store under `root`, or cold without one. */
	static function restartedRequest(root:String, useStore:Bool)
		return CompilerArguments.parse([
			"--target=hl",
			"--entry=Main",
			"--root=" + root + "/src",
			"--output=" + root + (useStore ? "/warm.hl" : "/cold.hl"),
			useStore ? "--build-cache=" + root + "/stores" : "--build-cache=off",
			"--keep-ir",
			root + "/src/Main.hx"
		]);

	/**
	 * Builds a restart case's sources in `session` with the query store, and cold in a session of its own: both run to
	 * `expectedValue`, and write the same bytes. Returns the build with the store.
	 */
	static function restartedWarm(root:String, step:String, session:CompilerSession,
			expectedValue:Int):compiler.Compiler.CompileResult {
		var label = Paths.withoutDirectory(root) + "/" + step;
		var cold = CompilerDriver.compile(restartedRequest(root, false), _ -> {}, new CompilerSession());
		expect(runIr(cold) == expectedValue, '$label (cold): expected $expectedValue, got ${runIr(cold)}');
		var coldBytes = HostFiles.readBytes(root + "/cold.hl");
		var warm = CompilerDriver.compile(restartedRequest(root, true), _ -> {}, session);
		expect(runIr(warm) == expectedValue, '$label (warm): expected $expectedValue, got ${runIr(warm)}');
		expectSameBytes(coldBytes, HostFiles.readBytes(root + "/warm.hl"), label);
		return warm;
	}

	static function runIr(result:compiler.Compiler.CompileResult):Int {
		return new IrInterpreter(result.ir).run("Main.run");
	}

	static function expectSameBytes(expected:Bytes, actual:Bytes, label:String):Void {
		expect(expected.compare(actual) == 0,
			'$label: output bytes differ from fresh cold build (expected ${expected.length} bytes, got ${actual.length})');
	}

	static function removeTree(path:String):Void {
		removeTreeInner(path);
	}

	static function removeTreeInner(path:String):Void {
		if (!HostFiles.exists(path))
			return;
		if (HostFiles.isDirectory(path)) {
			for (entry in HostFiles.readDirectory(path))
				removeTreeInner(path + "/" + entry);
			try
				HostFiles.deleteDirectory(path)
			catch (_:Exception) {}
		} else {
			try
				HostFiles.deleteFile(path)
			catch (_:Exception) {}
		}
	}

	static function expect(condition:Bool, message:String):Void {
		if (!condition)
			throw "MultiEditRestartReplayMain: " + message;
	}
}
