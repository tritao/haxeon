import compiler.CompileOptions;
import compiler.Compiler;
import compiler.compilation.BackendArtifact.BackendArtifacts;
import compiler.core.Diagnostic.CompileError;
import compiler.query.QueryStore.StoredQueries;

/**
 * A generic function specialization lives as long as a root reaches it, whichever caller asked first
 * (docs/adr/0042-results-are-owned-by-stable-identity.md): with two shared keys, reordering or removing the first caller keeps
 * the remaining specializations, removing the last root drops them and the helpers only they reach, a failed edit publishes
 * nothing and its fix builds what a fresh compiler builds, and a session restarted from its store agrees too. Each warm build
 * is compared with a fresh build of the same sources by the emitted program's exit code, function set and, outside live
 * builds, emitted bytes; never by how much it retyped.
 */
class SpecializationLifecycleMain {
	static inline final IDENTITY = "specialization lifecycle test";

	/** `pick` has an Int and a String key; `nested` reaches `pick` through its own key; `depth` calls itself. */
	static final LIB = [
		"class Lib {",
		"	public static function pick<T>(a:T, b:T, first:Bool):T return first ? a : b;",
		"	public static function nested<T>(a:T, b:T):T return pick(a, b, false);",
		"	public static function depth<T>(value:T, n:Int):Int return n <= 0 ? 0 : 1 + depth(value, n - 1);",
		"}"
	].join("\n");

	/** `pick` moved down a line, with an unrelated field before it. */
	static final LIB_MOVED = [
		"class Lib {",
		"	public static var unrelated:Int = 0;",
		"",
		"	public static function pick<T>(a:T, b:T, first:Bool):T return first ? a : b;",
		"	public static function nested<T>(a:T, b:T):T return pick(a, b, false);",
		"	public static function depth<T>(value:T, n:Int):Int return n <= 0 ? 0 : 1 + depth(value, n - 1);",
		"}"
	].join("\n");

	/** `pick` now ignores `first`: every caller's result changes. */
	static final LIB_BODY = StringTools.replace(LIB, "first ? a : b", "first ? b : a");

	static final LIB_BROKEN = StringTools.replace(LIB, "first ? a : b", "first ? a : missingName");

	/** Uses both keys of `pick`, and `depth<Int>`. */
	static final CALLER_A = "class CallerA { public static function run():Int "
		+ "return Lib.pick(1, 2, true) + Lib.pick(\"aa\", \"b\", true).byteLength() + Lib.depth(0, 2); }";

	static final CALLER_B =
		"class CallerB { public static function run():Int return Lib.pick(10, 20, true) + Lib.nested(5, 6); }";
	static final CALLER_C =
		"class CallerC { public static function run():Int return Lib.pick(\"ccc\", \"d\", true).byteLength(); }";
	static final CALLER_B_BROKEN =
		"class CallerB { public static function run():Int return Lib.pick(10, \"x\", true); }";
	static final CONTROL = "class Control { public static function run():Int return 100; }";

	static function main_(calls:Array<String>):String
		return 'class Main { static function main():Int return ${calls.length == 0 ? "0" : calls.join(" + ")}; }';

	static final ALL = ["CallerA.run()", "CallerB.run()", "CallerC.run()", "Control.run()"];

	static final PICK = "$generic:Lib.pick[";
	static final NESTED = "$generic:Lib.nested[";
	static final DEPTH = "$generic:Lib.depth[";

	static var failures:Array<String> = [];

	final inlining:Bool;

	function new(inlining:Bool)
		this.inlining = inlining;

	static function main():Void {
		for (inlining in [false, true]) {
			var suite = new SpecializationLifecycleMain(inlining);
			for (live in [false, true])
				suite.editSequence(live);
			suite.restartSequence();
			suite.initializerRequests();
		}
		if (failures.length > 0) {
			for (failure in failures)
				Sys.println("FAIL: " + failure);
			Sys.exit(1);
		}
		Sys.println("PASS: generic function specializations follow their roots across edits and restarts");
	}

	/** An existing initializer gains a request without gaining a function or a new fact id. */
	function initializerRequests():Void {
		var holder = "class Holder { public final value:Int = 0; public function new() {} }";
		var files = [
			"Lib.hx" => LIB,
			"Holder.hx" => holder,
			"Control.hx" => CONTROL,
			"Main.hx" => "class Main { static function main():Int { var holder = new Holder(); "
				+ "var read = () -> holder.value; return read() + Control.run(); } }"
		];
		var warm = newCompiler(files, false, true);
		step(warm, files, false, "initializer before request", 100, [], [PICK], 0);
		edit(warm, files, "Holder.hx", StringTools.replace(holder, "= 0", "= Lib.pick(1, 2, true)"));
		step(warm, files, false, "initializer gains request", 101, [PICK], [], 1);
		edit(warm, files, "Control.hx", StringTools.replace(CONTROL, "100", "200"));
		step(warm, files, false, "initializer keeps request", 201, [PICK], [], 1);
		edit(warm, files, "Holder.hx", holder);
		step(warm, files, false, "initializer drops request", 200, [], [PICK], 0);
	}

	static function baseFiles():Map<String, String>
		return [
			"Lib.hx" => LIB,
			"CallerA.hx" => CALLER_A,
			"CallerB.hx" => CALLER_B,
			"CallerC.hx" => CALLER_C,
			"Control.hx" => CONTROL,
			"Main.hx" => main_(ALL)
		];

	/**
	 * One warm session through the lifecycle. `files` accumulates the sources, so each step's fresh build compiles exactly
	 * what the warm one sees.
	 */
	function editSequence(live:Bool):Void {
		var mode = live ? "live" : "plain";
		var files = baseFiles();
		var warm = newCompiler(files, live, true);
		// 1 + 2 + 10 + 6 + 3 + 100 (+ depth 2)
		step(warm, files, live, '$mode: cold', 124, [PICK, NESTED, DEPTH], [], 2);

		// Reorder: B is now the first to request pick<Int>; nothing about the specializations changes.
		edit(warm, files, "Main.hx", main_(["CallerB.run()", "CallerC.run()", "CallerA.run()", "Control.run()"]));
		step(warm, files, live, '$mode: callers reordered', 124, [PICK, NESTED, DEPTH], [], 2);

		// Remove the original first caller from the roots: pick<Int> and pick<String> stay through B and C, depth goes.
		edit(warm, files, "Main.hx", main_(["CallerB.run()", "CallerC.run()", "Control.run()"]));
		step(warm, files, live, '$mode: first caller unrooted', 119, [PICK, NESTED], [DEPTH], 2);

		// Remove the first caller's module too.
		warm.remove("CallerA.hx");
		files.remove("CallerA.hx");
		step(warm, files, live, '$mode: first caller deleted', 119, [PICK, NESTED], [DEPTH], 2);

		// Drop B: pick<Int> was B's and nested<Int>'s; only pick<String> stays.
		edit(warm, files, "Main.hx", main_(["CallerC.run()", "Control.run()"]));
		step(warm, files, live, '$mode: only String key left', 103, [PICK], [NESTED, DEPTH], 1);

		// Last root removed: no specialization of Lib remains.
		edit(warm, files, "Main.hx", main_(["Control.run()"]));
		step(warm, files, live, '$mode: last root removed', 100, [], [PICK, NESTED, DEPTH], 0);

		// Roots come back, with A restored: the same set as cold.
		edit(warm, files, "CallerA.hx", CALLER_A);
		edit(warm, files, "Main.hx", main_(ALL));
		step(warm, files, live, '$mode: roots restored', 124, [PICK, NESTED, DEPTH], [], 2);

		// A failed edit of the generic origin publishes nothing; its fix builds what a fresh compiler builds.
		edit(warm, files, "Lib.hx", LIB_BROKEN);
		failingStep(warm, '$mode: broken origin');
		edit(warm, files, "Lib.hx", LIB_BODY);
		// pick now returns the other argument: 2 + 1 + 2 + 20 + 5 + 1 + 100
		step(warm, files, live, '$mode: origin fixed with a new body', 131, [PICK, NESTED, DEPTH], [], 2);

		// A failed edit of a caller that requests a conflicting key; then back.
		edit(warm, files, "CallerB.hx", CALLER_B_BROKEN);
		failingStep(warm, '$mode: broken caller');
		edit(warm, files, "CallerB.hx", CALLER_B);
		step(warm, files, live, '$mode: caller fixed', 131, [PICK, NESTED, DEPTH], [], 2);

		// A pure move of the generic origin plus an unrelated field before it, and the original body back.
		edit(warm, files, "Lib.hx", LIB_MOVED);
		step(warm, files, live, '$mode: origin moved', 124, [PICK, NESTED, DEPTH], [], 2);
		edit(warm, files, "Lib.hx", LIB);
		step(warm, files, live, '$mode: origin moved back', 124, [PICK, NESTED, DEPTH], [], 2);
	}

	/** Restart from a store, then remove the first caller, then the last root, then restore; each build agrees with fresh. */
	function restartSequence():Void {
		var files = baseFiles();
		var first = newCompiler(files, false, false);
		step(first, files, false, "restart: before save", 124, [PICK, NESTED, DEPTH], [], 2);
		// Restored outlines and modules are compared with fresh parses and typing.
		var checked = loaded([save(first)], files, true);
		if (checked != null)
			step(checked, files, false, "checked restart: unchanged", 124, [PICK, NESTED, DEPTH], [], 2);
		var restarted = loaded([save(first)], files);
		if (restarted == null)
			return;
		step(restarted, files, false, "restart: unchanged", 124, [PICK, NESTED, DEPTH], [], 2);
		// Exercise restored inputs and nested dependencies on the first move and its reversal.
		edit(restarted, files, "Lib.hx", LIB_MOVED);
		step(restarted, files, false, "restart: moved", 124, [PICK, NESTED, DEPTH], [], 2);
		edit(restarted, files, "Lib.hx", LIB);
		step(restarted, files, false, "restart: moved back", 124, [PICK, NESTED, DEPTH], [], 2);
		edit(restarted, files, "Main.hx", main_(["CallerB.run()", "CallerC.run()", "Control.run()"]));
		step(restarted, files, false, "restart: first caller unrooted", 119, [PICK, NESTED], [DEPTH], 2);

		// Save again after unrooting, restart a second time, and remove the last root.
		var second = loaded([save(restarted)], files);
		if (second == null)
			return;
		edit(second, files, "Main.hx", main_(["Control.run()"]));
		step(second, files, false, "restart twice: last root removed", 100, [], [PICK, NESTED, DEPTH], 0);
		edit(second, files, "Main.hx", main_(ALL));
		step(second, files, false, "restart twice: roots restored", 124, [PICK, NESTED, DEPTH], [], 2);

		// A failed edit right after a restart, then its fix.
		var third = loaded([save(first)], baseFiles());
		if (third == null)
			return;
		var thirdFiles = baseFiles();
		edit(third, thirdFiles, "Lib.hx", LIB_BROKEN);
		failingStep(third, "restart: broken origin");
		edit(third, thirdFiles, "Lib.hx", LIB_BODY);
		step(third, thirdFiles, false, "restart: origin fixed", 131, [PICK, NESTED, DEPTH], [], 2);
	}

	/**
	 * Builds `warm` and a fresh compiler of `files`, and checks the result, which specializations exist, that `pick` has
	 * `pickKeys` keys, and that the warm build matches the fresh one.
	 */
	function step(warm:Compiler, files:Map<String, String>, live:Bool, label:String, exit:Int,
			present:Array<String>,
			absent:Array<String>, pickKeys:Int):Void {
		label = (inlining ? "inline " : "no-inline ") + label;
		try {
			var built = warm.compile("Main");
			var names = functionNames(built);
			var result = GeneratedProgramRunner.exitCode(built);
			if (result != exit)
				failures.push('$label: warm build returned $result, expected $exit');
			// A fully inlined specialization can disappear from final IR. Check demand with inlining disabled.
			if (!inlining)
				for (prefix in present)
					if (count(names, prefix) == 0)
						failures.push('$label: no $prefix specialization');
			if (!live)
				for (prefix in absent)
					if (count(names, prefix) > 0)
						failures.push('$label: ${matching(names, prefix)} kept though no root reaches it');
			if (!live && !inlining && count(names, PICK) != pickKeys)
				failures.push('$label: ${count(names, PICK)} pick specializations, expected $pickKeys: ${matching(names, PICK)}');
			var fresh = newCompiler(files, live, false).compile("Main");
			var expected = functionNames(fresh);
			if (expected.join("\n") != names.join("\n"))
				failures.push('$label: warm functions differ from fresh: ${difference(names, expected)}');
			// A live session keeps its function slots stable for patching, so only a plain build must match fresh bytes.
			else if (!live && !sameBytes(built, fresh))
				failures.push('$label: warm bytes differ from a fresh build of the same sources');
		} catch (error:Dynamic) {
			failures.push('$label: ${Std.string(error)}');
		}
	}

	static function failingStep(warm:Compiler, label:String):Void {
		try {
			warm.compile("Main");
			failures.push('$label: the broken edit compiled');
		} catch (_:CompileError) {
			// A user diagnostic is expected. An internal compiler error must fail the test.
		}
	}

	function newCompiler(files:Map<String, String>, live:Bool, check:Bool):Compiler {
		var result = new Compiler("stdlib");
		result.livePatching = live;
		result.options = new CompileOptions({checkReuse: check, inlining: inlining});
		for (path => source in files)
			result.update(path, source);
		return result;
	}

	static function edit(target:Compiler, files:Map<String, String>, path:String, source:String):Void {
		files.set(path, source);
		target.update(path, source);
	}

	static function save(target:Compiler):haxe.io.Bytes {
		target.state.storedModules.capture(target.state);
		return target.state.queries.save(IDENTITY, true).bytes();
	}

	function loaded(segments:Array<haxe.io.Bytes>, files:Map<String, String>, check = false):Null<Compiler> {
		var result = new Compiler("stdlib", null, null, new StoredQueries(IDENTITY, segments, true));
		result.livePatching = false;
		result.options = new CompileOptions({checkReuse: check, inlining: inlining});
		if (!result.storeLoaded) {
			failures.push("restart: the store does not load");
			return null;
		}
		for (path => source in files)
			result.update(path, source);
		return result;
	}

	static function functionNames(built:compiler.Compiler.CompileResult):Array<String> {
		var names = [for (fn in built.ir.functions) fn.name];
		names.sort(Reflect.compare);
		return names;
	}

	static function count(names:Array<String>, prefix:String):Int
		return matching(names, prefix).length;

	static function matching(names:Array<String>, prefix:String):Array<String>
		return [for (name in names) if (StringTools.startsWith(name, prefix)) name];

	static function sameBytes(left:compiler.Compiler.CompileResult, right:compiler.Compiler.CompileResult):Bool
		return BackendArtifacts.hashLinkBytes(BackendArtifacts.hashLink(left.artifact))
			.sameBytes(BackendArtifacts.hashLinkBytes(BackendArtifacts.hashLink(right.artifact)));

	static function difference(actual:Array<String>, expected:Array<String>):String {
		var extra = [for (name in actual) if (expected.indexOf(name) < 0) name];
		var missing = [for (name in expected) if (actual.indexOf(name) < 0) name];
		return 'extra ${extra.join(", ")}; missing ${missing.join(", ")}';
	}
}
